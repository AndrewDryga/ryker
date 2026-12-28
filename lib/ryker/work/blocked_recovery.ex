defmodule Ryker.Work.BlockedRecovery do
  @moduledoc """
  Revisit one blocked owner. Only settled automated investigations can get
  one isolated observation. A later alert by itself never closes an incident.
  """
  alias Ryker.{Admission, CanonicalJSON, CoopFleet, Delivery, Emisar, Episodes}
  alias Ryker.{ErrorDetail, Ingress, Operator, Publication, Records, Repo, Waits}
  alias Ryker.Work.{Cancellation, Custody, Recheck, RecheckJob, RetainedCheckpoint}
  alias Ryker.Work.{Session, Submission, Turn}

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
          do: Custody.Cancellation.recheck(owner, executor[:client])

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
        %Session{execution_kind: :work, workspace_task: nil, publication_target: nil} = session,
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
          cancellation_receipt: %{}
        } = turn,
        client
      ) do
    eligible_stop?(episode, session, turn, client) and
      Repo.peek(candidates(nil) |> Turn.Query.by_ids([id])) == owner and
      settled_stop?(episode, turn, :observation) and
      current_alert?(episode, session, turn)
  end

  def eligible?(_, _, _, _, _), do: false

  # Setup on an old worker failed before the observer could submit a prompt.
  # The replacement remains an observer. Its predecessor also has a recheck
  # ref, so prevents_recheck/2 will reject a further attempt.
  defp eligible_stop?(
         %{queued_input_refs: []} = episode,
         %Session{
           coop_session_id: nil,
           worker_job_document: %{"model_credentials" => "controller"}
         } = session,
         %Turn{
           turn_ref: "turn:recheck:" <> origin,
           submission: nil,
           coop_turn_id: nil,
           candidate: nil,
           validation_intent: nil,
           cancellation_receipt: %{
             "kind" => "absent_turn",
             "submit_operation_ref" => nil,
             "remote_session_id" => nil
           }
         } = turn,
         %CoopFleet.Client{bridge: CoopFleet.Bridge} = client
       ) do
    refused_setup?(turn.last_error_detail) and RecheckJob.restricted?(session) and
      CoopFleet.Client.accepts_session?(client, session) and
      first_observer?(episode.id, origin, turn.turn_ref)
  end

  defp eligible_stop?(_episode, _session, turn, _client),
    do: not Recheck.recheck?(turn.turn_ref) and stopped?(turn, turn.cancellation_receipt)

  defp first_observer?(episode_id, id, ref) do
    with {:ok, ^id} <- Ecto.UUID.cast(id),
         %Turn{status: :superseded, cancellation_receipt: %{} = receipt} = prior <-
           Repo.peek(Turn.Query.by_episode_id(episode_id) |> Turn.Query.by_id(id)),
         {:ok, intent} <-
           Cancellation.new_transfer(ref, "transfer:recheck:#{id}", nil, prior.last_error_detail) do
      prior.cancellation_intent == intent and consistent?(prior, receipt) and
        stopped?(prior, receipt)
    else
      _ -> false
    end
  end

  defp refused_setup?(saved) do
    failure =
      {:coop_operation_failed, "network_unavailable", Ryker.Coop.Documents.account_refusal()}

    Enum.any?([failure, {:work_retry_exhausted, failure}], fn reason ->
      {code, description} = ErrorDetail.describe(reason, :work_execution_failed)
      saved == "#{code}: #{description}"
    end)
  end

  @doc "Validate the exact stop and exclude conflicting effects before either automatic transfer."
  def settled_stop?(episode, turn), do: settled_stop?(episode, turn, :checkpoint)

  defp settled_stop?(episode, %Turn{cancellation_receipt: %{} = receipt} = turn, purpose),
    do: consistent?(turn, receipt) and settled?(episode, turn, purpose)

  defp settled_stop?(_, _, _), do: false

  defp consistent?(turn, receipt) do
    turn.cancellation_intent["reason"] == turn.last_error_detail and
      Cancellation.prepare_receipt(receipt) == {:ok, receipt} and
      Cancellation.fingerprint(turn.cancellation_intent) ==
        turn.cancellation_intent_fingerprint and
      Cancellation.fingerprint(receipt) == turn.cancellation_receipt_fingerprint and
      (is_nil(turn.submission) or
         Submission.fingerprint(turn.submission) == turn.submission_fingerprint)
  end

  defp settled?(episode, turn, purpose) do
    commands =
      CoopFleet.Command.Query.by_episode_id(episode.id) |> CoopFleet.Command.Query.unsettled()

    pending =
      case purpose do
        :observation -> CoopFleet.Command.Query.excluding_lost_turn_read(commands, turn)
        :checkpoint -> commands
      end

    not Repo.exists?(Turn.Query.prevents_recheck(episode.id, turn.id)) and
      not Repo.exists?(pending) and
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

  # Do not widen an investigation across actors, conversations or work policies.
  @scope ~w(source_ref actor_kind actor_ref destination_transport destination_conversation_ref
            work_profile repository_ref work_policy work_policy_digest slack_bot_user_ref source_capabilities)a

  defp current_alert?(episode, session, turn) do
    refs = episode.active_input_refs ++ episode.queued_input_refs

    length(refs) <= 16 and
      (is_nil(turn.submission) or episode.active_input_refs == (turn.selected_input_refs || [])) and
      sources_match?(episode, session, turn, refs)
  end

  defp sources_match?(episode, session, turn, refs) do
    events =
      episode.id
      |> Episodes.Event.Query.by_episode_id()
      |> Episodes.Event.Query.by_kind(:input_admitted)
      |> Episodes.Event.Query.ordered_by_sequence()
      |> Episodes.Event.Query.limit_to(17)
      |> Repo.all()

    entries =
      episode.id
      |> Ingress.Inbox.Entry.Query.by_episode_id()
      |> Ingress.Inbox.Entry.Query.limit_to(17)
      |> Repo.all()

    {host, slack} =
      Enum.split_with(events, &match?(%{"actor_ref" => "system:" <> _}, &1.payload))

    with true <- length(events) in 1..16 and entries != [] and length(slack) == length(entries),
         true <- refs -- Enum.map(events, & &1.dedupe_key) == [],
         true <- Enum.all?(entries, &automated?/1),
         [_] <- Enum.uniq_by(entries, &Map.take(&1, @scope)),
         sources = Enum.map(slack, &verified_source(episode, &1)),
         [] <- entries -- sources,
         true <- host_matches?(host, episode, session, slack) do
      current_inputs?(episode, turn, slack, sources)
    else
      _ -> false
    end
  end

  # A wakeup and a completed linked check have no inbox row. Reconstruct
  # the exact command from the saved producer before trusting either.
  defp host_matches?([], _, _, _), do: true

  defp host_matches?(
         [event],
         %{active_input_refs: [active], queued_input_refs: []} = episode,
         session,
         slack
       ) do
    last = List.last(slack)

    proof =
      cond do
        active == event.dedupe_key and event.sequence > last.sequence ->
          Waits.EventWaits.timer_admission(episode, event)

        active == last.dedupe_key and event.sequence < last.sequence ->
          Records.IncidentVerification.completed_admission(episode, event, session)

        true ->
          :unverified
      end

    with {:ok, origin, record, command} <- proof,
         true <- Enum.any?(slack, &(&1.id == origin and &1.sequence < event.sequence)) do
      episode.input_revisions[command.native_input_id] == command.revision and
        original_admission?(event, record, command)
    else
      _ -> false
    end
  end

  defp host_matches?(_, _, _, _), do: false

  defp original_admission?(event, record, command) do
    saved = %{"payload" => record.payload, "continuation" => record.continuation}

    record.payload_fingerprint == CanonicalJSON.digest(saved) and
      event.occurred_at == command.occurred_at and
      event.dedupe_key == Episodes.Command.dedupe_key(command) and
      event.fingerprint == Episodes.Command.fingerprint(command) and
      event.payload == Episodes.Command.document(command)
  end

  defp verified_source(episode, event) do
    with {:ok, source} <- Ingress.Inbox.fetch_admitted_source(episode, event),
         true <- event.payload["actor_ref"] == "slack:#{source.actor_kind}:#{source.actor_ref}",
         true <- event.payload["native_input_id"] == source.native_input_id,
         true <- event.payload["revision"] == source.revision do
      source
    else
      _ -> nil
    end
  end

  defp automated?(entry) do
    entry.source_kind == "slack" and entry.execution_mode == :live and
      entry.actor_kind in [:bot, :app] and entry.slack_audience == :ambient and
      entry.event_kind in [:message, :edit] and entry.status == :decided and
      is_nil(entry.operational_pruned_at)
  end

  defp current_inputs?(%{queued_input_refs: []} = episode, _turn, _events, sources),
    do: Enum.all?(sources, &latest?(episode, &1))

  # Match the complete admission sequence. For a prompt already sent,
  # use the host admission time, never the sender's clock.
  defp current_inputs?(
         %{active_input_refs: [first], queued_input_refs: queued} = episode,
         turn,
         [%{dedupe_key: first} | admitted] = events,
         [opening | updates]
       ) do
    queued == Enum.map(admitted, & &1.dedupe_key) and
      Enum.all?(admitted, &admitted_before_stop?(turn, &1)) and
      Enum.all?(updates, &continued?/1) and
      current_updates?(episode, events, opening, updates)
  end

  defp current_inputs?(_, _, _, _), do: false

  defp admitted_before_stop?(%Turn{submission: nil}, _event), do: true

  defp admitted_before_stop?(%Turn{cancelled_at: %DateTime{} = stopped}, event),
    do: DateTime.before?(event.inserted_at, stopped)

  defp admitted_before_stop?(_turn, _event), do: false

  defp continued?(%{decision_action: :continue_episode} = update) do
    case Admission.Decision.parse(update.decision_document) do
      {:ok,
       %{action: :continue_episode, relation: :same_work, separate_question: false} = decision} ->
        Admission.Decision.fingerprint(decision) == update.decision_fingerprint

      _ ->
        false
    end
  end

  defp continued?(_), do: false

  defp latest?(episode, entry) do
    episode.input_revisions[entry.native_input_id] == entry.revision and
      not Repo.exists?(Ingress.Inbox.Entry.Query.later_revisions_of(entry))
  end

  defp current_updates?(episode, _events, %{event_kind: :message} = opening, [
         %{event_kind: :edit} = update
       ]) do
    revisions =
      opening
      |> Ingress.Inbox.Entry.Query.later_revisions_of()
      |> Ingress.Inbox.Entry.Query.limit_to(2)

    opening.source_item_ref == update.source_item_ref and
      opening.destination_thread_ref == update.destination_thread_ref and
      latest?(episode, update) and Repo.all(revisions) == [update]
  end

  defp current_updates?(episode, events, opening, updates) do
    sources = [opening | updates]

    fits_transfer?(events) and
      Enum.uniq_by(sources, & &1.native_input_id) == sources and
      Enum.all?(Enum.zip(sources, updates), fn {prior, update} ->
        update.event_kind == :message and DateTime.before?(prior.occurred_at, update.occurred_at) and
          update.destination_thread_ref in [
            opening.destination_thread_ref,
            update.source_item_ref
          ]
      end) and Enum.all?(sources, &latest?(episode, &1))
  end

  # Two inputs already fit. For a larger observation, measure the frozen
  # payloads together and reject files that would expand the briefing.
  defp fits_transfer?([_, _]), do: true

  defp fits_transfer?(events) when length(events) <= 8 do
    payloads = Enum.map(events, & &1.payload)

    case Ryker.CanonicalJSON.encode(payloads, max_bytes: 32 * 1_024) do
      {:ok, bytes} ->
        not String.contains?(bytes, ~s("artifact_ref")) and Enum.all?(payloads, &file_free?/1)

      {:error, _} ->
        false
    end
  end

  defp fits_transfer?(_), do: false

  defp file_free?(%{"payload" => %{"content" => content}}) when is_map(content),
    do: content["files"] in [nil, []]

  defp file_free?(_), do: false
end
