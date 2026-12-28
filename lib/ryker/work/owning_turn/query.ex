defmodule Ryker.Work.OwningTurn.Query do
  @moduledoc """
  Each episode with the turn that owns it: the one Work runs, or the one
  whose accepted answer is being delivered. The Work pool claims from these
  (`Ryker.Work.Custody.Claims`), and learning, routing and work examples and
  self-analysis wait for them to come to rest. Queries bind the episode as
  `:episode_kernel_episodes` and the turn as `:episode_work_turns`.
  """
  use Ryker, :query
  alias Ryker.Episodes
  alias Ryker.Ingress
  alias Ryker.Publication
  alias Ryker.Slack
  alias Ryker.Work.{Session, Turn}

  @doc """
  The next eligible episode the Work pool may claim at `now` in
  `phase`, leaving out `skipped` and skipping any another worker holds.
  """
  def next_claimable_episode(now, phase, skipped) do
    from(episode in Episodes.Episode.Query.all(),
      where: episode.id in subquery(claimable_episode_ids(now, phase)),
      where: episode.id not in ^skipped,
      limit: 1,
      lock: fragment("FOR UPDATE OF ? SKIP LOCKED", episode)
    )
    |> order_for_claim(phase)
  end

  # Delivery has a separate pool and needs no model. Keep its FIFO order.
  defp order_for_claim(query, :delivery),
    do: order_by(query, [episode], asc: episode.updated_at, asc: episode.id)

  # A standing rank would starve ordinary automation during a busy shift.
  # Give each class a bounded head start on the same durable queue clock.
  defp order_for_claim(query, _phase) do
    current_session =
      from(s in Session,
        where: s.episode_id == parent_as(:episode_kernel_episodes).id,
        order_by: [desc: s.generation],
        limit: 1,
        select: %{policy: s.policy}
      )

    latest =
      from(entry in Ingress.Inbox.Entry,
        where: entry.episode_id == parent_as(:episode_kernel_episodes).id,
        order_by: [desc: entry.inserted_at, desc: entry.id],
        limit: 1,
        select: %{
          actor: entry.actor_kind,
          verification: fragment("?::jsonb->>'verification'", entry.decision_document),
          class: fragment("?::jsonb->>'work_class'", entry.decision_document)
        }
      )

    from(episode in query,
      inner_lateral_join: session in subquery(current_session),
      on: true,
      left_lateral_join: input in subquery(latest),
      on: true,
      order_by: [
        asc:
          fragment(
            """
            ? - CASE
              WHEN ? <> 'live' OR ? <> 'turn' THEN interval '0'
              WHEN ? = 'ryker-incident' OR ? LIKE 'turn:incident-room:%' THEN interval '30 minutes'
              WHEN ? = 'user' THEN interval '15 minutes'
              WHEN ? = 'deep' OR (? LIKE 'turn:rerun:%' AND ? IS NOT NULL)
                THEN interval '10 minutes'
              WHEN ? IN ('github_rollout','terraform_apply','deployment') THEN interval '5 minutes'
              WHEN ? = 'deployment_readiness' THEN interval '0'
              ELSE interval '2 minutes'
            END
            """,
            episode.updated_at,
            episode.execution_mode,
            episode.owner_kind,
            session.policy,
            episode.owner_ref,
            input.actor,
            input.class,
            episode.owner_ref,
            input.verification,
            input.verification,
            input.verification
          ),
        asc: episode.id
      ]
    )
  end

  @doc """
  The ids of the episodes the Work pool may claim at `now` in `phase`
  (`:work`, `:delivery` or `:any`): working on a turn or a delivery, pinned to
  a session, due and unleased or with a lapsed lease, and, for Work, not held
  by a readiness review.
  """
  def claimable_episode_ids(now, phase) do
    pinned_episode_ids = from(session in Session, select: session.episode_id)

    reviewing_episode_ids =
      from(publication in Publication.Publication,
        where: publication.status == :review_pending and publication.lease_expires_at > ^now,
        select: publication.episode_id
      )

    phase_filter = phase_filter(phase, now)

    from([episode_kernel_episodes: episode] in owning_turns(),
      where: episode.state == :working and episode.owner_kind in [:turn, :delivery],
      where: episode.id in subquery(pinned_episode_ids),
      where: ^phase_filter,
      where: episode.owner_kind == :delivery or episode.id not in subquery(reviewing_episode_ids),
      select: episode.id
    )
    |> without_pending_root_delivery()
  end

  defp without_pending_root_delivery(query) do
    pending_root =
      from(card in Slack.TaskCard,
        where:
          card.episode_id == parent_as(:episode_kernel_episodes).id and
            is_nil(card.thread_ref) and is_nil(card.message_ref),
        select: 1
      )

    from([episode_kernel_episodes: episode, episode_work_turns: turn] in query,
      where:
        not (episode.owner_kind == :delivery and is_nil(turn.delivery_target) and
               turn.delivery_attempt_count == 0 and is_nil(turn.external_receipt) and
               exists(pending_root))
    )
  end

  @doc """
  Every episode Work was pinned to, with whether that Work is still running
  and when it last changed. Running is every state the pool claims from
  (`claimable_episode_ids/2`), whatever the clock says: a turn about to
  start, running, waiting to retry or stopping, or an accepted answer not
  yet delivered. Anything else is at rest, with nothing left for Work to do
  until something new arrives or a person acts: answered, waiting for a
  person or an event, blocked, cancelled or closed. For Work at rest the
  last change is when it came to rest, on the episode, or on the turn
  blocked under it. Settled is narrower: the request is done, complete or
  cancelled, with nothing it waits for. Learning waits for that
  (`Ryker.Learning.Batches`).
  """
  def work_rest do
    from([episode_kernel_episodes: episode, episode_work_turns: turn] in owning_turns(),
      where:
        exists(
          from(session in Session,
            where: session.episode_id == parent_as(:episode_kernel_episodes).id
          )
        ),
      select: %{
        episode_id: episode.id,
        running:
          episode.state == :working and
            ((episode.owner_kind == :turn and
                (is_nil(turn.id) or turn.status in [:pending, :cancel_pending])) or
               (episode.owner_kind == :delivery and turn.status == :delivery_pending)),
        rested_at: fragment("GREATEST(?, ?)", episode.updated_at, turn.updated_at),
        settled: episode.state in [:complete, :cancelled]
      }
    )
  end

  defp owning_turns do
    from(episode in Episodes.Episode.Query.all(),
      left_join: turn in Turn,
      as: :episode_work_turns,
      on:
        turn.episode_id == episode.id and
          ((episode.owner_kind == :turn and turn.turn_ref == episode.owner_ref) or
             (episode.owner_kind == :delivery and turn.delivery_ref == episode.owner_ref))
    )
  end

  defp parts_ready do
    # A page of half-assembled requests exhausted the candidate budget on
    # every poll. Skip them before LIMIT, then recheck under the episode lock.
    pending =
      from(head in Ingress.Inbox.Entry.Query.pending_selected_parts(),
        where: head.episode_id == parent_as(:episode_kernel_episodes).id,
        select: 1
      )

    dynamic(
      [episode_work_turns: turn],
      turn.status == :cancel_pending or not is_nil(turn.submission) or not exists(pending)
    )
  end

  defp phase_filter(:work, now) do
    ready = parts_ready()

    dynamic(
      [episode_kernel_episodes: episode, episode_work_turns: turn],
      episode.owner_kind == :turn and ^ready and
        (is_nil(turn.id) or
           (turn.status in [:pending, :cancel_pending] and
              (is_nil(turn.next_attempt_at) or turn.next_attempt_at <= ^now) and
              (is_nil(turn.lease_ref) or turn.lease_expires_at <= ^now)))
    )
  end

  defp phase_filter(:delivery, now) do
    dynamic(
      [episode_kernel_episodes: episode, episode_work_turns: turn],
      episode.owner_kind == :delivery and not is_nil(turn.id) and
        turn.status == :delivery_pending and
        (is_nil(turn.next_attempt_at) or turn.next_attempt_at <= ^now) and
        (is_nil(turn.lease_ref) or turn.lease_expires_at <= ^now)
    )
  end

  defp phase_filter(:any, now) do
    work = phase_filter(:work, now)
    delivery = phase_filter(:delivery, now)
    dynamic(^work or ^delivery)
  end
end
