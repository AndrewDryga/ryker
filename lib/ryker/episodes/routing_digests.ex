defmodule Ryker.Episodes.RoutingDigests do
  @moduledoc """
  Host-maintained, source-backed summary of what one episode is about.

  A routing decision compares evidence. First and latest input previews are
  not evidence: the message that names the failing resource is usually in the
  middle. The digest keeps the objective, the latest material development,
  bounded searchable text drawn from every retained input, the identifiers
  those inputs actually contained, and its own coverage — so a stale digest
  says what it covers rather than inventing an up-to-date narrative.

  It is derived deterministically in the admitting transaction and rebuilt
  from retained inputs. The one exception is the title: a single line the Work
  turn that named the episode wrote, stored with that turn's id. It is Ryker's
  own name for the work, so routing reads it beside the source text, never as
  evidence for it.
  """
  alias Ryker.CanonicalJSON
  alias Ryker.Episodes.{Episode, Event, Origins, RoutingDigest}
  alias Ryker.GitHub
  alias Ryker.Ingress
  alias Ryker.Knowledge
  alias Ryker.Repo
  alias Ryker.Work

  @objective_bytes 1_024
  @development_bytes 1_024
  @search_bytes 8 * 1_024
  @maximum_anchors 64
  @maximum_conversations 32

  @doc """
  Builds a bounded OR query from the incoming text.

  Real operational messages contain URLs, run identifiers and alert names, so
  every term is quoted: an unquoted `https:` or `firing:1` is not a word, and
  one such message would otherwise fail the whole retrieval.
  """
  # Words that say nothing about which work a message belongs to: English
  # function words, and the conversational filler people type around a
  # question ("please", "see", "keep", "check"). Searching for them matched
  # unrelated work that happened to be phrased the same way.
  @filler ~w(
    about above after again against all also and any are aren't because been before being below
    between both but can can't cannot could couldn't did didn't does doesn't doing don't down
    during each few for from further had hadn't has hasn't have haven't having her here hers
    herself him himself his how into isn't it's its itself just let more most myself nor not now
    off once only other our ours ourselves out over own same she should shouldn't some such than
    that the their theirs them themselves then there these they this those through too under
    until very was wasn't were weren't what when where which while who whom why will with won't
    would wouldn't you your yours yourself yourselves
    please thanks thank hey hello okay yes yeah see look looks looking keep kept need needs want
    wants help check checking get got getting make made say said tell told know think like still
    keeps keeping since ago via per etc
    today yesterday tomorrow maybe one two new use using used thing things something anything
    everything way lot bit really actually quick quickly short explain question questions answer
    ryker don doesn didn isn wasn weren aren haven hasn hadn couldn wouldn shouldn won
  ) |> MapSet.new()

  @spec search_terms(String.t() | nil) :: String.t()
  def search_terms(text), do: text |> search_words() |> Enum.map_join(" | ", &"'#{&1}'")

  @doc """
  The words that query is made of, in the order the message used them: what
  a person reads when asking which words the search looked for.
  """
  @spec search_words(String.t() | nil) :: [String.t()]
  def search_words(text) do
    # Links are matched whole by the identifier search; as words they were
    # cut at 80 characters into fragments such as "bes/" that match nothing.
    text = (text || "") |> String.slice(0, 4_000) |> String.replace(~r{https?://\S+}u, " ")

    ~r/[\p{L}\p{N}][\p{L}\p{N}_.:\/-]{2,79}/u
    |> Regex.scan(text)
    |> List.flatten()
    |> Enum.map(&String.downcase/1)
    |> Enum.map(&String.trim_trailing(&1, "."))
    |> Enum.map(&String.trim(&1, ":"))
    |> Enum.map(&String.replace(&1, ~r/['\\]/, ""))
    |> Enum.reject(&(String.length(&1) < 3))
    |> Enum.uniq()
    |> Enum.reject(&MapSet.member?(@filler, &1))
    |> Enum.take(24)
  end

  @doc false
  @spec refresh_in_transaction(Episode.t(), Event.t()) :: :ok | {:error, term()}
  def refresh_in_transaction(%Episode{id: id}, %Event{kind: :input_admitted} = event) do
    previous =
      if event.sequence == 1,
        do: %RoutingDigest{},
        else: Repo.peek(RoutingDigest.Query.by_episode_id(id))

    {text, keys} = input_terms(input_content(event))

    if previous && appendable?(previous.search_text, text) do
      write(id, previous, [event], [text], [keys])
    else
      rebuild(id)
    end
  end

  def refresh_in_transaction(_episode, _event), do: :ok

  # Search text deduplicates entire inputs, including multiline ones. At a
  # possible duplicate or a partial UTF-8 boundary only the ledger can tell
  # where the original text ended. An already full prefix cannot change.
  defp appendable?(nil, _text), do: true
  defp appendable?(_stored, ""), do: true
  defp appendable?(stored, _text) when byte_size(stored) == @search_bytes, do: true

  defp appendable?(stored, text),
    do: byte_size(stored) <= @search_bytes - 4 and not String.contains?(stored, text)

  defp rebuild(id) do
    events =
      id
      |> Event.Query.by_episode_id()
      |> Event.Query.by_kind(:input_admitted)
      |> Event.Query.ordered_by_sequence()
      |> Event.Query.select_digest_inputs()
      |> Repo.all()

    case events do
      [] ->
        {:error, :no_inputs}

      _ ->
        {texts, identifiers} = events |> Enum.map(&input_terms(input_content(&1))) |> Enum.unzip()
        write(id, %RoutingDigest{}, events, texts, identifiers)
    end
  end

  defp write(id, previous, events, texts, identifiers) do
    latest = List.last(events)
    count = previous.input_count + length(events)

    attributes = %{
      episode_id: id,
      objective: previous.objective || bounded(hd(texts), @objective_bytes),
      latest_development: if(count > 1, do: bounded(List.last(texts), @development_bytes)),
      search_text: bounded(search_text([previous.search_text || "" | texts]), @search_bytes),
      anchor_keys: anchor_keys_for(previous.anchor_keys, identifiers),
      conversation_refs: conversation_refs(previous.conversation_refs, events),
      input_count: count,
      covered_through_sequence: latest.sequence,
      covered_through_at: latest.occurred_at,
      latest_revision: max(previous.latest_revision || 1, latest_revision(events))
    }

    now = DateTime.utc_now()
    row = attributes |> Map.put(:inserted_at, now) |> Map.put(:updated_at, now)

    # New text makes the request's vector stale; the embeddings worker
    # computes it again (`Ryker.Embeddings.Worker`).
    updates =
      attributes
      |> Map.drop([:episode_id])
      |> Map.merge(%{updated_at: now, embedding: nil, embedding_model: nil, embedded_at: nil})
      |> Map.to_list()

    case Repo.insert_all(RoutingDigest, [row],
           on_conflict: [set: updates],
           conflict_target: [:episode_id]
         ) do
      {1, _} -> :ok
      other -> {:error, {:persistence_failed, :episode_routing_digest, other}}
    end
  end

  @doc """
  Rebuilds every digest from its retained inputs, one transaction each, and
  returns how many it rebuilt. Admissions normally extend the existing
  digest. Run this after changing which kinds of identifiers are recognized.
  Titles stay; vectors are cleared for the embeddings worker to compute again.
  """
  @spec refresh_all() :: non_neg_integer()
  def refresh_all do
    RoutingDigest.Query.select_episode_ids()
    |> Repo.all()
    |> Enum.count(fn episode_id ->
      match?({:ok, :ok}, Repo.transaction(fn -> refresh(episode_id) end))
    end)
  end

  defp refresh(episode_id) do
    # Serialize an operator rebuild with admissions on this same episode.
    query =
      episode_id
      |> Episode.Query.by_id()
      |> Episode.Query.lock_for_update()
      |> Episode.Query.select_ids()

    with {:ok, _episode} <- Repo.fetch(query), :ok <- rebuild(episode_id) do
      :ok
    else
      _nothing -> Repo.rollback(:not_refreshed)
    end
  end

  @doc "Each episode's current title, for the episodes that have one."
  @spec titles([Ecto.UUID.t()]) :: %{Ecto.UUID.t() => String.t()}
  def titles([]), do: %{}

  def titles(episode_ids) do
    episode_ids
    |> RoutingDigest.Query.by_episode_ids()
    |> RoutingDigest.Query.select_titles()
    |> Repo.all()
    |> Map.new()
  end

  @doc """
  Adopts the title an accepted Work answer set, inside the transaction that
  accepts it.

  The accepted candidate's exact bytes are the source: a title of null keeps
  the current one, and an answer recorded before titles existed has none.
  """
  @spec accept_title_in_transaction(Episode.t(), Work.Turn.t()) :: :ok
  def accept_title_in_transaction(%Episode{id: episode_id} = episode, %Work.Turn{} = turn) do
    case accepted_title(turn) do
      nil ->
        :ok

      title ->
        now = Repo.now!()
        Ryker.Episodes.broadcast_episode_updated(episode)

        query =
          episode_id
          |> RoutingDigest.Query.by_episode_id()
          |> RoutingDigest.Query.without_title(title)

        Repo.update_all(query,
          set: [
            title: title,
            title_turn_id: turn.id,
            title_updated_at: now,
            updated_at: now,
            embedding: nil,
            embedding_model: nil,
            embedded_at: nil
          ]
        )

        :ok
    end
  end

  defp accepted_title(%Work.Turn{id: turn_id, candidate_attempt: attempt})
       when is_integer(attempt) do
    with {:ok, %Work.CandidateResponse{body: body}} when is_binary(body) <-
           Repo.fetch(Work.CandidateResponse.Query.by_attempt(turn_id, attempt)),
         {:ok, %{} = document} <- Jason.decode(body),
         {:ok, %Work.Final{title: title}} <- Work.Final.parse(document) do
      title
    else
      _unreadable -> nil
    end
  end

  defp accepted_title(_turn), do: nil

  @embedding_characters 2_000

  @doc """
  What a request's vector is computed from: Ryker's title for it, its opening
  and latest messages, then the rest of its messages, as far as they fit.
  """
  @spec embedding_text(RoutingDigest.t()) :: String.t()
  def embedding_text(%RoutingDigest{} = digest) do
    [digest.title, digest.objective, digest.latest_development, digest.search_text]
    |> Enum.reject(&(is_nil(&1) or &1 == ""))
    |> Enum.uniq()
    |> Enum.join("\n")
    |> String.slice(0, @embedding_characters)
  end

  @doc "Indexed keys for source-backed identity clues; never an authority or uniqueness claim."
  @spec anchor_keys([String.t()]) :: [String.t()]
  def anchor_keys(anchors) do
    anchors
    |> Enum.map(&Knowledge.KnowledgeAnchors.normalize/1)
    |> Enum.map(&CanonicalJSON.digest(%{"anchor" => &1}))
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc """
  What routing reads about one episode beyond its messages: the name Ryker gave
  it and how many messages and conversations it spans. The first and latest
  messages travel as the candidate's own messages, not again as digest text.
  """
  @spec document(RoutingDigest.t() | nil) :: map() | nil
  def document(nil), do: nil

  def document(%RoutingDigest{} = digest) do
    %{
      "conversations" => length(digest.conversation_refs),
      "message_count" => digest.input_count,
      "title" => digest.title
    }
  end

  defp search_text(texts) do
    texts
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.join("\n")
  end

  defp anchor_keys_for(previous, identifiers) do
    # Merging the smallest K keys with new keys preserves the smallest K.
    identifiers
    |> Enum.concat()
    |> Enum.uniq()
    |> anchor_keys()
    |> Enum.concat(previous)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.take(@maximum_anchors)
  end

  @doc """
  What one input names, as routing searches with it and remembers it: the identifiers in its
  words, and the links and alert labels it carries outside them (`RecallText.references/1`).
  """
  @spec input_terms(term()) :: {String.t(), [String.t()]}
  def input_terms(nil), do: {"", []}

  def input_terms(content) do
    text = Ingress.RecallText.from(content)
    %{links: links, labels: labels} = Ingress.RecallText.references(content)

    keys =
      [text, Enum.join(links, " ")]
      |> identifiers()
      |> Kernel.++(labels)
      |> Enum.uniq()
      |> Enum.take(64)

    {text, keys}
  end

  @doc """
  The links and identifiers in `texts` that each name one thing: URLs and
  UUIDs (`Ryker.Knowledge.KnowledgeAnchors.discover/1`), and the names
  operations gives things. Hosts and services numbered like pgsql-prod-01
  or ci-runner-3, run IDs like run-7f2a1c, versions like v2.14.0, alert
  rules like CheckoutLatencyHigh, pull requests and issues like #482,
  commit hashes, and domains like api.example.com.

  Andrew, 2026-09-30: routing's search is "rudimentary and won't actually
  work in real life". It matched only URLs and UUIDs as identifiers, so a
  message naming the failing host or run found its work by wording alone,
  behind unrelated work that happened to be running (the routing search
  benchmark ranked a shared run ID fifth).
  """
  @spec identifiers([String.t()]) :: [String.t()]
  def identifiers(texts) do
    texts = texts |> Enum.filter(&is_binary/1) |> Enum.take(16)

    (Enum.flat_map(Knowledge.KnowledgeAnchors.discover(texts), &link_forms/1) ++
       Enum.flat_map(texts, &names/1))
    |> Enum.uniq()
    |> Enum.take(64)
  end

  # Query parameters that only say when or how often a page was looked at.
  @viewing_parameters ~w(from to time refresh _g)

  # One thing is one identifier however it was linked (ID5, 2026-09-30): a pull request's files
  # or commits tab is the pull request, whose link also names it as #482, and a dashboard opened
  # over another time range is the same dashboard.
  # A pull request or issue is linked on the GitHub Ryker is connected to
  # (`Ryker.GitHub.web_url/0`), github.com or an enterprise's.
  defp link_forms(link) do
    web = GitHub.web_url()

    if String.starts_with?(link, web <> "/"),
      do: github_link_forms(link, web),
      else: page_link_forms(link)
  end

  defp github_link_forms(link, web) do
    case Regex.run(
           ~r{\A#{Regex.escape(web)}/([^/?#]+/[^/?#]+)/(pull|issues)/(\d+)(?=[/?#]|\z)},
           link
         ) do
      [_, repository, kind, number] ->
        ["#{web}/#{String.downcase(repository)}/#{kind}/#{number}", "##{number}"]

      nil ->
        [link]
    end
  end

  defp page_link_forms(link) do
    uri = URI.parse(link)

    with query when is_binary(query) <- uri.query,
         {:ok, parameters} <- decoded(query) do
      kept = Enum.reject(parameters, fn {name, _value} -> name in @viewing_parameters end)
      query = if kept == [], do: nil, else: URI.encode_query(kept)
      [URI.to_string(%{uri | query: query})]
    else
      _plain -> [link]
    end
  end

  defp decoded(query) do
    {:ok, URI.query_decoder(query) |> Enum.to_list()}
  rescue
    ArgumentError -> :error
  end

  # Words so common in operations text that they name nothing on their own.
  @generic_names ~w(utf-8 utf-16 x86_64 x86-64 ipv4 ipv6 base64 sha256 sha-256 http/1.1 http/2
    tls1.2 tls1.3 github.com gitlab.com google.com slack.com grafana.com amazonaws.com
    cloudflare.com localhost.localdomain)

  # Names sit near the top of what people and alerts write; scanning a pasted
  # log's full 64 KB for them cost seven times what links and UUIDs cost, on
  # every message a request receives.
  @names_characters 8_192

  defp names(text) do
    # Links and UUIDs are found whole above; read again here, a UUID's first block was also a
    # commit hash, so one UUID counted twice or three times (ID2, 2026-09-30).
    text =
      text
      |> String.slice(0, @names_characters)
      |> String.replace(~r{https?://\S+}u, " ")
      |> String.replace(~r/[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}/iu, " ")

    numbered =
      ~r/(?<![\p{L}\p{N}_.\/#-])[a-z][a-z0-9]*(?:[-_.][a-z0-9]+)+(?![\p{L}\p{N}_\/-])/iu
      |> Regex.scan(text)
      |> List.flatten()
      |> Enum.filter(&(String.length(&1) >= 5 and Regex.match?(~r/\d/, &1)))

    rules =
      ~r/(?<![\p{L}\p{N}])[A-Z][a-z]+(?:[A-Z][a-z0-9]+){2,}(?![\p{L}\p{N}])/u
      |> Regex.scan(text)
      |> List.flatten()

    references =
      ~r/(?<![\p{L}\p{N}&#])#\d{2,7}(?!\d)/u
      |> Regex.scan(text)
      |> List.flatten()

    # In either case: "!tft_update 37357FE72DED74EE prod" never matched (ID3, 2026-09-30).
    hashes =
      ~r/(?<![\p{L}\p{N}])[0-9a-f]{7,40}(?![\p{L}\p{N}])/iu
      |> Regex.scan(text)
      |> List.flatten()
      |> Enum.filter(&(Regex.match?(~r/\d/, &1) and Regex.match?(~r/[a-f]/i, &1)))

    domains =
      ~r/(?<![\p{L}\p{N}@.-])(?:[a-z0-9-]+\.)+(?:com|net|org|io|dev|app|co|cloud|ai|ua|es|de|uk|eu)(?![\p{L}\p{N}-])/iu
      |> Regex.scan(text)
      |> List.flatten()

    (numbered ++ rules ++ references ++ hashes ++ domains ++ unnumbered(text))
    |> Enum.map(&String.downcase/1)
    |> Enum.reject(&(&1 in @generic_names))
  end

  # Names read once shared identifiers count by how rare they are (ID1), so they no longer need a
  # digit, a "v" or three parts (ID8, 2026-09-30): an incident or ticket number, a bare version,
  # an alert named for what went wrong, a service named for what it is.
  @unnumbered [
    ~r/(?<![\p{L}\p{N}._\/#-])[1-9]\d{6,18}(?![\p{L}\p{N}._\/-])/u,
    ~r/(?<![\p{L}\p{N}.])\d+\.\d+\.\d+(?:-[0-9a-z]+(?:\.[0-9a-z]+)*)?(?![\p{L}\p{N}.])/iu,
    ~r/(?<![\p{L}\p{N}])(?:(?:High|Low)[A-Z][A-Za-z0-9]*|[A-Z][a-z]+(?:Down|Up|Full|Errors?|Failed|Failing|Missing|Latency|Stuck|Unavailable|Unreachable))(?![\p{L}\p{N}])/u,
    ~r/(?<![\p{L}\p{N}_.\/#-])[a-z][a-z0-9]*(?:-[a-z0-9]+)*-(?:api|service|svc|worker|web|db|proxy|gateway|server|app|job|cron|queue|cache|edge|frontend|backend|prod|production|staging|dev)(?![\p{L}\p{N}_\/-])/iu
  ]

  defp unnumbered(text),
    do: Enum.flat_map(@unnumbered, &(&1 |> Regex.scan(text) |> List.flatten()))

  defp conversation_refs(previous, events) do
    events
    |> Enum.map(&Origins.from_event/1)
    |> Enum.map(& &1.conversation_ref)
    |> Enum.concat(previous)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.take(@maximum_conversations)
  end

  defp latest_revision(events) do
    events
    |> Enum.map(&(&1.payload["revision"] || 1))
    |> Enum.max()
  end

  defp input_content(%Event{payload: %{"payload" => payload}}) when is_map(payload),
    do: Map.get(payload, "content", payload)

  defp input_content(%Event{payload: payload}) when is_map(payload), do: payload
  defp input_content(_event), do: nil

  defp bounded(text, limit) do
    if byte_size(text) <= limit, do: text, else: String.byte_slice(text, 0, limit)
  end
end
