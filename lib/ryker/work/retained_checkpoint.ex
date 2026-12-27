defmodule Ryker.Work.RetainedCheckpoint do
  @moduledoc """
  Save the previous worker's clean unmerged commit when a replacement stopped
  before starting. Only the same request may resume from the verified bundle.
  The original working copy stays in retention.
  """
  alias Ryker.{ConversationRef, CoopFleet, Emisar, Episodes}
  alias Ryker.ErrorDetail
  alias Ryker.GitObject
  alias Ryker.{Ingress, Operator, Records}
  alias Ryker.{Repo, Settings, Slack}
  alias Ryker.Work.{BlockedRecovery, Custody, RepositoryContext, RepositorySource, Session, Turn}
  alias Ryker.Work.Custody.{Locks, Sessions}

  @doc "Save the retained checkpoint once and reauthorize the original task before resuming."
  def reconcile(episode_id, options) do
    executor = options[:executor_options]

    with %Turn{last_error_detail: "coop_workspace_checkpoint_required:" <> _} = turn <-
           blocked_turn(episode_id),
         CoopFleet.Client <- executor[:api],
         %CoopFleet.Client{} = client <- executor[:client] do
      recover(turn, client)
      :handled
    else
      _ -> :skip
    end
  end

  defp blocked_turn(episode_id) do
    Operator.FailureDismissal.Query.unacknowledged_work()
    |> Turn.Query.by_episode_id(episode_id)
    |> Repo.peek()
  end

  # Recheck at delivery as well as enqueue. A worker poll already holds the
  # worker lock, so never take the episode lock in reverse order here.
  @doc false
  def capture_request?(source, payload, key) do
    with %Turn{session_id: id} = turn <- blocked_turn(source.episode_id),
         %Episodes.Episode{} = episode <-
           Repo.peek(Episodes.Episode.Query.working_for(source.episode_id, :turn, turn.turn_ref)),
         %Session{id: ^id} = session <-
           Repo.peek(Session.Query.latest_of_episode(source.episode_id)),
         {:ok, _} <- CoopFleet.JobAuthority.validate(source),
         {:ok, proof} <- proof(episode, turn, source, session),
         :missing <- saved(proof) do
      key == proof.key and
        payload == %{
          "coop_session_id" => source.coop_session_id,
          "expected_revision" => source.discard_plan_expected_revision,
          "repository_ref" => source.repository_ref,
          "session_ref" => source.id
        }
    else
      _ -> false
    end
  end

  defp recover(turn, client) do
    with {:ok, proof} <- Repo.transaction(fn -> locked_proof(turn) end),
         :ok <- capture(turn, proof, client),
         {:ok, transfer} <- saved(proof),
         true <- pinned?(proof, transfer) and settled?(proof, turn),
         {:ok, entry} <- instruction(proof.episode, proof.session),
         true <- Slack.TaskAccess.proactive?(entry),
         {:ok, descriptor} <-
           CoopFleet.Checkpoints.export(proof.source, client.bridge_options, &verified/2),
         true <- descriptor == transfer.descriptor do
      transfer(turn, proof, transfer, entry)
    end
  end

  defp verified(descriptor, _stream), do: {:ok, descriptor}

  # The saved copy survives a refused transfer. A recovery never supplies
  # a new approval. Lock in the same order as Records.TaskOffers.start/4.
  defp transfer(turn, proof, transfer, entry) do
    Repo.transaction(fn ->
      authorize!(proof, entry)
      current = locked_proof(turn)
      ensure_unchanged(current == proof and saved(current) == {:ok, transfer})
      ensure_unchanged(settled?(current, turn))
      Custody.retry_blocked(current.episode.key, Custody.recovery_fingerprint(turn))
    end)
  end

  defp authorize!(%{episode: episode, session: session}, entry) do
    conversation = episode.destination_conversation_ref
    destination = %{transport: "slack", conversation_ref: conversation}

    with :ok <- Episodes.ConversationLock.lock(destination),
         :ok <- Settings.synchronize_in_transaction(),
         :ok <- Records.TaskInstruction.lock_source(entry),
         :ok <- Slack.ChannelFence.authorize_in_transaction("slack", conversation),
         {:ok, ^entry} <- instruction(episode, session),
         true <- Slack.TaskAccess.proactive?(entry),
         true <- current_policy?(conversation, session) do
      :ok
    else
      _changed -> Repo.rollback(:task_grant_changed)
    end
  end

  defp instruction(episode, session) do
    parent = episode.linked_episode_id
    conversation = episode.destination_conversation_ref
    actor = "system:proactive:" <> conversation
    task = session.workspace_task
    ref = task["offer_ref"]
    repository = session.repository_ref

    with "slack" <- episode.destination_transport,
         true <- episode.input_revisions == %{"task-confirmation:#{ref}" => 1},
         %Records.Record{
           episode_id: ^parent,
           ref: ^ref,
           status: :confirmed,
           confirmed_by_actor_ref: ^actor,
           confirmation_ref: event_id,
           payload: %{"kind" => "engineering", "repository" => ^repository} = payload
         } <-
           Repo.peek(Records.Record.Query.task_offer_confirming(episode.id)),
         true <- task["instruction_ref"] == event_id,
         true <- Map.delete(task, "offer_ref") == Map.take(payload, Map.keys(task)),
         {:ok, ^event_id} <- Ecto.UUID.cast(event_id),
         %Episodes.Event{episode_id: ^parent} = event <-
           Repo.peek(Episodes.Event.Query.by_id(event_id)),
         {:ok,
          %Ingress.Inbox.Entry{
            source_kind: "slack",
            status: :decided,
            operational_pruned_at: nil,
            destination_conversation_ref: ^conversation
          } = entry} <-
           Ingress.Inbox.fetch_admitted_source(%{id: parent}, event),
         false <- Repo.exists?(Ingress.Inbox.Entry.Query.later_revisions_of(entry)) do
      {:ok, entry}
    else
      _ -> :invalid
    end
  end

  defp current_policy?(conversation, session) do
    with {:ok, workspace, channel} <- ConversationRef.parse_slack(conversation),
         {:ok, snapshot} <- Settings.fetch(),
         default = Settings.default_environment_ref(snapshot),
         ref when is_binary(ref) <-
           Slack.ChannelConfigurations.channel_environment_ref(workspace, channel, default),
         true <- ref == session.environment_ref,
         %Settings.Environment{} = environment <- Settings.environment(snapshot, ref),
         true <- session.repository_ref in Settings.Environment.writable_refs(environment),
         true <- same_repository?(snapshot, session),
         true <-
           session.repository_context["parallel_goal_limit"] == environment.parallel_goal_limit do
      Enum.any?(CoopFleet.JobTemplates.from_settings(snapshot), fn policy ->
        policy.purpose == :contributor and policy.policy_name == session.policy and
          policy.policy_digest == session.policy_digest and
          session.authority_digest in [nil, policy.authority_digest] and
          policy.repositories == RepositoryContext.readable_repositories(session)
      end) and emisar_pin?(snapshot, session)
    else
      _ -> false
    end
  end

  defp same_repository?(snapshot, session) do
    source = session.worker_job_document["source"]

    Enum.any?(
      snapshot.github_bindings,
      &(&1.repository_ref == session.repository_ref and
          &1.repository_id == source["github_repository_id"])
    ) and
      Enum.any?(
        snapshot.repositories,
        &(&1.ref == session.repository_ref and
            &1.github_repository == source["github_repository"])
      )
  end

  defp emisar_pin?(snapshot, session) do
    case Emisar.Connections.resolve(snapshot, session.environment_ref) do
      {:ok, pin} -> Sessions.session_authority(session).emisar == pin
      {:error, :not_configured} -> is_nil(session.emisar_connection_ref)
      _ -> false
    end
  end

  defp pinned?(%{source: source, session: session}, transfer) do
    # A new job gets a fresh reference and can refresh read-only companions.
    # Its writable tree must be the very one the saved checkpoint came from.
    base = transfer.descriptor["base_revision"]

    with {:ok, _} <- CoopFleet.JobAuthority.validate(session),
         {:ok, _} <- CoopFleet.JobAuthority.validate(source),
         true <- GitObject.id?(base) do
      authority(source) == authority(session) and is_nil(session.publication_target) and
        Enum.all?(
          [source, session],
          &(get_in(&1.worker_job_document, ["source", "binding", "base_commit"]) == base)
        )
    else
      _ -> false
    end
  end

  defp authority(session) do
    session
    |> Sessions.session_authority()
    |> Map.drop([:worker_job_document, :worker_job_digest])
  end

  defp settled?(%{source: source, session: session, episode: episode}, turn) do
    # Only the first turn of the first replacement can spend this retry.
    other = Turn.Query.by_session_id(session.id) |> Turn.Query.excluding_ids([turn.id])

    source.generation == 1 and not Repo.exists?(other) and
      BlockedRecovery.settled_stop?(episode, turn)
  end

  defp ensure_unchanged(true), do: :ok
  defp ensure_unchanged(false), do: Repo.rollback(:changed)

  defp enqueue(turn, proof, "checkpoint_workspace", operation) do
    case Repo.transaction(fn ->
           CoopFleet.ControlPlane.lock_holding_workers(proof.source.id)
           ensure_unchanged(locked_proof(turn) == proof)
           operation.()
         end) do
      {:ok, result} -> result
      error -> error
    end
  end

  # A crash after capture finds its transfer again. A crash before it uses
  # the same worker operation. Never wait for the worker under a SQL lock.
  defp capture(turn, proof, client) do
    case saved(proof) do
      {:ok, _} ->
        :ok

      :missing ->
        guarded = CoopFleet.Client.with_enqueue_guard(client, &enqueue(turn, proof, &1, &2))

        with {:ok, _} <-
               CoopFleet.Client.checkpoint_workspace(
                 guarded,
                 proof.source.coop_session_id,
                 proof.key,
                 proof.revision
               ),
             do: :ok

      :conflict ->
        :conflict
    end
  end

  defp saved(proof) do
    case Repo.fetch(
           CoopFleet.WorkspaceCheckpointTransfer.Query.latest_for_replacement(proof.session)
         ) do
      {:error, :not_found} ->
        :missing

      {:ok, {transfer, source}} ->
        with true <- source.id == proof.source.id,
             true <- transfer.descriptor["committed_revision"] == proof.head,
             {:ok, command} <- Repo.fetch(CoopFleet.Command.Query.by_id(transfer.command_id)),
             true <-
               command.idempotency_key == proof.key and command.kind == "checkpoint_workspace" and
                 command.payload["coop_session_id"] == source.coop_session_id and
                 command.payload["expected_revision"] == proof.revision do
          {:ok, transfer}
        else
          _ -> :conflict
        end
    end
  end

  defp locked_proof(turn) do
    with {:ok, episode} <-
           Locks.fetch_and_lock_episode_owner(turn.episode_id, :turn, turn.turn_ref),
         {:ok, session, ^turn} <-
           Locks.fetch_and_lock_turn_after_episode(episode.id, episode.owner_ref),
         true <-
           Repo.exists?(
             Turn.Query.by_id(Operator.FailureDismissal.Query.unacknowledged_work(), turn.id)
           ),
         %Session{id: id} when id == session.id <-
           Repo.peek(Session.Query.latest_of_episode(episode.id)),
         {:ok, source} <-
           Repo.fetch(Session.Query.lock_for_update(Session.Query.previous_generation(session))),
         {:ok, proof} <- proof(episode, turn, source, session) do
      proof
    else
      _ -> Repo.rollback(:not_recoverable)
    end
  end

  defp proof(episode, turn, source, session) do
    revision = source.discard_plan_expected_revision
    remote = source.coop_session_id

    with %{execution_mode: :live, history_pruned_at: nil, queued_input_refs: []} <- episode,
         true <- unstarted?(turn) and turn.last_error_detail == reason(source),
         true <- retained?(source) and same_task?(source, session),
         %{
           "session_id" => ^remote,
           "revision" => ^revision,
           "workspace" => %{"dirty" => false, "unmerged" => true, "head" => head}
         } <-
           source.discard_plan,
         true <- GitObject.id?(head),
         true <-
           Ryker.CanonicalJSON.digest(source.discard_plan) == source.discard_plan_fingerprint do
      {:ok,
       %{
         episode: episode,
         source: source,
         session: session,
         head: head,
         revision: revision,
         key: "ryker:retained:#{source.id}:r#{revision}"
       }}
    else
      _ -> :invalid
    end
  end

  defp reason(source) do
    reason = {:coop_workspace_checkpoint_required, source.id, source.generation}
    {code, detail} = ErrorDetail.describe(reason, :work_execution_failed)
    "#{code}: #{detail}"
  end

  defp unstarted?(turn) do
    turn.last_error_code == "work_execution_blocked" and
      turn.cancellation_intent["action"] == "block" and
      is_nil(turn.cancellation_intent["cancel_ref"]) and
      turn.cancellation_receipt["kind"] == "absent_turn" and
      is_nil(turn.cancellation_receipt["submit_operation_ref"]) and
      Enum.all?(
        [
          turn.remote_operation_kind,
          turn.remote_operation_key,
          turn.slack_write_started_at,
          turn.accepted_at,
          turn.coop_turn_id,
          turn.submission,
          turn.candidate,
          turn.completion_receipt,
          turn.result_ref,
          turn.delivery_ref,
          turn.external_receipt,
          turn.operational_pruned_at,
          turn.operator_stop,
          turn.lease_ref,
          turn.validation_intent,
          turn.candidate_sha256
        ],
        &is_nil/1
      )
  end

  defp retained?(source) do
    source.cleanup_status == :retained and source.retained_reason == "unpublished_unmerged" and
      is_binary(source.coop_session_id) and not is_nil(source.closed_at) and
      is_integer(source.discard_plan_expected_revision) and
      source.discard_plan_expected_revision > 0
  end

  defp same_task?(source, session) do
    source.generation + 1 == session.generation and is_map(source.workspace_task) and
      source.workspace_task == session.workspace_task and
      source.repository_ref == session.repository_ref and
      source.execution_kind == :work and session.execution_kind == :work and
      RepositorySource.same?(source.repository_source, session.repository_source)
  end
end
