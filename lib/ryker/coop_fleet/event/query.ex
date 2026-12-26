defmodule Ryker.CoopFleet.Event.Query do
  @moduledoc "What workers reported about their sessions, for every read of `coop_worker_events`."
  use Ryker, :query
  alias Ryker.CoopFleet.Event

  def all, do: from(events in Event, as: :coop_worker_events)

  @doc "Events from every work session generation belonging to this job episode."
  def by_job_episode(nil), do: where(all(), false)

  def by_job_episode(episode_id) do
    sessions = Ryker.Work.Session.Query.by_episode_id(episode_id)

    from(e in all(), join: s in subquery(sessions), on: s.id == e.session_id)
  end

  def by_session_ids(queryable \\ all(), session_ids),
    do: where(queryable, [coop_worker_events: e], e.session_id in ^session_ids)

  def excluding_kind(queryable, kind),
    do: where(queryable, [coop_worker_events: e], e.kind != ^kind)

  def ordered_by_inserted_at_and_sequence(queryable),
    do: order_by(queryable, [coop_worker_events: e], asc: e.inserted_at, asc: e.sequence)

  def limit_to(queryable, count), do: limit(queryable, ^count)

  @doc "Stored replay identities by sequence. Session events and coarse events have separate cursors."
  def replay_identities(placement_id, sequences, session_events?) do
    query =
      from(e in all(),
        where: e.placement_id == ^placement_id and e.sequence in ^sequences,
        select: {e.sequence, {e.kind, e.payload_fingerprint}}
      )

    if session_events?,
      do: where(query, [coop_worker_events: e], e.kind == "session_event"),
      else: excluding_kind(query, "session_event")
  end
end
