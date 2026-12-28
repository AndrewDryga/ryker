defmodule Ryker.GitHub.ClientTest do
  use ExUnit.Case, async: true
  alias Ryker.GitHub.Client
  alias Ryker.Publication.LifecycleStatus
  alias Ryker.TestSupport.GitHubRequester, as: FakeRequester

  test "finds an issue comment marker without mistaking pagination for absence" do
    marker = "<!-- ryker-delivery:#{String.duplicate("a", 64)} -->"
    first_page = Enum.map(1..100, &%{"body" => "old #{&1}", "id" => &1})

    {:ok, requester} =
      FakeRequester.start([
        response(200, [
          Map.merge(hd(first_page), %{"body" => marker, "user" => %{"id" => 7}}) | tl(first_page)
        ]),
        response(200, [%{"body" => "done\n\n#{marker}", "id" => 8_001, "user" => %{"id" => 30}}])
      ])

    client = client(requester)

    assert Client.find_issue_comment(client, "octo/example", 42, marker) == {:ok, 8_001}

    assert [
             {:get, "/repos/octo/example/issues/42/comments?per_page=100&page=1", nil,
              first_headers},
             {:get, "/repos/octo/example/issues/42/comments?per_page=100&page=2", nil,
              second_headers}
           ] = FakeRequester.requests(requester)

    assert second_headers == first_headers
    assert {"accept", "application/vnd.github+json"} in first_headers
    assert {"x-github-api-version", "2022-11-28"} in first_headers
  end

  # GitHub answers a new pull request review with 200, not the 201 of a new comment. On
  # 2026-09-30 Ryker's reply to a comment on AndrewDryga/test#3 was posted and then recorded as
  # failed, {:github_api_error, 200, review}, because this double had answered 201.
  test "creates issue comments, native pull reviews, and inline replies at exact targets" do
    {:ok, requester} =
      FakeRequester.start([
        response(201, %{"id" => 9_001}),
        response(200, %{"body" => "Review summary", "id" => 9_100, "state" => "COMMENTED"}),
        response(201, %{"id" => 9_002})
      ])

    client = client(requester)

    assert Client.create_issue_comment(client, "octo/example", 42, "Issue reply") ==
             {:ok, 9_001}

    assert Client.create_pull_review(client, "octo/example", 42, "Review summary") ==
             {:ok, 9_100}

    assert Client.create_review_reply(client, "octo/example", 42, 8_000, "Review reply") ==
             {:ok, 9_002}

    assert [
             {:post, "/repos/octo/example/issues/42/comments", %{"body" => "Issue reply"}, _},
             {:post, "/repos/octo/example/pulls/42/reviews",
              %{"body" => "Review summary", "event" => "COMMENT"}, _},
             {:post, "/repos/octo/example/pulls/42/comments/8000/replies",
              %{"body" => "Review reply"}, _}
           ] = FakeRequester.requests(requester)
  end

  test "finds a native pull review marker across the bounded review history" do
    marker = "<!-- ryker-delivery:#{String.duplicate("c", 64)} -->"
    first_page = Enum.map(1..100, &%{"body" => "old #{&1}", "id" => &1})

    {:ok, requester} =
      FakeRequester.start([
        response(200, first_page),
        response(200, [
          %{"body" => "summary\n\n#{marker}", "id" => 9_100, "user" => %{"id" => 30}}
        ])
      ])

    assert Client.find_pull_review(client(requester), "octo/example", 42, marker) ==
             {:ok, 9_100}

    assert [
             {:get, "/repos/octo/example/pulls/42/reviews?per_page=100&page=1", nil, _},
             {:get, "/repos/octo/example/pulls/42/reviews?per_page=100&page=2", nil, _}
           ] = FakeRequester.requests(requester)
  end

  test "updates only the exact typed issue, pull review, or review comment" do
    {:ok, requester} =
      FakeRequester.start([
        response(200, %{"id" => 9_001}),
        response(200, %{"body" => "Updated summary", "id" => 9_100}),
        response(200, %{"id" => 9_002}),
        response(200, %{"id" => 8_000})
      ])

    client = client(requester)

    assert Client.update_issue_comment(client, "octo/example", 9_001, "Updated issue") == :ok
    assert Client.update_pull_review(client, "octo/example", 42, 9_100, "Updated summary") == :ok
    assert Client.update_review_comment(client, "octo/example", 9_002, "Updated review") == :ok

    assert Client.update_issue_comment(client, "octo/example", 9_003, "Crossed") ==
             {:error, {:github_protocol_error, :comment}}

    assert [
             {:patch, "/repos/octo/example/issues/comments/9001", %{"body" => "Updated issue"},
              _},
             {:put, "/repos/octo/example/pulls/42/reviews/9100", %{"body" => "Updated summary"},
              _},
             {:patch, "/repos/octo/example/pulls/comments/9002", %{"body" => "Updated review"},
              _},
             {:patch, "/repos/octo/example/issues/comments/9003", %{"body" => "Crossed"}, _}
           ] = FakeRequester.requests(requester)
  end

  test "finds only a reply belonging to the requested review thread" do
    marker = "<!-- ryker-delivery:#{String.duplicate("b", 64)} -->"

    {:ok, requester} =
      FakeRequester.start([
        response(200, [
          %{"body" => marker, "id" => 9_001, "in_reply_to_id" => 7_999},
          %{
            "body" => "reply #{marker}",
            "id" => 9_002,
            "user" => %{"id" => 30},
            "in_reply_to_id" => 8_000
          }
        ])
      ])

    assert Client.find_review_reply(client(requester), "octo/example", 42, 8_000, marker) ==
             {:ok, 9_002}
  end

  test "uses GitHub's typed reaction endpoints for issue and review comments" do
    {:ok, requester} =
      FakeRequester.start([
        response(201, %{"id" => 1}),
        response(200, %{"id" => 2})
      ])

    client = client(requester)

    assert Client.add_issue_comment_reaction(client, "octo/example", 9_001, "+1") == :ok
    assert Client.add_review_comment_reaction(client, "octo/example", 9_002, "rocket") == :ok

    assert [
             {:post, "/repos/octo/example/issues/comments/9001/reactions", %{"content" => "+1"},
              _},
             {:post, "/repos/octo/example/pulls/comments/9002/reactions",
              %{"content" => "rocket"}, _}
           ] = FakeRequester.requests(requester)
  end

  test "reads bounded pull request body discussion reviews threads and changed files" do
    sha = String.duplicate("a", 40)

    {:ok, requester} =
      FakeRequester.start([
        response(200, %{
          "additions" => 12,
          "base" => %{"ref" => "main", "sha" => sha},
          "body" => "Exact pull body",
          "changed_files" => 1,
          "deletions" => 3,
          "draft" => false,
          "head" => %{"ref" => "feature", "sha" => sha},
          "html_url" => "https://github.com/octo/example/pull/42",
          "id" => 4_200,
          "merged" => false,
          "number" => 42,
          "state" => "open",
          "title" => "Make GitHub complete",
          "updated_at" => "2026-08-28T12:00:00Z",
          "user" => %{"id" => 7, "login" => "octocat", "type" => "User"}
        }),
        response(200, [
          %{
            "body" => "Issue discussion",
            "created_at" => "2026-08-28T12:01:00Z",
            "html_url" => "https://github.com/octo/example/pull/42#issuecomment-1",
            "id" => 9_001,
            "updated_at" => "2026-08-28T12:01:00Z",
            "user" => %{"id" => 8, "login" => "reviewer", "type" => "User"}
          }
        ]),
        response(200, [
          %{
            "body" => "Review summary",
            "commit_id" => String.duplicate("a", 40),
            "html_url" => "https://github.com/octo/example/pull/42#pullrequestreview-1",
            "id" => 7_001,
            "state" => "COMMENTED",
            "submitted_at" => "2026-08-28T12:02:00Z",
            "user" => %{"id" => 8, "login" => "reviewer", "type" => "User"}
          }
        ]),
        response(200, [
          %{
            "body" => "Other thread",
            "created_at" => "2026-08-28T12:03:00Z",
            "html_url" => "https://github.com/octo/example/pull/42#discussion_r1",
            "id" => 8_000,
            "in_reply_to_id" => nil,
            "line" => 10,
            "path" => "lib/other.ex",
            "side" => "RIGHT",
            "updated_at" => "2026-08-28T12:03:00Z",
            "user" => %{"id" => 8, "login" => "reviewer", "type" => "User"}
          },
          %{
            "body" => "Exact thread reply",
            "created_at" => "2026-08-28T12:04:00Z",
            "html_url" => "https://github.com/octo/example/pull/42#discussion_r2",
            "id" => 8_002,
            "in_reply_to_id" => 8_001,
            "line" => 42,
            "path" => "lib/ryker.ex",
            "side" => "RIGHT",
            "updated_at" => "2026-08-28T12:04:00Z",
            "user" => %{"id" => 7, "login" => "octocat", "type" => "User"}
          }
        ]),
        response(200, review_comment(8_001, nil)),
        response(200, [
          %{
            "additions" => 12,
            "changes" => 15,
            "deletions" => 3,
            "filename" => "lib/ryker.ex",
            "patch" => "@@ -1 +1 @@\n-old\n+new",
            "status" => "modified"
          }
        ])
      ])

    client = client(requester)
    base = context_request("subject")

    assert {:ok, %{"items" => [%{"number" => 42, "title" => "Make GitHub complete"}]}} =
             Client.read_context(client, base)

    assert {:ok, %{"items" => [%{"body" => "Issue discussion"}]}} =
             Client.read_context(client, %{base | section: "issue_comments"})

    head = String.duplicate("a", 40)

    assert {:ok, %{"items" => [%{"state" => "commented", "commit_id" => ^head}]}} =
             Client.read_context(client, %{base | section: "reviews"})

    assert {:ok, %{"items" => [%{"body" => "Exact thread reply", "id" => 8_002}]}} =
             Client.read_context(client, %{base | section: "review_thread"})

    assert {:ok, %{"items" => [%{"filename" => "lib/ryker.ex"}]}} =
             Client.read_context(client, %{base | section: "files"})

    assert Enum.map(FakeRequester.requests(requester), fn {_method, path, _body, _headers} ->
             path
           end) == [
             "/repos/octo/example/pulls/42",
             "/repos/octo/example/issues/42/comments?page=1&per_page=20",
             "/repos/octo/example/pulls/42/reviews?page=1&per_page=20",
             "/repos/octo/example/pulls/42/comments?page=1&per_page=20",
             "/repos/octo/example/pulls/comments/8001",
             "/repos/octo/example/pulls/42/files?page=1&per_page=20"
           ]
  end

  test "searches only the exact repository and rejects crossed result identities" do
    item = %{
      "body" => "A bounded result",
      "html_url" => "https://github.com/octo/example/issues/42",
      "id" => 4_200,
      "number" => 42,
      "pull_request" => %{"url" => "https://api.github.com/repos/octo/example/pulls/42"},
      "repository_url" => "https://api.github.com/repos/octo/example",
      "state" => "open",
      "title" => "GitHub adapter",
      "updated_at" => "2026-08-28T12:00:00Z",
      "user" => %{"id" => 7, "login" => "octocat", "type" => "User"}
    }

    {:ok, requester} =
      FakeRequester.start([
        response(200, %{"incomplete_results" => false, "items" => [item], "total_count" => 1}),
        response(200, %{
          "incomplete_results" => false,
          "items" => [%{item | "repository_url" => "https://api.github.com/repos/other/repo"}],
          "total_count" => 1
        })
      ])

    request = %{
      kind: "pull_requests",
      limit: 20,
      page: 1,
      query: "adapter state:open",
      repository: "octo/example",
      state: "all"
    }

    assert {:ok, %{"items" => [%{"kind" => "pull_request", "number" => 42}]}} =
             Client.search(client(requester), request)

    assert Client.search(client(requester), request) ==
             {:error, {:github_protocol_error, :search_repository}}

    [{:get, path, nil, _headers} | _rest] = FakeRequester.requests(requester)
    query = path |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
    assert query["per_page"] == "20"
    assert query["page"] == "1"
    assert query["q"] =~ "repo:octo/example"
    assert query["q"] =~ "is:pr"
  end

  # A reply-only page used to lose the question it answers. These structural
  # provider documents extend the existing bounded GitHub adapter fixtures.
  test "review replies retain their exact parent even when it is on another page" do
    reply = review_comment(8_002, 8_001)
    root = review_comment(8_001, nil)
    {:ok, requester} = FakeRequester.start([response(200, [reply]), response(200, root)])

    assert {:ok, result} =
             Client.read_context(client(requester), context_request("review_thread"))

    assert [%{"id" => 8_002, "in_reply_to_id" => 8_001}] = result["items"]
    assert [%{"id" => 8_001, "body" => "Review original 8001"}] = result["review_parents"]
    assert result["parent_coverage"]["status"] == "complete"

    assert [{:get, _, _, _}, {:get, parent_path, nil, _}] = FakeRequester.requests(requester)
    assert parent_path == "/repos/octo/example/pulls/comments/8001"
  end

  test "parent context never discloses a comment from another pull request" do
    crossed =
      Map.put(
        review_comment(8_001, nil),
        "pull_request_url",
        "https://api.github.com/repos/octo/example/pulls/43"
      )

    {:ok, requester} =
      FakeRequester.start([response(200, [review_comment(8_002, 8_001)]), response(200, crossed)])

    assert Client.read_context(client(requester), context_request("review_thread")) ==
             {:error, {:github_protocol_error, :review_parent}}
  end

  test "review parent expansion reuses originals and stops after four missing parents" do
    comments =
      [review_comment(8_001, nil), review_comment(8_002, 8_001)] ++
        Enum.map(1..6, &review_comment(9_000 + &1, 7_000 + &1))

    responses =
      [response(200, comments)] ++ Enum.map(1..4, &response(200, review_comment(7_000 + &1, nil)))

    {:ok, requester} = FakeRequester.start(responses)

    assert {:ok, result} =
             Client.read_context(client(requester), context_request("review_comments"))

    assert length(result["review_parents"]) == 4
    assert Enum.all?(result["review_parents"], &(&1["id"] != 8_001))
    assert result["parent_coverage"]["status"] == "partial"
    assert result["parent_coverage"]["omitted_parent_ids"] == [7_005, 7_006]
    assert length(FakeRequester.requests(requester)) == 5
  end

  test "a deleted review parent is unavailable rather than an empty complete conversation" do
    {:ok, requester} =
      FakeRequester.start([response(200, [review_comment(8_002, 8_001)]), response(404, %{})])

    assert {:ok, result} =
             Client.read_context(client(requester), context_request("review_thread"))

    assert result["review_parents"] == []
    assert result["parent_coverage"]["status"] == "partial"
    assert result["parent_coverage"]["unavailable_parent_ids"] == [8_001]
  end

  test "keeps review-thread pagination when an unfiltered provider page is full" do
    comments =
      Enum.map(1..20, fn index ->
        %{
          "body" => "Unrelated review thread #{index}",
          "created_at" => "2026-08-28T12:03:00Z",
          "html_url" => "https://github.com/octo/example/pull/42#discussion_r#{index}",
          "id" => 9_000 + index,
          "in_reply_to_id" => 7_000,
          "line" => index,
          "path" => "lib/unrelated_#{index}.ex",
          "side" => "RIGHT",
          "updated_at" => "2026-08-28T12:03:00Z",
          "user" => %{"id" => 8, "login" => "reviewer", "type" => "User"}
        }
      end)

    {:ok, requester} = FakeRequester.start([response(200, comments), response(404, %{})])

    assert {:ok, %{"items" => [], "next_cursor" => "page:2"}} =
             Client.read_context(client(requester), context_request("review_thread"))
  end

  test "bounded context fails closed on malformed requests and provider documents" do
    issue = %{
      "html_url" => "https://github.com/octo/example/issues/42",
      "id" => 4_200,
      "number" => 42,
      "state" => "open",
      "title" => "Exact issue",
      "updated_at" => "2026-08-28T12:00:00Z",
      "user" => %{"id" => 7, "login" => "octocat", "type" => "User"}
    }

    search_item =
      Map.merge(issue, %{
        "repository_url" => "https://api.github.com/repos/octo/example"
      })

    {:ok, requester} =
      FakeRequester.start([
        response(200, issue),
        response(200, %{"unexpected" => true}),
        response(503, %{"message" => "context unavailable"}),
        response(200, [%{"id" => 1}]),
        response(200, [%{"id" => 1, "state" => "COMMENTED"}]),
        response(200, [%{"id" => 1, "path" => 42}]),
        response(200, [
          %{
            "additions" => 1,
            "changes" => 1,
            "deletions" => 0,
            "filename" => "lib/example.ex",
            "status" => "unknown"
          }
        ]),
        response(200, %{"unexpected" => true}),
        response(503, %{"message" => "search unavailable"}),
        response(200, %{
          "incomplete_results" => false,
          "items" => [search_item],
          "total_count" => 1
        })
      ])

    client = client(requester)
    issue_request = %{context_request("subject") | subject_kind: "issue", review_root_id: nil}

    assert Client.read_context(client, :invalid) ==
             {:error, {:invalid_github_api_request, :context}}

    assert {:ok, %{"items" => [%{"body" => nil, "kind" => "issue"}]}} =
             Client.read_context(client, issue_request)

    assert Client.read_context(client, %{issue_request | section: "issue_comments"}) ==
             {:error, {:github_protocol_error, :context}}

    assert {:error, {:github_api_error, 503, _body}} =
             Client.read_context(client, %{issue_request | section: "issue_comments"})

    assert Client.read_context(client, %{issue_request | section: "issue_comments"}) ==
             {:error, {:github_protocol_error, :context_comment}}

    for {section, reason} <- [
          {"reviews", :context_review},
          {"review_comments", :context_review_comment},
          {"files", :context_file}
        ] do
      assert Client.read_context(client, %{context_request(section) | review_root_id: nil}) ==
               {:error, {:github_protocol_error, reason}}
    end

    search_request = %{
      kind: "pull_requests",
      limit: 20,
      page: 1,
      query: "adapter",
      repository: "octo/example",
      state: "all"
    }

    assert Client.search(client, :invalid) ==
             {:error, {:invalid_github_api_request, :search}}

    assert Client.search(client, %{search_request | query: "repo:other/repository"}) ==
             {:error, {:invalid_github_api_request, :search}}

    assert Client.search(client, search_request) ==
             {:error, {:github_protocol_error, :search}}

    assert {:error, {:github_api_error, 503, _body}} = Client.search(client, search_request)

    assert Client.search(client, search_request) ==
             {:error, {:github_protocol_error, :search_repository}}
  end

  # Ryker left its superseded PR open and sent the cleanup back to a person
  # because the host exposed no close capability (2026-10-29).
  test "Ryker can close its own pull request and retry without another write" do
    pull = pull_request_document()
    closed = Map.put(pull, "state", "closed")

    {:ok, requester} =
      FakeRequester.start([response(200, pull), response(200, closed), response(200, closed)])

    github = client(requester)

    assert {:ok, receipt} = Client.close_own_pull_request(github, "octo/example", 42, 99)
    assert receipt == %{"number" => 42, "state" => "closed", "url" => pull["html_url"]}
    assert Client.close_own_pull_request(github, "octo/example", 42, 99) == {:ok, receipt}

    assert [
             {:get, "/repos/octo/example/pulls/42", nil, _},
             {:patch, "/repos/octo/example/pulls/42", %{"state" => "closed"}, _},
             {:get, "/repos/octo/example/pulls/42", nil, _}
           ] = FakeRequester.requests(requester)
  end

  test "closing refuses a human or another bot before writing" do
    for user <- [%{"id" => 100, "type" => "Bot"}, %{"id" => 99, "type" => "User"}] do
      pull = Map.put(pull_request_document(), "user", user)
      {:ok, requester} = FakeRequester.start([response(200, pull)])

      assert Client.close_own_pull_request(client(requester), "octo/example", 42, 99) ==
               {:error, {:github_action_unavailable, :not_owned}}

      assert [{:get, _, nil, _}] = FakeRequester.requests(requester)
    end
  end

  test "closing refuses merged or crossed pull requests and unconfirmed writes" do
    pull = pull_request_document()

    merged =
      Map.merge(pull, %{
        "merged" => true,
        "state" => "closed",
        "merge_commit_sha" => String.duplicate("b", 40),
        "merged_at" => "2026-10-29T12:00:00Z"
      })

    for {document, reason} <- [
          {merged, :already_merged},
          {Map.put(pull, "number", 43), :pull_request_identity},
          {Map.put(pull, "html_url", "https://github.com/octo/other/pull/42"),
           :pull_request_identity}
        ] do
      {:ok, requester} = FakeRequester.start([response(200, document)])

      assert Client.close_own_pull_request(client(requester), "octo/example", 42, 99) ==
               {:error, {:github_action_unavailable, reason}}

      assert [{:get, _, nil, _}] = FakeRequester.requests(requester)
    end

    for reply <- [response(200, pull), response(403, %{"message" => "Forbidden"})] do
      {:ok, requester} = FakeRequester.start([response(200, pull), reply])

      assert {:error, _reason} =
               Client.close_own_pull_request(client(requester), "octo/example", 42, 99)
    end
  end

  test "reads one exact draft pull request" do
    sha = String.duplicate("a", 40)

    pull = %{
      "base" => %{"ref" => "main"},
      "draft" => true,
      "head" => %{"ref" => "ryker/fix-123", "sha" => sha},
      "html_url" => "https://github.com/octo/example/pull/42",
      "merged" => false,
      "number" => 42,
      "state" => "open",
      "user" => %{"id" => 99, "type" => "Bot"}
    }

    {:ok, requester} = FakeRequester.start([response(200, pull)])

    assert {:ok, read} = Client.get_pull_request(client(requester), "octo/example", 42)
    assert read["number"] == 42
    assert read["head_sha"] == sha
    assert read["draft"]
    assert [{:get, "/repos/octo/example/pulls/42", nil, _}] = FakeRequester.requests(requester)
  end

  test "pull request APIs reject crossed and malformed GitHub identities" do
    malformed = %{
      "base" => %{"ref" => "main"},
      "draft" => true,
      "head" => %{"ref" => "other", "sha" => "not-a-sha"},
      "html_url" => "https://attacker.example/pull/42",
      "merged" => false,
      "number" => 42,
      "state" => "open"
    }

    {:ok, requester} = FakeRequester.start([response(200, malformed)])

    assert Client.get_pull_request(client(requester), "octo/example", 42) ==
             {:error, {:github_protocol_error, :pull_request}}
  end

  test "reports exact pull request, check-run, and commit-status lifecycle" do
    head_sha = String.duplicate("a", 40)
    merge_sha = String.duplicate("b", 40)

    pull = %{
      "base" => %{"ref" => "main"},
      "draft" => false,
      "head" => %{"ref" => "ryker/fix-123", "sha" => head_sha},
      "html_url" => "https://github.com/octo/example/pull/42",
      "merge_commit_sha" => merge_sha,
      "merged" => true,
      "merged_at" => "2026-08-28T12:00:00Z",
      "number" => 42,
      "state" => "closed",
      "user" => %{"id" => 99, "type" => "Bot"}
    }

    {:ok, requester} =
      FakeRequester.start([
        response(200, pull),
        response(200, %{
          "check_runs" => [
            %{"conclusion" => "success", "status" => "completed"},
            %{"conclusion" => nil, "status" => "in_progress"}
          ],
          "total_count" => 2
        }),
        response(200, %{"statuses" => [%{"state" => "success"}], "total_count" => 1})
      ])

    assert {:ok, status} =
             Client.get_publication_status(client(requester), "octo/example", 42)

    assert status["merged"]
    assert status["merge_sha"] == merge_sha
    assert status["merged_at"] == "2026-08-28T12:00:00Z"
    assert status["checks_state"] == "pending"
    assert status["checks_total"] == 3
    assert status["checks_passed"] == 2
    assert status["checks_failed"] == 0
    assert status["checks_url"] == "https://github.com/octo/example/pull/42/checks"

    assert [
             {:get, "/repos/octo/example/pulls/42", nil, _},
             {:get, check_path, nil, _},
             {:get, status_path, nil, _}
           ] = FakeRequester.requests(requester)

    assert check_path ==
             "/repos/octo/example/commits/#{head_sha}/check-runs?per_page=100&page=1"

    assert status_path == "/repos/octo/example/commits/#{head_sha}/status?per_page=100&page=1"
  end

  # The first page alone counted at most a hundred statuses, so a failing one
  # past them read as passing (2026-10-04 review).
  test "a failing commit status past the first page fails the checks" do
    pull = %{
      "base" => %{"ref" => "main"},
      "draft" => false,
      "head" => %{"ref" => "ryker/fix-124", "sha" => String.duplicate("c", 40)},
      "html_url" => "https://github.com/octo/example/pull/43",
      "merge_commit_sha" => nil,
      "merged" => false,
      "merged_at" => nil,
      "number" => 43,
      "state" => "open",
      "user" => %{"id" => 99, "type" => "Bot"}
    }

    {:ok, requester} =
      FakeRequester.start([
        response(200, pull),
        response(200, %{"check_runs" => [], "total_count" => 0}),
        response(200, %{
          "statuses" => List.duplicate(%{"state" => "success"}, 100),
          "total_count" => 101
        }),
        response(200, %{"statuses" => [%{"state" => "failure"}], "total_count" => 101})
      ])

    assert {:ok, status} =
             Client.get_publication_status(client(requester), "octo/example", 43)

    assert status["checks_state"] == "failing"
    assert status["checks_total"] == 101
    assert status["checks_failed"] == 1
  end

  test "never turns malformed or failed GitHub responses into successful delivery" do
    {:ok, requester} =
      FakeRequester.start([
        response(500, %{"message" => "unavailable"}),
        response(201, %{"id" => "not-an-id"}),
        response(200, %{"unexpected" => true})
      ])

    client = client(requester)

    assert {:error, {:github_api_error, 500, _body}} =
             Client.create_issue_comment(client, "octo/example", 42, "reply")

    assert Client.create_issue_comment(client, "octo/example", 42, "reply") ==
             {:error, {:github_protocol_error, :comment}}

    assert Client.find_issue_comment(client, "octo/example", 42, "marker") ==
             {:error, {:github_protocol_error, :comments}}
  end

  test "preserves GitHub rate-limit timing while leaving ordinary forbidden responses permanent" do
    reset_at = System.system_time(:second) + 30

    {:ok, requester} =
      FakeRequester.start([
        response(
          403,
          %{"message" => "API rate limit exceeded"},
          [{"retry-after", "17"}]
        ),
        response(429, "upstream rate limit", [{"retry-after", "11"}]),
        response(429, %{"message" => "secondary rate limit"}, [
          {"x-ratelimit-remaining", "0"},
          {"x-ratelimit-reset", Integer.to_string(reset_at)}
        ]),
        response(403, %{"message" => "API rate limit exceeded"}),
        response(429, "secondary rate limit"),
        response(403, %{"message" => "Resource not accessible by integration"})
      ])

    client = client(requester)

    assert Client.create_issue_comment(client, "octo/example", 42, "reply") ==
             {:error,
              {:delivery_rate_limited, 17,
               {:github_api_error, 403, %{"message" => "API rate limit exceeded"}}}}

    assert Client.create_issue_comment(client, "octo/example", 42, "reply") ==
             {:error,
              {:delivery_rate_limited, 11, {:github_api_error, 429, "upstream rate limit"}}}

    assert {:error,
            {:delivery_rate_limited, reset_delay,
             {:github_api_error, 429, %{"message" => "secondary rate limit"}}}} =
             Client.create_issue_comment(client, "octo/example", 42, "reply")

    assert reset_delay in 1..30

    assert Client.create_issue_comment(client, "octo/example", 42, "reply") ==
             {:error,
              {:delivery_rate_limited, 60,
               {:github_api_error, 403, %{"message" => "API rate limit exceeded"}}}}

    assert Client.create_issue_comment(client, "octo/example", 42, "reply") ==
             {:error,
              {:delivery_rate_limited, 60, {:github_api_error, 429, "secondary rate limit"}}}

    assert Client.create_issue_comment(client, "octo/example", 42, "reply") ==
             {:error,
              {:github_api_error, 403, %{"message" => "Resource not accessible by integration"}}}
  end

  test "requires an exact requester callback and bounded trusted configuration" do
    assert Client.new(http: self(), requester: String) ==
             {:error, {:invalid_github_client, :requester}}

    assert Client.new(http: self(), requester: :not_a_module) ==
             {:error, {:invalid_github_client, :requester}}

    assert Client.new(:invalid) == {:error, {:invalid_github_client, :fields}}
  end

  test "comment, review, reaction, and pull reconciliation reject every malformed response" do
    {:ok, requester} =
      FakeRequester.start([
        response(200, [%{}]),
        response(200, [:invalid]),
        response(200, [:invalid]),
        response(201, %{}),
        response(500, %{"message" => "reaction failed"}),
        response(500, %{"message" => "get failed"})
      ])

    client = client(requester)

    assert Client.find_issue_comment(client, "octo/example", 42, "missing") == :not_found

    assert Client.find_issue_comment(client, "octo/example", 42, "marker") ==
             {:error, {:github_protocol_error, :comment}}

    assert Client.find_review_reply(client, "octo/example", 42, 8_000, "marker") ==
             {:error, {:github_protocol_error, :comment}}

    assert Client.create_issue_comment(client, "octo/example", 42, "reply") ==
             {:error, {:github_protocol_error, :comment}}

    assert {:error, {:github_api_error, 500, _}} =
             Client.add_issue_comment_reaction(client, "octo/example", 9_001, "eyes")

    assert {:error, {:github_api_error, 500, _}} =
             Client.get_pull_request(client, "octo/example", 42)
  end

  # Found live 2026-09-27: every publication follow-up poll was deferred with
  # {:invalid_publication_lifecycle_status, :document} because the pull
  # request's author fields (added 2026-09-04) rode along into a lifecycle
  # document that must hold exactly its own fields. So since then Ryker never
  # recorded a merge, a close or red checks on a pull request it opened.
  test "a pull request's publication status is a lifecycle document the follow-up accepts" do
    status =
      publication_status([
        response(200, %{"check_runs" => [], "total_count" => 0}),
        response(200, %{"statuses" => [], "total_count" => 0})
      ])

    assert {:ok, ^status} = LifecycleStatus.prepare(status)
  end

  test "check and commit status summaries distinguish none, passing, failing, and malformed pages" do
    none =
      publication_status([
        response(200, %{"check_runs" => [], "total_count" => 0}),
        response(200, %{"statuses" => [], "total_count" => 0})
      ])

    assert none["checks_state"] == "none"

    passing =
      publication_status([
        response(200, %{
          "check_runs" => [%{"conclusion" => "neutral", "status" => "completed"}],
          "total_count" => 1
        }),
        response(200, %{"statuses" => [%{"state" => "success"}], "total_count" => 1})
      ])

    assert passing["checks_state"] == "passing"

    failing =
      publication_status([
        response(200, %{
          "check_runs" => [%{"conclusion" => "failure", "status" => "completed"}],
          "total_count" => 1
        }),
        response(200, %{"statuses" => [%{"state" => "error"}], "total_count" => 1})
      ])

    assert failing["checks_state"] == "failing"
    assert failing["checks_failed"] == 2

    full_page =
      Enum.map(1..100, fn _ -> %{"conclusion" => nil, "status" => "queued"} end)

    assert publication_status_error([
             response(200, %{"check_runs" => full_page, "total_count" => 101}),
             response(200, %{"check_runs" => [], "total_count" => 101})
           ]) == {:error, {:github_protocol_error, :check_runs_count}}

    assert publication_status_error([response(200, %{"check_runs" => [%{}], "total_count" => 1})]) ==
             {:error, {:github_protocol_error, :check_runs}}

    assert publication_status_error([response(200, %{"unexpected" => true})]) ==
             {:error, {:github_protocol_error, :check_runs}}

    assert {:error, {:github_api_error, 503, _}} =
             publication_status_error([response(503, %{"message" => "checks offline"})])

    assert publication_status_error([
             response(200, %{"check_runs" => [], "total_count" => 0}),
             response(200, %{"statuses" => [%{}], "total_count" => 1})
           ]) == {:error, {:github_protocol_error, :commit_statuses}}

    assert publication_status_error([
             response(200, %{"check_runs" => [], "total_count" => 0}),
             response(200, %{"unexpected" => true})
           ]) == {:error, {:github_protocol_error, :commit_statuses}}
  end

  test "GitHub targets, refs, URLs, and merge timestamps are validated before use" do
    {:ok, requester} =
      FakeRequester.start([
        response(
          200,
          Map.merge(pull_request_document(), %{
            "merge_commit_sha" => String.duplicate("b", 40),
            "merged" => true,
            "merged_at" => "invalid"
          })
        ),
        response(200, []),
        response(200, %{pull_request_document() | "html_url" => 42})
      ])

    client = client(requester)

    assert Client.get_pull_request(client, "octo/example", 42) ==
             {:error, {:github_protocol_error, :pull_request}}

    assert Client.get_pull_request(client, "octo/example", 42) ==
             {:error, {:github_protocol_error, :pull_request}}

    assert Client.get_pull_request(client, "octo/example", 42) ==
             {:error, {:github_protocol_error, :pull_request}}

    for call <- [
          fn -> Client.find_issue_comment(client, "bad repository", 42, "marker") end,
          fn -> Client.find_review_reply(client, "octo/example", 42, 0, "marker") end,
          fn -> Client.create_issue_comment(client, "octo/example", -1, "body") end,
          fn -> Client.create_issue_comment(client, "octo/example", 42, "") end
        ] do
      assert {:error, {:invalid_github_api_request, _field}} = call.()
    end
  end

  # A published task asked its operator to paste a CI failure although the App already
  # had Actions read. Metadata and a logs_path could not tell it which input was missing.
  # The fixture retains the real failure/run-link bytes with tenant identity substituted.
  test "a failed CI read includes the actual error and created run link" do
    sha = String.duplicate("a", 40)
    log = File.read!("test/fixtures/github/failed-terraform-job.log")

    {:ok, requester} =
      FakeRequester.start([
        response(200, workflow_run(91, 2, "completed", sha)),
        response(200, %{"jobs" => [workflow_job(301, sha)], "total_count" => 1}),
        {:ok,
         %{
           status: 302,
           body: nil,
           headers: [
             {"location",
              "https://productionresultssa1.blob.core.windows.net/logs/job.txt?sig=private"}
           ]
         }},
        response(200, log)
      ])

    assert {:ok, evidence} = Client.read_ci_attempt(client(requester), "octo/example", 91, 2)
    assert [%{"log" => %{"state" => "available", "text" => text}}] = evidence["jobs"]
    assert text =~ "service_alert_webhook_url"
    assert text =~ "No value for required variable"

    assert text =~
             "https://app.terraform.io/app/sample-org/workspaces/sample-observability/runs/run-example123"
  end

  # One burst read 28 CI attempts with only 17 distinct arguments. Share the
  # finished jobs after verifying the exact run on each caller's own binding.
  test "a fresh listing can supply completed jobs to another review of the exact commit" do
    sha = String.duplicate("a", 40)
    run = workflow_run(91, 2, "completed", sha)
    job = workflow_job(301, sha)

    listing =
      response(200, %{"total_count" => 1, "workflow_runs" => [Map.put(run, "name", "test")]})

    newer = run |> Map.put("name", "test") |> Map.put("run_attempt", 3)
    crossed = run |> Map.put("name", "test") |> put_in(["repository", "full_name"], "octo/other")

    {:ok, requester} =
      FakeRequester.start([
        response(200, run),
        response(200, %{"jobs" => [job], "total_count" => 1}),
        response(403, %{"message" => "Logs unavailable"}),
        listing,
        response(200, %{"total_count" => 1, "workflow_runs" => [newer]}),
        response(200, %{"total_count" => 1, "workflow_runs" => [crossed]}),
        response(200, run),
        response(403, %{"message" => "Logs unavailable"}),
        response(403, %{"message" => "Access revoked"})
      ])

    assert {:ok, %{"jobs" => [first]}} =
             Client.read_ci_attempt(client(requester), "octo/example", 91, 2)

    assert {:ok, %{"runs" => [same]}} =
             Client.find_ci_runs(client(requester), "octo/example", sha)

    assert same["completed_jobs"] == [Map.take(first, ~w(name status conclusion url))]

    assert {:ok, %{"runs" => [retry]}} =
             Client.find_ci_runs(client(requester), "octo/example", sha)

    refute Map.has_key?(retry, "completed_jobs")

    assert Client.find_ci_runs(client(requester), "octo/example", sha) ==
             {:error, {:github_protocol_error, :workflow_run}}

    # Logs and the permission to read the run are never borrowed.
    assert {:ok, %{"jobs" => [^first]}} =
             Client.read_ci_attempt(client(requester), "octo/example", 91, 2)

    assert {:error, {:github_api_error, 403, _}} =
             Client.read_ci_attempt(client(requester), "octo/example", 91, 2)

    assert Enum.count(FakeRequester.requests(requester), fn {_, path, _, _} ->
             path =~ "/jobs?"
           end) == 1

    {:ok, another_installation} = FakeRequester.start([listing])

    assert {:ok, %{"runs" => [isolated]}} =
             Client.find_ci_runs(client(another_installation), "octo/example", sha)

    refute Map.has_key?(isolated, "completed_jobs")
  end

  test "incomplete job pages and running checks cannot become shared evidence" do
    sha = String.duplicate("a", 40)
    run = workflow_run(91, 2, "completed", sha)
    job = %{workflow_job(301, sha) | "conclusion" => "success"}

    for {current, jobs, total} <- [
          {run, [job], 2},
          {run, [%{job | "status" => "in_progress", "conclusion" => nil}], 1},
          {run, [%{job | "head_sha" => String.duplicate("b", 40)}], 1},
          {run, [Map.put(job, "run_attempt", 1)], 1},
          {run, [Map.put(job, "run_id", 92)], 1},
          {%{run | "status" => "in_progress", "conclusion" => nil}, [job], 1}
        ] do
      {:ok, requester} =
        FakeRequester.start([
          response(200, current),
          response(200, %{"jobs" => jobs, "total_count" => total}),
          response(200, %{"total_count" => 1, "workflow_runs" => [Map.put(run, "name", "test")]})
        ])

      assert {:ok, _} = Client.read_ci_attempt(client(requester), "octo/example", 91, 2)

      assert {:ok, %{"runs" => [listed]}} =
               Client.find_ci_runs(client(requester), "octo/example", sha)

      refute Map.has_key?(listed, "completed_jobs")
    end
  end

  test "reads and acts on only the exact current Actions attempt" do
    sha = String.duplicate("a", 40)
    run = workflow_run(91, 2, "completed", sha)

    {:ok, requester} =
      FakeRequester.start([
        response(200, run),
        response(200, %{
          "jobs" => [workflow_job(301, sha)],
          "total_count" => 1
        }),
        response(403, %{"message" => "Logs unavailable"}),
        response(200, run),
        response(201, %{}),
        response(200, run)
      ])

    github = client(requester)

    assert {:ok, evidence} = Client.read_ci_attempt(github, "octo/example", 91, 2)
    assert evidence["attempt"] == 2
    assert evidence["artifacts_path"] == "/repos/octo/example/actions/runs/91/artifacts"

    assert [%{"annotations_path" => annotations, "logs_path" => logs}] = evidence["jobs"]
    assert annotations == "/repos/octo/example/check-runs/301/annotations"
    assert logs == "/repos/octo/example/actions/jobs/301/logs"

    assert {:ok, %{"requested_attempt" => 3}} =
             Client.rerun_failed_ci(github, "octo/example", 91, 2)

    assert Client.cancel_ci(github, "octo/example", 91, 1) ==
             {:error, {:github_action_unavailable, :stale_attempt}}
  end

  test "failure excerpts redact before cutting and never return a signed download URL" do
    sha = String.duplicate("a", 40)
    signed = "https://productionresultssa1.blob.core.windows.net/logs/job.txt?sig=private"

    body =
      String.duplicate("old line\n", 130) <>
        "Authorization: Bearer private-bearer-value\napi_key=private-key-value\n" <>
        File.read!("test/fixtures/github/failed-terraform-job.log")

    {:ok, requester} =
      FakeRequester.start([
        response(200, workflow_run(91, 2, "completed", sha)),
        response(200, %{"jobs" => [workflow_job(301, sha)], "total_count" => 1}),
        {:ok, %{status: 302, body: nil, headers: [{"Location", signed}]}},
        response(200, body)
      ])

    assert {:ok, evidence} = Client.read_ci_attempt(client(requester), "octo/example", 91, 2)

    assert [
             %{
               "log" => %{
                 "state" => "available",
                 "redacted" => true,
                 "truncated" => true,
                 "text" => text
               }
             }
           ] = evidence["jobs"]

    assert text =~ "[redacted]"
    assert text =~ "service_alert_webhook_url"
    refute text =~ "private-bearer-value"
    refute text =~ "private-key-value"
    refute Jason.encode!(evidence) =~ "sig=private"
    assert byte_size(text) <= 24 * 1_024
    assert length(String.split(text, "\n")) <= 120
    assert List.last(FakeRequester.requests(requester)) == {:download, signed, 2_097_152, []}
  end

  test "log failures retain job metadata without exposing API bodies or unsafe destinations" do
    sha = String.duplicate("a", 40)

    unsafe = [
      "http://productionresultssa1.blob.core.windows.net/logs/x",
      "https://evil.example/logs/x",
      "https://productionresultssa1.blob.core.windows.net.evil.example/logs/x",
      "https://token@productionresultssa1.blob.core.windows.net/logs/x",
      "https://productionresultssa1.blob.core.windows.net:444/logs/x",
      "https://productionresultssa1.blob.core.windows.net/logs/x#fragment"
    ]

    failures =
      Enum.map(unsafe, &{:ok, %{status: 302, body: nil, headers: [{"location", &1}]}}) ++
        [
          response(403, %{"message" => "private upstream details"}),
          {:error, {:delivery_transport_unavailable, :timeout}}
        ]

    for failure <- failures do
      {:ok, requester} =
        FakeRequester.start([
          response(200, workflow_run(91, 2, "completed", sha)),
          response(200, %{"jobs" => [workflow_job(301, sha)], "total_count" => 1}),
          failure
        ])

      assert {:ok, evidence} = Client.read_ci_attempt(client(requester), "octo/example", 91, 2)

      assert [%{"id" => 301, "conclusion" => "failure", "log" => %{"state" => "unavailable"}}] =
               evidence["jobs"]

      assert length(FakeRequester.requests(requester)) == 3
      refute Jason.encode!(evidence) =~ "private upstream details"
    end
  end

  test "a long multibyte log retains a valid bounded failure tail" do
    sha = String.duplicate("a", 40)

    body =
      String.duplicate("界", 30_000) <>
        "\n" <>
        File.read!("test/fixtures/github/failed-terraform-job.log")

    {:ok, requester} =
      FakeRequester.start([
        response(200, workflow_run(91, 2, "completed", sha)),
        response(200, %{"jobs" => [workflow_job(301, sha)], "total_count" => 1}),
        {:ok,
         %{
           status: 302,
           body: nil,
           headers: [
             {"location", "https://results.actions.githubusercontent.com/job.txt?sig=private"}
           ]
         }},
        response(200, body)
      ])

    assert {:ok, evidence} = Client.read_ci_attempt(client(requester), "octo/example", 91, 2)
    assert [%{"log" => %{"text" => text, "truncated" => true}}] = evidence["jobs"]
    assert String.valid?(text)
    assert byte_size(text) <= 24 * 1_024
    assert text =~ "service_alert_webhook_url"
    assert text =~ "run-example123"
  end

  test "expired oversized invalid or redirected downloads are explicit without losing the attempt" do
    sha = String.duplicate("a", 40)

    for {download, reason} <- [
          {response(410, "expired signed credential"), "http_error"},
          {response(302, "second redirect"), "http_error"},
          {response(200, <<255>>), "invalid_text"},
          {{:error, {:delivery_protocol_error, :response_too_large}}, "too_large"}
        ] do
      {:ok, requester} =
        FakeRequester.start([
          response(200, workflow_run(91, 2, "completed", sha)),
          response(200, %{"jobs" => [workflow_job(301, sha)], "total_count" => 1}),
          {:ok,
           %{
             status: 302,
             body: nil,
             headers: [
               {"location", "https://results.actions.githubusercontent.com/job.txt?sig=private"}
             ]
           }},
          download
        ])

      assert {:ok, evidence} = Client.read_ci_attempt(client(requester), "octo/example", 91, 2)
      assert evidence["attempt"] == 2
      assert [%{"log" => %{"state" => "unavailable", "reason" => ^reason}}] = evidence["jobs"]
      assert length(FakeRequester.requests(requester)) == 4
    end
  end

  test "CI reads fetch only three failed job logs and skip successful or running jobs" do
    sha = String.duplicate("a", 40)

    jobs =
      Enum.map(301..304, &workflow_job(&1, sha)) ++
        [
          %{workflow_job(305, sha) | "conclusion" => "success"},
          %{workflow_job(306, sha) | "status" => "in_progress", "conclusion" => nil}
        ]

    {:ok, requester} =
      FakeRequester.start(
        [
          response(200, workflow_run(91, 2, "completed", sha)),
          response(200, %{"jobs" => jobs, "total_count" => 6})
        ] ++ List.duplicate(response(404, %{}), 3)
      )

    assert {:ok, evidence} = Client.read_ci_attempt(client(requester), "octo/example", 91, 2)
    assert Enum.count(evidence["jobs"], &(get_in(&1, ["log", "state"]) == "unavailable")) == 3
    assert get_in(Enum.at(evidence["jobs"], 3), ["log", "state"]) == "omitted"
    refute Map.has_key?(Enum.at(evidence["jobs"], 4), "log")
    refute Map.has_key?(Enum.at(evidence["jobs"], 5), "log")
    assert length(FakeRequester.requests(requester)) == 5
  end

  # Audit F10, 2026-10-12: a task that knew its pull request's head but no run
  # id could not look that head's CI up; read_ci_attempt/4 needs the run id.
  test "finds the Actions runs of one commit, and only of that commit" do
    sha = String.duplicate("a", 40)
    other = String.duplicate("b", 40)

    {:ok, requester} =
      FakeRequester.start([
        response(200, %{
          "total_count" => 2,
          "workflow_runs" => [
            Map.merge(workflow_run(91, 2, "completed", sha), %{
              "event" => "pull_request",
              "name" => "test"
            }),
            Map.put(workflow_run(92, 1, "in_progress", sha), "name", "lint")
          ]
        }),
        response(200, %{"total_count" => 0, "workflow_runs" => []}),
        response(200, %{
          "total_count" => 1,
          "workflow_runs" => [Map.put(workflow_run(93, 1, "completed", other), "name", "test")]
        })
      ])

    github = client(requester)

    assert {:ok, %{"runs" => [first, second], "total_count" => 2}} =
             Client.find_ci_runs(github, "octo/example", sha)

    assert %{
             "attempt" => 2,
             "conclusion" => "failure",
             "event" => "pull_request",
             "name" => "test",
             "run_id" => 91,
             "url" => "https://github.com/octo/example/actions/runs/91"
           } = first

    assert %{"conclusion" => nil, "run_id" => 92, "status" => "in_progress"} = second

    # Nothing ran for that commit: GitHub's answer, not a failure.
    assert {:ok, %{"runs" => [], "total_count" => 0}} =
             Client.find_ci_runs(github, "octo/example", sha)

    # A run of another commit answers a different question.
    assert Client.find_ci_runs(github, "octo/example", sha) ==
             {:error, {:github_protocol_error, :workflow_run}}

    assert [{:get, path, nil, _headers} | _rest] = FakeRequester.requests(requester)
    assert path == "/repos/octo/example/actions/runs?head_sha=#{sha}&per_page=30"

    assert Client.find_ci_runs(github, "octo/example", "main") ==
             {:error, {:invalid_github_api_request, :sha}}
  end

  test "publishes a review only while the requested head is current" do
    current = String.duplicate("a", 40)
    stale = String.duplicate("b", 40)

    {:ok, requester} =
      FakeRequester.start([
        response(200, []),
        response(200, %{"head" => %{"sha" => current}}),
        response(201, %{
          "html_url" => "https://github.com/octo/example/pull/42#pullrequestreview-77",
          "state" => "CHANGES_REQUESTED",
          "commit_id" => current,
          "id" => 77
        }),
        response(200, []),
        response(200, %{"head" => %{"sha" => current}})
      ])

    github = client(requester)

    assert {:ok, %{"commit_id" => ^current, "review_id" => 77}} =
             Client.submit_review(
               github,
               "octo/example",
               42,
               current,
               "REQUEST_CHANGES",
               "One actionable finding.",
               [%{"body" => "Fix this.", "line" => 4, "path" => "lib/a.ex", "side" => "RIGHT"}]
             )

    assert Client.submit_review(github, "octo/example", 42, stale, "COMMENT", "Done.", []) ==
             {:error, {:github_action_unavailable, :stale_head}}
  end

  # The last head of one review cycle received the same native objection three
  # times. Another review turn must reuse the App's published review receipt.
  test "an already reviewed head returns the App's verdict without posting again" do
    head = String.duplicate("f", 40)
    url = "https://github.com/octo/example/pull/42#pullrequestreview-77"

    earlier = %{
      "html_url" => url,
      "state" => "CHANGES_REQUESTED",
      "commit_id" => head,
      "id" => 77,
      "user" => %{"id" => 30, "type" => "Bot"}
    }

    {:ok, requester} =
      FakeRequester.start([
        response(200, [earlier]),
        response(200, %{"head" => %{"sha" => head}})
      ])

    assert {:ok, %{"commit_id" => ^head, "review_id" => 77, "status" => "request_changes"}} =
             Client.submit_review(
               client(requester),
               "octo/example",
               42,
               head,
               "REQUEST_CHANGES",
               "One remaining finding.",
               []
             )

    assert Enum.all?(FakeRequester.requests(requester), &(elem(&1, 0) == :get))
  end

  test "overlapping turns recover a lost review response without a second post" do
    head = String.duplicate("d", 40)
    pull = %{"head" => %{"sha" => head}}

    accepted = %{
      "html_url" => "https://github.com/octo/example/pull/42#pullrequestreview-77",
      "state" => "CHANGES_REQUESTED",
      "commit_id" => head,
      "id" => 77,
      "user" => %{"id" => 30, "type" => "Bot"}
    }

    {:ok, requester} =
      FakeRequester.start([
        response(200, []),
        response(200, pull),
        {:error, :timeout},
        response(200, [accepted]),
        response(200, pull)
      ])

    github = client(requester)

    submit = fn ->
      Client.submit_review(
        github,
        "octo/example",
        42,
        head,
        "REQUEST_CHANGES",
        "Remaining finding.",
        []
      )
    end

    results = Task.await_many([Task.async(submit), Task.async(submit)])

    assert {:error, :timeout} in results

    assert Enum.any?(results, &match?({:ok, %{"review_id" => 77, "reused" => true}}, &1))
    assert Enum.count(FakeRequester.requests(requester), &(elem(&1, 0) == :post)) == 1
  end

  test "new evidence can lead to a change request after a same-head dismissal" do
    head = String.duplicate("e", 40)
    url = "https://github.com/octo/example/pull/42#pullrequestreview-77"

    earlier = %{
      "html_url" => url,
      "state" => "COMMENTED",
      "body" => "Summary.\n\n<!-- ryker-native-review -->",
      "commit_id" => head,
      "id" => 77,
      "user" => %{"id" => 30, "type" => "Bot"}
    }

    approval = %{earlier | "state" => "APPROVED", "id" => 81}
    changed = %{earlier | "state" => "CHANGES_REQUESTED", "id" => 83}

    quoted_marker = %{
      earlier
      | "id" => 82,
        "body" => "Quoted text: <!-- ryker-native-review -->\n\n<!-- ryker-delivery:example -->"
    }

    pull = %{"head" => %{"sha" => head}}

    {:ok, requester} =
      FakeRequester.start([
        response(200, [earlier]),
        response(200, pull),
        response(201, approval),
        response(200, [earlier, %{approval | "state" => "DISMISSED"}, quoted_marker]),
        response(200, pull),
        response(201, changed)
      ])

    github = client(requester)

    assert {:ok, %{"review_id" => 81, "status" => "approve"}} =
             Client.submit_review(
               github,
               "octo/example",
               42,
               head,
               {:approve_or_withdraw, 67},
               "Verified.",
               []
             )

    assert {:ok, %{"review_id" => 83, "status" => "request_changes"}} =
             Client.submit_review(
               github,
               "octo/example",
               42,
               head,
               "REQUEST_CHANGES",
               "The benchmark now shows a regression.",
               []
             )

    assert Enum.count(FakeRequester.requests(requester), &(elem(&1, 0) == :post)) == 2
  end

  # A COMMENT on a repaired PR left the bot's old request blocking merge.
  test "a reviewer can withdraw only its own older change request on the inspected head" do
    head = String.duplicate("b", 40)
    old = String.duplicate("a", 40)
    url = "https://github.com/octo/example/pull/42#pullrequestreview-77"

    review = %{
      "id" => 77,
      "state" => "CHANGES_REQUESTED",
      "commit_id" => old,
      "html_url" => url,
      "user" => %{"id" => 30, "type" => "Bot"}
    }

    pull = %{"state" => "open", "head" => %{"sha" => head}}

    submit = fn responses, expected ->
      {:ok, requester} = FakeRequester.start(Enum.map(responses, &response(200, &1)))

      result =
        Client.submit_review(
          client(requester),
          "octo/example",
          42,
          expected,
          {:withdraw, 77},
          "Both findings verified.",
          []
        )

      {result, FakeRequester.requests(requester)}
    end

    current = %{
      "id" => 78,
      "state" => "COMMENTED",
      "commit_id" => head,
      "html_url" => "https://github.com/octo/example/pull/42#pullrequestreview-78"
    }

    assert {{:ok,
             %{
               "status" => "dismissed",
               "dismissed_review_id" => 77,
               "verified_head" => ^head,
               "commit_id" => ^head,
               "review_id" => 78
             }},
            [
              _,
              _,
              {:put, path, body, _},
              _,
              _,
              {:post, _, %{"commit_id" => ^head, "event" => "COMMENT"}, _}
            ]} =
             submit.([review, pull, %{review | "state" => "DISMISSED"}, [], pull, current], head)

    assert path == "/repos/octo/example/pulls/42/reviews/77/dismissals"
    assert body["message"] =~ head

    for other <- [
          put_in(review["user"]["id"], 31),
          %{review | "state" => "APPROVED"},
          %{review | "commit_id" => head}
        ] do
      assert {{:error, _}, [{:get, _, _, _}]} = submit.([other], head)
    end

    assert {{:error, _}, [{:get, _, _, _}, {:get, _, _, _}]} =
             submit.([review, put_in(pull["head"]["sha"], old)], head)
  end

  test "verified fixes approve the exact head and fall back to an owned dismissal on GitHub refusal" do
    head = String.duplicate("b", 40)
    pull = %{"state" => "open", "head" => %{"sha" => head}}

    prior = %{
      "id" => 77,
      "state" => "CHANGES_REQUESTED",
      "commit_id" => String.duplicate("a", 40),
      "user" => %{"id" => 30, "type" => "Bot"},
      "html_url" => "https://github.com/octo/example/pull/42#pullrequestreview-77"
    }

    approved = %{
      "id" => 81,
      "state" => "APPROVED",
      "commit_id" => head,
      "html_url" => "https://github.com/octo/example/pull/42#pullrequestreview-81"
    }

    submit = fn replies ->
      {:ok, requester} = FakeRequester.start([response(200, []), response(200, pull) | replies])

      {Client.submit_review(
         client(requester),
         "octo/example",
         42,
         head,
         {:approve_or_withdraw, 77},
         "Both findings fixed.",
         []
       ), FakeRequester.requests(requester)}
    end

    assert {{:ok, %{"status" => "approve", "commit_id" => ^head}},
            [_, _, {:post, _, %{"commit_id" => ^head, "event" => "APPROVE"}, _}]} =
             submit.([response(200, approved)])

    assert {{:ok, %{"status" => "dismissed", "dismissed_review_id" => 77}},
            [_, _, _, _, _, {:put, _, _, _}, _, _, {:post, _, %{"event" => "COMMENT"}, _}]} =
             submit.([
               response(422, %{}),
               response(200, prior),
               response(200, pull),
               response(200, %{prior | "state" => "DISMISSED"}),
               response(200, []),
               response(200, pull),
               response(201, %{approved | "state" => "COMMENTED"})
             ])

    assert {{:error, :review_dismissal_forbidden}, [_, _, _, _, _, {:put, _, _, _}]} =
             submit.([
               response(403, %{}),
               response(200, prior),
               response(200, pull),
               response(403, %{})
             ])

    assert {{:error, {:github_protocol_error, :review_verdict}}, [_, _, _]} =
             submit.([response(200, %{approved | "state" => "COMMENTED"})])
  end

  defp client(requester) do
    assert {:ok, client} =
             Client.new(http: requester, requester: FakeRequester, ryker_actor_id: 30)

    client
  end

  defp context_request(section) do
    %{
      limit: 20,
      number: 42,
      page: 1,
      repository: "octo/example",
      review_root_id: 8_001,
      section: section,
      subject_kind: "pull"
    }
  end

  defp review_comment(id, parent) do
    %{
      "body" => "Review original #{id}",
      "created_at" => "2026-08-28T12:03:00Z",
      "updated_at" => "2026-08-28T12:03:00Z",
      "html_url" => "https://github.com/octo/example/pull/42#discussion_r#{id}",
      "pull_request_url" => "https://api.github.com/repos/octo/example/pulls/42",
      "id" => id,
      "in_reply_to_id" => parent,
      "line" => 42,
      "path" => "lib/ryker.ex",
      "side" => "RIGHT",
      "user" => %{"id" => 8, "login" => "reviewer", "type" => "User"}
    }
  end

  defp response(status, body, headers \\ []),
    do: {:ok, %{body: body, headers: headers, status: status}}

  defp publication_status(responses) do
    {:ok, requester} = FakeRequester.start([response(200, pull_request_document()) | responses])
    assert {:ok, status} = Client.get_publication_status(client(requester), "octo/example", 42)
    status
  end

  defp publication_status_error(responses) do
    {:ok, requester} = FakeRequester.start([response(200, pull_request_document()) | responses])
    Client.get_publication_status(client(requester), "octo/example", 42)
  end

  defp pull_request_document do
    %{
      "base" => %{"ref" => "main"},
      "draft" => true,
      "head" => %{"ref" => "ryker/fix", "sha" => String.duplicate("a", 40)},
      "html_url" => "https://github.com/octo/example/pull/42",
      "merged" => false,
      "number" => 42,
      "state" => "open",
      "user" => %{"id" => 99, "type" => "Bot"}
    }
  end

  defp workflow_run(id, attempt, status, sha) do
    %{
      "conclusion" => if(status == "completed", do: "failure", else: nil),
      "head_sha" => sha,
      "html_url" => "https://github.com/octo/example/actions/runs/#{id}",
      "id" => id,
      "repository" => %{"full_name" => "octo/example"},
      "run_attempt" => attempt,
      "status" => status
    }
  end

  defp workflow_job(id, sha) do
    %{
      "completed_at" => "2026-09-20T10:01:00Z",
      "conclusion" => "failure",
      "head_sha" => sha,
      "html_url" => "https://github.com/octo/example/actions/runs/91/job/#{id}",
      "id" => id,
      "name" => "test",
      "started_at" => "2026-09-20T10:00:00Z",
      "status" => "completed",
      "steps" => []
    }
  end
end
