defmodule Ryker.Slack.ThreadActivity.Query do
  @moduledoc """
  What the live Slack threads of a workspace are doing, as
  `Ryker.Slack.ThreadStatusProjection` reads it: recent messages and episodes,
  the turns that own working episodes, and what each running turn last said.
  """
  use Ryker, :query
  alias Ryker.Accounting
  alias Ryker.Episodes
  alias Ryker.Ingress
  alias Ryker.Slack.{ChannelConfiguration, IncidentRoom}
  alias Ryker.Work

  # Every wake reads both lists. Leave message content, routing snapshots
  # and the episode's input history in PostgreSQL.
  @thread_fields ~w(id execution_mode destination_transport destination_conversation_ref destination_thread_ref)a
  @entry_fields @thread_fields ++ [:status, :next_attempt_at]
  @episode_fields @thread_fields ++ [:state, :owner_kind, :owner_ref]

  @doc """
  The `limit` latest live Slack messages of `workspace_ref` that are pending,
  blocked or changed since `cutoff`.
  """
  def recent_entries(workspace_ref, cutoff, limit, default) do
    from(entry in Ingress.Inbox.Entry,
      as: :status_subject,
      where:
        entry.source_kind == "slack" and entry.source_ref == ^workspace_ref and
          entry.destination_transport == "slack" and entry.execution_mode == :live and
          (entry.status in [:pending, :blocked] or entry.updated_at >= ^cutoff),
      order_by: [desc: entry.updated_at],
      limit: ^limit,
      select: map(entry, ^@entry_fields)
    )
    |> with_admission_state()
    |> visible_in(workspace_ref, default)
  end

  defp with_admission_state(query) do
    from(entry in query,
      left_join: execution in Accounting.Execution,
      on:
        entry.status == :pending and not is_nil(entry.lease_ref) and
          execution.kind == "admission" and execution.source_id == entry.id and
          execution.generation == fragment("?::text", entry.execution_generation),
      select_merge: %{execution_status: execution.status}
    )
  end

  @doc """
  The `limit` latest live episodes of `workspace_ref`'s Slack conversations
  still under way or changed since `cutoff`.
  """
  def recent_episodes(workspace_ref, cutoff, limit, default) do
    from(episode in Episodes.Episode,
      as: :status_subject,
      where:
        episode.destination_transport == "slack" and episode.execution_mode == :live and
          fragment(
            "split_part(?, ':', 1) = 'slack' AND split_part(?, ':', 2) = ?",
            episode.destination_conversation_ref,
            episode.destination_conversation_ref,
            ^workspace_ref
          ) and
          (episode.state in [:working, :waiting_for_input, :waiting_for_event] or
             episode.updated_at >= ^cutoff),
      order_by: [desc: episode.updated_at],
      limit: ^limit,
      select: struct(episode, ^@episode_fields)
    )
    |> visible_in(workspace_ref, default)
  end

  # Ingress already excludes shadow work. An earlier live request can still be
  # queued when a channel switches to Observe only. Managed incident rooms
  # have their own participation, as in Slack.Runtime.effective_settings/1.
  defp visible_in(query, workspace_ref, default) do
    rooms =
      from(room in IncidentRoom,
        where:
          room.workspace_ref == ^workspace_ref and
            room.channel_ref ==
              fragment(
                "split_part(?, ':', 3)",
                parent_as(:status_subject).destination_conversation_ref
              ),
        select: 1
      )

    from(subject in query,
      left_join: channel in ChannelConfiguration,
      on:
        channel.workspace_ref == ^workspace_ref and
          channel.channel_ref ==
            fragment("split_part(?, ':', 3)", subject.destination_conversation_ref),
      where:
        (is_nil(channel.participation) and ^(default != :shadow)) or
          channel.participation != :shadow or
          exists(subquery(rooms))
    )
  end

  @doc """
  The turns of `episode_ids` with one of `turn_refs` and the last state
  Coop reported for the exact submission. The caller keeps only the exact pairs.
  """
  def owning_turns(episode_ids, turn_refs) do
    from(turn in Work.Turn,
      join: session in Work.Session,
      on: session.id == turn.session_id,
      left_join: execution in Accounting.Execution,
      on:
        execution.kind == "work" and execution.source_id == turn.id and
          execution.generation ==
            fragment("?::text || ':' || ?::text", session.generation, turn.submit_generation) and
          execution.session_id == turn.session_id and execution.remote_ref == turn.coop_turn_id,
      where: turn.episode_id in ^episode_ids and turn.turn_ref in ^turn_refs,
      select: %{
        coop_turn_id: turn.coop_turn_id,
        episode_id: turn.episode_id,
        execution_status: execution.status,
        next_attempt_at: turn.next_attempt_at,
        session_id: turn.session_id,
        status: turn.status,
        turn_ref: turn.turn_ref
      }
    )
  end

  @doc """
  Each of `remote_turns`' latest step of `kinds`, a tool start before any
  narration, as `{{session_id, coop_turn_id}, {kind, payload}}`.
  """
  def latest_steps(remote_turns, kinds) do
    from(event in Work.ActivityEvent,
      where: event.coop_turn_id in ^remote_turns and event.kind in ^kinds,
      distinct: [event.session_id, event.coop_turn_id],
      order_by: [desc: fragment("? = 'tool.started'", event.kind), desc: event.sequence],
      select: {{event.session_id, event.coop_turn_id}, {event.kind, event.payload}}
    )
  end

  @doc """
  When each of `remote_turns` last reported one of `kinds`, as
  `{{session_id, coop_turn_id}, occurred_at}`.
  """
  def last_heard(remote_turns, kinds) do
    from(event in Work.ActivityEvent,
      where: event.coop_turn_id in ^remote_turns and event.kind in ^kinds,
      group_by: [event.session_id, event.coop_turn_id],
      select: {{event.session_id, event.coop_turn_id}, max(event.occurred_at)}
    )
  end
end
