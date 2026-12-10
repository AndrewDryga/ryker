defmodule Ryker.Slack.ReplyPlacement do
  @moduledoc "Resolves a conversational Slack reply within its authenticated conversation."
  alias Ryker.ConversationRef
  alias Ryker.Slack.Timestamp

  @choices ~w(main thread move_to_main move_to_thread)

  def choices, do: @choices

  def offered?(%{
        source_kind: "slack",
        destination_transport: "slack",
        actor_kind: :user,
        event_kind: kind,
        source_item_ref: item,
        content: content,
        engagement_receipt: receipt
      })
      when kind in [:message, :edit] do
    Timestamp.valid?(item) and is_nil(content["interaction_kind"]) and
      get_in(receipt, ["path"]) != "slack_shortcut"
  end

  def offered?(_entry), do: false

  def model_context(entry) do
    if offered?(entry) do
      %{
        "conversation_kind" =>
          conversation_kind(entry.destination_conversation_ref, entry.source_envelope),
        "current" =>
          if(root?(entry.source_item_ref, entry.destination_thread_ref),
            do: "main",
            else: "thread"
          ),
        "default" => if(default_thread(entry), do: "thread", else: "main")
      }
    end
  end

  def direct_chat?(conversation, envelope),
    do: conversation_kind(conversation, envelope) in ~w(dm group_dm)

  defp conversation_kind(conversation, envelope) do
    case ConversationRef.parse_slack(conversation) do
      {:ok, _, "D" <> _} ->
        "dm"

      {:ok, _, _} ->
        if(get_in(envelope, ["channel_type"]) == "mpim", do: "group_dm", else: "channel")

      :error ->
        nil
    end
  end

  def root?(item, thread), do: is_binary(item) and (is_nil(thread) or thread == item)

  def explicit?(%{"reply_placement" => value}), do: value in ~w(move_to_main move_to_thread)
  def explicit?(_decision), do: false

  def thread(%{destination_thread_ref: thread} = entry) do
    if offered?(entry) do
      case (entry.decision_document || %{})["reply_placement"] do
        value when value in ~w(main move_to_main) -> nil
        value when value in ~w(thread move_to_thread) -> thread || entry.source_item_ref
        _default -> default_thread(entry)
      end
    else
      thread
    end
  end

  defp default_thread(entry) do
    if root?(entry.source_item_ref, entry.destination_thread_ref) and
         direct_chat?(entry.destination_conversation_ref, entry.source_envelope),
       do: nil,
       else: entry.destination_thread_ref
  end
end
