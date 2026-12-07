defmodule Ryker.ControlPlane.ConversationMemory do
  @moduledoc """
  The Learned page's read model: searchable, source-linked topics and
  conversation summaries, one topic's update history with each update linked
  to the learning card on the Timeline that wrote it, the source messages
  behind a record, and the relearning picker for a topic whose sources are
  gone.
  """
  alias Ryker.Continuity
  alias Ryker.ControlPlane.{Activity, Learned, LearningActivity, LearningRequests, Search}
  alias Ryker.ControlPlane.{PagedRelation, Paths, RepositoryNames}
  alias Ryker.ConversationRef
  alias Ryker.Episodes
  alias Ryker.InspectionRedactor
  alias Ryker.Knowledge
  alias Ryker.Learning
  alias Ryker.Memories
  alias Ryker.Repo
  alias Ryker.Slack

  @page_size 30
  @history_size 50
  @expired_text "Saved text expired under the conversation memory retention policy."
  @forgotten_text "Forgotten. Ryker no longer uses it and does not learn from the messages it came from."
  @query_keys ~w(kind q page item history_page related_to rebuild_q rebuild_page)

  @doc "The query keys the Learned page reads."
  def query_keys, do: @query_keys

  @doc """
  What forgetting a topic (`{:knowledge, id}`) or a fact (`{:memory, ref}`)
  would take with it, by topic title: the topics forgotten with it and those
  that stop being used until they are relearned. A topic's own title comes
  with it; a missing or already forgotten one is `:error`.
  """
  @spec forgetting({:knowledge, String.t()} | {:memory, String.t()}) ::
          {:ok, %{optional(:title) => String.t(), forgotten: [String.t()], relearn: [String.t()]}}
          | :error
  def forgetting({:knowledge, id}) do
    secrets = InspectionRedactor.configured_secrets()

    with {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, %Knowledge.ConversationKnowledge{forgotten_at: nil} = topic} <-
           Repo.fetch(Knowledge.ConversationKnowledge.Query.by_id(id)) do
      outcome = Memories.Forgetting.preview_topic(id)

      {:ok,
       %{
         title: knowledge_title(topic, secrets),
         forgotten: topic_titles(outcome.forgotten, secrets),
         relearn: topic_titles(outcome.relearn, secrets)
       }}
    else
      _missing_or_forgotten -> :error
    end
  end

  def forgetting({:memory, ref}) when is_binary(ref) do
    secrets = InspectionRedactor.configured_secrets()

    active =
      ref
      |> Memories.MemoryEntry.Query.by_ref()
      |> Memories.MemoryEntry.Query.active()
      |> Repo.fetch()

    case active do
      {:ok, %Memories.MemoryEntry{} = fact} ->
        outcome = Memories.Forgetting.preview_fact(fact)

        {:ok,
         %{
           forgotten: topic_titles(outcome.forgotten, secrets),
           relearn: topic_titles(outcome.relearn, secrets)
         }}

      {:error, :not_found} ->
        :error
    end
  end

  def forgetting(_subject), do: :error

  defp topic_titles([], _secrets), do: []

  defp topic_titles(ids, secrets) do
    ids
    |> Knowledge.ConversationKnowledge.Query.by_ids()
    |> Knowledge.ConversationKnowledge.Query.ordered_by_recently_updated()
    |> Repo.all()
    |> Enum.map(&knowledge_title(&1, secrets))
  end

  def project(%{"kind" => "usage"}) do
    %{kind: "usage", usage: Repo.one!(Learned.Query.briefing_usage())}
  end

  def project(params) do
    InspectionRedactor.with_configured_secrets(fn -> project_items(params) end)
  end

  defp project_items(params) do
    secrets = InspectionRedactor.configured_secrets()
    source_parent = source_parent(params["related_to"], secrets)

    kind = selected_kind(params["kind"], source_parent)
    search = Search.term(params["q"]) || ""
    selected = selected_id(params["item"])

    checking? = Map.get(params, :checking_summary_history, false)
    query = listed(kind, source_parent, search, selected, checking?)

    {counts, page} = read_page(query, kind, search, selected, params)
    items = page.items
    ids = items |> Enum.map(& &1.source_episode_id) |> Enum.reject(&is_nil/1)
    lookup = lookup(items, ids)
    topics = if kind == "knowledge", do: items, else: []

    available_ids = if kind == "knowledge", do: available_ids(items), else: MapSet.new()
    source_counts = source_counts(topics)
    history = history(selected, kind, secrets, params)

    %{
      counts: counts,
      kind: kind,
      q: search,
      related_to: if(source_parent, do: source_parent.ref),
      source_parent: source_parent,
      page: page.page,
      pages: page.pages,
      total: page.total,
      selected: selected,
      rebuild: rebuild(selected, kind, available_ids, params),
      history: history.items,
      history_page: history.page,
      history_pages: history.pages,
      items:
        Enum.map(
          items,
          &listed_item(&1, lookup, secrets, %{
            checking?: checking?,
            available: available_ids,
            counts: source_counts,
            selected: selected
          })
        )
    }
  end

  defp read_page(query, kind, _search, selected, _params)
       when kind in ["context", "knowledge"] and is_binary(selected) do
    items = Repo.all(query)
    {nil, %{page: 1, pages: 1, items: items, total: length(items)}}
  end

  defp read_page(query, kind, search, _selected, params) do
    counts = %{
      context: Repo.aggregate(Continuity.ConversationSummary.Query.all(), :count),
      knowledge: Repo.aggregate(Knowledge.ConversationKnowledge.Query.all(), :count)
    }

    page_options =
      case {kind, search} do
        {"knowledge", ""} -> [total: counts.knowledge]
        {"context", ""} -> [total: counts.context]
        _filtered -> []
      end

    order = [desc: :updated_at, desc: :id]
    order = if kind == "knowledge", do: [asc: :history_only] ++ order, else: order

    page =
      PagedRelation.read(
        query,
        order,
        "page",
        params,
        [{:page_size, @page_size} | page_options]
      )

    {counts, page}
  end

  defp listed_item(%Knowledge.ConversationKnowledge{} = row, lookup, secrets, sources) do
    {count, direct, oldest} = Map.get(sources.counts, row.id, {0, 0, nil})

    reference =
      Learning.LearningSources.knowledge_reference(
        row.id,
        row.source_generation,
        row.version
      )

    oldest =
      if row.source_dependencies == [reference],
        do: oldest,
        else: Learning.LearningSources.oldest(row.source_dependencies, oldest)

    row
    |> base(lookup, expires_at(oldest))
    |> Map.merge(preview(row, secrets))
    |> Map.merge(%{
      available: MapSet.member?(sources.available, row.id),
      withheld: not Knowledge.safe_for_briefing?([row.topic_key, row.state]),
      source_count: count,
      source_path: source_path("knowledge", row.id, count),
      history_only: row.history_only,
      work_session_count:
        if(sources.selected == row.id, do: Repo.one!(Learned.Query.work_sessions(row.id))),
      direct_source_count: direct,
      inherited_source_count: count - direct,
      version: row.version
    })
  end

  defp listed_item(%Continuity.ConversationSummary{} = row, lookup, secrets, %{
         checking?: true,
         selected: nil
       }) do
    Map.merge(base(row, lookup, nil), summary_preview(row, secrets, :checking))
  end

  defp listed_item(%Continuity.ConversationSummary{} = row, lookup, secrets, %{selected: nil}) do
    # The directory shows the handover's update time and recall warning. Its
    # original message times, source links and expiry belong to its own page.
    Map.merge(base(row, lookup, nil), preview(row, secrets))
  end

  defp listed_item(%Continuity.ConversationSummary{} = row, lookup, secrets, _sources) do
    item(row, lookup, secrets)
  end

  defp listed_item(row, lookup, secrets, _sources), do: item(row, lookup, secrets)

  @doc """
  Presents learned rows the way `/memory/learned` does: sanitized state, safe
  titles, source links and retention, never a raw payload or dependency list.
  """
  @spec present([struct()]) :: [map()]
  def present(rows) when is_list(rows) do
    ids = rows |> Enum.map(& &1.source_episode_id) |> Enum.reject(&is_nil/1)
    lookup = lookup(rows, ids)
    secrets = InspectionRedactor.configured_secrets()
    Enum.map(rows, &item(&1, lookup, secrets))
  end

  @doc "Channel list rows show the saved text and recall warning. Source timestamps and expiry belong to the detail page."
  def channel_rows(rows) do
    request_ids =
      rows |> Enum.map(& &1.source_episode_id) |> Enum.reject(&is_nil/1) |> episode_keys()

    secrets = InspectionRedactor.configured_secrets()

    Enum.map(rows, fn row ->
      path =
        if Map.has_key?(request_ids, row.source_episode_id),
          do: Paths.request(row.source_episode_id)

      Map.put(preview(row, secrets), :request_path, path)
    end)
  end

  @doc "The saved titles and excerpts for a channel's overview, without checking source history."
  def channel_previews([]), do: []

  def channel_previews(rows) do
    secrets = InspectionRedactor.configured_secrets()
    Enum.map(rows, &channel_preview(&1, secrets))
  end

  defp channel_preview(%Knowledge.ConversationKnowledge{} = topic, secrets) do
    Map.merge(preview(topic, secrets), %{
      id: topic.id,
      path: topic_path(topic.id),
      updated_at: topic.updated_at,
      available: nil
    })
  end

  defp channel_preview(%Continuity.ConversationSummary{} = summary, secrets) do
    Map.merge(continuity_state(summary.state, secrets), %{
      ref: summary.ref,
      path: summary_path(summary.id),
      thread_ref: summary.thread_ref,
      repository_ref: summary.repository_ref,
      updated_at: summary.updated_at
    })
  end

  # The human-readable heading, text and fact groups of one continuity state.
  @spec continuity_state(term(), [String.t()]) :: %{
          title: String.t(),
          text: String.t(),
          groups: [{String.t(), [String.t()]}]
        }
  defp continuity_state(state, secrets) do
    state = InspectionRedactor.document(state, secrets)

    %{
      title:
        List.first(state["active_topics"] || []) || state["purpose"] || "Conversation summary",
      text: state["situation"] || state["goal"] || "",
      groups: summary_groups(state)
    }
  end

  defp episode_keys([]), do: %{}

  defp episode_keys(ids) do
    ids
    |> Episodes.Episode.Query.by_ids()
    |> Episodes.Episode.Query.select_id_keys()
    |> Repo.all()
    |> Map.new()
  end

  # A forgotten topic is not offered for relearning: the person asked Ryker to
  # stop knowing it.
  defp rebuild(id, "knowledge", available_ids, params) when is_binary(id) do
    if not MapSet.member?(available_ids, id) and not forgotten?(id) do
      options = %{
        page: PagedRelation.requested(params, "rebuild_page"),
        q: Search.term(params["rebuild_q"]) || ""
      }

      case Learning.Rebuilds.preview(id, options) do
        {:ok, preview} -> preview
        {:error, _} -> nil
      end
    end
  end

  defp rebuild(_, _, _, _), do: nil

  defp forgotten?(id) do
    id
    |> Knowledge.ConversationKnowledge.Query.by_id()
    |> Knowledge.ConversationKnowledge.Query.forgotten()
    |> Repo.exists?()
  end

  # The operator can inspect withdrawn history, but its recall label must apply
  # the same inherited-source visibility and retention fences as model recall.
  @doc false
  def available_ids(items) do
    items
    |> Enum.reject(&(&1.state["retention"] == "pruned"))
    |> Enum.group_by(&{&1.transport, &1.conversation_ref, &1.repository_ref})
    |> Enum.flat_map(&available_group/1)
    |> MapSet.new()
  end

  defp available_group({{transport, conversation, repository}, items}) do
    destination = %{
      destination_transport: transport,
      destination_conversation_ref: conversation,
      destination_thread_ref: nil
    }

    ids = Enum.map(items, & &1.id)

    case Continuity.destination_context(destination, repository) do
      {:ok, scope} ->
        scope |> Knowledge.availability_query(ids) |> Repo.all()

      _ ->
        []
    end
  end

  defp source_parent("knowledge:" <> id, secrets) do
    with id when is_binary(id) <- selected_id(id),
         {:ok, %Knowledge.ConversationKnowledge{} = knowledge} <-
           Repo.fetch(Knowledge.ConversationKnowledge.Query.by_id(id)) do
      title = knowledge_title(knowledge, secrets)

      %{
        back_label: title,
        back_path: topic_path(id),
        ref: "knowledge:#{id}",
        source_ids: source_ids(knowledge.source_dependencies),
        direct_ids: Repo.all(Learned.Query.direct_source_ids(knowledge)),
        title: title
      }
    else
      _ -> nil
    end
  end

  defp source_parent("context:" <> id, secrets) do
    with id when is_binary(id) <- selected_id(id),
         {:ok, %Continuity.ConversationSummary{} = summary} <-
           Repo.fetch(Continuity.ConversationSummary.Query.by_id(id)) do
      %{
        back_label: "Conversation summaries",
        back_path: "/memory/learned?kind=context#summary-#{id}",
        ref: "context:#{id}",
        source_ids: source_ids(summary.source_dependencies),
        title: continuity_state(summary.state, secrets).title
      }
    else
      _ -> nil
    end
  end

  defp source_parent(_, _), do: nil

  defp source_ids(dependencies) do
    dependencies |> Learning.LearningSources.expand() |> observation_ids()
  end

  defp observation_ids(nil), do: []

  defp observation_ids(roots) do
    roots
    |> Enum.map(&selected_id(&1["observation_id"]))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  @doc "Where one learned topic opens: its full text, history and sources."
  def topic_path(id), do: Paths.query("/memory/learned", %{"item" => id})

  @doc "Where the topic a `knowledge:<id>` source ref names opens; nil for any other ref."
  @spec knowledge_path(term()) :: String.t() | nil
  def knowledge_path("knowledge:" <> id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> topic_path(id)
      :error -> nil
    end
  end

  def knowledge_path(_ref), do: nil

  @doc "Where one conversation summary's page is."
  @spec summary_path(String.t()) :: String.t()
  def summary_path(id),
    do: Paths.query("/memory/learned", %{"kind" => "context", "item" => id})

  defp source_path(_kind, _id, 0), do: nil

  defp source_path(kind, id, _count) do
    "/memory/learned?" <>
      Paths.encode_query(%{"kind" => "sources", "related_to" => "#{kind}:#{id}"})
  end

  defp selected_kind(value, _) when value in ["knowledge", "context"], do: value
  defp selected_kind("sources", %{}), do: "sources"
  defp selected_kind(_, _), do: "knowledge"

  # The rows the page lists: one kind, searched, or only the selected item
  # when one is open.
  defp listed("context", source_parent, text, nil, true) do
    "context"
    |> kind_query(source_parent)
    |> search("context", text)
    |> Learned.Query.summary_directory()
  end

  defp listed(kind, source_parent, search, selected, _checking?) do
    query = kind |> kind_query(source_parent) |> search(kind, search)

    if selected && kind in ["knowledge", "context"],
      do: Learned.Query.only(query, selected),
      else: query
  end

  defp kind_query("sources", %{source_ids: ids, direct_ids: direct}),
    do: Learned.Query.notes(ids) |> Learned.Query.direct_first(direct)

  defp kind_query("sources", %{source_ids: ids}), do: Learned.Query.notes(ids)
  defp kind_query(kind, _parent), do: Learned.Query.items(kind)

  defp search(query, _kind, ""), do: query
  defp search(query, kind, text), do: Learned.Query.matching(query, kind, text)

  # The requests rows came from, and the names of the repositories they used.
  defp lookup(rows, episode_ids),
    do: %{
      episodes: episode_keys(episode_ids),
      names: if(Enum.any?(rows, & &1.repository_ref), do: RepositoryNames.all(), else: %{})
    }

  defp item(%Learning.ConversationObservation{} = note, lookup, secrets) do
    state = InspectionRedactor.document(note.note, secrets)

    base(note, lookup)
    |> Map.merge(%{
      title: Enum.join(state["topics"] || [], " · "),
      text:
        String.trim_trailing(state["summary"] || "", " Source: message #{note.source_input_id}."),
      at: note.occurred_at,
      source_at: note.occurred_at,
      groups: [],
      source: source_message(note)
    })
  end

  defp item(%Knowledge.ConversationKnowledge{} = knowledge, lookup, secrets) do
    Map.merge(base(knowledge, lookup), preview(knowledge, secrets))
  end

  defp item(%Continuity.ConversationSummary{} = summary, lookup, secrets) do
    roots = Learning.LearningSources.canonical_roots(summary.source_dependencies)
    warning = summary_history_warning(summary.source_dependencies, roots)

    # Even an unordered historical receipt list can link to inspectable evidence.
    ids =
      if is_nil(roots), do: source_ids(summary.source_dependencies), else: observation_ids(roots)

    count = length(ids)

    expiry =
      if is_nil(warning),
        do: expires_at(Learning.LearningSources.oldest_from_roots(roots, summary.updated_at))

    base(summary, lookup, expiry)
    |> Map.merge(summary_preview(summary, secrets, warning))
    |> Map.merge(%{
      source_at: if(is_nil(warning), do: summary_source_at(roots)),
      source_count: count,
      source_path: source_path("context", summary.id, count)
    })
  end

  defp preview(%Knowledge.ConversationKnowledge{} = knowledge, secrets) do
    state = InspectionRedactor.document(knowledge.state, secrets)

    %{
      title: if(knowledge.forgotten_at, do: "Forgotten knowledge", else: knowledge_title(state)),
      text: if(knowledge.forgotten_at, do: @forgotten_text, else: knowledge_text(state)),
      forgotten_at: knowledge.forgotten_at,
      groups: [],
      source: nil,
      at: knowledge.updated_at,
      source_at: knowledge.latest_source_at
    }
  end

  defp preview(%Continuity.ConversationSummary{} = summary, secrets) do
    sources = summary.source_dependencies

    summary_preview(
      summary,
      secrets,
      summary_history_warning(sources, Learning.LearningSources.canonical_roots(sources))
    )
  end

  defp summary_preview(summary, secrets, warning) do
    Map.merge(continuity_state(summary.state, secrets), %{
      source: nil,
      recall_warning: warning,
      maintenance_error: LearningActivity.error(summary.compaction_error_code),
      maintenance_retry_at: summary.compaction_retry_at
    })
  end

  defp knowledge_title(%Knowledge.ConversationKnowledge{forgotten_at: %DateTime{}}, _secrets),
    do: "Forgotten knowledge"

  defp knowledge_title(%Knowledge.ConversationKnowledge{} = knowledge, secrets),
    do: knowledge.state |> InspectionRedactor.document(secrets) |> knowledge_title()

  defp knowledge_title(state) do
    if state["retention"] == "pruned",
      do: "Expired knowledge",
      else: state["title"] || "Conversation knowledge"
  end

  defp summary_source_at(dependencies) do
    # Read original event time only from the exact retained revision. A source
    # edited since the handover must not substitute today's message timestamp.
    dependencies
    |> Ryker.CanonicalJSON.encode!()
    |> Learned.Query.latest_source_at()
    |> Repo.peek()
  end

  defp summary_groups(state) do
    for {key, label} <- [
          {"decisions", "Decisions"},
          {"open_loops", "Open work"},
          {"unresolved_questions", "Open questions"}
        ],
        values = state[key],
        is_list(values) and values != [],
        do: {label, values}
  end

  @doc "Check recall warnings for the exact summary rows currently displayed."
  def summary_warnings(ids) do
    ids
    |> Learned.Query.summary_histories()
    |> Repo.all()
    |> Map.new(fn {id, updated_at, sources} ->
      {{id, updated_at},
       summary_history_warning(sources, Learning.LearningSources.canonical_roots(sources))}
    end)
  end

  defp summary_history_warning(sources, roots) do
    cond do
      not Learning.LearningSources.sourced?(sources) -> :missing_source_history
      is_nil(roots) -> :invalid_source_history
      true -> nil
    end
  end

  defp source_counts([]), do: %{}

  defp source_counts(ids), do: ids |> Learned.Query.source_counts() |> Repo.all() |> Map.new()

  defp selected_id(value) when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, ^value} -> value
      _ -> nil
    end
  end

  defp selected_id(_), do: nil

  defp history(nil, _, _, _), do: %{items: [], page: 1, pages: 1}

  defp history(id, "knowledge", secrets, params) do
    erased_text = if forgotten?(id), do: @forgotten_text, else: @expired_text

    page =
      PagedRelation.read(
        Learned.Query.history(id),
        [desc: :version],
        "history_page",
        params,
        page_size: @history_size
      )

    learned = learning_paths(Enum.map(page.items, &elem(&1, 0)))

    items =
      Enum.map(page.items, fn {revision, transport, conversation, message} ->
        state = InspectionRedactor.document(revision.state, secrets)

        %{
          version: revision.version,
          at: revision.inserted_at,
          source_at: revision.source_at,
          text: knowledge_text(state, erased_text),
          source_input_id: revision.source_input_id,
          learning_path: Map.get(learned, revision.source_result_ref),
          source:
            source_message(%{
              transport: transport,
              conversation_ref: conversation,
              source_message_ref: message
            })
        }
      end)

    %{items: items, page: page.page, pages: page.pages}
  end

  defp history(_, _, _, _), do: %{items: [], page: 1, pages: 1}

  # How each update was learned: the learning card of the attempt whose exact
  # applied response wrote it, by the reference the update recorded. A
  # reference to any other attempt, or to a response that is not the one
  # applied, links nowhere.
  defp learning_paths(revisions) do
    references =
      for %{source_result_ref: ref} <- revisions,
          [_, id, digest] <- [learning_reference(ref)],
          into: %{},
          do: {ref, {id, digest}}

    ids = references |> Map.values() |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

    runs =
      if ids == [],
        do: [],
        else:
          ids
          |> Learning.LearningRun.Query.by_ids()
          |> Learning.LearningRun.Query.by_status(:applied)
          |> Learning.LearningRun.Query.select_result_digests()
          |> Repo.all()

    paths = LearningRequests.paths(runs)
    digests = Map.new(runs, &{&1.id, &1.result_sha256})

    for {ref, {id, digest}} <- references,
        digests[id] == digest,
        path = paths[id],
        is_binary(path),
        into: %{},
        do: {ref, path}
  end

  defp learning_reference(value) when is_binary(value) do
    Regex.run(
      ~r/\Alearning:([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}):([0-9a-f]{64})\z/,
      value
    )
  end

  defp learning_reference(_value), do: nil

  defp knowledge_text(state, erased_text \\ @expired_text)
  defp knowledge_text(%{"retention" => "pruned"}, erased_text), do: erased_text
  defp knowledge_text(state, _erased_text), do: state["summary"] || ""

  defp base(item, lookup) do
    oldest = Learning.LearningSources.oldest(item.source_dependencies, item.updated_at)
    base(item, lookup, expires_at(oldest))
  end

  defp base(item, lookup, expiry) do
    %{
      id: item.id,
      conversation: Slack.Names.destination(item.conversation_ref),
      workspace: Slack.Names.workspace_from_destination(item.conversation_ref),
      conversation_path: Activity.conversation_path(item.transport, item.conversation_ref),
      at: item.updated_at,
      changed_at: item.updated_at,
      source_at: nil,
      expires_at: expiry,
      repository: RepositoryNames.name(lookup.names, item.repository_ref),
      request_path:
        if(Map.has_key?(lookup.episodes, item.source_episode_id),
          do: Paths.request(item.source_episode_id)
        )
    }
  end

  defp expires_at(nil), do: nil

  defp expires_at(updated_at) do
    case Learning.LearningSources.retention_seconds() do
      seconds when is_integer(seconds) -> DateTime.add(updated_at, seconds)
      nil -> nil
    end
  end

  @doc false
  def source_message(
        %{
          transport: "slack",
          conversation_ref: conversation,
          source_message_ref: ref
        } = item
      )
      when is_binary(conversation) and is_binary(ref) do
    case ConversationRef.parse_slack(conversation) do
      {:ok, workspace, channel} ->
        Slack.archive_url(workspace, channel, ref, Map.get(item, :thread_ref))

      :error ->
        nil
    end
  end

  def source_message(%{
        transport: "control_plane",
        conversation_ref: "control-plane:lab:" <> id
      }),
      do: Paths.conversation(id)

  def source_message(_), do: nil
end
