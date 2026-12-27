defmodule Ryker.ControlPlane.EpisodeTrace.Query do
  @moduledoc """
  What a request's timeline reads across tables (`Ryker.ControlPlane.EpisodeTrace`
  and its chapters): its messages as they read now, each revision beside its
  message's current one, the offer a task started from, the incident rooms a
  request belongs to, and the requests linked to it.
  """
  use Ryker, :query
  alias Ryker.Artifacts
  alias Ryker.ControlPlane.CurrentInput
  alias Ryker.Episodes
  alias Ryker.Ingress
  alias Ryker.Records
  alias Ryker.Slack
  alias Ryker.Work

  # Routing context belongs to the paged model cards. A trace can show
  # 200 inputs and 20 revisions without decoding any of those snapshots.
  @input_fields Ingress.Inbox.Entry.__schema__(:fields) --
                  [:admission_context, :work_profile, :source_capabilities]

  @doc "The episode key for a routed message without loading its stored input."
  def select_episode_key(input_id) do
    from(input in Ingress.Inbox.Entry,
      join: episode in Episodes.Episode,
      on: input.episode_id == episode.id,
      where: input.id == ^input_id,
      select: episode.key
    )
  end

  @doc "The inputs used for timing and preparation. Raw envelopes are read with revisions."
  def inputs(episode_id) do
    fields = @input_fields -- [:source_envelope]

    episode_id
    |> Ingress.Inbox.Entry.Query.by_episode_id()
    |> select([ingress_inbox_entries: e], struct(e, ^fields))
  end

  @doc "Only the frozen submission and its chain and retention markers for older turns."
  def select_session_contexts(queryable) do
    from([episode_work_turns: t] in queryable,
      where: not is_nil(t.submission_fingerprint),
      select:
        struct(t, [:session_id, :submission_fingerprint, :operational_pruned_at, :submission])
    )
  end

  @doc "One retained output selected by the delivered turn in this episode."
  def delivered_artifact(episode_id, turn_id, ref) do
    from(a in Artifacts.OutputArtifact,
      join: t in Work.Turn,
      on: t.id == a.turn_id,
      where: t.episode_id == ^episode_id and t.id == ^turn_id and a.ref == ^ref,
      where:
        not is_nil(t.accepted_at) and not is_nil(t.delivered_at) and
          is_nil(t.operational_pruned_at),
      where:
        fragment(
          "(?::jsonb #> '{outcome,artifact_refs}') @> jsonb_build_array(?)",
          t.delivery_document,
          a.ref
        )
    )
  end

  @doc "The messages of `episode_id`, each once, as they read now (`CurrentInput.Query.by_episode_id/1`)."
  def messages(episode_id),
    do: from(entry in subquery(CurrentInput.Query.by_episode_id(episode_id)), as: :messages)

  def ordered_by_occurred_at(queryable),
    do: order_by(queryable, [messages: e], asc: e.occurred_at, asc: e.id)

  def ordered_by_occurred_at_desc(queryable),
    do: order_by(queryable, [messages: e], desc: e.occurred_at, desc: e.id)

  def limit_to(queryable, count), do: limit(queryable, ^count)

  @doc """
  The `limit` newest revisions `episode_id` admitted, each beside the current
  revision of its message, which may have arrived anywhere, as `{entry,
  {current_id, current_event_kind}}`.
  """
  def revisions(episode_id, limit) do
    from(entry in Ingress.Inbox.Entry,
      as: :revision,
      inner_lateral_join: current in subquery(CurrentInput.Query.current()),
      on: true,
      where: entry.episode_id == ^episode_id,
      order_by: [desc: entry.occurred_at, desc: entry.id],
      limit: ^limit,
      select: {struct(entry, ^@input_fields), {current.id, current.event_kind}}
    )
  end

  @doc """
  The confirmed offer `episode`'s task started from, made in the request it
  is linked to (or itself), as `%{inserted_at, confirmed_at, episode_id}`.
  """
  def task_offer(%Episodes.Episode{} = episode) do
    from(record in Records.Record,
      join: source in Episodes.Episode,
      on: source.id == record.episode_id,
      where: record.kind == "task_offer" and record.status == :confirmed,
      where: record.confirmed_episode_id == ^episode.id,
      where: record.episode_id == ^(episode.linked_episode_id || episode.id),
      select: %{
        inserted_at: record.inserted_at,
        confirmed_at: record.confirmed_at,
        episode_id: source.id
      },
      order_by: [desc: record.confirmed_at, desc: record.id],
      limit: 1
    )
  end

  @doc """
  The incident rooms `episode_id` investigates, and, given a Slack `{workspace,
  channel}`, the rooms of that channel.
  """
  def incident_rooms(episode_id, nil),
    do: from(room in Slack.IncidentRoom, where: room.episode_id == ^episode_id)

  def incident_rooms(episode_id, {workspace, channel}) do
    from(room in Slack.IncidentRoom,
      where:
        room.episode_id == ^episode_id or
          (room.workspace_ref == ^workspace and room.channel_ref == ^channel)
    )
  end

  @doc """
  The requests of `episode`'s conversation linked to it, or that it is
  linked to, oldest first, `limit` at most.
  """
  def related(%Episodes.Episode{} = episode, limit) do
    from(other in Episodes.Episode,
      where: other.destination_transport == ^episode.destination_transport,
      where: other.destination_conversation_ref == ^episode.destination_conversation_ref,
      where:
        other.linked_episode_id == ^episode.id or
          other.id == ^(episode.linked_episode_id || episode.id),
      where: other.id != ^episode.id,
      order_by: [asc: other.inserted_at, asc: other.id],
      limit: ^limit
    )
  end
end
