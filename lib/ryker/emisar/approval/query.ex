defmodule Ryker.Emisar.Approval.Query do
  @moduledoc "Emisar approvals Ryker asked a person for, for every read of `episode_emisar_approvals`."
  use Ryker, :query
  alias Ryker.Emisar.Approval
  alias Ryker.Episodes
  alias Ryker.Records

  def all, do: from(approvals in Approval, as: :episode_emisar_approvals)

  def by_id(queryable \\ all(), id),
    do: where(queryable, [episode_emisar_approvals: a], a.id == ^id)

  def by_ids(queryable \\ all(), ids),
    do: where(queryable, [episode_emisar_approvals: a], a.id in ^ids)

  def by_record_id(queryable \\ all(), record_id),
    do: where(queryable, [episode_emisar_approvals: a], a.record_id == ^record_id)

  def by_episode_id(queryable \\ all(), episode_id),
    do: where(queryable, [episode_emisar_approvals: a], a.episode_id == ^episode_id)

  def by_run_id(queryable \\ all(), run_id),
    do: where(queryable, [episode_emisar_approvals: a], a.run_id == ^run_id)

  @doc """
  The approvals turn `turn_id` asked for, in the order its reply named their
  records (`record_refs`), and any it did not name after them in the order it
  asked.
  """
  def asked_by_turn(queryable \\ all(), turn_id, record_refs) do
    from([episode_emisar_approvals: a] in queryable,
      join: record in Records.Record,
      on: record.id == a.record_id,
      where: record.turn_id == ^turn_id,
      order_by: [
        asc: fragment("array_position(?::text[], ?)", ^record_refs, record.ref),
        asc: record.inserted_at,
        asc: record.id
      ]
    )
  end

  def by_connection(queryable \\ all(), connection_ref),
    do: where(queryable, [episode_emisar_approvals: a], a.connection_ref == ^connection_ref)

  @doc "The watch of Emisar request `request_id` on account `connection_ref`."
  def by_request(connection_ref, request_id) do
    where(
      all(),
      [episode_emisar_approvals: a],
      a.connection_ref == ^connection_ref and a.request_id == ^request_id
    )
  end

  def by_status(queryable, status),
    do: where(queryable, [episode_emisar_approvals: a], a.status == ^status)

  def by_statuses(queryable, statuses),
    do: where(queryable, [episode_emisar_approvals: a], a.status in ^statuses)

  # An account's watches, each with the card that asked and its episode.
  defp watches(connection_ref), do: connection_ref |> by_connection() |> with_joined_origin()

  @doc "Each watch with the card that asked and its episode."
  def with_joined_origin(queryable) do
    queryable
    |> join(:inner, [episode_emisar_approvals: a], r in Records.Record,
      on: r.id == a.record_id and r.episode_id == a.episode_id,
      as: :episode_state_records
    )
    |> join(:inner, [episode_emisar_approvals: a], e in Episodes.Episode,
      on: e.id == a.episode_id,
      as: :episode_kernel_episodes
    )
  end

  @doc "Of watches `with_joined_origin/1`, the blocked ones whose card is open on a request still going."
  def blocked_on_open_cards(queryable) do
    where(
      queryable,
      [episode_emisar_approvals: a, episode_state_records: r, episode_kernel_episodes: e],
      a.status == :blocked and r.status == :open and e.state != :cancelled
    )
  end

  @doc """
  Of watches `with_joined_origin/1`, the monitored ones a task waits for
  (`awaited/1`) that cannot make progress: on an account in `stalled_refs`, or
  failing with one of `token_codes`.
  """
  def stalled(queryable, stalled_refs, token_codes) do
    queryable
    |> awaited()
    |> by_status(:monitoring)
    |> where(
      [episode_emisar_approvals: a],
      a.connection_ref in ^stalled_refs or a.last_error_code in ^token_codes
    )
  end

  def ordered_by_recently_updated(queryable),
    do: order_by(queryable, [episode_emisar_approvals: a], desc: a.updated_at, desc: a.id)

  def select_with_origin(queryable) do
    select(
      queryable,
      [episode_emisar_approvals: a, episode_state_records: r, episode_kernel_episodes: e],
      {a, r, e}
    )
  end

  @doc "An account's open watches on tasks that are still active."
  def waited_for(connection_ref), do: connection_ref |> watches() |> awaited()

  @doc """
  Of watches `with_joined_origin/1`, open approvals of active tasks. A run
  exists as soon as its record is registered: its review must be watched even
  while the asking turn works, delivers, or is blocked saving its result.
  Outcomes received before that turn yields wait in the task's input queue.
  """
  def awaited(queryable) do
    queryable
    |> where(
      [episode_state_records: r],
      r.kind == "emisar_approval" and r.status == :open
    )
    |> where(
      [episode_kernel_episodes: e],
      e.state == :working or
        (e.state == :waiting_for_event and e.owner_kind == :event) or
        (e.state == :waiting_for_input and e.owner_kind == :input)
    )
  end

  # Still watched, though its card was answered or its request cancelled.
  defp ended(queryable) do
    queryable
    |> by_statuses([:monitoring, :blocked])
    |> where(
      [episode_state_records: r, episode_kernel_episodes: e],
      r.status != :open or e.state == :cancelled
    )
  end

  @doc "Blocked because Emisar refused the account's token."
  def refused(queryable) do
    queryable
    |> by_status(:blocked)
    |> where(
      [episode_emisar_approvals: a],
      a.last_error_code in ["emisar_http_401", "emisar_http_403"]
    )
  end

  @doc "Watched, and last stopped by one of the error `codes`."
  def failed_with(queryable, codes) do
    queryable
    |> by_status(:monitoring)
    |> where([episode_emisar_approvals: a], a.last_error_code in ^codes)
  end

  def unleased_at(queryable, now) do
    where(
      queryable,
      [episode_emisar_approvals: a],
      is_nil(a.lease_ref) or a.lease_expires_at <= ^now
    )
  end

  def due_at(queryable, now) do
    where(
      queryable,
      [episode_emisar_approvals: a],
      is_nil(a.next_attempt_at) or a.next_attempt_at <= ^now
    )
  end

  @doc "The next watch of account `connection_ref` due a look at `now`, taken by one worker."
  def next_claimable(connection_ref, now) do
    eligible =
      connection_ref
      |> waited_for()
      |> by_status(:monitoring)
      |> due_at(now)
      |> unleased_at(now)
      |> select_ids()

    # The ID subquery keeps its snapshot when a row changes before locking.
    # Repeat eligibility on the locking row so its current values win too.
    all()
    |> where([episode_emisar_approvals: a], a.id in subquery(eligible))
    |> by_status(:monitoring)
    |> due_at(now)
    |> unleased_at(now)
    |> order_by([episode_emisar_approvals: a],
      asc_nulls_first: a.next_attempt_at,
      asc: a.inserted_at,
      asc: a.id
    )
    |> limit(1)
    |> lock_next_free()
  end

  @doc "One ended watch without a live observer, locking only its approval row."
  def next_ended(connection_ref, now) do
    eligible =
      connection_ref
      |> watches()
      |> ended()
      |> unleased_at(now)
      |> select_ids()

    # Recheck the current lease and status on the locking row here as well.
    connection_ref
    |> by_connection()
    |> where(
      [episode_emisar_approvals: a],
      (a.status in [:monitoring, :blocked] and a.id in subquery(eligible)) or
        (a.status == :closed and a.next_attempt_at <= ^now)
    )
    |> unleased_at(now)
    |> ordered_by_least_recently_updated()
    |> limit_to(1)
    |> lock_next_free()
  end

  @doc "The next look and the next lease expiry after `since` of account `connection_ref`'s watches."
  def select_next_due_after(connection_ref, since) do
    connection_ref
    |> by_connection()
    |> where(
      [episode_emisar_approvals: a],
      a.status == :monitoring or (a.status == :closed and not is_nil(a.next_attempt_at))
    )
    |> select([episode_emisar_approvals: a], [
      filter(min(a.next_attempt_at), a.next_attempt_at > ^since),
      filter(min(a.lease_expires_at), a.lease_expires_at > ^since)
    ])
  end

  def ordered_by_least_recently_updated(queryable),
    do: order_by(queryable, [episode_emisar_approvals: a], asc: a.updated_at, asc: a.id)

  def select_ids(queryable), do: select(queryable, [episode_emisar_approvals: a], a.id)
  def limit_to(queryable, count), do: limit(queryable, ^count)
  def lock_for_update(queryable), do: lock(queryable, "FOR UPDATE")
  def lock_next_free(queryable), do: lock(queryable, "FOR UPDATE SKIP LOCKED")
end
