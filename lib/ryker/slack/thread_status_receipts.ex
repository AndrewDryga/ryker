defmodule Ryker.Slack.ThreadStatusReceipts do
  @moduledoc "Append-only observations of actual Slack status API results, separate from desired state."
  alias Ryker.Ingress
  alias Ryker.InspectionRedactor
  alias Ryker.Repo
  alias Ryker.Slack.{ThreadStatuses, ThreadStatusReceipt}

  def queued_text, do: "⏳ queued"

  def record(status, result, sent_at \\ DateTime.utc_now()) do
    %ThreadStatusReceipt{
      workspace_ref: status.workspace_ref,
      channel_ref: status.channel_ref,
      thread_ref: status.thread_ref,
      generation: status.generation,
      lease_ref: status.lease_ref,
      origin_kind: status.origin_kind,
      origin_id: status.origin_id,
      origin_turn_ref: status.origin_turn_ref,
      phase: Atom.to_string(status.phase),
      text: displayed_text(status),
      sent_at: sent_at,
      acknowledged_at: if(result == :ok, do: DateTime.utc_now()),
      error:
        if(result != :ok, do: InspectionRedactor.artifact(inspect(result), max_bytes: 1_000).text)
    }
    |> Repo.insert(on_conflict: :nothing, conflict_target: [:lease_ref])
    |> tap(fn _receipt -> ThreadStatuses.broadcast_thread_status_updated(status) end)
  end

  defp displayed_text(%{desired_text: ""}), do: ""

  defp displayed_text(status) do
    if Ryker.Slack.ThreadStatus.queued?(status), do: queued_text(), else: "is working"
  end

  def for_episode(episode_id) do
    input_ids =
      episode_id
      |> Ingress.Inbox.Entry.Query.by_episode_id()
      |> Ingress.Inbox.Entry.Query.select_ids()
      |> Repo.all()

    episode_id
    |> ThreadStatusReceipt.Query.by_episode_id(input_ids)
    |> ThreadStatusReceipt.Query.ordered_by_recent()
    |> ThreadStatusReceipt.Query.limit_to(500)
    |> Repo.all()
    |> Enum.reverse()
    |> Enum.chunk_by(&{&1.text, &1.error, &1.origin_kind, &1.origin_id, &1.origin_turn_ref})
    |> Enum.map(&hd/1)
  end
end
