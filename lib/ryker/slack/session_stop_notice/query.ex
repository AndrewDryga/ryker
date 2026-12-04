defmodule Ryker.Slack.SessionStopNotice.Query do
  @moduledoc false
  use Ryker, :query
  alias Ryker.Slack.SessionStopNotice

  def all, do: from(notices in SessionStopNotice, as: :slack_session_stop_notices)

  defp pending(queryable, workspace_ref) do
    where(
      queryable,
      [slack_session_stop_notices: n],
      n.workspace_ref == ^workspace_ref and is_nil(n.delivered_at)
    )
  end

  def next_due(queryable \\ all(), workspace_ref, now) do
    from([slack_session_stop_notices: n] in pending(queryable, workspace_ref),
      where: n.next_attempt_at <= ^now,
      order_by: [asc: n.next_attempt_at, asc: n.id],
      limit: 1
    )
  end

  def select_next_at(queryable \\ all(), workspace_ref) do
    select(
      pending(queryable, workspace_ref),
      [slack_session_stop_notices: n],
      min(n.next_attempt_at)
    )
  end
end
