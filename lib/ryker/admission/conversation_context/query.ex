defmodule Ryker.Admission.ConversationContext.Query do
  @moduledoc """
  What came before one message in the same place, for the backdrop routing
  decides it against (`Ryker.Admission.ConversationContext`): the messages
  Ryker kept, and what Ryker itself said there. `kind` is the place rule: a
  thread reply sees its own thread, a channel root sees top-level messages
  only, anything else its whole conversation. Everything is before the
  message's own occurrence and of its execution mode.
  """
  use Ryker, :query
  alias Ryker.Delivery
  alias Ryker.Episodes
  alias Ryker.Ingress
  alias Ryker.Publication
  alias Ryker.Work

  @doc """
  The `limit` latest kept messages before `entry` in its place, newest first.
  The cutoff is the triggering occurrence. Equal timestamps fall back to the
  captured source item so two messages in the same Slack second stay ordered.
  """
  def retained_predecessors(entry, kind, limit) do
    from(other in Ingress.Inbox.Entry.Query.all(),
      where:
        other.destination_transport == ^entry.destination_transport and
          other.destination_conversation_ref == ^entry.destination_conversation_ref and
          other.execution_mode == ^entry.execution_mode and
          other.id != ^entry.id,
      where: other.occurred_at < ^entry.occurred_at
    )
    |> tie_break(entry)
    |> entry_scope(entry, kind)
    |> retained_revisions(kind)
    |> where([ingress_inbox_entries: other], is_nil(other.operational_pruned_at))
    |> order_by([ingress_inbox_entries: other],
      desc: other.occurred_at,
      desc: other.source_item_ref
    )
    |> limit(^limit)
  end

  # Two Slack messages can share a second. The captured item orders them, but
  # only when this source has one: a webhook occurrence has no item reference.
  defp tie_break(queryable, %Ingress.Inbox.Entry{source_item_ref: nil}), do: queryable

  defp tie_break(queryable, %Ingress.Inbox.Entry{} = entry) do
    from(other in queryable,
      or_where:
        other.destination_transport == ^entry.destination_transport and
          other.destination_conversation_ref == ^entry.destination_conversation_ref and
          other.execution_mode == ^entry.execution_mode and
          other.id != ^entry.id and
          other.occurred_at == ^entry.occurred_at and
          other.source_item_ref < ^entry.source_item_ref
    )
  end

  defp entry_scope(queryable, entry, :thread_reply) do
    from(other in queryable, where: other.destination_thread_ref == ^entry.destination_thread_ref)
  end

  # A Slack root binds its own timestamp as its thread, so top-level messages
  # are exactly the entries whose captured item is their own thread.
  defp entry_scope(queryable, _entry, :channel_root),
    do: from(other in queryable, where: other.destination_thread_ref == other.source_item_ref)

  defp entry_scope(queryable, _entry, :conversation), do: queryable

  defp retained_revisions(queryable, :conversation), do: queryable

  defp retained_revisions(queryable, _slack_scope) do
    latest =
      queryable
      |> without_file_expiry()
      |> distinct([ingress_inbox_entries: other], other.native_input_id)
      |> order_by([ingress_inbox_entries: other],
        desc: other.revision,
        desc: other.inserted_at,
        desc: other.id
      )

    # Filter after choosing the revision so a deleted message, or a newer
    # revision whose body has expired, cannot reveal an older version.
    from(other in subquery(latest),
      as: :ingress_inbox_entries,
      where: other.event_kind != :delete
    )
  end

  # Ingress ignores these metadata updates now. Apply the same rule when the
  # update was already recorded, based on its saved Slack envelope rather
  # than the download result (a real edit can also contain unavailable files).
  defp without_file_expiry(queryable) do
    where(
      queryable,
      [ingress_inbox_entries: o],
      o.event_kind != :edit or
        fragment(
          """
          NOT EXISTS (
            SELECT 1 FROM (SELECT ?::jsonb AS event) AS slack
            WHERE event @> '{"type":"message","subtype":"message_changed",
                "message":{"files":[{"mode":"tombstone"}]}}'::jsonb
              AND (event #>> '{message,edited,ts}' IS NULL OR
                event #>> '{message,edited,ts}' IS DISTINCT FROM
                  coalesce(event->>'event_ts', event->>'ts', event #>> '{message,edited,ts}'))
          )
          """,
          o.source_envelope
        )
    )
  end

  @doc "Provider items that already had a local revision at the capture cutoff."
  def recorded_refs(entry, refs) do
    from(other in Ingress.Inbox.Entry.Query.all(),
      where:
        other.destination_transport == ^entry.destination_transport and
          other.destination_conversation_ref == ^entry.destination_conversation_ref and
          other.execution_mode == ^entry.execution_mode and
          other.source_item_ref in ^refs and other.occurred_at <= ^entry.occurred_at,
      distinct: true,
      select: other.source_item_ref
    )
  end

  @doc "The latest revision of thread root `root_ref`, including a deletion or pruned body."
  def retained_root(entry, root_ref) do
    from(other in Ingress.Inbox.Entry.Query.all(),
      where:
        other.destination_transport == ^entry.destination_transport and
          other.destination_conversation_ref == ^entry.destination_conversation_ref and
          other.execution_mode == ^entry.execution_mode and
          other.source_item_ref == ^root_ref and other.occurred_at <= ^entry.occurred_at,
      order_by: [desc: other.revision, desc: other.inserted_at, desc: other.id],
      limit: 1
    )
    |> without_file_expiry()
  end

  @doc """
  The `limit` latest Work replies delivered in `entry`'s place before it,
  each with its time, document, receipt and the episode it answered.
  """
  def delivered_replies(entry, kind, limit) do
    from(turn in Work.Turn.Query.all(),
      join: episode in Episodes.Episode,
      on: episode.id == turn.episode_id,
      where:
        not is_nil(turn.delivered_at) and turn.delivered_at < ^entry.occurred_at and
          is_nil(turn.operational_pruned_at) and
          episode.execution_mode == ^entry.execution_mode and
          fragment("(?::jsonb ->> 'transport')", turn.external_receipt) ==
            ^entry.destination_transport and
          fragment("(?::jsonb ->> 'conversation_ref')", turn.external_receipt) ==
            ^entry.destination_conversation_ref
    )
    |> reply_scope(entry, kind)
    |> order_by([episode_work_turns: turn], desc: turn.delivered_at)
    |> limit(^limit)
    |> select([episode_work_turns: turn], %{
      at: turn.delivered_at,
      document: turn.delivery_document,
      receipt: turn.external_receipt,
      request: %{"episode_id" => turn.episode_id}
    })
  end

  defp reply_scope(queryable, entry, :thread_reply) do
    from(turn in queryable,
      where:
        fragment(
          "coalesce(?::jsonb ->> 'thread_ref', ?::jsonb ->> 'message_ref')",
          turn.external_receipt,
          turn.external_receipt
        ) == ^entry.destination_thread_ref
    )
  end

  defp reply_scope(queryable, _entry, :channel_root) do
    from(turn in queryable,
      where:
        fragment(
          "coalesce(?::jsonb ->> 'thread_ref', ?::jsonb ->> 'message_ref') = ?::jsonb ->> 'message_ref'",
          turn.external_receipt,
          turn.external_receipt,
          turn.external_receipt
        )
    )
  end

  defp reply_scope(queryable, _entry, :conversation), do: queryable

  @doc "The `limit` latest messages Work posted in `entry`'s place before it, as updates."
  def delivered_posts(entry, kind, limit) do
    from(action in Delivery.PlatformAction.Query.all(),
      join: episode in Episodes.Episode,
      on: episode.id == action.episode_id,
      where:
        action.kind == :message and action.status == :delivered and
          action.delivered_at < ^entry.occurred_at and
          episode.execution_mode == ^entry.execution_mode and
          action.transport == ^entry.destination_transport and
          action.conversation_ref == ^entry.destination_conversation_ref
    )
    |> post_scope(entry, kind)
    |> order_by([platform_actions: action], desc: action.delivered_at)
    |> limit(^limit)
    |> select([platform_actions: action], %{
      at: action.delivered_at,
      document: action.document,
      receipt: action.external_receipt,
      thread_ref: action.thread_ref
    })
  end

  @doc """
  The `limit` latest quick replies routing delivered in `entry`'s place
  before it, each with the message it answered.
  """
  def delivered_quick_replies(entry, kind, limit) do
    from(response in Delivery.RoutingResponse.Query.all(),
      join: input in Ingress.Inbox.Entry,
      on: input.id == response.input_id,
      where:
        response.kind == :message and response.status == :delivered and
          response.delivered_at < ^entry.occurred_at and
          input.execution_mode == ^entry.execution_mode and
          response.transport == ^entry.destination_transport and
          response.conversation_ref == ^entry.destination_conversation_ref
    )
    |> post_scope(entry, kind)
    |> order_by([delivery_routing_responses: response], desc: response.delivered_at)
    |> limit(^limit)
    |> select([delivery_routing_responses: response], %{
      at: response.delivered_at,
      document: response.document,
      receipt: response.external_receipt,
      request: %{"input_id" => response.input_id},
      thread_ref: response.thread_ref
    })
  end

  @doc "Publication updates Ryker had recorded in the same place before this input."
  def publication_updates(entry, kind, limit) do
    from(event in Publication.LifecycleEvent.Query.all(),
      join: publication in Publication.Publication,
      as: :episode_publications,
      on: publication.id == event.publication_id,
      join: episode in Episodes.Episode,
      on: episode.id == event.episode_id,
      where:
        publication.destination_transport == ^entry.destination_transport and
          publication.destination_conversation_ref == ^entry.destination_conversation_ref and
          episode.execution_mode == ^entry.execution_mode and
          event.inserted_at < ^entry.occurred_at and event.occurred_at < ^entry.occurred_at,
      order_by: [desc: event.inserted_at, desc: event.ref],
      limit: ^limit,
      select: %{at: event.inserted_at, ref: event.ref, summary: event.summary}
    )
    |> publication_scope(entry, kind)
  end

  defp publication_scope(queryable, entry, :thread_reply) do
    where(
      queryable,
      [episode_publications: p],
      p.destination_thread_ref == ^entry.destination_thread_ref
    )
  end

  defp publication_scope(queryable, _entry, :channel_root) do
    where(queryable, [episode_publications: p], is_nil(p.destination_thread_ref))
  end

  defp publication_scope(queryable, _entry, :conversation), do: queryable

  @doc "Recent reaction receipts on the captured messages, before the triggering input."
  def delivered_routing_reactions(entry, message_refs, limit) do
    from(response in Delivery.RoutingResponse.Query.all(),
      join: input in Ingress.Inbox.Entry,
      as: :ingress_inbox_entries,
      on: input.id == response.input_id,
      where:
        response.kind == :reaction and response.status == :delivered and
          response.delivered_at < ^entry.occurred_at and
          input.execution_mode == ^entry.execution_mode and
          response.transport == ^entry.destination_transport and
          response.conversation_ref == ^entry.destination_conversation_ref and
          response.source_item_ref in ^message_refs,
      order_by: [desc: response.delivered_at, desc: response.id],
      limit: ^limit,
      select: %{
        at: response.delivered_at,
        id: response.id,
        document: response.document,
        message_ref: response.source_item_ref
      }
    )
  end

  def delivered_work_reactions(entry, message_refs, limit) do
    from(action in Delivery.PlatformAction.Query.all(),
      join: episode in Episodes.Episode,
      as: :episodes,
      on: episode.id == action.episode_id,
      where:
        action.kind == :reaction and action.status == :delivered and
          action.delivered_at < ^entry.occurred_at and
          episode.execution_mode == ^entry.execution_mode and
          action.transport == ^entry.destination_transport and
          action.conversation_ref == ^entry.destination_conversation_ref and
          action.source_item_ref in ^message_refs,
      order_by: [desc: action.delivered_at, desc: action.id],
      limit: ^limit,
      select: %{
        at: action.delivered_at,
        id: action.id,
        document: action.document,
        message_ref: action.source_item_ref
      }
    )
  end

  @doc "Known routing questions among captured messages; only their existence is reused as context."
  def clarification_message_refs(entry, refs) do
    Delivery.RoutingQuestionReceipt.Query.captured_refs(entry, refs)
  end

  defp post_scope(queryable, entry, :thread_reply) do
    from(post in queryable,
      where:
        coalesce(post.thread_ref, fragment("(?::jsonb ->> 'message_ref')", post.external_receipt)) ==
          ^entry.destination_thread_ref
    )
  end

  defp post_scope(queryable, _entry, :channel_root) do
    from(post in queryable,
      where:
        is_nil(post.thread_ref) or
          post.thread_ref == fragment("(?::jsonb ->> 'message_ref')", post.external_receipt)
    )
  end

  defp post_scope(queryable, _entry, :conversation), do: queryable
end
