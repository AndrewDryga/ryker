defmodule Ryker.GitHub.ReviewFollowupTest do
  use ExUnit.Case, async: true
  alias Ryker.GitHub.ReviewFollowup

  defmodule Requester do
    def request(http, :post, "/graphql", %{"query" => query, "variables" => variables}, _) do
      send(self(), {:query, query, variables})

      {:ok,
       %{
         status: 200,
         body: %{"data" => %{"repository" => %{"databaseId" => 12, "pullRequest" => http.pull}}}
       }}
    end
  end

  # The two follow-up inline comments on the updated head left an older CHANGES_REQUESTED in force.
  test "only the App's outstanding objection to an older revision starts a follow-up" do
    head = String.duplicate("b", 40)

    prior = %{
      "state" => "CHANGES_REQUESTED",
      "author" => %{"databaseId" => 30},
      "fullDatabaseId" => "6000000042",
      "commit" => %{"oid" => String.duplicate("a", 40)}
    }

    pull = %{"state" => "OPEN", "headRefOid" => head, "reviews" => %{"nodes" => [prior]}}
    binding = %{repository_full_name: "octo/example", ryker_actor_id: 30}

    lookup = fn doc ->
      client = %{http: %{base_url: "https://api.github.com", pull: doc}, requester: Requester}
      ReviewFollowup.outstanding(client, binding, "widget", 42, head)
    end

    assert lookup.(pull) == {:ok, 6_000_000_042}

    assert_received {:query, query,
                     %{
                       "owner" => "octo",
                       "name" => "example",
                       "number" => 42,
                       "author" => "widget[bot]"
                     }}

    assert query =~ "states: [APPROVED, CHANGES_REQUESTED, DISMISSED]"
    assert query =~ "fullDatabaseId"

    for other <- [
          %{prior | "state" => "APPROVED"},
          %{prior | "state" => "DISMISSED"},
          put_in(prior["author"]["databaseId"], 31),
          put_in(prior["commit"]["oid"], head)
        ] do
      assert lookup.(put_in(pull["reviews"]["nodes"], [other])) == {:ok, nil}
    end

    assert lookup.(put_in(pull["reviews"]["nodes"], [])) == {:ok, nil}
    assert lookup.(%{pull | "headRefOid" => String.duplicate("c", 40)}) == {:ok, nil}
  end

  test "recovery requires the same repository and exact pull even when its head moved" do
    pull = %{"number" => 42, "state" => "CLOSED", "headRefOid" => String.duplicate("b", 40)}
    client = %{http: %{base_url: "https://api.github.com", pull: pull}, requester: Requester}
    binding = %{repository_full_name: "octo/example", repository_id: 12}
    old = String.duplicate("a", 40)

    assert ReviewFollowup.admission_review(client, binding, "widget", 42, old) == {:ok, pull}
    assert_received {:query, query, %{"admission" => true, "number" => 42}}
    assert query =~ "requestedReviewer"

    assert ReviewFollowup.admission_review(client, binding, "widget", 43, old) ==
             {:error, :github_unavailable}

    assert ReviewFollowup.admission_review(
             client,
             %{binding | repository_id: 13},
             "widget",
             42,
             old
           ) == {:error, :github_unavailable}
  end

  test "a blocked review is superseded only by the same App's verdict on the current head" do
    # Two failed inspections of historical heads were still offered for rerun after a native
    # current-head verdict. A dismissal, a human's vote, or a vote on another commit cannot settle it.
    head = String.duplicate("b", 40)
    old = String.duplicate("a", 40)

    review = %{
      "state" => "CHANGES_REQUESTED",
      "author" => %{"databaseId" => 30},
      "fullDatabaseId" => "6000000043",
      "commit" => %{"oid" => head}
    }

    pull = %{"state" => "OPEN", "headRefOid" => head, "reviews" => %{"nodes" => [review]}}
    binding = %{repository_full_name: "octo/example", repository_id: 12, ryker_actor_id: 30}

    lookup = fn doc, frozen, binding ->
      client = %{http: %{base_url: "https://api.github.com", pull: doc}, requester: Requester}
      ReviewFollowup.superseding_verdict(client, binding, "widget", 42, frozen)
    end

    assert lookup.(pull, old, binding) ==
             {:ok,
              %{"review_id" => 6_000_000_043, "head_sha" => head, "state" => "CHANGES_REQUESTED"}}

    assert lookup.(pull, head, binding) == {:ok, nil}
    assert lookup.(pull, old, %{binding | repository_id: 13}) == {:error, :github_unavailable}
    assert lookup.(%{pull | "state" => "CLOSED"}, old, binding) == {:ok, nil}

    for other <- [
          %{review | "state" => "DISMISSED"},
          %{review | "state" => "COMMENTED"},
          put_in(review["author"]["databaseId"], 31),
          put_in(review["commit"]["oid"], old)
        ] do
      assert lookup.(put_in(pull["reviews"]["nodes"], [other]), old, binding) == {:ok, nil}
    end
  end
end
