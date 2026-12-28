defmodule Ryker.Work.Custody.Claims do
  @moduledoc """
  Worker claims and the fenced lease on one turn.

  A worker claims the next eligible episode in priority order under
  `FOR UPDATE SKIP LOCKED`, checks its owning turn again under the turn's own
  lock, starts or resumes one attempt, and holds an opaque lease that it renews
  while healthy, yields at the end of a polling window, or defers after a
  failed attempt. Leased custody mutations elsewhere prove this lease before
  they write.

  An episode that cannot be claimed (its session cannot be set up, say) is
  logged, its turn when it has one waits a minute with the error on it, and the
  claim goes on to the next episode, so one broken episode never stops all Work.
  """
  import Ryker.Work.Custody.Locks
  alias Ryker.Ingress
  alias Ryker.Lease
  alias Ryker.Publication
  alias Ryker.Repo
  alias Ryker.UTCDateTime
  alias Ryker.Work.Custody
  alias Ryker.Work.Custody.{Delivery, Sessions}
  alias Ryker.Work.{OwningTurn, Turn}
  require Logger

  # How many episodes one claim tries past ones that could not be claimed.
  @claim_candidates 8
  @claim_failure_retry_seconds 60
  @recovery_window_seconds 2 * 60 * 60

  @spec claim_next(String.t(), pos_integer()) ::
          {:ok, Custody.claim() | nil} | {:error, term()}
  def claim_next(worker_ref, lease_seconds) do
    claim_next(worker_ref, lease_seconds, :any)
  end

  @spec claim_next(String.t(), pos_integer(), :any | :work | :delivery) ::
          {:ok, Custody.claim() | nil} | {:error, term()}
  def claim_next(worker_ref, lease_seconds, phase) do
    with :ok <- reference(worker_ref, :worker_ref),
         :ok <- positive_integer(lease_seconds, :lease_seconds),
         :ok <- claim_phase(phase) do
      claim_candidate(worker_ref, lease_seconds, phase, [], @claim_candidates)
    end
  end

  defp claim_candidate(_worker_ref, _lease_seconds, _phase, _skipped, 0), do: {:ok, nil}

  defp claim_candidate(worker_ref, lease_seconds, phase, skipped, left) do
    case Repo.transaction(fn -> claim_locked(worker_ref, lease_seconds, phase, skipped) end) do
      {:error, {:work_claim_failed, episode_id, reason}} ->
        claim_failed(episode_id, reason)
        claim_candidate(worker_ref, lease_seconds, phase, [episode_id | skipped], left - 1)

      {:error, {:work_claim_taken, episode_id}} ->
        claim_candidate(worker_ref, lease_seconds, phase, [episode_id | skipped], left - 1)

      result ->
        result
    end
  end

  # Nothing of the failed claim was kept, so this says what happened: the log
  # always, and the episode's turn, when it has one, waits a minute with the
  # error on it instead of being tried first again on the next poll. A claim
  # that can never succeed stops the turn for a person instead.
  defp claim_failed(episode_id, reason) do
    Logger.warning(
      "work episode #{episode_id} could not be claimed: #{inspect(reason, limit: 8)}"
    )

    if unrunnable?(reason),
      do: stop_unrunnable(episode_id, reason),
      else: wait_after_failed_claim(episode_id, reason)
  end

  # A new session copies the episode's frozen Coop job, so a job today's
  # workers refuse is refused for every session the episode could have.
  defp unrunnable?(reason), do: reason == :invalid_coop_worker_job

  defp stop_unrunnable(episode_id, reason) do
    detail = "This task was started by an older Ryker, and today's workers cannot run its setup."

    with {:error, error} <-
           Sessions.block_unrunnable_owner(episode_id, claim_failure_code(reason), detail) do
      Logger.warning("work episode #{episode_id} could not be stopped: #{inspect(error)}")
    end
  end

  defp wait_after_failed_claim(episode_id, reason) do
    now = Repo.now!()

    Repo.update_all(Turn.Query.waiting_owner(episode_id),
      set: [
        next_attempt_at: DateTime.add(now, @claim_failure_retry_seconds, :second),
        last_error_code: claim_failure_code(reason),
        last_error_detail: reason |> inspect(limit: 20) |> String.slice(0, 4_000),
        updated_at: now
      ]
    )
  end

  defp claim_failure_code({code, _detail}) when is_atom(code), do: Atom.to_string(code)
  defp claim_failure_code(code) when is_atom(code), do: Atom.to_string(code)
  defp claim_failure_code(_reason), do: "work_claim_failed"

  @doc false
  @spec renew(Ecto.UUID.t(), String.t(), String.t(), pos_integer()) ::
          {:ok, Turn.t()} | {:error, term()}
  def renew(episode_id, turn_ref, lease_ref, lease_seconds) do
    with {:ok, episode_id} <- uuid(episode_id, :episode_id),
         :ok <- reference(turn_ref, :turn_ref),
         :ok <- reference(lease_ref, :lease_ref),
         :ok <- positive_integer(lease_seconds, :lease_seconds) do
      Repo.transaction(fn ->
        renew_locked(episode_id, turn_ref, lease_ref, lease_seconds)
      end)
    end
  end

  @doc false
  @spec defer(
          Ecto.UUID.t(),
          String.t(),
          String.t(),
          pos_integer(),
          String.t(),
          String.t(),
          [String.t()]
        ) :: {:ok, Turn.t()} | {:error, term()}
  def defer(
        episode_id,
        turn_ref,
        lease_ref,
        retry_seconds,
        error_code,
        error_detail,
        upload_refs \\ []
      ) do
    with {:ok, episode_id} <- uuid(episode_id, :episode_id),
         :ok <- reference(turn_ref, :turn_ref),
         :ok <- reference(lease_ref, :lease_ref),
         :ok <- positive_integer(retry_seconds, :retry_seconds),
         :ok <- bounded_text(error_code, 128, :error_code),
         :ok <- bounded_text(error_detail, 4_096, :error_detail),
         :ok <- upload_refs(upload_refs) do
      Repo.transaction(fn ->
        defer_locked(
          episode_id,
          turn_ref,
          lease_ref,
          retry_seconds,
          {error_code, error_detail},
          upload_refs
        )
      end)
    end
  end

  @doc false
  @spec yield_progress(Ecto.UUID.t(), String.t(), String.t(), pos_integer()) ::
          {:ok, Turn.t()} | {:error, term()}
  def yield_progress(episode_id, turn_ref, lease_ref, retry_seconds) do
    with {:ok, episode_id} <- uuid(episode_id, :episode_id),
         :ok <- reference(turn_ref, :turn_ref),
         :ok <- reference(lease_ref, :lease_ref),
         :ok <- positive_integer(retry_seconds, :retry_seconds) do
      Repo.transaction(fn ->
        yield_progress_locked(episode_id, turn_ref, lease_ref, retry_seconds)
      end)
    end
  end

  @doc false
  def next_due_at(%DateTime{} = since, phase) when phase in [:work, :delivery] do
    statuses = if phase == :work, do: [:pending, :cancel_pending], else: [:delivery_pending]

    turns = Repo.one(Turn.Query.select_next_due_after(since, statuses))

    UTCDateTime.earliest(turns ++ reviews_due(since, phase))
  end

  def wait_for_capacity(episode_id, turn_ref, lease_ref, retry_seconds, code, detail) do
    with :ok <- bounded_text(code, 128, :error_code),
         :ok <- bounded_text(detail, 4_096, :error_detail) do
      Repo.transaction(fn ->
        wait_for_capacity_locked(episode_id, turn_ref, lease_ref, retry_seconds, code, detail)
      end)
    end
  end

  defp wait_for_capacity_locked(episode_id, turn_ref, lease_ref, retry_seconds, code, detail) do
    case yield_progress(episode_id, turn_ref, lease_ref, retry_seconds) do
      {:ok, turn} ->
        turn
        |> Turn.Changeset.capacity_wait(code, detail)
        |> Repo.update()
        |> unwrap_or_rollback(:work_capacity_wait)

      {:error, reason} ->
        Repo.rollback(reason)
    end
  end

  defp reviews_due(since, :work),
    do: [Repo.peek(Publication.Publication.Query.next_review_expiry_after(since))]

  defp reviews_due(_since, :delivery), do: []

  defp claim_locked(worker_ref, lease_seconds, phase, skipped) do
    now = Repo.now!()

    case fetch_and_lock_eligible_episode(now, phase, skipped) do
      {:error, :not_found} ->
        nil

      {:ok, episode} ->
        with {:ok, session, turn} <- Sessions.ensure_session_and_turn(episode),
             :ok <- parts_ready(episode, turn),
             :ok <- still_free(turn, now),
             false <- active_publication_review?(session, turn),
             {:ok, turn} <- Delivery.bind_task_destination(episode, turn),
             {:ok, turn} <- claim_turn(turn, worker_ref, now, lease_seconds) do
          %{
            episode: episode,
            lease_ref: turn.lease_ref,
            session: session,
            turn: turn
          }
        else
          true -> nil
          :taken -> Repo.rollback({:work_claim_taken, episode.id})
          :pending -> Repo.rollback({:work_claim_taken, episode.id})
          {:error, reason} -> Repo.rollback({:work_claim_failed, episode.id, reason})
        end
    end
  end

  defp parts_ready(episode, %Turn{status: :pending, submission: nil}) do
    if Repo.exists?(Ingress.Inbox.Entry.Query.pending_selected_parts(episode.id)),
      do: :pending,
      else: :ok
  end

  defp parts_ready(_episode, _turn), do: :ok

  defp fetch_and_lock_eligible_episode(now, phase, skipped),
    do: Repo.fetch(OwningTurn.Query.next_claimable_episode(now, phase, skipped))

  # The episode came from the snapshot the choosing query started with, which
  # can predate another worker's committed claim, and a claim writes the turn,
  # not the episode row the choice locked. Unchecked, a worker took a turn
  # another had just leased and overwrote that lease: two pool workers owned
  # one turn on a loaded gate (2026-10-07).
  defp still_free(turn, now) do
    due? = is_nil(turn.next_attempt_at) or DateTime.compare(turn.next_attempt_at, now) != :gt
    if due? and not Lease.held?(turn, turn.lease_ref, now), do: :ok, else: :taken
  end

  defp active_publication_review?(session, %Turn{status: status})
       when status in [:pending, :cancel_pending] do
    # Both claimers lock the session. Recheck after that lock as the selection
    # query may have started before the other claimant committed its lease.
    reviewing =
      session.id
      |> Publication.Publication.Query.by_session_id()
      |> Publication.Publication.Query.reviewing_at(Repo.now!())

    Repo.exists?(reviewing)
  end

  defp active_publication_review?(_session, _turn), do: false

  defp claim_turn(%Turn{status: status} = turn, worker_ref, now, lease_seconds)
       when status in [:pending, :cancel_pending, :delivery_pending] do
    attempt = next_attempt(turn, now)

    attributes =
      %{
        last_error_code: nil,
        last_error_detail: nil,
        lease_expires_at: DateTime.add(now, lease_seconds, :second),
        lease_owner: worker_ref,
        lease_ref: "work-lease:#{Ecto.UUID.generate()}",
        next_attempt_at: nil
      }
      |> Map.put(attempt_field(status), attempt)

    turn
    |> Turn.Changeset.claim(attributes)
    |> Repo.update()
    |> persistence_result(:work_turn_claim)
  end

  defp claim_turn(%Turn{}, _worker_ref, _now, _lease_seconds),
    do: {:error, :work_turn_not_claimable}

  defp attempt_field(:pending), do: :work_attempt_count
  defp attempt_field(:cancel_pending), do: :cancel_attempt_count
  defp attempt_field(:delivery_pending), do: :delivery_attempt_count

  # still_free/2 proved the prior lease expired. If an outage prevented the
  # holder from recording a deferral, resume its attempt under a new fence.
  # The original turn clock bounds even a host that crashes on every claim.
  defp next_attempt(%Turn{status: :pending} = turn, now) do
    stage = recovery_stage(turn)

    if stage && DateTime.diff(now, turn.inserted_at) < @recovery_window_seconds do
      id = turn.id

      Repo.after_commit(fn ->
        Logger.warning("work turn #{id} resumed after lease expiry #{stage}")
      end)

      turn.work_attempt_count
    else
      turn.work_attempt_count + 1
    end
  end

  defp next_attempt(%Turn{status: :cancel_pending} = turn, _now),
    do: turn.cancel_attempt_count + 1

  defp next_attempt(%Turn{status: :delivery_pending} = turn, _now),
    do: turn.delivery_attempt_count + 1

  # A frozen submission alone might already be in flight. A bound draft
  # instead resumes by reading that exact remote turn before validation.
  defp recovery_stage(
         %Turn{
           lease_ref: lease,
           work_attempt_count: attempts,
           remote_operation_kind: nil,
           validation_intent: nil,
           completion_receipt: nil,
           cancellation_intent: nil,
           operator_stop: nil
         } = turn
       )
       when is_binary(lease) and attempts > 0 do
    case {turn.submission, turn.coop_turn_id, turn.candidate} do
      {nil, nil, nil} ->
        "before submission"

      {brief, remote, draft} when is_map(brief) and is_binary(remote) and is_binary(draft) ->
        "before validation"

      _other ->
        nil
    end
  end

  defp recovery_stage(%Turn{}), do: nil

  @doc false
  def renew_locked(episode_id, turn_ref, lease_ref, lease_seconds) do
    case turn_for_lease(episode_id, turn_ref, lease_ref) do
      {:ok, _session, turn} ->
        lease_expires_at = Lease.renewed(turn.lease_expires_at, Repo.now!(), lease_seconds)

        turn
        |> Turn.Changeset.renew(lease_expires_at)
        |> Repo.update()
        |> unwrap_or_rollback(:work_lease_renewal)

      {:error, reason} ->
        Repo.rollback(reason)
    end
  end

  defp defer_locked(episode_id, turn_ref, lease_ref, retry_seconds, error, upload_refs) do
    {_session, turn} = leased!(episode_id, turn_ref, lease_ref)
    {error_code, error_detail} = error
    now = Repo.now!()

    attributes = %{
      last_error_code: error_code,
      last_error_detail: error_detail,
      lease_expires_at: nil,
      lease_owner: nil,
      lease_ref: nil,
      next_attempt_at: DateTime.add(now, retry_seconds, :second),
      status: turn.status
    }

    turn
    |> Turn.Changeset.defer(keep_uploads(attributes, upload_refs))
    |> Repo.update()
    |> unwrap_or_rollback(:work_defer)
  end

  # Files an attempt uploaded stay with the turn, and only rearming or moving
  # the reply forgets them (`Turn.Changeset.retry_delivery/1`); an attempt that
  # uploaded nothing leaves them be.
  defp keep_uploads(attributes, []), do: attributes

  defp keep_uploads(attributes, upload_refs),
    do: Map.put(attributes, :delivery_upload_refs, upload_refs)

  defp yield_progress_locked(episode_id, turn_ref, lease_ref, retry_seconds) do
    {_session, turn} = leased!(episode_id, turn_ref, lease_ref)
    now = Repo.now!()

    case progress_attempt(turn) do
      {field, count} when count > 0 ->
        turn
        |> Turn.Changeset.yield_progress(
          DateTime.add(now, retry_seconds, :second),
          field,
          count - 1
        )
        |> Repo.update()
        |> unwrap_or_rollback(:work_progress_yield)

      _not_yieldable ->
        Repo.rollback(:work_progress_not_yieldable)
    end
  end

  defp progress_attempt(%Turn{status: :pending, work_attempt_count: count}),
    do: {:work_attempt_count, count}

  defp progress_attempt(%Turn{status: :cancel_pending, cancel_attempt_count: count}),
    do: {:cancel_attempt_count, count}

  defp progress_attempt(%Turn{}), do: nil

  defp claim_phase(phase) when phase in [:any, :work, :delivery], do: :ok
  defp claim_phase(_phase), do: {:error, {:invalid_work_custody, :phase}}
end
