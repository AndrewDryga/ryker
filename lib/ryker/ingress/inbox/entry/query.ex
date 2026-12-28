defmodule Ryker.Ingress.Inbox.Entry.Query do
  @moduledoc "Recorded messages and events, for every read of `ingress_inbox_entries`."
  use Ryker, :query
  alias Ryker.Ingress.Inbox.Entry
  alias Ryker.Ingress.InputCustodyTransition

  def all, do: from(entries in Entry, as: :ingress_inbox_entries)

  def by_id(queryable \\ all(), id), do: where(queryable, [ingress_inbox_entries: e], e.id == ^id)

  @doc "The inbox source an admitted kernel event names, with its exact revision."
  def by_work_source(queryable, source) do
    where(
      queryable,
      [ingress_inbox_entries: e],
      e.source_kind == ^source["source"]["kind"] and
        e.source_ref == ^source["source"]["ref"] and e.event_ref == ^source["event_ref"] and
        e.native_input_id == ^source["native_input_id"] and e.revision == ^source["revision"]
    )
  end

  def by_ids(queryable \\ all(), ids),
    do: where(queryable, [ingress_inbox_entries: e], e.id in ^ids)

  def by_conversation(queryable \\ all(), conversation_ref) do
    where(
      queryable,
      [ingress_inbox_entries: e],
      e.destination_conversation_ref == ^conversation_ref
    )
  end

  @doc """
  The messages of `entry`'s conversation before `before`, other than
  `excluded_ids`, the newest first: the thread a learning pass may read.
  """
  def earlier_in_conversation(entry, excluded_ids, before) do
    from(e in all(),
      where:
        e.destination_transport == ^entry.destination_transport and
          e.destination_conversation_ref == ^entry.destination_conversation_ref and
          e.id not in ^excluded_ids and e.occurred_at < ^before,
      order_by: [desc: e.occurred_at, desc: e.id]
    )
  end

  @doc "Each account's last observed GitHub login, independent of the request being viewed."
  def github_actor_logins(refs) do
    from(e in all(),
      where: e.source_kind == "github" and e.actor_ref in ^refs,
      where: not is_nil(e.github_actor_login),
      distinct: e.actor_ref,
      order_by: [desc: e.occurred_at, desc: e.id],
      select: {e.actor_ref, e.github_actor_login}
    )
  end

  @doc "The episode handling this GitHub pull request when the source event occurred."
  def github_thread_episode(input) do
    from(e in all(),
      where:
        e.source_kind == "github" and e.source_ref == ^input.source.ref and
          e.execution_mode == :live,
      where:
        e.destination_conversation_ref == ^input.destination.conversation_ref and
          e.destination_thread_ref == ^input.destination.thread_ref and not is_nil(e.episode_id) and
          e.occurred_at <= ^input.occurred_at,
      order_by: [desc: e.occurred_at, desc: e.inserted_at, desc: e.id],
      select: e.episode_id,
      limit: 1
    )
  end

  @doc "Human Slack revisions received in the same thread and execution mode since the opening input."
  def thread_updates(%Entry{} = opening, count) do
    thread =
      all()
      |> by_conversation(opening.destination_conversation_ref)
      |> by_thread_ref(opening.destination_thread_ref)

    from(e in thread,
      where: [source_kind: "slack", destination_transport: "slack", actor_kind: :user],
      where: [source_ref: ^opening.source_ref, execution_mode: ^opening.execution_mode],
      where: e.event_kind in [:message, :edit, :delete] and e.status != :superseded,
      where: is_nil(e.operational_pruned_at),
      where: e.inserted_at >= ^opening.inserted_at and e.id != ^opening.id,
      order_by: [desc: e.inserted_at, desc: e.id],
      limit: ^count
    )
  end

  @doc "The newest human thread revision outside the sources already shown to the router."
  def unseen_routing_update(opening) do
    covered = Enum.map((opening.admission_context || %{})["batch_inputs"] || [], & &1["id"])

    opening
    |> thread_updates(1)
    |> where([ingress_inbox_entries: e], e.id not in ^covered)
    |> select([ingress_inbox_entries: e], e.id)
  end

  @doc "The most recently received message in the exact Slack routing lane."
  def last_for_routing_batch(input, mode, inline_dm?) do
    from(e in all(),
      where: [
        destination_conversation_ref: ^input.destination.conversation_ref,
        destination_transport: "slack",
        source_kind: "slack",
        source_ref: ^input.source.ref,
        execution_mode: ^mode
      ],
      order_by: [desc: e.inserted_at, desc: e.id],
      limit: 1,
      select: e.routing_batch_ref
    )
    |> routing_batch_place(input, inline_dm?)
  end

  defp routing_batch_place(query, _input, true) do
    where(query, [ingress_inbox_entries: e], e.destination_thread_ref == e.source_item_ref)
  end

  defp routing_batch_place(query, input, false),
    do: by_thread_ref(query, input.destination.thread_ref)

  def by_routing_batch(ref), do: from(e in all(), where: e.routing_batch_ref == ^ref)

  @doc "Unrouted parts explicitly grouped into an admitted request's first answer."
  def pending_selected_parts(episode_id), do: by_episode_id(pending_selected_parts(), episode_id)

  def pending_selected_parts do
    from(head in all(),
      join: part in Entry,
      as: :batch_parts,
      on: part.routing_batch_ref == head.id and part.id != head.id,
      where:
        head.status == :decided and part.status == :pending and
          fragment(
            "jsonb_exists(?::jsonb -> 'same_request_inputs', ?::text)",
            head.decision_document,
            part.id
          )
    )
  end

  @doc "The messages that opened the threads `thread_refs` names."
  def thread_openings(queryable, thread_refs),
    do: where(queryable, [ingress_inbox_entries: e], e.source_item_ref in ^thread_refs)

  @doc "Replies in the threads `thread_refs` names, not their openings."
  def thread_replies(queryable, thread_refs) do
    where(
      queryable,
      [ingress_inbox_entries: e],
      e.destination_thread_ref in ^thread_refs and
        (is_nil(e.source_item_ref) or e.source_item_ref not in ^thread_refs)
    )
  end

  @doc """
  The messages each `{conversation, message}` names: by its platform item,
  or by its native id when it has none.
  """
  def by_messages(messages) do
    matching =
      Enum.reduce(messages, dynamic(false), fn {conversation, message}, matching ->
        dynamic(
          [ingress_inbox_entries: e],
          ^matching or
            (e.destination_conversation_ref == ^conversation and
               (e.source_item_ref == ^message or
                  (is_nil(e.source_item_ref) and e.native_input_id == ^message)))
        )
      end)

    where(all(), ^matching)
  end

  def ordered_by_occurred_at_desc(queryable),
    do: order_by(queryable, [ingress_inbox_entries: e], desc: e.occurred_at, desc: e.id)

  def having_admission_context(queryable),
    do: where(queryable, [ingress_inbox_entries: e], not is_nil(e.admission_context))

  def having_decision_document(queryable),
    do: where(queryable, [ingress_inbox_entries: e], not is_nil(e.decision_document))

  def select_admission_contexts(queryable),
    do: select(queryable, [ingress_inbox_entries: e], e.admission_context)

  @doc "Each routing decision as `{source_kind, source_ref, event_ref, decision_document}`."
  def select_decisions(queryable) do
    select(
      queryable,
      [ingress_inbox_entries: e],
      {e.source_kind, e.source_ref, e.event_ref, e.decision_document}
    )
  end

  def ordered_by_occurred_at(queryable),
    do: order_by(queryable, [ingress_inbox_entries: e], asc: e.occurred_at, asc: e.id)

  def ordered_by_id(queryable), do: order_by(queryable, [ingress_inbox_entries: e], asc: e.id)

  # Keep the conversation predecessor fence in claimable_at/1. The credit
  # only orders different conversations and eventually expires against age.
  def ordered_for_admission(queryable) do
    from(e in queryable,
      order_by: [
        asc:
          fragment(
            """
            ? - CASE
              WHEN ? = 'live' AND ? = 'user'
              THEN interval '15 minutes'
              ELSE interval '0'
            END
            """,
            e.inserted_at,
            e.execution_mode,
            e.actor_kind
          ),
        asc: e.id
      ]
    )
  end

  def ordered_by_oldest(queryable),
    do: order_by(queryable, [ingress_inbox_entries: e], asc: e.inserted_at, asc: e.id)

  def by_dedupe_key(queryable \\ all(), dedupe_key),
    do: where(queryable, [ingress_inbox_entries: e], e.dedupe_key == ^dedupe_key)

  def blocked(queryable \\ all()),
    do: where(queryable, [ingress_inbox_entries: e], e.status == :blocked)

  @doc "A host review that stopped during admission, before any episode or model attempt."
  def blocked_github_review(queryable \\ all(), after_id) do
    query =
      from(e in blocked(queryable),
        where: e.execution_mode == :live and e.source_kind == "github",
        where: e.destination_transport == "github" and e.actor_kind == :user,
        where: e.event_kind == :event and e.last_error_code == "admission_rejected",
        where: is_nil(e.episode_id) and is_nil(e.lease_ref) and is_nil(e.routing_batch_ref),
        where: is_nil(e.github_withdrawn_at) and is_nil(e.operational_pruned_at),
        where:
          not exists(
            from(a in Ryker.Admission.Attempt,
              where: a.input_id == parent_as(:ingress_inbox_entries).id
            )
          ),
        order_by: [asc: e.id],
        limit: 1
      )

    if after_id, do: where(query, [ingress_inbox_entries: e], e.id > ^after_id), else: query
  end

  @doc "Only the last stop decides who can retry. A worker gets one automatic recovery."
  def recoverable_after_worker_failure(queryable, failure_ref, recovery_ref) do
    transitions =
      from(t in InputCustodyTransition.Query.all(),
        where: t.input_id == parent_as(:ingress_inbox_entries).id
      )

    last_stop =
      from(t in transitions,
        where: t.kind == :blocked,
        order_by: [desc: t.sequence],
        limit: 1,
        select: t.owner_ref
      )

    recovered = from(t in transitions, where: t.kind == :rearmed and t.owner_ref == ^recovery_ref)

    where(queryable, subquery(last_stop) == ^failure_ref and not exists(subquery(recovered)))
  end

  def inserted_since(queryable, %DateTime{} = since),
    do: where(queryable, [ingress_inbox_entries: e], e.inserted_at >= ^since)

  def ordered_by_recently_updated(queryable),
    do: order_by(queryable, [ingress_inbox_entries: e], desc: e.updated_at, desc: e.id)

  defp pending(queryable \\ all()),
    do: where(queryable, [ingress_inbox_entries: e], e.status == :pending)

  @doc """
  The pending input that keeps `entry` out of the claimable set at `now`: an
  earlier pending input of its transport, conversation and execution mode,
  or one whose routing lease is still live.
  """
  def queue_predecessor(entry, now) do
    from(other in pending_predecessors(now),
      where: other.id != ^entry.id,
      where:
        other.destination_transport == ^entry.destination_transport and
          other.destination_conversation_ref == ^entry.destination_conversation_ref and
          other.execution_mode == ^entry.execution_mode,
      where:
        other.inserted_at < ^entry.inserted_at or
          (other.inserted_at == ^entry.inserted_at and other.id < ^entry.id) or
          (not is_nil(other.lease_ref) and other.lease_expires_at > ^now),
      order_by: [asc: other.inserted_at, asc: other.id],
      limit: 1
    )
  end

  @doc "Voice messages still waiting for their transcript."
  def awaiting_transcript(queryable \\ all()) do
    queryable
    |> pending()
    |> where([ingress_inbox_entries: e], not is_nil(e.awaiting_transcript_until))
  end

  @doc """
  The inputs routing may claim at `now`. Admission's candidates cover the
  whole destination conversation, so that boundary is serialized, not the
  whole inbox: a backoff must not let a later message overtake its missing
  context, nor a voice message's transcript.
  """
  def claimable_at(now) do
    from(e in pending(),
      where: is_nil(e.next_attempt_at) or e.next_attempt_at <= ^now,
      where: is_nil(e.lease_ref) or e.lease_expires_at <= ^now,
      where: is_nil(e.awaiting_transcript_until) or e.awaiting_transcript_until <= ^now,
      where: not exists(subquery(conversation_predecessor(now)))
    )
  end

  # An earlier pending input of the claimed one's lane, or one whose routing
  # lease is still live at `now`.
  defp conversation_predecessor(now) do
    from(other in pending_predecessors(now),
      where: other.id != parent_as(:ingress_inbox_entries).id,
      where:
        other.destination_transport == parent_as(:ingress_inbox_entries).destination_transport and
          other.destination_conversation_ref ==
            parent_as(:ingress_inbox_entries).destination_conversation_ref and
          other.execution_mode == parent_as(:ingress_inbox_entries).execution_mode,
      where:
        other.inserted_at < parent_as(:ingress_inbox_entries).inserted_at or
          (other.inserted_at == parent_as(:ingress_inbox_entries).inserted_at and
             other.id < parent_as(:ingress_inbox_entries).id) or
          (not is_nil(other.lease_ref) and other.lease_expires_at > ^now),
      select: 1
    )
  end

  defp pending_predecessors(now) do
    # Only a future, unleased receipt wait releases its channel. A due answer
    # is a predecessor even before its next claim commits; otherwise a second
    # claimer could SKIP LOCKED past it and route the conversation concurrently.
    where(
      pending(),
      [ingress_inbox_entries: e],
      is_nil(e.last_error_code) or e.last_error_code != "routing_question_delivery_wait" or
        is_nil(e.next_attempt_at) or e.next_attempt_at <= ^now or
        (not is_nil(e.lease_ref) and e.lease_expires_at > ^now)
    )
  end

  @doc "The next retry, lease expiry and transcript wait end after `since` among pending inputs."
  def select_next_due_after(since) do
    select(pending(), [ingress_inbox_entries: e], [
      filter(min(e.next_attempt_at), e.next_attempt_at > ^since),
      filter(min(e.lease_expires_at), not is_nil(e.lease_ref) and e.lease_expires_at > ^since),
      filter(min(e.awaiting_transcript_until), e.awaiting_transcript_until > ^since)
    ])
  end

  @doc "The recorded revision of `input`'s source item: same revision and event."
  def same_revision(input) do
    from(e in all(),
      where:
        e.source_kind == ^input.source.kind and e.source_ref == ^input.source.ref and
          e.native_input_id == ^input.native_input_id and e.revision == ^input.revision and
          e.event_kind == ^input.event_kind,
      order_by: [asc: e.inserted_at],
      limit: 1
    )
  end

  @doc "The revisions recorded of `input`'s source item."
  def revisions_of(input) do
    where(
      all(),
      [ingress_inbox_entries: e],
      e.source_kind == ^input.source.kind and e.source_ref == ^input.source.ref and
        e.native_input_id == ^input.native_input_id
    )
  end

  def revision_between(queryable, low, high) do
    where(
      queryable,
      [ingress_inbox_entries: e],
      e.revision >= ^low and e.revision <= ^high
    )
  end

  def select_latest_revision(queryable),
    do: select(queryable, [ingress_inbox_entries: e], max(e.revision))

  def select_broadcast_fields(queryable) do
    select(
      queryable,
      [ingress_inbox_entries: e],
      struct(e, [:id, :episode_id, :destination_transport, :destination_conversation_ref])
    )
  end

  def by_source_event(queryable \\ all(), source_kind, event_ref) do
    where(
      queryable,
      [ingress_inbox_entries: e],
      e.source_kind == ^source_kind and e.event_ref == ^event_ref
    )
  end

  def ordered_by_recent(queryable),
    do: order_by(queryable, [ingress_inbox_entries: e], desc: e.inserted_at, desc: e.id)

  @doc "The latest said first: by occurrence, then revision, then arrival."
  def ordered_by_occurred_at_and_revision_desc(queryable) do
    order_by(queryable, [ingress_inbox_entries: e],
      desc: e.occurred_at,
      desc: e.revision,
      desc: e.inserted_at
    )
  end

  def by_episode_id(queryable \\ all(), episode_id),
    do: where(queryable, [ingress_inbox_entries: e], e.episode_id == ^episode_id)

  def by_episode_ids(queryable \\ all(), episode_ids),
    do: where(queryable, [ingress_inbox_entries: e], e.episode_id in ^episode_ids)

  @doc "The deletions of the source items `native_input_ids` names."
  def deletions_of_items(native_input_ids) do
    where(
      all(),
      [ingress_inbox_entries: e],
      e.event_kind == :delete and e.native_input_id in ^native_input_ids
    )
  end

  @doc "Each entry's source item, as `{source_kind, source_ref, native_input_id}`."
  def select_source_items(queryable) do
    select(
      queryable,
      [ingress_inbox_entries: e],
      {e.source_kind, e.source_ref, e.native_input_id}
    )
  end

  @doc "Earlier revisions of the message `entry` revises, oldest first, each with what a revision changes."
  def earlier_revisions_of(entry) do
    all()
    |> where(
      [ingress_inbox_entries: e],
      e.source_kind == ^entry.source_kind and e.source_ref == ^entry.source_ref and
        e.native_input_id == ^entry.native_input_id and
        e.execution_mode == ^entry.execution_mode and
        e.revision < ^entry.revision and e.id != ^entry.id
    )
    |> order_by([ingress_inbox_entries: e], asc: e.revision, asc: e.inserted_at, asc: e.id)
    |> select(
      [ingress_inbox_entries: e],
      struct(e, [:id, :actor_ref, :episode_id, :occurred_at, :revision, :event_kind])
    )
  end

  @doc """
  What the author of `entry` said earlier in its conversation, from `since`
  until `entry`, newest first and at most `limit`: messages and edits not
  pruned, each with what asking again compares.
  """
  def earlier_questions(entry, since, limit) do
    all()
    |> where(
      [ingress_inbox_entries: e],
      e.source_kind == ^entry.source_kind and e.source_ref == ^entry.source_ref and
        e.occurred_at >= ^since and e.occurred_at < ^entry.occurred_at
    )
    |> where(
      [ingress_inbox_entries: e],
      e.actor_kind == :user and e.actor_ref == ^entry.actor_ref
    )
    |> where(
      [ingress_inbox_entries: e],
      e.destination_transport == ^entry.destination_transport and
        e.destination_conversation_ref == ^entry.destination_conversation_ref and
        e.execution_mode == ^entry.execution_mode
    )
    |> where([ingress_inbox_entries: e], e.event_kind in [:message, :edit] and e.id != ^entry.id)
    |> where([ingress_inbox_entries: e], is_nil(e.operational_pruned_at))
    |> order_by([ingress_inbox_entries: e], desc: e.occurred_at, desc: e.id)
    |> limit(^limit)
    |> select(
      [ingress_inbox_entries: e],
      struct(e, [:id, :content, :episode_id, :occurred_at, :destination_thread_ref])
    )
  end

  @doc "Later revisions of the message `entry` revises."
  def later_revisions_of(entry) do
    where(
      all(),
      [ingress_inbox_entries: e],
      e.source_kind == ^entry.source_kind and e.source_ref == ^entry.source_ref and
        e.native_input_id == ^entry.native_input_id and e.revision > ^entry.revision
    )
  end

  @doc """
  The immediately preceding revision in the same execution mode.
  """
  def preceding_revision(entry) do
    from([ingress_inbox_entries: e] in all(),
      where:
        e.source_kind == ^entry.source_kind and e.source_ref == ^entry.source_ref and
          e.native_input_id == ^entry.native_input_id and e.revision < ^entry.revision and
          e.execution_mode == ^entry.execution_mode,
      order_by: [desc: e.revision],
      limit: 1
    )
  end

  @doc "The newest later revision of `entry`'s message recorded in its execution mode, if any."
  def newest_later_revision(entry) do
    entry
    |> later_revisions_of()
    |> where([ingress_inbox_entries: e], e.execution_mode == ^entry.execution_mode)
    |> select_latest_revision()
  end

  @doc "A GitHub item Ryker already engaged with, by its repository and the item it is."
  def github_requests_revised_by(input) do
    input.source.ref
    |> engaged_github_item(input.source_item_ref)
    |> where(
      [ingress_inbox_entries: e],
      e.execution_mode == :live and is_nil(e.github_withdrawn_at) and
        e.occurred_at <= ^input.occurred_at and
        e.destination_conversation_ref == ^input.destination.conversation_ref
    )
  end

  def withdrawn_github_requests(query, refs) do
    where(
      query,
      [ingress_inbox_entries: e],
      e.event_ref in ^refs and not is_nil(e.github_withdrawn_at)
    )
  end

  def engaged_github_item(source_ref, source_item_ref) do
    where(
      all(),
      [ingress_inbox_entries: e],
      e.source_kind == "github" and e.source_ref == ^source_ref and
        e.source_item_ref == ^source_item_ref and not is_nil(e.engagement_receipt)
    )
  end

  @doc "Decided and still keeping its bodies."
  def decided_with_bodies(queryable) do
    where(
      queryable,
      [ingress_inbox_entries: e],
      e.status == :decided and is_nil(e.operational_pruned_at)
    )
  end

  @doc """
  The deletions of any of `messages`, each `{conversation_ref, message_ref}`:
  a message is named by its source item, or by its native id without one.
  """
  def deletions_of(messages) do
    {conversation_refs, message_refs} = Enum.unzip(messages)

    where(
      all(),
      [ingress_inbox_entries: e],
      e.event_kind == :delete and
        fragment(
          "(?, COALESCE(?, ?)) IN (SELECT * FROM unnest(?::text[], ?::text[]))",
          e.destination_conversation_ref,
          e.source_item_ref,
          e.native_input_id,
          ^conversation_refs,
          ^message_refs
        )
    )
  end

  @doc """
  Every revision of each message in `conversation_refs` named by `message_refs`
  that someone edited, with the words of each revision.

  The edited messages are named once each before their revisions are read.
  Joined edit by edit, a message with 450 edits read its 451 revisions 450
  times over: the read ran past 15 seconds inside the Slack gateway and
  crashed it about 250 times in 95 minutes (the tenant install, 2026-12-09).
  """
  def edit_histories(conversation_refs, message_refs) do
    edited =
      from(edit in Entry,
        where:
          edit.event_kind == :edit and edit.destination_conversation_ref in ^conversation_refs and
            fragment("COALESCE(?, ?)", edit.source_item_ref, edit.native_input_id) in ^message_refs,
        distinct: true,
        select: %{
          source_kind: edit.source_kind,
          source_ref: edit.source_ref,
          native_input_id: edit.native_input_id,
          conversation_ref: edit.destination_conversation_ref,
          message_ref: fragment("COALESCE(?, ?)", edit.source_item_ref, edit.native_input_id)
        }
      )

    from(revision in Entry,
      join: message in subquery(edited),
      as: :message,
      on:
        revision.source_kind == message.source_kind and
          revision.source_ref == message.source_ref and
          revision.native_input_id == message.native_input_id,
      distinct: revision.id,
      select: %{
        id: revision.id,
        message: {message.conversation_ref, message.message_ref},
        revision: revision.revision,
        inserted_at: revision.inserted_at,
        event_kind: revision.event_kind,
        actor_kind: revision.actor_kind,
        text: fragment("(?::jsonb)->>'text'", revision.content)
      }
    )
  end

  def by_saved_environment(queryable \\ all(), environment_ref) do
    where(
      queryable,
      [ingress_inbox_entries: e],
      fragment("?::jsonb->>'environment_ref'", e.work_profile) == ^environment_ref
    )
  end

  @doc "How many live messages received between `from` and `to` routing decided with each of `actions`."
  def decision_counts_between(queryable \\ all(), from, to, actions) do
    queryable
    |> where(
      [ingress_inbox_entries: e],
      e.execution_mode == :live and e.decision_action in ^actions and e.inserted_at >= ^from and
        e.inserted_at < ^to
    )
    |> group_by([ingress_inbox_entries: e], e.decision_action)
    |> select([ingress_inbox_entries: e], {e.decision_action, count()})
  end

  @doc "The messages admitted to `episode_id` up to `until`, the earliest first."
  def admitted_to(episode_id, until) do
    all()
    |> where(
      [ingress_inbox_entries: e],
      e.episode_id == ^episode_id and e.inserted_at <= ^until
    )
    |> order_by([ingress_inbox_entries: e], asc: e.inserted_at, asc: e.id)
  end

  @doc "Parked answers whose saved routing candidates include the newly delivered question."
  def awaiting_question_receipt(opening) do
    candidate = %{"candidates" => [%{"episode_id" => opening.id}]}

    from(e in others_in_thread(opening),
      where:
        e.status == :pending and is_nil(e.lease_ref) and
          e.last_error_code == "routing_question_delivery_wait" and
          e.source_kind == ^opening.source_kind and e.source_ref == ^opening.source_ref and
          e.actor_ref == ^opening.actor_ref and
          fragment("?::jsonb @> ?", e.admission_context, type(^candidate, :map))
    )
  end

  @doc "The other messages of `entry`'s thread, in its execution mode."
  def others_in_thread(entry) do
    where(
      all(),
      [ingress_inbox_entries: e],
      e.destination_transport == ^entry.destination_transport and
        e.destination_conversation_ref == ^entry.destination_conversation_ref and
        e.destination_thread_ref == ^entry.destination_thread_ref and
        e.execution_mode == ^entry.execution_mode and
        e.native_input_id != ^entry.native_input_id
    )
  end

  def by_thread_ref(queryable, thread_ref),
    do: where(queryable, [ingress_inbox_entries: e], e.destination_thread_ref == ^thread_ref)

  @doc "Live member mentions of this Slack bot in the exact thread before the incoming event."
  def earlier_slack_mentions(input, bot_user_ref) do
    all()
    |> by_conversation(input.destination.conversation_ref)
    |> by_thread_ref(input.destination.thread_ref)
    |> where(
      [ingress_inbox_entries: e],
      e.source_kind == "slack" and e.source_ref == ^input.source.ref and
        e.destination_transport == "slack" and e.actor_kind == :user and
        e.execution_mode == :live and e.slack_audience == :mention and
        e.slack_bot_user_ref == ^bot_user_ref and e.occurred_at < ^input.occurred_at
    )
  end

  @doc "Messages waiting for routing whose routing lease is held at `now`."
  def leased_at(now) do
    where(
      all(),
      [ingress_inbox_entries: e],
      e.status == :pending and not is_nil(e.lease_ref) and e.lease_expires_at > ^now
    )
  end

  def select_ids(queryable), do: select(queryable, [ingress_inbox_entries: e], e.id)

  def select_pruned_at(queryable),
    do: select(queryable, [ingress_inbox_entries: e], e.operational_pruned_at)

  @doc "Each message as `{episode_id, destination_transport, destination_conversation_ref}`."
  def select_episode_destinations(queryable) do
    select(
      queryable,
      [ingress_inbox_entries: e],
      {e.episode_id, e.destination_transport, e.destination_conversation_ref}
    )
  end

  def select_earliest_insert(queryable),
    do: select(queryable, [ingress_inbox_entries: e], min(e.inserted_at))

  def select_destinations(queryable) do
    select(
      queryable,
      [ingress_inbox_entries: e],
      struct(e, [:id, :destination_transport, :destination_conversation_ref])
    )
  end

  # Keeps the message from being deleted until the transaction ends, without
  # blocking anything that only updates it.
  def lock_for_key_share(queryable), do: lock(queryable, "FOR KEY SHARE")

  def lock_for_share(queryable), do: lock(queryable, "FOR SHARE")
  def lock_for_update(queryable), do: lock(queryable, "FOR UPDATE")
  def lock_next_free(queryable), do: lock(queryable, "FOR UPDATE SKIP LOCKED")

  def limit_to(queryable, count), do: limit(queryable, ^count)
end
