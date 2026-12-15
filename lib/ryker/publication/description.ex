defmodule Ryker.Publication.Description do
  @moduledoc "The authored pull request description and its original discussion."
  alias Ryker.{ConversationRef, Episodes, Repo, Slack, Text, Work}

  @doc "The reviewed description from a saved answer, separate from its chat reply."
  def authored_body(%Work.Turn{candidate: candidate}) when is_binary(candidate) do
    with {:ok, document} <- Jason.decode(candidate),
         {:ok, %Work.Final{pull_request_body: body}} when is_binary(body) <-
           Work.Final.parse(document) do
      String.trim(body)
    else
      _no_description -> nil
    end
  end

  def authored_body(%Work.Turn{}), do: nil

  @doc "Resolve a bound implementation's original workspace-visible conversation before freezing its briefing."
  def discussion_url(
        %{key: "task-offer:" <> offer, linked_episode_id: parent, execution_mode: :live},
        %{workspace_task: %{"offer_ref" => offer} = task}
      )
      when is_binary(parent) do
    unless task["purpose"] == "verification", do: slack_thread(parent)
  end

  def discussion_url(_episode, _session), do: nil

  defp slack_thread(parent) do
    with {:ok,
          %{
            destination_transport: "slack",
            destination_conversation_ref: conversation,
            destination_thread_ref: thread,
            history_pruned_at: nil
          }}
         when is_binary(thread) <-
           Repo.fetch(Episodes.Episode.Query.by_id(parent)),
         {:ok, workspace, channel} <- ConversationRef.parse_slack(conversation),
         {:ok, %{status: :joined, private: false, external_shared: false}} <-
           Slack.ChannelConfigurations.fetch_membership(workspace, channel) do
      Slack.archive_url(workspace, channel, thread)
    else
      _unavailable -> nil
    end
  end

  @doc "Keep the frozen source visible if the authored description omitted its link."
  def with_discussion(body, nil), do: body

  def with_discussion(body, url) do
    if Slack.Permalink.archive_url?(url) and not linked?(body, url) do
      link = "[Original Slack discussion](#{url})"
      available = 8_000 - byte_size(link) - 2

      if byte_size(body) <= available do
        body <> "\n\n" <> link
      else
        # Shortening Markdown can leave an open code fence around anything appended to it.
        link <> "\n\n" <> Text.cut(body, available)
      end
    else
      body
    end
  end

  defp linked?(body, url) do
    Regex.scan(~r{https?://[^\s<>()\[\]]+}u, body)
    |> Enum.any?(fn [link] -> String.trim_trailing(link, ".") == url end)
  end
end
