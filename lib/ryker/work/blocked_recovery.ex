defmodule Ryker.Work.BlockedRecovery do
  @moduledoc """
  Revisit one blocked owner. Only settled automated investigations can get
  one isolated observation. A later alert by itself never closes an incident.
  """
  alias Ryker.{CoopFleet, Delivery, Emisar, Episodes, Ingress, Operator, Publication, Repo}
  alias Ryker.Work.{Cancellation, Custody, Recheck, RetainedCheckpoint, Session, Submission, Turn}

  @doc "Check one owner, moving past it even when evidence is incomplete."
  def next(cursor, dispatcher_options) do
    case Repo.one(candidates(cursor)) do
      nil ->
        nil

      {id, episode_id, _, _, true} ->
        RetainedCheckpoint.reconcile(episode_id, dispatcher_options)
        id

      {id, _, _, _, _} = owner ->
        # cite_source is a fixed tool on every configured gateway.
        executor = dispatcher_options[:executor_options]

        if executor[:state_tools_endpoint] && executor[:state_tools_secret],
          do: Custody.Cancellation.recheck(owner)

        id
    end
  end

  defp candidates(cursor) do
    Operator.FailureDismissal.Query.unacknowledged_work()
    |> Turn.Query.next_blocked_recovery(cursor)
  end

  @doc "Check again under the owner and session locks. Custody also verifies the precise Coop operation keys."
  def eligible?(
        {id, _, _, _, false} = owner,
        %Episodes.Episode{destination_transport: "slack"} = episode,
        %Session{execution_kind: :work, workspace_task: nil, publication_target: nil},
        %Turn{
          status: :blocked,
          last_error_code: "work_execution_blocked",
          remote_operation_kind: nil,
          remote_operation_key: nil,
          completion_receipt: nil,
          accepted_at: nil,
          external_receipt: nil,
          slack_write_started_at: nil,
          cancellation_intent: %{"action" => "block", "cancel_ref" => nil},
          cancellation_receipt: %{} = receipt
        } = turn
      ) do
    not Recheck.recheck?(turn.turn_ref) and
      stopped?(turn, receipt) and
      Repo.peek(candidates(nil) |> Turn.Query.by_ids([id])) == owner and
      settled_stop?(episode, turn) and
      current_alert?(episode, turn)
  end

  def eligible?(_, _, _, _), do: false

  @doc "Validate the exact stop and exclude conflicting effects before either automatic transfer."
  def settled_stop?(episode, %Turn{cancellation_receipt: %{} = receipt} = turn),
    do: consistent?(turn, receipt) and settled?(episode, turn)

  def settled_stop?(_, _), do: false

  defp consistent?(turn, receipt) do
    turn.cancellation_intent["reason"] == turn.last_error_detail and
      Cancellation.prepare_receipt(receipt) == {:ok, receipt} and
      Cancellation.fingerprint(turn.cancellation_intent) ==
        turn.cancellation_intent_fingerprint and
      Cancellation.fingerprint(receipt) == turn.cancellation_receipt_fingerprint and
      (is_nil(turn.submission) or
         Submission.fingerprint(turn.submission) == turn.submission_fingerprint)
  end

  defp settled?(episode, turn) do
    not Repo.exists?(Turn.Query.prevents_recheck(episode.id, turn.id)) and
      not Repo.exists?(
        CoopFleet.Command.Query.by_episode_id(episode.id)
        |> CoopFleet.Command.Query.unsettled()
      ) and
      not Repo.exists?(Publication.Publication.Query.by_episode_id(episode.id)) and
      not Repo.exists?(Emisar.Approval.Query.by_episode_id(episode.id)) and
      not Repo.exists?(
        Delivery.PlatformAction.Query.by_episode_id(episode.id)
        |> Delivery.PlatformAction.Query.unsettled()
      )
  end

  # One alert stopped while the history reader handled a rolled-back read.
  # No other exception, even from the same function, authorizes a new run.
  defp stopped?(
         %Turn{
           submission: nil,
           coop_turn_id: nil,
           candidate: nil,
           validation_intent: nil,
           last_error_detail: "work_host_exception: Ryker failure origin " <> description
         },
         %{"kind" => "absent_turn", "submit_operation_ref" => nil}
       ) do
    with [header, "{:work_host_exception, MatchError," <> _] <-
           String.split(description, "\n", parts: 2),
         {:ok,
          %{
            "module" => "Elixir.Ryker.Work.Dispatcher",
            "check" => "executor_exception",
            "location" => site
          }}
         when is_binary(site) <- Jason.decode(header) do
      String.ends_with?(site, "Ryker.Records.DerivedContext.filter/4")
    else
      _unknown -> false
    end
  end

  defp stopped?(
         %Turn{submission: %{}, session_id: session_id, last_error_detail: detail},
         %{"kind" => "terminal_turn", "remote_state" => state}
       )
       when is_binary(detail) and state in ~w(cancelled failed interrupted budget_exhausted) do
    String.starts_with?(detail, [
      "work_retry_exhausted: {:work_retry_exhausted, {:coop_session_replacement_required, #{inspect(session_id)},",
      "work_continuation_deadline_elapsed: :work_continuation_deadline_elapsed",
      ~s(work_turn_terminal: {:work_turn_terminal, "failed", "output_contract_failed",),
      ~s(work_turn_terminal: {:work_turn_terminal, "failed", "acp_timeout",),
      ~s(work_turn_terminal: {:work_turn_terminal, "failed", "acp_process_error",)
    ])
  end

  defp stopped?(_, _), do: false

  # A sent prompt was bound to its own inputs. Only an absent pre-submit
  # read may take an automated update into its first briefing.
  defp current_alert?(episode, turn) do
    refs = episode.active_input_refs ++ episode.queued_input_refs

    length(refs) <= 16 and
      same_inputs?(episode, turn) and
      sources_match?(episode, refs)
  end

  defp same_inputs?(episode, %Turn{submission: nil}), do: length(episode.queued_input_refs) <= 1

  defp same_inputs?(episode, turn) do
    episode.queued_input_refs == [] and
      episode.active_input_refs == (turn.selected_input_refs || [])
  end

  defp sources_match?(episode, refs) do
    events =
      episode.id
      |> Episodes.Event.Query.by_episode_id()
      |> Episodes.Event.Query.by_kind(:input_admitted)
      |> Episodes.Event.Query.limit_to(17)
      |> Repo.all()

    entries =
      episode.id
      |> Ingress.Inbox.Entry.Query.by_episode_id()
      |> Ingress.Inbox.Entry.Query.limit_to(17)
      |> Repo.all()

    length(entries) in 1..16 and length(events) == length(entries) and
      refs -- Enum.map(events, & &1.dedupe_key) == [] and
      Enum.all?(entries, &automated?/1) and
      Enum.all?(events, &verified?(episode, &1, entries))
  end

  defp verified?(episode, event, entries) do
    with {:ok, source} <- Ingress.Inbox.fetch_admitted_source(episode, event),
         true <- source in entries do
      event.payload["actor_ref"] == "slack:#{source.actor_kind}:#{source.actor_ref}"
    else
      _ -> false
    end
  end

  defp automated?(entry) do
    entry.source_kind == "slack" and entry.execution_mode == :live and
      entry.actor_kind in [:bot, :app] and entry.slack_audience == :ambient and
      entry.event_kind in [:message, :edit] and entry.status == :decided and
      is_nil(entry.operational_pruned_at) and
      not Repo.exists?(Ingress.Inbox.Entry.Query.later_revisions_of(entry))
  end
end
