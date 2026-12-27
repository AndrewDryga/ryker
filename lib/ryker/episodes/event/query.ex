defmodule Ryker.Episodes.Event.Query do
  @moduledoc "What happened in each request, for every read of `episode_kernel_events`."
  use Ryker, :query
  alias Ryker.Episodes.{Episode, Event}

  def all, do: from(events in Event, as: :episode_kernel_events)

  @doc "The events of the episode keyed `key`, in order."
  def by_episode_key(key) do
    all()
    |> join(:inner, [episode_kernel_events: e], episode in assoc(e, :episode),
      as: :episode_kernel_episodes
    )
    |> where([episode_kernel_episodes: episode], episode.key == ^key)
    |> order_by([episode_kernel_events: e], e.sequence)
  end

  def by_kind(queryable, kind), do: where(queryable, [episode_kernel_events: e], e.kind == ^kind)

  @doc "Admissions of every retained revision of one original input."
  def by_native_input_id(queryable, native_input_id) do
    where(
      queryable,
      [episode_kernel_events: e],
      fragment("?::jsonb ->> 'native_input_id'", e.payload) == ^native_input_id
    )
  end

  @doc """
  The events that started wait `wait_ref`, accepted a silent result that went
  on to wait on it, or confirmed a delivery that did: the moments a later input answers it.
  """
  def wait_marks(queryable, wait_ref) do
    wait_kinds = [:input_wait_started, :event_wait_started]

    predicate =
      dynamic(
        [episode_kernel_events: e],
        (e.kind in ^wait_kinds and fragment("(?::jsonb)->>'wait_ref' = ?", e.payload, ^wait_ref)) or
          (e.kind == :delivery_confirmed and
             fragment("(?::jsonb)->'next_wait'->>'ref' = ?", e.payload, ^wait_ref)) or
          (e.kind == :result_accepted and fragment("(?::jsonb)->>'delivery' = 'none'", e.payload) and
             fragment("(?::jsonb)->'next_wait'->>'ref' = ?", e.payload, ^wait_ref))
      )

    where(queryable, ^predicate)
  end

  def ordered_by_occurred_at(queryable),
    do: order_by(queryable, [episode_kernel_events: e], asc: e.occurred_at, asc: e.sequence)

  # Two bounded index probes per episode, one round trip for the shortlist.
  def input_endpoints(episode_ids) do
    inputs =
      from(event in all(),
        where:
          event.episode_id == parent_as(:episode_kernel_episodes).id and
            event.kind == :input_admitted,
        limit: 1
      )

    first = ordered_by_occurred_at(inputs)
    latest = order_by(inputs, [episode_kernel_events: e], desc: e.occurred_at, desc: e.sequence)

    from(episode in Episode.Query.by_ids(episode_ids),
      inner_lateral_join: first in subquery(first),
      on: true,
      inner_lateral_join: latest in subquery(latest),
      on: true,
      select: {episode.id, first, latest}
    )
  end

  def limit_to(queryable, count), do: limit(queryable, ^count)

  def by_dedupe_key(queryable, dedupe_key),
    do: where(queryable, [episode_kernel_events: e], e.dedupe_key == ^dedupe_key)

  def by_episode_id(queryable \\ all(), episode_id),
    do: where(queryable, [episode_kernel_events: e], e.episode_id == ^episode_id)

  @doc "The admissions of the inputs `dedupe_keys` names."
  def admitted_inputs(queryable, dedupe_keys) do
    where(
      queryable,
      [episode_kernel_events: e],
      e.kind == :input_admitted and e.dedupe_key in ^dedupe_keys
    )
  end

  @doc "The original message identity and revision of each queued Slack edit."
  def slack_edit_revisions(queryable) do
    queryable
    |> where(
      [episode_kernel_events: e],
      fragment("?::jsonb #>> '{payload,source,kind}'", e.payload) == "slack" and
        fragment("?::jsonb #>> '{payload,event_kind}'", e.payload) == "edit"
    )
    |> select([episode_kernel_events: e], {
      e.dedupe_key,
      fragment("?::jsonb ->> 'native_input_id'", e.payload),
      fragment("(?::jsonb ->> 'revision')::bigint", e.payload)
    })
  end

  @doc """
  The admissions from `sequence` on, and of the inputs still queued, which
  `queued_refs` names: what a turn has not answered yet.
  """
  def admitted_since_or_queued(queryable, sequence, queued_refs) do
    where(
      queryable,
      [episode_kernel_events: e],
      e.kind == :input_admitted and (e.sequence >= ^sequence or e.dedupe_key in ^queued_refs)
    )
  end

  def select_payloads(queryable), do: select(queryable, [episode_kernel_events: e], e.payload)

  @doc "Only host decisions needed to follow wait lineage; internal model reasoning is excluded."
  def monitoring_decisions(queryable \\ all()) do
    queryable
    |> where(
      [episode_kernel_events: e],
      e.kind in [:wait_resumed, :owner_transferred, :result_accepted, :delivery_confirmed]
    )
    |> select([episode_kernel_events: e], %{
      "kind" => type(e.kind, :string),
      "payload" => fragment("(?::jsonb) - 'decision_reason'", e.payload)
    })
  end

  @doc "Each admission as `{episode_id, dedupe_key, payload}`."
  def select_admissions(queryable),
    do: select(queryable, [episode_kernel_events: e], {e.episode_id, e.dedupe_key, e.payload})

  @doc "The newest active asker, then the latest historical asker; queued inputs never rebind privacy."
  def select_asking_actor(%Episode{} = episode) do
    episode.id
    |> by_episode_id()
    |> by_kind(:input_admitted)
    |> before_sequence(episode.next_sequence)
    |> excluding_dedupe_keys(episode.queued_input_refs)
    |> where(
      [episode_kernel_events: e],
      not is_nil(fragment("?::jsonb ->> 'actor_ref'", e.payload))
    )
    |> order_by([episode_kernel_events: e],
      desc: e.dedupe_key in ^episode.active_input_refs,
      desc: e.sequence
    )
    |> limit_to(1)
    |> select_actor_refs()
  end

  def select_asking_actor(_episode), do: where(all(), false) |> select_actor_refs()

  def select_actor_refs(queryable) do
    select(
      queryable,
      [episode_kernel_events: e],
      fragment("?::jsonb ->> 'actor_ref'", e.payload)
    )
  end

  @doc """
  The dedupe key of the latest admission of message `message` in Lab
  conversation `conversation`, by the source item or native input it names.
  """
  def lab_admission_key(conversation, message) do
    from(e in all(),
      join: episode in Episode,
      on: episode.id == e.episode_id,
      where:
        episode.destination_transport == "control_plane" and
          episode.destination_conversation_ref == ^conversation and
          episode.destination_thread_ref == ^conversation and e.kind == :input_admitted,
      where:
        fragment(
          "?::jsonb #>> '{payload,source_item_ref}' = ? OR ?::jsonb ->> 'native_input_id' = ?",
          e.payload,
          ^message,
          e.payload,
          ^message
        ),
      order_by: [
        desc: fragment("(?::jsonb ->> 'revision')::bigint", e.payload),
        desc: e.occurred_at,
        desc: e.id
      ],
      limit: 1,
      select: e.dedupe_key
    )
  end

  def by_id(queryable \\ all(), id), do: where(queryable, [episode_kernel_events: e], e.id == ^id)

  def by_episode_ids(queryable \\ all(), episode_ids),
    do: where(queryable, [episode_kernel_events: e], e.episode_id in ^episode_ids)

  def before_sequence(queryable, sequence),
    do: where(queryable, [episode_kernel_events: e], e.sequence < ^sequence)

  def select_digest_inputs(queryable) do
    select(
      queryable,
      [episode_kernel_events: e],
      struct(e, [:payload, :occurred_at, :sequence])
    )
  end

  def by_dedupe_keys(queryable, dedupe_keys),
    do: where(queryable, [episode_kernel_events: e], e.dedupe_key in ^dedupe_keys)

  def excluding_dedupe_keys(queryable, dedupe_keys),
    do: where(queryable, [episode_kernel_events: e], e.dedupe_key not in ^dedupe_keys)

  def at_sequence(queryable, sequence),
    do: where(queryable, [episode_kernel_events: e], e.sequence == ^sequence)

  def after_sequence(queryable, sequence),
    do: where(queryable, [episode_kernel_events: e], e.sequence > ^sequence)

  @doc "Accepted results that answered the turn `turn_ref` a wakeup expected."
  def accepted_for_turn(queryable, turn_ref) do
    where(
      queryable,
      [episode_kernel_events: e],
      e.kind == :result_accepted and
        fragment("(?::jsonb ->> 'expected_turn_ref') = ?", e.payload, ^turn_ref)
    )
  end

  def select_inserted_at(queryable),
    do: select(queryable, [episode_kernel_events: e], e.inserted_at)

  def inserted_by(queryable, at),
    do: where(queryable, [episode_kernel_events: e], e.inserted_at <= ^at)

  @doc "The latest `limit` reactions of `episode_id` before `next_sequence`, in order."
  def reactions_before(episode_id, next_sequence, limit) do
    latest =
      episode_id
      |> by_episode_id()
      |> by_kind(:reaction_recorded)
      |> before_sequence(next_sequence)
      |> ordered_by_sequence_desc()
      |> limit(^limit)
      |> select([episode_kernel_events: e], %{payload: e.payload, sequence: e.sequence})

    from(e in subquery(latest), order_by: e.sequence)
  end

  @doc "The latest `limit` reactions recorded on any of `episode_ids`, in the order recorded."
  def recent_reactions(episode_ids, limit) do
    latest =
      from(e in by_episode_ids(episode_ids),
        where: e.kind == :reaction_recorded,
        order_by: [desc: e.inserted_at, desc: e.id],
        limit: ^limit,
        select: %{
          episode_id: e.episode_id,
          id: e.id,
          inserted_at: e.inserted_at,
          occurred_at: e.occurred_at,
          payload: e.payload,
          sequence: e.sequence
        }
      )

    from(e in subquery(latest), order_by: [asc: e.inserted_at, asc: e.id])
  end

  def ordered_by_sequence(queryable),
    do: order_by(queryable, [episode_kernel_events: e], asc: e.sequence)

  def ordered_by_sequence_desc(queryable),
    do: order_by(queryable, [episode_kernel_events: e], desc: e.sequence)
end
