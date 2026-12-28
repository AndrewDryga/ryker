defmodule Ryker.Work.RecheckCorrection do
  @moduledoc "Identify missing evidence in a closed, restricted observation."
  alias Ryker.{CanonicalJSON, Crypto, Records, Repo, StateTools, UTCDateTime, Waits}
  alias Ryker.Work.{CandidateResponse, Final, RecheckReceipt, Turn, ValidationContext, Validator}

  @reads ~w(get_work_state wait_for_run cite_source recent_runs list_automations read_github_ci
            read_github_pull_request read_slack_source search_memory find_actions get_operation)

  # No saved verdict and no external action.
  # The new turn must still read its own sources and cite them independently.
  def gap(
        episode,
        %Turn{
          submission: %{"output_schema" => schema},
          candidate: body,
          candidate_attempt: 1,
          candidate_sha256: digest,
          validation_intent: nil,
          validation_intent_fingerprint: nil,
          validation_receipt: nil,
          validation_history: [],
          final_preflight_candidate_sha256: nil,
          delivery_document: nil,
          cancellation_receipt: %{
            "kind" => "terminal_turn",
            "remote_state" => "cancelled",
            "session_state" => "closed"
          }
        } = turn
      )
      when is_binary(body) do
    with true <- schema == Final.json_schema(:shadow) and Crypto.sha256_hex(body) == digest,
         {:ok,
          %CandidateResponse{
            operational_pruned_at: nil,
            body: ^body,
            sha256: ^digest,
            byte_size: bytes
          }}
         when bytes == byte_size(body) <-
           Repo.fetch(CandidateResponse.Query.current_attempt(turn)),
         true <- only_reads?(turn),
         context = ValidationContext.build(episode, turn),
         {:accept,
          %{
            final: %Final{
              delivery: :none,
              state: :complete,
              title: nil,
              settled_inputs: [],
              pull_request_body: nil,
              artifact_refs: [],
              record_refs: refs
            }
          }} <-
           Validator.validate(body, context, Repo.now!()) do
      correctable?(episode, turn, refs)
    else
      _ -> false
    end
  end

  def gap(_, _), do: false

  defp only_reads?(turn) do
    unexpected =
      turn.id
      |> StateTools.CallRecord.Query.by_turn_id()
      |> StateTools.CallRecord.Query.outside_tools(@reads)

    not Repo.exists?(unexpected)
  end

  # A corrected source can hide a completion along with its obsolete
  # citations. Never recover the old prose or accept the empty conclusion.
  defp correctable?(
         episode,
         %Turn{submission: %{"context" => context, "prompt" => prompt}} = turn,
         []
       ) do
    with %{"records" => records} when is_list(records) <- context,
         {:ok, %{"work" => ^context}} <- Jason.decode(prompt),
         false <- Repo.exists?(Records.Record.Query.by_turn_id(turn.id)),
         goals = Records.goals(turn.episode_id),
         true <- Enum.all?(goals, &completed_before?(&1, turn.inserted_at)) do
      cond do
        not Map.has_key?(context, "current_goals") ->
          Enum.any?(goals, &missing_completion?(&1, records)) && :missing_goal

        not Map.has_key?(context, "prior_reply_delivered_at") and
            timed_scope?(episode, turn, context, goals) ->
          :missing_delivery

        true ->
          false
      end
    else
      _ -> false
    end
  end

  defp correctable?(%{active_input_refs: [_]}, turn, refs), do: mixed?(turn, refs) && :mixed
  defp correctable?(_, _, _), do: false

  # An empty first answer can be corrected, never accepted. A receipt only
  # proves delivery of the visible earlier answer, not a later observation.
  def clarify?(
        episode,
        %Turn{
          candidate_attempt: 1,
          validation_history: [],
          submission: %{"context" => %{"prior_reply_delivered_at" => at} = context}
        } = turn
      )
      when is_binary(at) do
    goals = Records.goals(episode.id)

    Enum.all?(goals, &completed_before?(&1, turn.inserted_at)) and
      timed_scope?(episode, turn, context, goals)
  end

  def clarify?(_, _), do: false

  defp timed_scope?(
         episode,
         turn,
         %{"records" => records, "current_goals" => shown} = context,
         goals
       )
       when is_list(records) and is_list(shown) do
    with at when is_binary(at) <- RecheckReceipt.delivered_at(episode, context),
         true <- Map.get(context, "prior_reply_delivered_at", at) == at,
         true <- Enum.any?(goals, &(&1["kind"] == "schedule" and &1["required"])),
         true <-
           Enum.all?(goals, fn goal ->
             Enum.any?(shown, &(&1["id"] == goal["id"] and &1["state"] == "completed"))
           end),
         false <- Repo.exists?(Waits.EventSubscription.Query.active_in_episode(episode.id)),
         true <- Repo.exists?(StateTools.CallRecord.Query.inspected_reads(turn.id)) do
      waits =
        episode.id
        |> Records.Record.Query.by_episode_id()
        |> Records.Record.Query.by_kind("event_wait")
        |> Records.Record.Query.open()
        |> Repo.all()

      waits != [] and
        Enum.all?(waits, fn wait ->
          Records.Record.document(wait) in records and
            elapsed_check?(wait, goals, turn.inserted_at)
        end)
    else
      _ -> false
    end
  end

  defp timed_scope?(_, _, _, _), do: false

  defp elapsed_check?(wait, goals, cutoff) do
    with {:ok, deadline} <- UTCDateTime.parse(wait.payload["deadline_at"]),
         true <- DateTime.before?(deadline, cutoff),
         {:ok, due} <-
           Waits.EventWaitTiming.due_at(wait.payload["event_matcher"], wait.inserted_at) do
      Enum.any?(
        goals,
        &(&1["kind"] == "schedule" and &1["required"] and DateTime.after?(&1["changed_at"], due))
      )
    else
      _ -> false
    end
  end

  defp completed_before?(
         %{
           "authority" => "read_only",
           "state" => "completed",
           "kind" => kind,
           "changed_at" => at,
           "successor_id" => nil
         },
         cutoff
       )
       when kind in ["check", "schedule"], do: DateTime.before?(at, cutoff)

  defp completed_before?(_, _), do: false

  defp missing_completion?(goal, records) do
    goal["required"] and not Enum.any?(records, &completion?(&1, goal["id"]))
  end

  defp completion?(
         %{"kind" => "goal_state", "payload" => %{"state" => "completed", "goal_id" => id}},
         id
       ),
       do: true

  defp completion?(_, _), do: false

  defp mixed?(turn, refs) when length(refs) > 1 do
    rows = Records.DiagnosticEvidence.cited(turn.episode_id, refs)
    all = Records.Record.Query.by_episode_id(turn.episode_id)
    reported = Enum.reject(rows, & &1.directly_observed)

    length(rows) == length(refs) and length(rows) == Repo.aggregate(all, :count) and
      match?([%{payload: %{"source_id" => "slack-" <> _}}], reported) and
      Enum.all?(rows, &verified?(&1, turn.id))
  end

  defp mixed?(_, _), do: false

  defp verified?(row, turn_id) do
    saved = %{"payload" => row.payload, "continuation" => nil}

    row.turn_id == turn_id and row.status == :open and is_nil(row.continuation) and
      row.payload["relation"] == "supports" and row.payload["supersedes"] == [] and
      row.payload_fingerprint == CanonicalJSON.digest(saved) and
      row.directly_observed == StateTools.DiagnosticSources.observed?(turn_id, row.payload)
  end
end
