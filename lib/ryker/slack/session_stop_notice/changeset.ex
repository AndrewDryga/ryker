defmodule Ryker.Slack.SessionStopNotice.Changeset do
  @moduledoc false
  use Ryker, :changeset
  alias Ryker.Slack.SessionStopNotice

  @fields [:workspace_ref, :channel_ref, :thread_ref, :ref, :actor, :next_attempt_at]

  def insert(attrs) do
    %SessionStopNotice{}
    |> cast(attrs, @fields)
    |> validate_required(@fields)
  end

  def deliver(notice, now), do: change(notice, delivered_at: now)
  def defer(notice, next_attempt_at), do: change(notice, next_attempt_at: next_attempt_at)
end
