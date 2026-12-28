defmodule Ryker.Work.Custody.Cancellation do
  @moduledoc """
  Stopping a turn: cancel, transfer, stop, and block requests, their settlement
  against terminal Coop proof, and the recovery of a blocked episode.

  A request freezes its intent on the turn first. When the episode has no turn
  row yet, the request settles in the same transaction; otherwise the turn
  keeps its owner until a leased worker records the exact terminal receipt, or
  the removal from Ryker of the worker holding the run, and only then does the
  episode cancel or transfer. Blocked work resumes through
  the same transfer path once an operator confirms the exact stopped turn.
  """
  import Ryker.Work.Custody.Locks
  alias Ryker.CanonicalJSON
  alias Ryker.CoopFleet
  alias Ryker.Defaults
  alias Ryker.Episodes
  alias Ryker.GitHub
  alias Ryker.Repo
  alias Ryker.Settings
  alias Ryker.Work.BlockedRecovery
  alias Ryker.Work.Cancellation, as: WorkCancellation
  alias Ryker.Work.Custody
  alias Ryker.Work.Custody.{CurrentAuthority, Delivery, Sessions, Turns}
  alias Ryker.Work.{OperationKeys, Recheck, RecheckJob, Session, Turn}

  @doc "Cancel against this observed owner. Held remote work settles through its usual cancellation proof."
  def cancel_current(%Episodes.Episode{state: state} = episode, _cancel_ref, _reason)
      when state in [:complete, :cancelled],
      do: {:ok, %{episode: episode, status: :settled}}

  def cancel_current(
        %Episodes.Episode{state: :working, owner_kind: :turn, owner_ref: turn_ref} = episode,
        cancel_ref,
        reason
      ) do
    request_cancel(
      episode.id,
      episode.key,
      turn_ref,
      cancel_ref,
      reason
    )
  end

  def cancel_current(
        %Episodes.Episode{state: state, owner_kind: owner_kind, owner_ref: owner_ref} = episode,
        cancel_ref,
        reason
      )
      when state in [:waiting_for_input, :waiting_for_event] and owner_kind in [:input, :event] do
    command = %Episodes.Command.CancelEpisode{
      cancel_ref: cancel_ref,
      episode_key: episode.key,
      expected_owner: %{kind: owner_kind, ref: owner_ref},
      occurred_at: DateTime.utc_now(),
      reason: reason
    }

    case Episodes.apply(command) do
      {:ok, transition} -> {:ok, %{episode: transition.episode, status: :settled}}
      {:error, reason} -> {:error, reason}
    end
  end

  def cancel_current(_episode, _cancel_ref, _reason),
    do: {:error, :work_owner_changed}

  @doc false
  @spec request_cancel(Ecto.UUID.t(), String.t(), String.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, term()}
  def request_cancel(episode_id, episode_key, turn_ref, cancel_ref, reason) do
    with {:ok, episode_id} <- uuid(episode_id, :episode_id),
         :ok <- reference(episode_key, :episode_key),
         :ok <- reference(turn_ref, :turn_ref),
         {:ok, intent} <- WorkCancellation.new_cancel(cancel_ref, reason) do
      request_cancellation(episode_id, episode_key, turn_ref, intent)
    end
  end

  @doc false
  @spec request_transfer(Ecto.UUID.t(), String.t(), String.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, term()}
  def request_transfer(episode_id, episode_key, turn_ref, new_turn_ref, transfer_ref) do
    with {:ok, episode_id} <- uuid(episode_id, :episode_id),
         :ok <- reference(episode_key, :episode_key),
         :ok <- reference(turn_ref, :turn_ref),
         {:ok, intent} <- WorkCancellation.new_transfer(new_turn_ref, transfer_ref) do
      request_cancellation(episode_id, episode_key, turn_ref, intent)
    end
  end

  @rerun_prefix "turn:rerun:"

  @doc false
  @spec request_rerun(
          Ecto.UUID.t(),
          String.t(),
          String.t(),
          Ecto.UUID.t(),
          String.t(),
          pos_integer(),
          :wait_state_changed | :provider_limited | nil,
          String.t() | nil
        ) :: {:ok, map()} | {:error, term()}
  def request_rerun(
        episode_id,
        episode_key,
        turn_ref,
        turn_id,
        lease_ref,
        run \\ 1,
        cause \\ nil,
        detail \\ nil
      ) do
    with {:ok, episode_id} <- uuid(episode_id, :episode_id),
         {:ok, turn_id} <- uuid(turn_id, :turn_id),
         :ok <- reference(episode_key, :episode_key),
         :ok <- reference(turn_ref, :turn_ref),
         :ok <- reference(lease_ref, :lease_ref),
         :ok <- positive_integer(run, :run),
         {:ok, intent} <-
           WorkCancellation.new_transfer(
             rerun_ref(run, turn_id, turn_ref, cause),
             rerun_transfer_ref(turn_id, cause),
             nil,
             detail
           ) do
      request_cancellation(episode_id, episode_key, turn_ref, intent, lease_ref)
    end
  end

  defp rerun_transfer_ref(turn_id, cause) when cause in [nil, :provider_limited],
    do: "transfer:rerun:#{turn_id}"

  defp rerun_transfer_ref(turn_id, :wait_state_changed),
    do: "transfer:wait-state-changed:#{turn_id}"

  # The first rerun keeps the reference it always had; a later one carries its number, so the
  # turn says how many reruns came before it without reading any other.
  defp rerun_ref(run, turn_id, previous, :provider_limited),
    do: "#{@rerun_prefix}quota:#{run}:#{reruns(previous)}:#{turn_id}"

  defp rerun_ref(1, turn_id, _previous, _cause), do: @rerun_prefix <> turn_id
  defp rerun_ref(run, turn_id, _previous, _cause), do: "#{@rerun_prefix}#{run}:#{turn_id}"

  @doc false
  @spec quota_reruns(String.t()) :: non_neg_integer()
  def quota_reruns(@rerun_prefix <> "quota:" <> counts) do
    {quota, _bounded} = quota_counts(counts)
    quota
  end

  # Older references do not distinguish the cause. Keep their existing delay.
  def quota_reruns(turn_ref), do: reruns(turn_ref)

  defp quota_counts(counts) do
    with {quota, ":" <> rest} when quota > 0 <- Integer.parse(counts),
         {bounded, ":" <> _id} when bounded >= 0 <- Integer.parse(rest) do
      {quota, bounded}
    else
      _invalid -> {1, 1}
    end
  end

  @doc false
  @spec reruns(String.t()) :: non_neg_integer()
  def reruns(@rerun_prefix <> "quota:" <> counts) do
    {_quota, bounded} = quota_counts(counts)
    bounded
  end

  def reruns(@rerun_prefix <> rest) do
    case Integer.parse(rest) do
      {run, ":" <> _turn_id} when run > 1 -> run
      _first -> 1
    end
  end

  def reruns(turn_ref) when is_binary(turn_ref), do: 0

  @doc false
  @spec request_stop(Ecto.UUID.t(), String.t(), String.t(), String.t(), String.t(), map() | nil) ::
          {:ok, map()} | {:error, term()}
  def request_stop(episode_id, episode_key, turn_ref, stop_ref, reason, stop \\ nil) do
    with {:ok, episode_id} <- uuid(episode_id, :episode_id),
         :ok <- reference(episode_key, :episode_key),
         :ok <- reference(turn_ref, :turn_ref),
         :ok <- reference(stop_ref, :stop_ref),
         {:ok, intent} <- WorkCancellation.new_stop(stop_ref, reason, stop) do
      request_cancellation(episode_id, episode_key, turn_ref, intent)
    end
  end

  @doc false
  @spec request_block(Ecto.UUID.t(), String.t(), String.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, term()}
  def request_block(episode_id, episode_key, turn_ref, lease_ref, reason) do
    with {:ok, episode_id} <- uuid(episode_id, :episode_id),
         :ok <- reference(episode_key, :episode_key),
         :ok <- reference(turn_ref, :turn_ref),
         :ok <- reference(lease_ref, :lease_ref),
         {:ok, intent} <- WorkCancellation.new_block(reason) do
      request_cancellation(episode_id, episode_key, turn_ref, intent, lease_ref)
    end
  end

  @doc false
  @spec resume_blocked_in_transaction(Episodes.Episode.t(), String.t() | nil) ::
          {:ok, Episodes.Episode.t()} | {:error, term()}
  def resume_blocked_in_transaction(%Episodes.Episode{} = episode, required_input_ref) do
    with :ok <- transaction_open(),
         :ok <- optional_reference(required_input_ref, :required_input_ref),
         {:ok, current} <- Episodes.fetch_and_lock_current_in_transaction(episode.key),
         :ok <- exact_episode(current, episode.id) do
      resume_blocked_owner(current, required_input_ref)
    end
  end

  @doc false
  @spec retry_blocked(String.t(), String.t()) :: {:ok, Episodes.Episode.t()} | {:error, term()}
  def retry_blocked(episode_key, expected_recovery, supersession \\ nil) do
    with :ok <- reference(episode_key, :episode_key),
         :ok <- reference(expected_recovery, :expected_recovery) do
      Repo.transaction(fn ->
        retry_blocked_locked(episode_key, expected_recovery, supersession)
      end)
    end
  end

  @doc "Recheck a failed briefing and its inputs under normal custody locks before a single transfer."
  def recheck({id, episode_id, key, version, false} = owner, client) do
    Repo.transaction(fn ->
      with {:ok, %Episodes.Episode{id: ^episode_id, semantic_version: ^version} = episode} <-
             Episodes.fetch_and_lock_current_in_transaction(key),
           {:ok, session, %Turn{id: ^id} = turn} <- fetch_and_lock_retry_owner(episode),
           true <- BlockedRecovery.eligible?(owner, episode, session, turn, client),
           ref = "turn:recheck:#{id}",
           true <- Recheck.recheck?(ref),
           {:ok, intent} <-
             WorkCancellation.new_transfer(
               ref,
               "transfer:recheck:#{id}",
               nil,
               turn.last_error_detail
             ) do
        transfer_recheck(episode, session, turn, intent, ref)
      else
        _changed -> :skip
      end
    end)
  end

  defp transfer_recheck(episode, session, turn, intent, ref) do
    result =
      request_cancellation_for_turn(
        episode,
        session,
        turn,
        intent,
        WorkCancellation.fingerprint(intent),
        nil
      )

    expected = episode.active_input_refs ++ episode.queued_input_refs

    case result.episode do
      %{owner_ref: ^ref, active_input_refs: ^expected, queued_input_refs: []} -> result
      _ -> Repo.rollback(:work_recovery_changed)
    end
  end

  @doc false
  def recovery_fingerprint(%Turn{} = turn) do
    turn
    |> Map.take([
      :id,
      :status,
      :completion_receipt,
      :candidate_sha256,
      :candidate_attempt,
      :checkpoint_retry_generation,
      :completion_retry_base_count,
      :coop_turn_id,
      :result_ref,
      :delivery_ref,
      :cancellation_intent,
      :cancellation_receipt,
      :work_attempt_count,
      :cancel_attempt_count,
      :updated_at
    ])
    |> Jason.encode!()
    |> Jason.decode!()
    |> CanonicalJSON.digest()
  end

  @doc false
  @spec advance_cancellation(Ecto.UUID.t(), String.t(), String.t(), pos_integer()) ::
          {:ok, Turn.t()} | {:error, term()}
  def advance_cancellation(episode_id, turn_ref, lease_ref, expected_generation) do
    with {:ok, episode_id} <- uuid(episode_id, :episode_id),
         :ok <- reference(turn_ref, :turn_ref),
         :ok <- reference(lease_ref, :lease_ref),
         :ok <- positive_integer(expected_generation, :cancel_generation) do
      Repo.transaction(fn ->
        advance_cancellation_locked(episode_id, turn_ref, lease_ref, expected_generation)
      end)
    end
  end

  @doc false
  @spec freeze_cancellation_revision(
          Ecto.UUID.t(),
          String.t(),
          String.t(),
          :cancel_turn | :close_session,
          pos_integer()
        ) :: {:ok, Turn.t()} | {:error, term()}
  def freeze_cancellation_revision(episode_id, turn_ref, lease_ref, phase, observed_revision) do
    with {:ok, episode_id} <- uuid(episode_id, :episode_id),
         :ok <- reference(turn_ref, :turn_ref),
         :ok <- reference(lease_ref, :lease_ref),
         :ok <- cancellation_revision_phase(phase),
         :ok <- positive_integer(observed_revision, :cancellation_revision) do
      Repo.transaction(fn ->
        freeze_cancellation_revision_locked(
          episode_id,
          turn_ref,
          lease_ref,
          phase,
          observed_revision
        )
      end)
    end
  end

  defp freeze_cancellation_revision_locked(
         episode_id,
         turn_ref,
         lease_ref,
         phase,
         observed_revision
       ) do
    {_session, turn} = leased!(episode_id, turn_ref, lease_ref)
    field = cancellation_revision_field(phase)

    case Map.fetch!(turn, field) do
      nil ->
        turn
        |> Turn.Changeset.freeze_cancellation_revision(phase, observed_revision)
        |> Repo.update()
        |> unwrap_or_rollback(:work_cancellation_revision)

      _frozen_revision ->
        turn
    end
  end

  @doc false
  @spec settle_cancellation(Ecto.UUID.t(), String.t(), String.t(), String.t(), map()) ::
          {:ok, map()} | {:error, term()}
  def settle_cancellation(episode_id, episode_key, turn_ref, lease_ref, receipt) do
    with {:ok, episode_id} <- uuid(episode_id, :episode_id),
         :ok <- reference(episode_key, :episode_key),
         :ok <- reference(turn_ref, :turn_ref),
         :ok <- reference(lease_ref, :lease_ref),
         {:ok, receipt} <- WorkCancellation.prepare_receipt(receipt) do
      fingerprint = WorkCancellation.fingerprint(receipt)

      Repo.transaction(fn ->
        settle_cancellation_locked(
          episode_id,
          episode_key,
          turn_ref,
          lease_ref,
          receipt,
          fingerprint
        )
      end)
    end
  end

  defp request_cancellation(episode_id, episode_key, turn_ref, intent, lease_ref \\ nil) do
    fingerprint = WorkCancellation.fingerprint(intent)

    Repo.transaction(fn ->
      if Recheck.recheck?(turn_ref) and intent["action"] == "transfer",
        do: Repo.rollback(:recheck_transfer_forbidden)

      request_cancellation_locked(
        episode_id,
        episode_key,
        turn_ref,
        intent,
        fingerprint,
        lease_ref
      )
    end)
  end

  defp request_cancellation_locked(
         episode_id,
         episode_key,
         turn_ref,
         intent,
         fingerprint,
         lease_ref
       ) do
    with {:ok, episode} <- Episodes.fetch_and_lock_current_in_transaction(episode_key),
         :ok <- exact_episode(episode, episode_id) do
      case fetch_turn_identity(episode_id, turn_ref) do
        {:ok, identity} ->
          request_cancellation_for_identity(
            episode,
            identity,
            turn_ref,
            intent,
            fingerprint,
            lease_ref
          )

        {:error, :work_turn_not_found} ->
          settle_local_cancellation(episode, turn_ref, intent, fingerprint)
      end
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp resume_blocked_owner(
         %Episodes.Episode{state: :working, owner_kind: :turn} = episode,
         required_input_ref
       ) do
    case Repo.fetch(Turn.Query.current(episode)) do
      {:ok,
       %Turn{
         status: status,
         cancellation_intent: %{"action" => "block"}
       } = identity}
      when status in [:cancel_pending, :blocked] ->
        if Recheck.recheck?(identity.turn_ref) and not human_input?(episode, required_input_ref),
          do: {:ok, episode},
          else: resume_blocked_identity(episode, identity, required_input_ref)

      _other ->
        {:ok, episode}
    end
  end

  defp resume_blocked_owner(%Episodes.Episode{} = episode, _required_input_ref),
    do: {:ok, episode}

  defp human_input?(episode, ref) when is_binary(ref) do
    source =
      episode.id
      |> Episodes.Event.Query.by_episode_id()
      |> Episodes.Event.Query.admitted_inputs([ref])

    match?(%{payload: %{"actor_ref" => "slack:user:" <> _}}, Repo.one(source))
  end

  defp human_input?(_, _), do: false

  defp retry_blocked_locked(episode_key, expected_recovery, supersession) do
    with {:ok, episode} <- Episodes.fetch_and_lock_current_in_transaction(episode_key),
         {:ok, session, turn} <- fetch_and_lock_retry_owner(episode) do
      if recovery_fingerprint(turn) != expected_recovery,
        do: Repo.rollback(:work_recovery_changed)

      recover_locked(episode, session, turn, supersession)
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp recover_locked(episode, session, turn, nil) do
    # A task no worker ever took runs again on settings as they are now.
    CurrentAuthority.refresh_locked(session)
    retry_blocked_episode(episode, turn)
  end

  defp recover_locked(episode, session, turn, %{verdict: verdict} = proof) do
    with true <- GitHub.ReviewRecovery.confirmed?(episode, session, turn, proof),
         ref = "github-review-superseded:#{episode.id}:#{verdict["review_id"]}",
         reason =
           "GitHub review #{verdict["review_id"]} covers the current PR revision #{verdict["head_sha"]}.",
         {:ok, intent} <- WorkCancellation.new_cancel(ref, reason) do
      request_cancellation_for_turn(
        episode,
        session,
        turn,
        intent,
        WorkCancellation.fingerprint(intent),
        nil
      )
    else
      _changed -> Repo.rollback(:work_recovery_changed)
    end
  end

  # A request closed or delivered since the person saw it blocked has no turn left to try again.
  defp fetch_and_lock_retry_owner(
         %Episodes.Episode{state: :working, owner_kind: :turn} = episode
       ),
       do: fetch_and_lock_turn_after_episode(episode.id, episode.owner_ref)

  defp fetch_and_lock_retry_owner(%Episodes.Episode{}), do: {:error, :work_recovery_changed}

  # The turn is the episode's owner, already locked in this transaction.
  defp retry_blocked_episode(
         %Episodes.Episode{state: :working, owner_kind: :turn} = episode,
         %Turn{
           status: :blocked,
           completion_receipt: %{},
           cancellation_intent: nil,
           result_ref: nil,
           delivery_ref: nil
         } = turn
       ) do
    with true <-
           is_nil(turn.operational_pruned_at) and
             Turns.completion_matches?(turn, turn.completion_receipt),
         {:ok, turn} <- Repo.update(Turn.Changeset.retry_completion(turn)) do
      Custody.broadcast_turn_updated(turn)
      episode
    else
      _invalid -> Repo.rollback(:work_completion_not_retryable)
    end
  end

  defp retry_blocked_episode(
         %Episodes.Episode{state: :working, owner_kind: :turn} = episode,
         %Turn{status: :blocked, cancellation_intent: %{"action" => "block"}} = turn
       ) do
    case resume_blocked_identity(episode, turn, nil) do
      {:ok, resumed} -> resumed
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp retry_blocked_episode(%Episodes.Episode{}, %Turn{}), do: Repo.rollback(:work_not_blocked)

  defp resume_blocked_identity(episode, identity, required_input_ref) do
    new_turn_ref = "turn:resume-blocked:#{identity.id}:v#{episode.semantic_version}"
    transfer_ref = "transfer:resume-blocked:#{identity.id}:v#{episode.semantic_version}"

    with :ok <- completed_workspace_recoverable(identity),
         {:ok, intent} <-
           WorkCancellation.new_transfer(new_turn_ref, transfer_ref, required_input_ref) do
      fingerprint = WorkCancellation.fingerprint(intent)

      episode
      |> request_cancellation_for_identity(
        identity,
        episode.owner_ref,
        intent,
        fingerprint,
        nil
      )
      |> resumed_episode()
    end
  end

  @doc false
  def completed_workspace_recoverable(
        %Turn{cancellation_receipt: %{"remote_state" => "completed", "session_state" => state}} =
          turn
      )
      when state in ["closed", "discarded"] do
    session = Repo.fetch!(Session.Query.by_id(turn.session_id))
    key = OperationKeys.checkpoint(turn)
    saved = Repo.exists?(CoopFleet.WorkspaceCheckpointTransfer.Query.saved_by(session.id, key))

    if is_map(session.workspace_task) and not saved,
      do: {:error, :work_completed_workspace_recovery_required},
      else: :ok
  end

  def completed_workspace_recoverable(_turn), do: :ok

  @doc false
  @spec portable_workspace(Turn.t(), keyword()) ::
          %{byte_size: pos_integer(), checkpoint_ref: String.t(), repository_ref: String.t()}
          | nil
  def portable_workspace(turn, options \\ [])

  def portable_workspace(%Turn{status: :blocked, session_id: session_id}, options)
      when is_binary(session_id) do
    with {:ok, %Session{} = session} <- Repo.fetch(Session.Query.by_id(session_id)),
         workspace_ref when is_binary(workspace_ref) <- Settings.worker_workspace_ref() do
      storage_root = Keyword.get_lazy(options, :storage_root, &Ryker.Bootstrap.storage_root!/0)

      CoopFleet.ControlPlane.portable_workspace(
        session,
        %{
          capability_names: Defaults.fetch!(:work).capability_names,
          capability_versions: %{},
          repository_ref: session.repository_ref,
          workspace_ref: workspace_ref
        },
        Path.join(storage_root, "worker-bodies")
      )
    else
      _unavailable -> nil
    end
  end

  def portable_workspace(_turn, _options), do: nil

  defp resumed_episode(%{episode: episode}), do: {:ok, episode}

  @doc false
  def request_cancellation_for_identity(
        episode,
        identity,
        turn_ref,
        intent,
        fingerprint,
        lease_ref
      ) do
    with {:ok, session} <- fetch_and_lock_session(episode.id, identity.session_id),
         {:ok, turn} <- fetch_and_lock_turn(episode.id, turn_ref) do
      request_cancellation_for_turn(episode, session, turn, intent, fingerprint, lease_ref)
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp request_cancellation_for_turn(episode, session, turn, intent, fingerprint, lease_ref) do
    if exact_cancellation_intent?(turn, fingerprint) do
      retry_cancellation_request(episode, turn, lease_ref)
    else
      prepare_new_cancellation(episode, session, turn, intent, fingerprint, lease_ref)
    end
  end

  defp retry_cancellation_request(episode, turn, lease_ref) do
    case exact_internal_lease(turn, lease_ref) do
      :ok ->
        status =
          if turn.cancellation_receipt != nil or locally_settled_cancellation?(turn),
            do: :settled,
            else: :pending

        %{episode: episode, status: status, turn: turn}

      {:error, reason} ->
        Repo.rollback(reason)
    end
  end

  defp locally_settled_cancellation?(%Turn{
         status: :blocked,
         coop_turn_id: nil,
         submission: nil,
         remote_operation_kind: nil
       }),
       do: true

  defp locally_settled_cancellation?(%Turn{}), do: false

  defp prepare_new_cancellation(episode, session, turn, intent, fingerprint, lease_ref) do
    with :ok <- valid_cancellation_target(episode, turn, intent),
         :ok <- exact_internal_lease(turn, lease_ref) do
      cond do
        not turn_owner?(episode, turn) ->
          Repo.rollback(:work_episode_owner_lost)

        operator_supersedes_pending_block?(turn, intent) ->
          prepare_cancellation(turn, episode, intent, fingerprint)

        operator_supersedes_settled_block?(turn, intent) ->
          replace_settled_block(episode, session, turn, intent, fingerprint)

        block_follows_operator_intent?(turn, intent) ->
          %{episode: episode, status: :pending, turn: turn}

        conflicting_cancellation?(turn, fingerprint) ->
          Repo.rollback({:work_cancellation_conflict, turn.cancellation_intent_fingerprint})

        true ->
          prepare_cancellation(turn, episode, intent, fingerprint)
      end
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp prepare_cancellation(turn, episode, intent, fingerprint) do
    turn =
      turn
      |> Turn.Changeset.prepare_cancellation(intent, fingerprint, nil)
      |> Repo.update()
      |> unwrap_or_rollback(:work_cancellation_intent)

    %{episode: episode, status: :pending, turn: turn}
  end

  defp exact_cancellation_intent?(turn, fingerprint),
    do: turn.cancellation_intent_fingerprint == fingerprint

  defp valid_cancellation_target(_episode, _turn, %{"action" => action})
       when action in ~w(cancel block),
       do: :ok

  defp valid_cancellation_target(episode, turn, %{
         "action" => "transfer",
         "new_turn_ref" => new_turn_ref
       }) do
    cond do
      new_turn_ref == turn.turn_ref ->
        {:error, :work_transfer_target_conflict}

      turn_exists?(episode.id, new_turn_ref) ->
        {:error, :work_transfer_target_conflict}

      true ->
        :ok
    end
  end

  defp turn_exists?(episode_id, turn_ref) do
    episode_id |> Turn.Query.by_episode_id() |> Turn.Query.by_turn_ref(turn_ref) |> Repo.exists?()
  end

  defp operator_supersedes_pending_block?(
         %Turn{status: :cancel_pending, cancellation_intent: %{"action" => "block"}},
         %{"action" => action}
       )
       when action in ~w(cancel transfer),
       do: true

  defp operator_supersedes_pending_block?(_turn, _intent), do: false

  defp operator_supersedes_settled_block?(
         %Turn{
           status: :blocked,
           cancellation_intent: %{"action" => "block"},
           cancellation_receipt: receipt
         },
         %{"action" => action}
       )
       when is_map(receipt) and action in ~w(cancel transfer),
       do: true

  # A block Ryker settled itself before the run was ever submitted (a task
  # parked for an archived incident room before its first run) has no remote
  # run to prove stopped. Closing it was refused as a conflicting stop, so a
  # person could not close the request and a deleted room's investigation
  # stayed parked for good.
  defp operator_supersedes_settled_block?(
         %Turn{
           status: :blocked,
           cancellation_intent: %{"action" => "block"},
           cancellation_receipt: nil
         } = turn,
         %{"action" => "cancel"}
       ),
       do: locally_settled_cancellation?(turn)

  defp operator_supersedes_settled_block?(_turn, _intent), do: false

  defp block_follows_operator_intent?(
         %Turn{cancellation_intent: %{"action" => action}},
         %{"action" => "block"}
       )
       when action in ~w(cancel transfer),
       do: true

  defp block_follows_operator_intent?(_turn, _intent), do: false

  defp exact_internal_lease(_turn, nil), do: :ok

  defp exact_internal_lease(turn, lease_ref),
    do: current_turn_lease(turn, lease_ref, Repo.now!())

  defp replace_settled_block(episode, session, turn, intent, fingerprint) do
    now = Repo.now!()

    with :ok <- settled_block_proof(turn, session),
         {:ok, settled_episode} <-
           settle_episode_after_cancellation(
             WorkCancellation.command(intent, episode, now),
             episode,
             turn
           ),
         changeset =
           Turn.Changeset.replace_cancellation_disposition(
             turn,
             intent,
             fingerprint,
             cancellation_error_code(intent),
             cancellation_error_detail(intent),
             :superseded
           ),
         {:ok, turn} <- persist_update(changeset, :work_cancellation_disposition),
         :ok <- maybe_rotate_cancelled_session(intent, turn.cancellation_receipt, session) do
      %{episode: settled_episode, status: :settled, turn: turn}
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  @doc "Recheck a predecessor's stored remote identities and operation keys under the episode lock."
  def proven_stop?(%Turn{cancellation_receipt: %{} = receipt} = turn, session),
    do: exact_cancellation_proof(receipt, session, turn) == :ok

  defp settled_block_proof(%Turn{cancellation_receipt: nil} = turn, _session) do
    if locally_settled_cancellation?(turn),
      do: :ok,
      else: {:error, :work_cancellation_receipt_mismatch}
  end

  defp settled_block_proof(turn, session),
    do: exact_cancellation_proof(turn.cancellation_receipt, session, turn)

  defp conflicting_cancellation?(turn, fingerprint),
    do: turn.cancellation_intent != nil and turn.cancellation_intent_fingerprint != fingerprint

  defp settle_local_cancellation(episode, turn_ref, %{"action" => "block"} = intent, fingerprint) do
    if episode.state != :working or episode.owner_kind != :turn or episode.owner_ref != turn_ref,
      do: Repo.rollback(:work_episode_owner_lost)

    block_unsubmitted_turn(episode, intent, fingerprint, cancellation_error_code(intent))
  end

  defp settle_local_cancellation(episode, _turn_ref, intent, _fingerprint) do
    command = WorkCancellation.command(intent, episode, Repo.now!())

    case Episodes.apply_batch_in_transaction([command]) do
      {:ok, [transition]} -> %{episode: transition.episode, status: :settled, turn: nil}
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  @doc false
  def block_unsubmitted_turn(episode, intent, fingerprint, code) do
    with {:ok, session} <- Sessions.current_session(episode),
         {:ok, turn} <- Sessions.insert_turn(episode, session),
         {:ok, turn} <-
           persist_update(
             Turn.Changeset.prepare_cancellation(turn, intent, fingerprint, nil),
             :work_local_stop
           ),
         blocked =
           Turn.Changeset.block(turn, %{
             last_error_code: code,
             last_error_detail: intent["reason"],
             lease_expires_at: nil,
             lease_owner: nil,
             lease_ref: nil,
             next_attempt_at: nil,
             status: :blocked
           }),
         {:ok, turn} <- persist_update(blocked, :work_local_stop) do
      Delivery.notify_blocked_request(episode, turn)
      %{episode: episode, status: :settled, turn: turn}
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp advance_cancellation_locked(episode_id, turn_ref, lease_ref, expected_generation) do
    {_session, turn} = leased!(episode_id, turn_ref, lease_ref)

    cond do
      turn.status != :cancel_pending ->
        Repo.rollback(:work_cancellation_not_pending)

      turn.cancellation_intent == nil ->
        Repo.rollback(:work_cancellation_intent_not_frozen)

      turn.cancellation_receipt != nil ->
        Repo.rollback(:work_cancellation_already_settled)

      turn.cancel_generation != expected_generation ->
        Repo.rollback({:work_cancel_generation_conflict, turn.cancel_generation})

      true ->
        turn
        |> Turn.Changeset.advance_cancel(turn.cancel_generation + 1)
        |> Repo.update()
        |> unwrap_or_rollback(:work_cancel_generation)
    end
  end

  defp settle_cancellation_locked(
         episode_id,
         episode_key,
         turn_ref,
         lease_ref,
         receipt,
         receipt_fingerprint
       ) do
    with {:ok, episode} <- Episodes.fetch_and_lock_current_in_transaction(episode_key),
         :ok <- exact_episode(episode, episode_id),
         {:ok, session, turn} <- fetch_and_lock_turn_after_episode(episode_id, turn_ref) do
      settle_cancellation_turn(
        episode,
        session,
        turn,
        lease_ref,
        receipt,
        receipt_fingerprint
      )
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp settle_cancellation_turn(
         episode,
         session,
         turn,
         lease_ref,
         receipt,
         receipt_fingerprint
       ) do
    now = Repo.now!()

    if cancellation_already_settled?(turn, receipt_fingerprint) do
      %{episode: episode, turn: turn}
    else
      with :ok <- cancellation_pending(turn),
           :ok <- cancellation_intent_frozen(turn),
           :ok <- exact_cancellation_proof(receipt, session, turn),
           :ok <- current_turn_owner(episode, turn),
           :ok <- current_turn_lease(turn, lease_ref, now) do
        persist_cancellation_settlement(
          episode,
          session,
          turn,
          receipt,
          receipt_fingerprint,
          now
        )
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end
  end

  defp cancellation_already_settled?(turn, receipt_fingerprint) do
    turn.status in [:blocked, :superseded] and
      turn.cancellation_receipt_fingerprint == receipt_fingerprint
  end

  defp cancellation_pending(%Turn{status: :cancel_pending}), do: :ok
  defp cancellation_pending(_turn), do: {:error, :work_cancellation_not_pending}

  defp cancellation_intent_frozen(%Turn{cancellation_intent: intent})
       when not is_nil(intent),
       do: :ok

  defp cancellation_intent_frozen(_turn),
    do: {:error, :work_cancellation_intent_not_frozen}

  defp exact_cancellation_proof(%{"kind" => "terminal_turn"} = receipt, session, turn) do
    expected_cancel_ref = OperationKeys.cancel(turn.id, turn.cancel_generation)

    with :ok <- exact_bound_remote_identity(receipt, session, turn),
         :ok <- optional_exact_reference(receipt["cancel_operation_ref"], expected_cancel_ref),
         do: exact_session_disposition(receipt, session, turn)
  end

  defp exact_cancellation_proof(%{"kind" => "absent_turn"} = receipt, session, turn) do
    expected_submit_ref =
      if turn.submission == nil, do: nil, else: OperationKeys.turn(turn)

    with :ok <-
           exact_reference(
             receipt["create_operation_ref"],
             OperationKeys.create(session)
           ),
         :ok <- exact_optional_reference(receipt["submit_operation_ref"], expected_submit_ref),
         :ok <- absent_remote_identity(receipt, session, turn),
         do: exact_session_disposition(receipt, session, turn)
  end

  # Checked here, under the turn's lock, not taken from the caller: the run's
  # remote identity is exactly what Ryker recorded, and the worker that holds
  # its session is removed from Ryker now.
  defp exact_cancellation_proof(
         %{"kind" => "worker_removed", "worker_id" => worker_id} = receipt,
         session,
         turn
       ) do
    with :ok <- exact_reference(receipt["remote_session_id"], session.coop_session_id),
         :ok <- exact_reference(receipt["remote_turn_id"], turn.coop_turn_id) do
      case removed_worker(session.id) do
        {:ok, ^worker_id} -> :ok
        _not_removed -> {:error, :work_cancellation_receipt_mismatch}
      end
    end
  end

  defp exact_cancellation_proof(_receipt, _session, _turn),
    do: {:error, :work_cancellation_receipt_mismatch}

  @doc """
  The worker holding this session, when it was removed from Ryker.

  A bound session is only ever placed back on the worker that created it, so
  its latest placement names the one worker that could still hold its run.
  Removal is permanent: a revoked worker can be neither resumed nor drained.
  """
  @spec removed_worker(Ecto.UUID.t()) :: {:ok, String.t()} | :none
  def removed_worker(session_id) do
    session_id
    |> CoopFleet.Placement.Query.by_session_id()
    |> CoopFleet.Placement.Query.with_joined_worker()
    |> CoopFleet.Placement.Query.ordered_by_generation_desc()
    |> CoopFleet.Placement.Query.limit_to(1)
    |> CoopFleet.Placement.Query.select_worker_standing()
    |> Repo.one()
    |> case do
      {worker_id, :revoked, _revoked_at} -> {:ok, worker_id}
      {worker_id, _state, %DateTime{}} -> {:ok, worker_id}
      _present_or_never_placed -> :none
    end
  end

  defp exact_bound_remote_identity(receipt, session, turn) do
    if is_binary(session.coop_session_id) and is_binary(turn.coop_turn_id) and
         receipt["remote_session_id"] == session.coop_session_id and
         receipt["remote_turn_id"] == turn.coop_turn_id,
       do: :ok,
       else: {:error, :work_cancellation_receipt_mismatch}
  end

  defp absent_remote_identity(receipt, %Session{coop_session_id: nil}, %Turn{coop_turn_id: nil}) do
    if receipt["remote_session_id"] == nil and receipt["session_state"] == nil and
         receipt["close_operation_ref"] == nil,
       do: :ok,
       else: {:error, :work_cancellation_receipt_mismatch}
  end

  defp absent_remote_identity(receipt, session, %Turn{coop_turn_id: nil}) do
    if is_binary(session.coop_session_id) and
         receipt["remote_session_id"] == session.coop_session_id,
       do: :ok,
       else: {:error, :work_cancellation_receipt_mismatch}
  end

  defp absent_remote_identity(_receipt, _session, _turn),
    do: {:error, :work_cancellation_receipt_mismatch}

  defp exact_session_disposition(%{"remote_session_id" => nil}, %Session{}, %Turn{}),
    do: :ok

  defp exact_session_disposition(receipt, session, turn) do
    state = receipt["session_state"]
    close_ref = receipt["close_operation_ref"]

    case {turn.cancellation_intent["action"], state} do
      {"transfer", "open"} ->
        exact_optional_reference(close_ref, nil)

      {_action, state} when state in ~w(closed discarded) ->
        optional_exact_reference(close_ref, OperationKeys.cancel_close(turn))

      _other ->
        {:error, :work_cancellation_receipt_mismatch}
    end
    |> case do
      :ok -> exact_reference(receipt["remote_session_id"], session.coop_session_id)
      {:error, reason} -> {:error, reason}
    end
  end

  defp exact_reference(expected, expected), do: :ok
  defp exact_reference(_actual, _expected), do: {:error, :work_cancellation_receipt_mismatch}

  defp exact_optional_reference(nil, nil), do: :ok
  defp exact_optional_reference(actual, expected), do: exact_reference(actual, expected)

  defp optional_exact_reference(nil, _expected), do: :ok
  defp optional_exact_reference(actual, expected), do: exact_reference(actual, expected)

  defp persist_cancellation_settlement(episode, session, turn, receipt, fingerprint, now) do
    command = WorkCancellation.command(turn.cancellation_intent, episode, now)

    with {:ok, settled_episode} <- settle_episode_after_cancellation(command, episode, turn),
         changeset =
           Turn.Changeset.settle_cancellation(
             turn,
             receipt,
             fingerprint,
             now,
             cancellation_error_code(turn.cancellation_intent),
             cancellation_error_detail(turn.cancellation_intent),
             cancellation_status(turn.cancellation_intent)
           ),
         {:ok, turn} <- persist_update(changeset, :work_cancellation),
         :ok <- maybe_rotate_cancelled_session(turn.cancellation_intent, receipt, session) do
      Delivery.notify_blocked_request(settled_episode, turn)
      %{episode: settled_episode, turn: turn}
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp maybe_rotate_cancelled_session(
         %{"action" => "transfer", "new_turn_ref" => "turn:recheck:" <> _},
         _receipt,
         session
       ),
       do: RecheckJob.rotate(session)

  defp maybe_rotate_cancelled_session(
         %{"action" => "transfer"},
         %{"session_state" => state},
         session
       )
       when state in ~w(closed discarded),
       do: rotate_cancelled_session(session)

  # The session is on a worker Ryker will never reach again; the next owner
  # starts on a new generation rather than discovering that one call later.
  defp maybe_rotate_cancelled_session(
         %{"action" => "transfer"},
         %{"kind" => "worker_removed"},
         session
       ),
       do: rotate_cancelled_session(session)

  defp maybe_rotate_cancelled_session(_intent, _receipt, _session), do: :ok

  defp rotate_cancelled_session(session) do
    case Sessions.insert_session(
           session.episode_id,
           session.generation + 1,
           Sessions.session_authority(session)
         ) do
      {:ok, _session} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp settle_episode_after_cancellation(nil, episode, _turn), do: {:ok, episode}

  defp settle_episode_after_cancellation(command, _episode, turn) do
    case Episodes.apply_batch_in_transaction([command], settled_work_turn_id: turn.id) do
      {:ok, [transition]} -> {:ok, transition.episode}
      {:error, reason} -> {:error, reason}
    end
  end

  defp cancellation_error_code(%{"action" => "cancel"}), do: "operator_cancelled"
  defp cancellation_error_code(%{"action" => "transfer"}), do: "owner_transferred"

  # A person's Stop names the control that pressed it (`WorkCancellation.new_stop/2`).
  defp cancellation_error_code(%{"action" => "block", "cancel_ref" => stop_ref})
       when is_binary(stop_ref),
       do: "operator_stop"

  defp cancellation_error_code(%{"action" => "block"}), do: "work_execution_blocked"

  defp cancellation_error_detail(%{"action" => "block", "reason" => reason}), do: reason

  defp cancellation_error_detail(%{"action" => "transfer", "reason" => reason})
       when is_binary(reason),
       do: reason

  defp cancellation_error_detail(_intent),
    do: "The bound Coop turn stopped before episode ownership changed."

  defp cancellation_status(%{"action" => "block"}), do: :blocked
  defp cancellation_status(_intent), do: :superseded

  defp cancellation_revision_phase(phase) when phase in [:cancel_turn, :close_session], do: :ok

  defp cancellation_revision_phase(_phase),
    do: {:error, {:invalid_work_custody, :cancellation_revision_phase}}

  defp cancellation_revision_field(:cancel_turn), do: :cancel_expected_revision
  defp cancellation_revision_field(:close_session), do: :close_expected_revision
end
