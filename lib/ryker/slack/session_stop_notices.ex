defmodule Ryker.Slack.SessionStopNotices do
  @moduledoc """
  The queued-input Stop confirmations. They share the admission transaction,
  and the Slack status worker sends them using an idempotent host-note ref.
  """
  alias Ryker.ConversationRef
  alias Ryker.Delivery
  alias Ryker.Repo
  alias Ryker.Slack.{SessionStopEvent, SessionStopNotice}

  def enqueue(%SessionStopEvent{} = event, ref, actor) do
    Repo.insert!(
      SessionStopNotice.Changeset.insert(%{
        workspace_ref: event.workspace_ref,
        channel_ref: event.channel_ref,
        thread_ref: event.thread_ref,
        ref: ref,
        actor: actor,
        next_attempt_at: Repo.now!()
      }),
      on_conflict: :nothing,
      conflict_target: :ref
    )
  end

  def next_at(workspace_ref),
    do: workspace_ref |> SessionStopNotice.Query.select_next_at() |> Repo.one()

  def deliver_due(workspace_ref, deliver \\ &Delivery.HostNote.deliver/1) do
    now = Repo.now!()

    notice = workspace_ref |> SessionStopNotice.Query.next_due(now) |> Repo.peek()

    case notice do
      %SessionStopNotice{} = notice ->
        settle(notice, deliver.(message(notice)), now)

      nil ->
        :idle
    end
  end

  defp message(notice) do
    %Delivery.HostNote{
      transport: "slack",
      frozen_at: notice.inserted_at,
      conversation_ref: ConversationRef.slack(notice.workspace_ref, notice.channel_ref),
      thread_ref: notice.thread_ref,
      execution_mode: :live,
      message: "Stopped the queued request.",
      ref: notice.ref
    }
  end

  defp settle(notice, {:ok, {:posted, _receipt}}, now) do
    notice |> SessionStopNotice.Changeset.deliver(now) |> Repo.update!()
    :written
  end

  defp settle(notice, _reason, now) do
    notice |> SessionStopNotice.Changeset.defer(DateTime.add(now, 30)) |> Repo.update!()
    :deferred
  end
end
