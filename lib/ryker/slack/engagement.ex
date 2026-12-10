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
  alias Ryker.Work

  @doc "Whether the live Slack event was admitted because Ryker was engaged in that thread."
  @spec admitted_thread?(map() | nil) :: boolean()
  def admitted_thread?(%{"path" => "slack_event", "result" => "process", "checks" => checks})
      when is_list(checks) do
    Enum.any?(checks, fn
      %{"check" => "thread_engagement", "outcome" => reason} ->
        reason in ~w(prior_mention episode quick_reply)

      _other ->
        false
    end)
  end

  def admitted_thread?(_receipt), do: false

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

      live_episode?(conversation_ref, thread_ref) or work_replied_in_thread?(event) ->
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

  defp live_episode?(conversation_ref, thread_ref) do
    "slack"
    |> Episodes.Episode.Query.by_thread(conversation_ref, thread_ref)
    |> Episodes.Episode.Query.by_execution_mode(:live)
    |> Repo.exists?()
  end

  defp work_replied_in_thread?(%{platform_thread_ref: ref, input: input})
       when is_binary(ref) do
    Repo.exists?(
      Work.Turn.Query.delivered_in_slack_thread(
        input.destination.conversation_ref,
        ref,
        input.occurred_at
      )
    )
  end

  defp work_replied_in_thread?(_event), do: false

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
