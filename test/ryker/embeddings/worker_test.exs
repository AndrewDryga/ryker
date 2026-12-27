defmodule Ryker.Embeddings.WorkerTest do
  # The embeddings worker keeps a vector beside each request's digest so
  # routing can search by meaning (`Ryker.Embeddings.Worker`). It writes a
  # vector only for the text it read, and leaves the rest waiting when the
  # server fails.
  use Ryker.DataCase, async: false
  import Ecto.Query
  alias Ryker.Embeddings.Worker
  alias Ryker.Episodes
  alias Ryker.Episodes.{Command, RoutingDigest}
  alias Ryker.Ingress.Input
  alias Ryker.Inspectors
  alias Ryker.Slack.Input, as: SlackInput

  @now ~U[2026-09-30 08:00:00.000000Z]

  setup do
    Repo.delete_all(RoutingDigest)
    :ok
  end

  test "one request is re-indexed when the configured model changes" do
    episode = admit!("Checkout returns 502 on the cart page")
    embed = fn texts, _options -> {:ok, Enum.map(texts, fn _ -> [1.0, 0.0] end)} end
    assert Worker.embed_next(options(embed)) == {:ok, 1}
    assert vector(episode) == {[1.0, 0.0], "bge-m3"}
    assert Worker.embed_next(%{options(embed) | model: "new-model"}) == {:ok, 1}
    assert vector(episode) == {[1.0, 0.0], "new-model"}
    assert Worker.embed_next(%{options(embed) | model: "new-model"}) == :idle
  end

  test "a delayed vector cannot overwrite a concurrent model change" do
    episode = admit!("Checkout returns 502 on the cart page")

    embed = fn _, _ ->
      Repo.update_all(RoutingDigest,
        set: [embedding: [0.0, 1.0], embedding_model: "other-model", embedded_at: @now]
      )

      {:ok, [[1.0, 0.0]]}
    end

    assert Worker.embed_next(options(embed)) == {:ok, 0}
    assert vector(episode) == {[0.0, 1.0], "other-model"}
  end

  test "every request without a vector gets one, then the worker has nothing to do" do
    checkout = admit!("Checkout returns 502 on the cart page")
    database = admit!("pgsql-prod-01 is unreachable")
    test = self()

    embed = fn texts, options ->
      send(test, {:asked, texts, options[:model]})

      {:ok,
       Enum.map(texts, fn text -> if text =~ "Checkout", do: [1.0, 0.0], else: [0.0, 1.0] end)}
    end

    assert Worker.embed_next(options(embed)) == {:ok, 2}
    assert_received {:asked, texts, "bge-m3"}

    assert Enum.sort(texts) == [
             "Checkout returns 502 on the cart page",
             "pgsql-prod-01 is unreachable"
           ]

    assert vector(checkout) == {[1.0, 0.0], "bge-m3"}
    assert vector(database) == {[0.0, 1.0], "bge-m3"}
    assert Worker.embed_next(options(embed)) == :idle
  end

  # On the CPU, bge-m3 took 27.6 s for sixteen digests of 2,000 characters
  # beside Compose's other models, against the batch's 30 s. A batch that
  # never answers in time is asked again every minute, and no digest behind it
  # ever gets a vector.
  test "a backlog is embedded a few digests at a time, so a server on the CPU answers in time" do
    for index <- 1..6, do: admit!("Request #{index}: checkout returns 502 on the cart page")
    test = self()

    embed = fn texts, _options ->
      send(test, {:asked, length(texts)})
      {:ok, Enum.map(texts, fn _text -> [1.0, 0.0] end)}
    end

    assert Worker.embed_next(options(embed)) == {:ok, 4}
    assert Worker.embed_next(options(embed)) == {:ok, 2}
    assert Worker.embed_next(options(embed)) == :idle
    assert_received {:asked, 4}
    assert_received {:asked, 2}
  end

  test "a request whose text changed while its vector was computed keeps waiting for the new one" do
    episode = admit!("Checkout returns 502 on the cart page")

    embed = fn texts, _options ->
      Repo.update_all(from(digest in RoutingDigest, where: digest.episode_id == ^episode.id),
        set: [updated_at: DateTime.add(@now, 60, :second)]
      )

      {:ok, Enum.map(texts, fn _text -> [1.0, 0.0] end)}
    end

    assert Worker.embed_next(options(embed)) == {:ok, 0}
    assert vector(episode) == {nil, nil}
  end

  test "a server that fails leaves every request waiting" do
    episode = admit!("Checkout returns 502 on the cart page")
    embed = fn _texts, _options -> {:error, :unreachable} end

    assert Worker.embed_next(options(embed)) == {:error, :unreachable}
    assert vector(episode) == {nil, nil}
  end

  defp options(embed), do: %{url: "http://embed.test", model: "bge-m3", embed: embed}

  defp vector(episode) do
    Repo.one!(
      from(digest in RoutingDigest,
        where: digest.episode_id == ^episode.id,
        select: {digest.embedding, digest.embedding_model}
      )
    )
  end

  defp admit!(text) do
    unique = System.unique_integer([:positive])

    {:ok, input} =
      SlackInput.new(%{
        actor: %{kind: :user, ref: "UALICE"},
        channel_ref: "CDEVOPS",
        content: %{"text" => text},
        event_kind: :message,
        event_ref: "Ev-embed-#{unique}",
        message_ref: "#{1_790_000_000 + unique}.000100",
        occurred_at: @now,
        revision: 1,
        thread_ref: nil,
        workspace_ref: "TEMBED"
      })

    id = Ecto.UUID.generate()

    {:ok, transition} =
      Episodes.apply(%Command.AdmitInput{
        actor_ref: Input.actor_ref(input),
        destination: input.destination,
        episode_id: id,
        episode_key: "embed:#{id}",
        linked_episode_id: nil,
        native_input_id: input.native_input_id,
        occurred_at: @now,
        payload: Input.document(input),
        revision: 1,
        turn_ref: "turn:#{id}"
      })

    _digest = Inspectors.routing_digest(id)
    transition.episode
  end
end
