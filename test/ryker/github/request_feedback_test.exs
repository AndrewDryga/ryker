defmodule Ryker.GitHub.RequestFeedbackTest do
  use ExUnit.Case, async: true
  alias Ryker.GitHub.{Client, Input, RequestFeedback}
  alias Ryker.TestSupport.GitHubRequester

  test "a lost acknowledgment is found in the original discussion before retrying" do
    {binding, input} = request()

    {:ok, requester} =
      GitHubRequester.start([
        response(200, []),
        response(201, %{"id" => 701})
      ])

    {:ok, client} =
      Client.new(
        http: requester,
        requester: GitHubRequester,
        ryker_actor_id: binding.ryker_actor_id
      )

    assert RequestFeedback.deliver(binding, input, {:denied, :write}, client) == :ok

    [_, {:post, "/repos/octo/example/issues/42/comments", %{"body" => body}, _}] =
      GitHubRequester.requests(requester)

    assert body =~ "Write access"
    assert body =~ "<!-- ryker-delivery:"

    {:ok, retry_requester} =
      GitHubRequester.start([
        response(200, [
          %{"id" => 701, "body" => body, "user" => %{"id" => binding.ryker_actor_id}}
        ])
      ])

    {:ok, retry_client} =
      Client.new(
        http: retry_requester,
        requester: GitHubRequester,
        ryker_actor_id: binding.ryker_actor_id
      )

    assert RequestFeedback.deliver(binding, input, {:denied, :write}, retry_client) == :ok
    assert [{:get, _, nil, _}] = GitHubRequester.requests(retry_requester)
  end

  test "confirmation outcomes explain success, repetition, and an unavailable offer" do
    {binding, input} = request()

    for {status, words} <- [
          {"confirmed", "Confirmed."},
          {"duplicate", "already confirmed"},
          {"invalid", "exact command"}
        ] do
      {:ok, requester} = GitHubRequester.start([response(200, []), response(201, %{"id" => 701})])

      {:ok, client} =
        Client.new(
          http: requester,
          requester: GitHubRequester,
          ryker_actor_id: binding.ryker_actor_id
        )

      assert RequestFeedback.deliver(binding, input, {:confirmation, status}, client) == :ok
      [_, {:post, _, %{"body" => body}, _}] = GitHubRequester.requests(requester)
      assert body =~ words
    end
  end

  test "a review label is consumed without posting an acknowledgment comment" do
    {binding, input} = request()
    {:ok, requester} = GitHubRequester.start([response(200, [%{"name" => "bug"}])])

    {:ok, client} =
      Client.new(
        http: requester,
        requester: GitHubRequester,
        ryker_actor_id: binding.ryker_actor_id
      )

    assert RequestFeedback.deliver(binding, input, :review_requested, client) == :ok

    assert [{:delete, "/repos/octo/example/issues/42/labels/ryker%3Areview", nil, _}] =
             GitHubRequester.requests(requester)
  end

  # The earlier in-progress acknowledgment shared the deduplication key of the final review link.
  test "a new label can link a completed review after an acknowledgment on the same head" do
    {binding, input} = request()
    head = String.duplicate("b", 40)
    later = %{input | event_ref: "github-label:second"}
    url = "https://github.com/octo/example/pull/42#pullrequestreview-11"

    {:ok, requester} =
      GitHubRequester.start([
        response(200, []),
        response(201, %{"id" => 701}),
        response(200, []),
        response(200, []),
        response(201, %{"id" => 702}),
        response(200, [])
      ])

    {:ok, client} =
      Client.new(
        http: requester,
        requester: GitHubRequester,
        ryker_actor_id: binding.ryker_actor_id
      )

    assert RequestFeedback.deliver(binding, input, {:review_in_progress, head}, client) == :ok
    assert RequestFeedback.deliver(binding, later, {:review_complete, head, url}, client) == :ok

    [working, completed] =
      for {:post, _, %{"body" => text}, _} <- GitHubRequester.requests(requester), do: text

    assert working =~ "already in progress"
    assert completed =~ url
    refute List.last(String.split(working, "\n")) == List.last(String.split(completed, "\n"))
  end

  defp request do
    {:ok, binding} =
      Ryker.GitHub.Binding.new(%{
        name: "github-main",
        installation_id: 41,
        repository_id: 99,
        repository_full_name: "octo/example",
        ryker_actor_id: 99
      })

    event = %{
      delivery_ref: "feedback",
      event_ref: "event:feedback",
      event_name: "issue_comment",
      payload: %{
        "action" => "created",
        "installation" => %{"id" => 41},
        "repository" => %{"id" => 99, "full_name" => "octo/example"},
        "sender" => %{"id" => 7, "type" => "User"},
        "comment" => %{
          "id" => 9001,
          "body" => "@ryker-test review this",
          "created_at" => "2026-08-28T12:00:00Z"
        },
        "issue" => %{"number" => 42, "pull_request" => %{}}
      }
    }

    {:ok, input} = Input.normalize(event, binding)
    {binding, input}
  end

  defp response(status, body), do: {:ok, %{status: status, body: body, headers: []}}
end
