defmodule Ryker.GitHub.ReviewFollowupTest do
  use ExUnit.Case, async: true
  alias Ryker.GitHub.ReviewFollowup

  defmodule Requester do
    def request(http, :post, "/graphql", %{"query" => query, "variables" => variables}, _) do
      send(self(), {:query, query, variables})
      {:ok, %{status: 200, body: %{"data" => %{"repository" => %{"pullRequest" => http.pull}}}}}
    end
  end

  # The two follow-up inline comments on the updated head left an older CHANGES_REQUESTED in force.
  test "only the App's outstanding objection to an older revision starts a follow-up" do
    head = String.duplicate("b", 40)

    prior = %{
      "state" => "CHANGES_REQUESTED",
      "author" => %{"databaseId" => 30},
      "databaseId" => 77,
      "commit" => %{"oid" => String.duplicate("a", 40)}
    }

    pull = %{"state" => "OPEN", "headRefOid" => head, "reviews" => %{"nodes" => [prior]}}
    binding = %{repository_full_name: "octo/example", ryker_actor_id: 30}

    lookup = fn doc ->
      client = %{http: %{base_url: "https://api.github.com", pull: doc}, requester: Requester}
      ReviewFollowup.outstanding(client, binding, "widget", 42, head)
    end

    assert lookup.(pull) == {:ok, 77}

    assert_received {:query, query,
                     %{
                       "owner" => "octo",
                       "name" => "example",
                       "number" => 42,
                       "author" => "widget[bot]"
                     }}

    assert query =~ "states: [APPROVED, CHANGES_REQUESTED, DISMISSED]"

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
end
