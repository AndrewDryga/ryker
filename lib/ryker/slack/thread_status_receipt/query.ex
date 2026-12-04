defmodule Ryker.Slack.ThreadStatusReceipt.Query do
  @moduledoc "What Slack answered to thread status writes, for every read of `slack_thread_status_receipts`."
  use Ryker, :query
  alias Ryker.Slack.ThreadStatusReceipt

  def all, do: from(receipts in ThreadStatusReceipt, as: :slack_thread_status_receipts)

  def by_thread(queryable \\ all(), workspace_ref, channel_ref, thread_ref) do
    where(
      queryable,
      [slack_thread_status_receipts: r],
      r.workspace_ref == ^workspace_ref and r.channel_ref == ^channel_ref and
        r.thread_ref == ^thread_ref
    )
  end

  @doc """
  Receipts of the writes made for `episode_id` or for one of its messages,
  `input_ids`. The ids come as a list: a subquery under the `OR` read every
  thread's receipts to find one episode's (2026-11-03).
  """
  def by_episode_id(episode_id, input_ids) do
    episode =
      where(
        all(),
        [slack_thread_status_receipts: r],
        r.origin_kind == "episode" and r.origin_id == ^episode_id
      )

    inputs =
      where(
        all(),
        [slack_thread_status_receipts: r],
        r.origin_kind == "input" and r.origin_id in ^input_ids
      )

    # The two origin kinds are disjoint. Filter by each indexed key before
    # applying the common sort and limit, which otherwise scan unrelated receipts.
    from(r in subquery(union_all(episode, ^inputs)), as: :slack_thread_status_receipts)
  end

  def latest_acknowledged_at_or_before(queryable, at) do
    from(r in queryable,
      where: not is_nil(r.acknowledged_at) and r.acknowledged_at <= ^at,
      order_by: [desc: r.acknowledged_at, desc: r.id],
      limit: 1
    )
  end

  def at_click_with_unsettled_response(queryable, at) do
    from(r in queryable,
      where: r.sent_at <= ^at and r.acknowledged_at > ^at,
      order_by: [desc: r.sent_at, desc: r.id],
      limit: 2
    )
  end

  def by_lease_ref(queryable, lease_ref),
    do: where(queryable, [slack_thread_status_receipts: r], r.lease_ref == ^lease_ref)

  def ordered_by_oldest(queryable),
    do: order_by(queryable, [slack_thread_status_receipts: r], asc: r.inserted_at, asc: r.id)

  def ordered_by_recent(queryable),
    do: order_by(queryable, [slack_thread_status_receipts: r], desc: r.inserted_at, desc: r.id)

  def limit_to(queryable, count), do: limit(queryable, ^count)
end
