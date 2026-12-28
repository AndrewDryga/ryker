defmodule Ryker.Work.RecheckCorrection do
  @moduledoc "Identify a closed first observation whose sole defect was one reported Slack citation."
  alias Ryker.{CanonicalJSON, Crypto, Records, Repo, StateTools}
  alias Ryker.Work.{CandidateResponse, Final, Turn, ValidationContext, Validator}

  @reads ~w(get_work_state wait_for_run cite_source recent_runs list_automations read_github_ci
            read_github_pull_request read_slack_source search_memory find_actions get_operation)

  # No saved verdict, no other records in the episode and no external action.
  # The new turn must still read its own sources and cite them independently.
  def eligible?(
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
      mixed?(turn, refs)
    else
      _ -> false
    end
  end

  def eligible?(_, _), do: false

  defp only_reads?(turn) do
    unexpected =
      turn.id
      |> StateTools.CallRecord.Query.by_turn_id()
      |> StateTools.CallRecord.Query.outside_tools(@reads)

    not Repo.exists?(unexpected)
  end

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
