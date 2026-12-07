defmodule Ryker.GitHub.PushOfferClientTest do
  use ExUnit.Case, async: true
  alias Ryker.GitHub
  alias Ryker.GitHub.Client.PushOffers

  defmodule Requester do
    def request(handler, :get, path, nil, _headers), do: handler.(path)
  end

  defmodule LostPost do
    def request(
          store,
          :get,
          "/repos/example/repo/issues/7/comments?per_page=100&page=1",
          nil,
          _headers
        ) do
      {:ok, %{status: 200, body: Agent.get(store, & &1)}}
    end

    def request(
          store,
          :post,
          "/repos/example/repo/issues/7/comments",
          %{"body" => body},
          _headers
        ) do
      Agent.update(store, &[%{"id" => 101, "body" => body, "user" => %{"id" => 30}} | &1])
      {:error, :closed}
    end
  end

  test "a lost response to posting the question recovers the same reactable PR comment" do
    {:ok, store} = Agent.start_link(fn -> [] end)
    {:ok, client} = GitHub.Client.new(%{http: store, requester: LostPost, ryker_actor_id: 30})

    offer = %GitHub.PushOffer{
      id: Ecto.UUID.generate(),
      binding_ref: "repo",
      repository_id: 17,
      number: 7,
      inserted_at: ~U[2026-11-17 00:00:00.000000Z],
      question: "Should I push this commit?"
    }

    {:ok, req} = GitHub.PushOffers.request(offer, :question, offer.question)

    registration = %{
      bindings: %{
        "repo" => %{
          api: GitHub.Client,
          client: client,
          repository_full_name: "example/repo",
          repository_id: 17
        }
      }
    }

    assert GitHub.Publisher.publish_message(req, registration) ==
             {:error, {:delivery_uncertain, :closed}}

    assert {:ok, %{"message_ref" => "github:issue_comment:101"}} =
             GitHub.Publisher.publish_message(req, registration)

    assert length(Agent.get(store, & &1)) == 1
  end

  defp config(handler) do
    {:ok, binding} =
      GitHub.Binding.new(%{
        name: "repo",
        repository_full_name: "example/repo",
        repository_id: 17,
        installation_id: 41,
        ryker_actor_id: 30
      })

    {:ok, client} = GitHub.Client.new(%{http: handler, requester: Requester})
    %{binding: binding, repository_full_name: "example/repo", read: client, access_http: handler}
  end

  test "thumbs-up on the offered comment counts only from a freshly confirmed human maintainer" do
    offer = %GitHub.PushOffer{reaction_page: 1, comment_id: 101}

    reactions =
      for {type, id, login} <- [
            {"Bot", 4, "not-human"},
            {"User", 6, "writer"},
            {"User", 7, "maintainer"}
          ],
          do: %{"content" => "+1", "user" => %{"type" => type, "id" => id, "login" => login}}

    configured =
      config(fn
        "/repos/example/repo/issues/comments/101/reactions?content=%2B1&per_page=10&page=1" ->
          {:ok, %{status: 200, body: reactions}}

        "/repos/example/repo/collaborators/writer/permission" ->
          {:ok, %{status: 200, body: %{"user" => %{"id" => 6}, "permission" => "write"}}}

        "/repos/example/repo/collaborators/maintainer/permission" ->
          {:ok,
           %{
             status: 200,
             body: %{"user" => %{"id" => 7}, "permission" => "write", "role_name" => "maintain"}
           }}
      end)

    assert PushOffers.approver(configured, offer) == {:ok, %{id: 7, login: "maintainer"}}
  end

  test "a deleted, edited, or impersonated question can never collect approval" do
    offer = %GitHub.PushOffer{id: Ecto.UUID.generate(), question: "Should I push?"}
    marker = GitHub.Publisher.marker("github-push-offer:#{offer.id}:question")

    body = %{
      "id" => 101,
      "user" => %{"id" => 30, "type" => "Bot"},
      "body" => offer.question <> "\n\n" <> marker,
      "created_at" => "2026-11-17T00:00:00Z"
    }

    configured = fn response ->
      config(fn "/repos/example/repo/issues/comments/101" -> {:ok, response} end)
    end

    assert PushOffers.posted(configured.(%{status: 200, body: body}), offer, 101) ==
             {:ok, ~U[2026-11-17 00:00:00Z]}

    for {status, observation} <- [
          {404, %{}},
          {200, Map.put(body, "body", "A different action?\n\n" <> marker)},
          {200, put_in(body, ["user", "id"], 31)}
        ] do
      assert PushOffers.posted(configured.(%{status: status, body: observation}), offer, 101) ==
               {:error, :offer_stale}
    end
  end
end
