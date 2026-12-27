defmodule Ryker.GitHub.PublicRepositoriesTest do
  # tenantcorp/tenant-core vendors skypjack/entt, which no installation of the GitHub App
  # reaches (2026-10-03): whether such a repository is public decides whether its code is
  # fetched without credentials, and only GitHub not answering is worth another attempt.
  use ExUnit.Case, async: true
  alias Ryker.Config
  alias Ryker.Crypto
  alias Ryker.GitHub.PublicRepositories

  defmodule Answers do
    def request(_client, :get, "/repos/acme/down", nil, _headers) do
      send(self(), {:public_lookup, "acme/down"})
      {:error, {:delivery_transport_unavailable, :timeout}}
    end

    def request(_client, :get, "/repos/" <> slug, nil, _headers) do
      send(self(), {:public_lookup, slug})

      case slug do
        "former/compressor" ->
          moved("https://api.github.invalid/repositories/29759715")

        "former/secret" ->
          moved("https://api.github.invalid/repositories/3")

        "former/elsewhere" ->
          moved("https://other.invalid/repositories/29759715")

        "former/mismatch" ->
          moved("https://api.github.invalid/repositories/4")

        "skypjack/entt" ->
          {:ok, %{status: 200, headers: [], body: repository("skypjack/entt", 2, false)}}

        "acme/secret" ->
          {:ok, %{status: 200, headers: [], body: repository("acme/secret", 3, true)}}

        "acme/hidden" ->
          {:ok, %{status: 404, headers: [], body: %{"message" => "Not Found"}}}

        "acme/limited" ->
          {:ok, %{status: 403, headers: [], body: %{"message" => "API rate limit exceeded"}}}
      end
    end

    def request(_client, :get, "/repositories/29759715", nil, _headers) do
      {:ok,
       %{status: 200, headers: [], body: repository("current/compressor", 29_759_715, false)}}
    end

    def request(_client, :get, "/repositories/3", nil, _headers),
      do: {:ok, %{status: 200, headers: [], body: repository("current/secret", 3, true)}}

    def request(_client, :get, "/repositories/4", nil, _headers),
      do: {:ok, %{status: 200, headers: [], body: repository("current/different", 5, false)}}

    defp moved(location) do
      {:ok,
       %{
         status: 301,
         headers: [{"location", location}],
         body: %{"message" => "Moved Permanently"}
       }}
    end

    defp repository(name, id, private?),
      do: %{"full_name" => name, "id" => id, "private" => private?}
  end

  defmodule Held do
    def request(client, method, path, document, headers) do
      send(Config.fetch_env!(:lookup_observer), {:checking, self()})
      receive do: (:release -> Answers.request(client, method, path, document, headers))
    end
  end

  # Twenty-one Work turns depended on one broken companion. All concurrent
  # readers missed the backoff while the first GitHub response was in flight.
  test "simultaneous failures make one probe per credential" do
    Config.put_override(:lookup_observer, self())
    token = Ecto.UUID.generate()
    leader = held_lookup(token, "acme/limited")
    assert_receive {:checking, first}, 2_000
    waiters = for _ <- 1..5, do: held_lookup(token, "acme/limited")
    other = held_lookup(Ecto.UUID.generate(), "acme/limited")
    other_pid = other.pid
    assert_receive {:checking, ^other_pid}, 2_000
    refute_receive {:checking, _}
    send(first, :release)
    send(other_pid, :release)

    for task <- [leader, other | waiters] do
      assert Task.await(task) == {:error, {:github_api_error, 403}}
    end

    refute_received {:checking, _}
  end

  test "a finished or lost probe releases callers to verify their own grants in parallel" do
    Config.put_override(:lookup_observer, self())

    for outcome <- [:success, :killed] do
      token = Ecto.UUID.generate()
      owner = held_lookup(token, "skypjack/entt")
      assert_receive {:checking, _}, 2_000
      waiters = for _ <- 1..2, do: held_lookup(token, "skypjack/entt")
      refute_receive {:checking, _}

      case outcome do
        :success -> release_public(owner)
        :killed -> Task.shutdown(owner, :brutal_kill)
      end

      for task <- waiters do
        pid = task.pid
        assert_receive {:checking, ^pid}, 2_000
      end

      Enum.each(waiters, &release_public/1)
    end
  end

  defp release_public(task) do
    send(task.pid, :release)
    assert {:ok, %{id: 2}} = Task.await(task)
  end

  defp held_lookup(token, slug) do
    test = self()

    task =
      Task.async(fn ->
        send(test, :started)
        PublicRepositories.lookup("https://api.github.invalid", slug, token, Held)
      end)

    assert_receive :started, 2_000
    task
  end

  # Twenty-one unrelated turns spent 168 claims resolving the same unavailable
  # companion. A failed lookup can cool down, a public grant cannot be reused.
  test "only a failed public lookup holds off matching probes for the same credential" do
    api = "https://api.github.invalid"
    token = Ecto.UUID.generate()
    limited = {:error, {:github_api_error, 403}}

    for _ <- 1..21 do
      assert PublicRepositories.lookup(api, "acme/limited", token, Answers) == limited
    end

    assert_received {:public_lookup, "acme/limited"}
    refute_received {:public_lookup, "acme/limited"}

    assert PublicRepositories.lookup(api, "acme/limited", Ecto.UUID.generate(), Answers) ==
             limited

    assert_received {:public_lookup, "acme/limited"}

    assert PublicRepositories.lookup("https://other.invalid", "acme/limited", token, Answers) ==
             limited

    assert_received {:public_lookup, "acme/limited"}

    for _ <- 1..2 do
      assert {:ok, %{id: 29_759_715}} =
               PublicRepositories.lookup(api, "former/compressor", token, Answers)

      assert_received {:public_lookup, "former/compressor"}

      assert PublicRepositories.lookup(api, "acme/hidden", token, Answers) ==
               {:error, :not_public}

      assert_received {:public_lookup, "acme/hidden"}
    end
  end

  test "an interrupted lookup holds no transport detail and retries after its deadline" do
    api = "https://api.github.invalid"
    token = Ecto.UUID.generate()
    key = {api, "acme/down", Crypto.sha256_hex(token)}
    lookup = fn -> PublicRepositories.lookup(api, "acme/down", token, Answers) end

    assert lookup.() == {:error, {:delivery_transport_unavailable, :timeout}}
    assert_received {:public_lookup, "acme/down"}
    assert lookup.() == {:error, {:delivery_transport_unavailable, :backoff}}
    refute_received {:public_lookup, "acme/down"}

    assert :ets.update_element(PublicRepositories, key, {3, System.monotonic_time(:millisecond)})
    assert lookup.() == {:error, {:delivery_transport_unavailable, :timeout}}
    assert_received {:public_lookup, "acme/down"}
  end

  # A moved nested dependency stopped 96 unrelated turns that needed the same companion.
  test "a moved submodule is resolved by GitHub repository ID and checked for public access" do
    lookup = &PublicRepositories.lookup("https://api.github.invalid", &1, "token", Answers)

    assert lookup.("former/compressor") ==
             {:ok, %{full_name: "current/compressor", id: 29_759_715}}

    assert lookup.("former/secret") == {:error, :not_public}
    assert lookup.("former/elsewhere") == {:error, {:github_api_error, 301}}
    assert lookup.("former/mismatch") == {:error, {:github_protocol_error, :repository}}
  end

  test "a public repository is named as GitHub spells it, and anything else is told apart" do
    lookup = &PublicRepositories.lookup("https://api.github.invalid", &1, "token", Answers)

    assert lookup.("skypjack/entt") == {:ok, %{full_name: "skypjack/entt", id: 2}}
    assert lookup.("acme/secret") == {:error, :not_public}
    assert lookup.("acme/hidden") == {:error, :not_public}
    assert lookup.("acme/limited") == {:error, {:github_api_error, 403}}
    assert lookup.("../outside") == {:error, :not_public}
  end
end
