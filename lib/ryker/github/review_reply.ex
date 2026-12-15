defmodule Ryker.GitHub.ReviewReply do
  @moduledoc "Verifies replies to this App and a reviewer's own follow-ups on the App's open PR."
  alias Ryker.Delivery
  alias Ryker.GitHub
  alias Ryker.GitHub.Binding

  @headers [
    {"accept", "application/vnd.github+json"},
    {"x-github-api-version", "2022-11-28"}
  ]

  @type result :: {:ok, boolean() | {:same_reviewer, map()}} | {:error, term()}
  @spec check(Binding.t(), map(), term(), keyword()) :: result()
  def check(binding, payload, http, options \\ [])

  def check(
        %Binding{} = binding,
        %{"comment" => %{"in_reply_to_id" => id}, "pull_request" => %{"number" => number}} =
          payload,
        http,
        options
      ) do
    if GitHub.id?(id) and GitHub.id?(number) do
      requester = Keyword.get(options, :requester, Delivery.JSONClient)
      path = "/repos/#{binding.repository_full_name}/pulls/comments/#{id}"
      subject = "#{GitHub.api_url()}repos/#{binding.repository_full_name}/pulls/#{number}"

      result(
        requester.request(http, :get, path, nil, @headers),
        {binding.ryker_actor_id, payload},
        id,
        subject
      )
    else
      {:ok, false}
    end
  end

  def check(_binding, _payload, _http, _options), do: {:ok, false}

  defp result(
         {:ok,
          %{
            status: 200,
            body: %{
              "id" => id,
              "pull_request_url" => subject,
              "user" => %{"id" => actor, "type" => "Bot"}
            }
          }},
         {actor, _payload},
         id,
         subject
       ),
       do: {:ok, true}

  # A nudge like "^" can be the first delivery we take in this thread. Only
  # carry the earlier request when the same human wrote both comments.
  defp result(
         {:ok,
          %{
            status: 200,
            body:
              %{
                "id" => id,
                "pull_request_url" => subject,
                "body" => body,
                "user" => %{"type" => "User", "id" => reviewer}
              } = parent
          }},
         {actor,
          %{
            "pull_request" => %{"state" => "open", "user" => %{"id" => actor, "type" => "Bot"}},
            "sender" => %{"id" => reviewer, "type" => "User"},
            "comment" => %{"user" => %{"id" => reviewer, "type" => "User"}}
          }},
         id,
         subject
       )
       when is_binary(body) and is_integer(reviewer) and reviewer > 0 do
    if is_nil(parent["in_reply_to_id"]) and String.trim(body) != "",
      do: {:ok, {:same_reviewer, Map.take(parent, ~w(id body))}},
      else: {:ok, false}
  end

  defp result({:ok, %{status: status}}, _actor, _id, _subject) when status in [200, 404],
    do: {:ok, false}

  defp result({:error, reason}, _actor, _id, _subject), do: unavailable(reason)

  defp result({:ok, %{status: status}}, _actor, _id, _subject),
    do: unavailable({:http_status, status})

  defp result(_response, _actor, _id, _subject), do: unavailable(:response)

  defp unavailable(reason), do: {:error, {:github_review_reply_unavailable, reason}}
end
