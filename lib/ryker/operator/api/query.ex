defmodule Ryker.Operator.API.Query do
  @moduledoc "Bounded pages of durable operator evidence. A page contains only selected fields."
  use Ryker, :query
  alias Ryker.Accounting
  alias Ryker.Admission
  alias Ryker.Delivery
  alias Ryker.Ingress
  alias Ryker.Memories
  alias Ryker.Waits
  alias Ryker.Work

  def page(queryable, page, size) do
    queryable
    |> offset(^(size * (page - 1)))
    |> limit(^(size + 1))
  end

  def recent(queryable, fields, clock) do
    from(r in queryable,
      order_by: [desc: field(r, ^clock), desc: r.id],
      select: map(r, ^fields)
    )
  end

  def execution_usage(episode_id) do
    where(Accounting.Execution.Query.all(), [execution_usage: e], e.episode_id == ^episode_id)
  end

  def waits(id) do
    where(
      Waits.EventSubscription.Query.all(),
      [episode_event_subscriptions: s],
      s.episode_id == ^id
    )
  end

  def attempts(inputs), do: for_inputs(Admission.Attempt.Query.all(), inputs)
  def responses(inputs), do: for_inputs(Delivery.RoutingResponse.Query.all(), inputs)

  defp for_inputs(queryable, inputs) do
    ids = select(inputs, [ingress_inbox_entries: e], e.id)
    from(row in queryable, where: row.input_id in subquery(ids))
  end

  def thread(conversation, thread_ts) do
    Ingress.Inbox.Entry.Query.by_conversation(conversation)
    |> where(
      [ingress_inbox_entries: e],
      e.destination_transport == "slack" and e.execution_mode == :live and
        (e.destination_thread_ref == ^thread_ts or e.source_item_ref == ^thread_ts)
    )
  end

  def admission_sessions(thread) do
    ids = select(thread, [ingress_inbox_entries: e], e.id)

    where(
      Work.Session.Query.all(),
      [episode_work_sessions: s],
      s.admission_input_id in subquery(ids)
    )
  end

  def memories(conversation, thread) do
    from(m in Memories.MemoryEntry,
      as: :operational_memory_entries,
      where: m.source_conversation_ref == ^conversation and m.source_thread_ref == ^thread
    )
  end

  def reviews(memories) do
    matches =
      from(m in memories,
        where:
          fragment("jsonb_exists(?::jsonb, ?)", parent_as(:memory_review_items).entry_refs, m.ref),
        select: 1
      )

    from(r in Memories.MemoryReviewItem, as: :memory_review_items, where: exists(matches))
  end
end
