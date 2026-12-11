defmodule Ryker.GitHub.ReviewResolutionsTest do
  use ExUnit.Case, async: true
  alias Ryker.Fixtures.GitHubActions
  alias Ryker.GitHub.{Binding, Client, ReviewResolutions}
  alias Ryker.TestSupport.GitHubRequester

  @head String.duplicate("b", 40)
  @comment_id 5_000_000_099
  @turn %{
    submission: %{"context" => %{"workspace" => %{"source" => %{"selected_commit" => @head}}}}
  }
  @mutation %{
    "resolveReviewThread" => %{"thread" => %{"id" => "thread-one", "isResolved" => true}}
  }

  defmodule Requester do
    def request(%{agent: agent}, method, path, body, headers),
      do: GitHubRequester.request(agent, method, path, body, headers)
  end

  # Authors had to clear each old thread after Ryker had checked the fix on the new commit.
  test "a confirmed finding resolves independently of a different outstanding blocker" do
    thread = thread()
    other = put_in(thread, ["comments", "nodes", Access.at(0), "fullDatabaseId"], "100")

    update = %{
      "comment_id" => @comment_id,
      "verification" => "Empty input now returns a warning."
    }

    {configured, agent} =
      configured([listing([thread, other]), graphql(%{"node" => thread}), graphql(@mutation)])

    assert {:ok, [%{"comment_id" => @comment_id, "commit_sha" => @head, "resolution" => "fixed"}]} =
             ReviewResolutions.apply(configured, arguments("request_changes", [update]), @turn)

    assert [_, _, {:post, "/graphql", %{"query" => mutation}, _}] =
             GitHubRequester.requests(agent)

    assert mutation =~ "resolveReviewThread"

    {configured, agent} = configured([listing([thread, other])])

    assert ReviewResolutions.apply(configured, arguments({:accept_fixes, 77}, [update]), @turn) ==
             {:error, :review_blockers_open}

    assert [{:post, "/graphql", _, _}] = GitHubRequester.requests(agent)
  end

  # A deliberate limit kept coming back as a request for changes. The exception needs a
  # maintainer's reply to this exact finding and can never come from another discussion.
  test "only an authorized direct reply can accept the current version of a finding" do
    thread = thread()
    update = %{"comment_id" => @comment_id, "acceptance_comment_id" => 200}
    args = arguments({:accept_fixes, 77}, [update])

    acceptance = %{
      "id" => 200,
      "in_reply_to_id" => @comment_id,
      "pull_request_url" => "https://api.github.com/repos/octo/example/pulls/7",
      "body" => "/ryker accept finding The preview already provides a warning.",
      "updated_at" => "2026-11-17T18:00:00Z",
      "user" => %{"type" => "User", "login" => "octocat", "id" => 12}
    }

    maintain =
      response(%{"permission" => "write", "role_name" => "maintain", "user" => %{"id" => 12}})

    {configured, agent} =
      configured([
        listing([thread]),
        response(acceptance),
        maintain,
        graphql(%{"node" => thread}),
        graphql(@mutation)
      ])

    assert {:ok,
            [
              %{
                "resolution" => "accepted_limit",
                "acceptance_comment_id" => 200,
                "reason" => "The preview already provides a warning."
              }
            ]} =
             ReviewResolutions.apply(configured, args, @turn)

    assert [
             _,
             {:get, "/repos/octo/example/pulls/comments/200", _, _},
             {:get, "/repos/octo/example/collaborators/octocat/permission", _, _},
             _,
             _
           ] =
             GitHubRequester.requests(agent)

    for bad <- [
          %{acceptance | "in_reply_to_id" => 100},
          %{acceptance | "body" => "I accept."},
          %{acceptance | "updated_at" => "2026-11-16T18:00:00Z"}
        ] do
      {configured, agent} = configured([listing([thread]), response(bad)])

      assert ReviewResolutions.apply(configured, args, @turn) ==
               {:error, :review_acceptance_unverified}

      assert length(GitHubRequester.requests(agent)) == 2
    end

    writer = response(%{"permission" => "write", "role_name" => "write", "user" => %{"id" => 12}})
    {configured, agent} = configured([listing([thread]), response(acceptance), writer])

    assert ReviewResolutions.apply(configured, args, @turn) ==
             {:error, :review_acceptance_unverified}

    assert length(GitHubRequester.requests(agent)) == 3
  end

  test "a push or a finding edit between reading and resolving leaves the thread open" do
    thread = thread()

    update = %{
      "comment_id" => @comment_id,
      "verification" => "Empty input now returns a warning."
    }

    for changed <- [
          put_in(thread, ["pullRequest", "headRefOid"], String.duplicate("c", 40)),
          put_in(thread, ["pullRequest", "baseRefName"], "release"),
          put_in(thread, ["comments", "nodes", Access.at(0), "body"], "A different problem.")
        ] do
      {configured, agent} = configured([listing([thread]), graphql(%{"node" => changed})])

      assert ReviewResolutions.apply(configured, arguments("request_changes", [update]), @turn) ==
               {:error, :review_changed}

      assert length(GitHubRequester.requests(agent)) == 2
    end
  end

  test "resolving a finding requires the prepared workspace of the reviewed commit" do
    {configured, agent} = configured([])
    update = %{"comment_id" => @comment_id, "verification" => "The regression test passed."}

    assert ReviewResolutions.apply(configured, arguments("request_changes", [update]), %{
             submission: %{}
           }) ==
             {:error, :review_head_unverified}

    assert GitHubRequester.requests(agent) == []
  end

  defp configured(replies) do
    {:ok, agent} = GitHubRequester.start(replies)
    http = %{base_url: "https://api.github.com", agent: agent}
    {:ok, client} = Client.new(http: http, requester: Requester)

    {:ok, binding} =
      Binding.new(%{
        installation_id: 41,
        name: "github-main",
        repository_id: 17,
        repository_full_name: "octo/example",
        ryker_actor_id: 30
      })

    {%{
       client: client,
       resolution_client: client,
       access_http: http,
       trusted_binding: binding,
       repository_full_name: binding.repository_full_name,
       repository_id: binding.repository_id,
       ryker_actor_id: 30
     }, agent}
  end

  defp arguments(event, updates),
    do: %{number: 7, head_sha: @head, event: event, resolved_findings: updates}

  defp thread do
    GitHubActions.publication_target()
    |> GitHubActions.review_thread(@head)
    |> put_in(["comments", "nodes", Access.at(0), "fullDatabaseId"], to_string(@comment_id))
    |> put_in(["comments", "nodes", Access.at(0), "body"], "**Blocking** — Handle empty input.")
    |> put_in(["comments", "nodes", Access.at(0), "pullRequestReview"], %{
      "fullDatabaseId" => "77",
      "state" => "CHANGES_REQUESTED"
    })
    |> Map.put("isOutdated", true)
  end

  defp listing(threads) do
    pull =
      Map.put(thread()["pullRequest"], "reviewThreads", %{
        "nodes" => threads,
        "pageInfo" => %{"hasNextPage" => false}
      })

    graphql(%{"repository" => %{"pullRequest" => pull}})
  end

  defp graphql(data), do: response(%{"data" => data})
  defp response(body), do: {:ok, %{status: 200, body: body, headers: []}}
end
