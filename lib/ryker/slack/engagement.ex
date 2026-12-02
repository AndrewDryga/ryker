defmodule Ryker.Slack.Engagement do
  @moduledoc """
  Host-owned Slack engagement lookup.

  A member's mention invites Ryker to follow human replies in that thread
  as soon as the mention is recorded. Threads with an episode or a quick
  reply also keep participating. Routing decides whether each input needs
  an answer.
  """
  alias Ryker.Delivery
  alias Ryker.Episodes
  alias Ryker.Ingress
  alias Ryker.Repo

  @spec thread_reason(map(), String.t()) :: :prior_mention | :episode | :quick_reply | nil
  def thread_reason(
        %{
          input: %{
            destination: %{
              transport: "slack",
              conversation_ref: conversation_ref,
              thread_ref: thread_ref
            }
          }
        } = event,
        bot_user_ref
      )
      when is_binary(conversation_ref) and is_binary(thread_ref) do
    cond do
      prior_mention?(event, bot_user_ref) ->
        :prior_mention

      Repo.exists?(Episodes.Episode.Query.by_thread("slack", conversation_ref, thread_ref)) ->
        :episode

      Repo.exists?(
        Delivery.RoutingResponse.Query.messages_in_thread("slack", conversation_ref, thread_ref)
      ) ->
        :quick_reply

      true ->
        nil
    end
  end

  def thread_reason(_event, _bot_user_ref), do: nil

  defp prior_mention?(
         %{
           platform_thread_ref: parent,
           input: %{actor: %{kind: :user}, source: %{kind: "slack"}} = input
         },
         bot_user_ref
       )
       when is_binary(parent) do
    Repo.exists?(Ingress.Inbox.Entry.Query.earlier_slack_mentions(input, bot_user_ref))
  end

  defp prior_mention?(_event, _bot_user_ref), do: false
end
