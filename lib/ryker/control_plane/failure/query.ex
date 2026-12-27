defmodule Ryker.ControlPlane.Failure.Query do
  @moduledoc """
  What the Failures page reads (`Ryker.ControlPlane.FailureProjection`) across
  tables: stopped work with the request it holds, stopped cleanups and
  publications with their requests, stops nobody confirmed, learning only a
  person can move, and the facts each row is decorated with. A list reads
  newest first; `limit_to/2` bounds it.
  """
  use Ryker, :query
  alias Ryker.CoopFleet
  alias Ryker.Episodes
  alias Ryker.Ingress
  alias Ryker.Learning
  alias Ryker.Operator
  alias Ryker.Publication
  alias Ryker.Slack
  alias Ryker.Work
  require Ryker.Operator.FailureDismissal.Query

  def limit_to(queryable, count), do: limit(queryable, ^count)

  @doc "Requests with only ambient bot messages or system events. Missing evidence stays unclassified."
  def automated_requests(ids) do
    from(entry in Ingress.Inbox.Entry,
      where: entry.episode_id in ^ids,
      group_by: entry.episode_id,
      having:
        fragment(
          "bool_and(coalesce(?, false))",
          (entry.source_kind == "slack" and entry.slack_audience == :ambient and
             entry.actor_kind in [:bot, :app]) or
            (entry.source_kind == "github" and entry.actor_kind == :system)
        ),
      select: entry.episode_id
    )
  end

  @doc """
  Blocked turns that hold their working episode, not delivering, as `{turn,
  episode, stop fingerprint}`, newest first.
  """
  def blocked_work do
    from(turn in Work.Turn,
      join: episode in Episodes.Episode,
      as: :episode,
      on:
        episode.id == turn.episode_id and episode.state == :working and
          episode.owner_kind == :turn and episode.owner_ref == turn.turn_ref,
      where: turn.status == :blocked and is_nil(turn.delivery_ref),
      order_by: [desc: turn.updated_at, desc: turn.id],
      select: {turn, episode, Operator.FailureDismissal.Query.work_stop(turn, episode)}
    )
  end

  @doc """
  The episode's own run, asked to stop, that its worker has not confirmed
  stopped after `attempts` tries, as `{turn, episode}`, newest first.
  """
  def stalled_stops(attempts) do
    from(turn in Work.Turn,
      join: episode in Episodes.Episode,
      as: :episode,
      on:
        episode.id == turn.episode_id and episode.state == :working and
          episode.owner_kind == :turn and episode.owner_ref == turn.turn_ref,
      where: turn.status == :cancel_pending and turn.cancel_attempt_count >= ^attempts,
      order_by: [desc: turn.updated_at, desc: turn.id],
      select: {turn, episode}
    )
  end

  @doc "Rows of `blocked_work/0` or `stalled_stops/1` for request `key`."
  def by_episode_key(queryable, key), do: where(queryable, [episode: e], e.key == ^key)

  @doc """
  Sessions whose cleanup is blocked, with their episode if they have one, as
  `{session, episode}`, newest first. A learning session has no episode; an
  inner join hid every blocked learning cleanup.
  """
  def blocked_cleanups do
    from(session in Work.Session,
      left_join: episode in Episodes.Episode,
      on: episode.id == session.episode_id,
      where: session.cleanup_status == :blocked,
      order_by: [desc: session.updated_at, desc: session.id],
      select: {session, episode}
    )
  end

  @doc "The blocked cleanup of session `external_ref`."
  def blocked_cleanup(external_ref),
    do: where(blocked_cleanups(), [session], session.external_ref == ^external_ref)

  @doc """
  Publications in one of `statuses` that recorded a failure, with their
  episode, as `{publication, episode}`, newest first.
  """
  def failing_publications(statuses) do
    from(publication in Publication.Publication,
      join: episode in Episodes.Episode,
      on: episode.id == publication.episode_id,
      where: publication.status in ^statuses and not is_nil(publication.last_error_code),
      order_by: [desc: publication.updated_at, desc: publication.id],
      select: {publication, episode}
    )
  end

  @doc "The failing publication `ref` of `failing_publications/1`."
  def failing_publication(statuses, ref),
    do: where(failing_publications(statuses), [publication], publication.ref == ^ref)

  @doc """
  Deferred learning batches with no run left to reconcile, newest first: a
  deferred batch is claimed again only while it has one, and that one moves
  on by itself. Without one, only a person granting it another start moves it.
  """
  def stalled_learning do
    outstanding =
      from(run in Learning.LearningRun,
        where:
          run.batch_id == parent_as(:batch).id and not is_nil(run.started_at) and
            is_nil(run.remote_stopped_at),
        select: 1
      )

    from(batch in Learning.Batch,
      as: :batch,
      where: batch.status == :deferred and not exists(outstanding),
      order_by: [desc: batch.updated_at, desc: batch.id]
    )
  end

  @doc "Batch `id` of `stalled_learning/0`."
  def stalled_batch(id), do: where(stalled_learning(), [batch: b], b.id == ^id)

  @doc "The name and state of an incident room investigating `episode_id`."
  def room_of(episode_id) do
    from(room in Slack.IncidentRoom,
      where: room.episode_id == ^episode_id,
      select: %{channel_name: room.channel_name, channel_state: room.channel_state},
      limit: 1
    )
  end

  @doc """
  The replies `delivery_refs` names that belong to a request whose incident
  room was deleted, as `{delivery_ref, delivery_target, room}`.
  """
  def replies_to_deleted_rooms(delivery_refs) do
    from(turn in Work.Turn,
      join: room in Slack.IncidentRoom,
      on: room.episode_id == turn.episode_id,
      where: turn.delivery_ref in ^delivery_refs and room.channel_state == :deleted,
      select: {turn.delivery_ref, turn.delivery_target, room}
    )
  end

  @doc """
  The latest placement of each of `session_ids`, with its session and the
  worker it named if that worker is still enrolled, as `{%{session_id,
  worker_id, requirements}, session, worker}`.
  """
  def session_workers(session_ids) do
    latest =
      from(placement in CoopFleet.Placement,
        where: placement.session_id in ^session_ids,
        distinct: placement.session_id,
        order_by: [asc: placement.session_id, desc: placement.generation],
        select: %{
          session_id: placement.session_id,
          worker_id: placement.worker_id,
          requirements: placement.requirements
        }
      )

    from(placement in subquery(latest),
      join: session in Work.Session,
      on: session.id == placement.session_id,
      left_join: worker in CoopFleet.Worker,
      on: worker.id == placement.worker_id,
      select: {placement, session, worker}
    )
  end
end
