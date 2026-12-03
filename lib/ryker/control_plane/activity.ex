defmodule Ryker.ControlPlane.Activity do
  @moduledoc "A bounded conversation-first inbox, including work not yet admitted."
  alias Ryker.ControlPlane.{Activity, ConversationProjection, PagedRelation, Paths}
  alias Ryker.ControlPlane.{RepositoryNames, Search, ShortTime, SlackMarkdown, UsageProjection}
  alias Ryker.ConversationRef
  alias Ryker.Episodes
  alias Ryker.InspectionRedactor
  alias Ryker.Repo
  alias Ryker.Slack

  @page_size 30

  @doc """
  Where a page's "this conversation" link leads: the chat itself for a direct
  conversation, or the Activity list for a conversation that holds more than
  one request. A conversation with one request has nowhere else to lead; the
  list would show only the page the reader came from.
  """
  @spec conversation_link(String.t() | nil, String.t() | nil, atom()) ::
          %{href: String.t(), label: String.t()} | nil
  def conversation_link(transport, conversation_ref, execution_mode \\ :live)

  def conversation_link(_transport, "control-plane:lab:" <> id, _execution_mode),
    do: %{href: Paths.conversation(id), label: "Open in Chat"}

  def conversation_link(transport, conversation_ref, execution_mode)
      when is_binary(transport) and is_binary(conversation_ref) do
    count =
      transport
      |> Episodes.Episode.Query.by_conversation(conversation_ref)
      |> Episodes.Episode.Query.by_execution_mode(execution_mode)
      |> Repo.aggregate(:count)

    if count > 1,
      do: %{
        href: conversation_path(transport, conversation_ref),
        label: "All #{count} requests in #{scope_phrase(conversation_ref)}"
      }
  end

  def conversation_link(_transport, _conversation_ref, _execution_mode), do: nil

  @doc """
  What a conversation's Activity scope is, in the words its links and chips
  use: a Slack channel, with its name once Slack has said it; a Slack direct
  message; or any other conversation, such as a chat or a pull request.

  "All 7 requests in this conversation" opened a channel's every thread and
  read as one thread (Andrew, 2026-10-16): a channel says it is one, and only
  a thread filter says thread.
  """
  @spec destination_scope(String.t() | nil) :: %{
          kind: :channel | :direct_message | :conversation,
          name: String.t() | nil
        }
  def destination_scope("slack:" <> _rest = ref) do
    case ConversationRef.parse_slack(ref) do
      {:ok, _workspace, <<prefix, _::binary>>} when prefix in [?C, ?G] ->
        %{kind: :channel, name: if(Slack.Names.named?(ref), do: Slack.Names.destination(ref))}

      {:ok, _workspace, "D" <> _channel} ->
        %{kind: :direct_message, name: nil}

      _other ->
        %{kind: :conversation, name: nil}
    end
  end

  def destination_scope(_ref), do: %{kind: :conversation, name: nil}

  @doc ~s(Where a conversation's requests are: "#emisar-test", "this channel" or "this direct message".)
  @spec scope_phrase(String.t() | nil) :: String.t()
  def scope_phrase(ref) do
    case destination_scope(ref) do
      %{kind: :channel, name: name} when is_binary(name) -> name
      %{kind: :channel} -> "this channel"
      %{kind: :direct_message} -> "this direct message"
      %{kind: :conversation} -> "this conversation"
    end
  end

  def conversation_path(transport, conversation, thread \\ nil) do
    params = %{
      "transport" => transport,
      "conversation" => conversation,
      "mode" => "all",
      "thread" => thread
    }

    Paths.query("/activity", params)
  end

  @doc """
  The conversations the Conversation filter offers, most recently active
  first, each named the way Chat and Slack name it: a chat by its title, a
  channel by its name. `conversation_name` is that name and
  `conversation_source` the word for where it is, which the filter's list
  shows side by side; `conversation_label` is both in one phrase, for the
  chip of a chosen one.
  """
  def conversation_filter_options do
    secrets = InspectionRedactor.configured_secrets()

    rows = DateTime.utc_now() |> Activity.Query.latest_per_conversation(500) |> Repo.all()

    chats =
      rows
      |> Enum.filter(&(&1.source == "control_plane"))
      |> Enum.map(& &1.conversation)
      |> ConversationProjection.titles()

    rows
    |> Enum.map(fn row ->
      name =
        if row.source == "control_plane",
          do: chats[row.conversation] || present(row, secrets).title,
          else: Slack.Names.destination(row.conversation)

      {row, name}
    end)
    |> distinguish_repeats()
    |> Enum.map(fn {row, name} ->
      %{
        source: row.source,
        transport: row.source,
        conversation_ref: row.conversation,
        conversation_label:
          if(row.source == "control_plane", do: "Direct conversation · " <> name, else: name),
        conversation_name: name,
        conversation_source: source_word(row.source),
        actor: nil,
        actor_kind: nil,
        workspace: nil
      }
    end)
  end

  defp source_word("control_plane"), do: "Chat"
  defp source_word("slack"), do: "Slack"
  defp source_word("github"), do: "GitHub"
  defp source_word(source), do: Episodes.Words.label(source)

  # Chats often share a title ("What Ryker does"), and four identical entries
  # could not be told apart; each repeat carries the time of its latest
  # message, in UTC like every time in the workspace.
  defp distinguish_repeats(labelled) do
    counts = Enum.frequencies_by(labelled, &elem(&1, 1))

    Enum.map(labelled, fn {row, label} ->
      if counts[label] > 1,
        do: {row, label <> " · " <> ShortTime.stamp(row.updated_at, DateTime.utc_now())},
        else: {row, label}
    end)
  end

  def request_titles([]), do: %{}

  def request_titles(refs) do
    refs = refs |> Enum.uniq() |> Enum.take(100)
    secrets = InspectionRedactor.configured_secrets()

    rows = DateTime.utc_now() |> Activity.Query.requests(refs) |> Repo.all()

    names = repository_names(rows)
    Map.new(rows, fn row -> {row.ref, row |> present(secrets) |> named(names)} end)
  end

  @doc """
  Names each row's episode the way the Activity page names it.

  A row with an `episode_ref` gains `request_title` and `request_conversation`
  when that episode is still on file; rows without one are returned as they are.
  """
  @spec with_request_titles([map()]) :: [map()]
  def with_request_titles(rows) do
    titles =
      rows
      |> Enum.map(&Map.get(&1, :episode_ref))
      |> Enum.reject(&is_nil/1)
      |> request_titles()

    Enum.map(rows, fn row ->
      case Map.get(titles, row[:episode_ref]) do
        nil ->
          row

        title ->
          Map.merge(row, %{request_title: title.title, request_conversation: title.conversation})
      end
    end)
  end

  @doc """
  One page of requests for the Activity list, and how many requests each of
  its views holds under the same search and filters.

  `views` counts the rows the Needs you (`"attention"`), In progress
  (`"running"`) and Finished (`"done"`) views list, so a count that links to a
  view always equals what that view shows.
  """
  def list(params) do
    mode = if params["mode"] in ~w(shadow all), do: params["mode"], else: "live"
    base_query = Activity.Query.rows(DateTime.utc_now())
    query = if mode == "all", do: base_query, else: Activity.Query.by_mode(base_query, mode)

    query =
      query
      |> criteria_filters(params)
      |> conversation_filters(params)
      |> UsageProjection.filter_activity(params)
      |> search(params["q"])

    views = view_counts(query)
    all_count = Enum.sum(Map.values(views))
    total = Map.get(views, params["filter"], all_count)

    page =
      PagedRelation.read(
        filter(query, params["filter"]),
        [desc: :updated_at, desc: :id],
        "page",
        params,
        page_size: @page_size,
        total: total
      )

    secrets = InspectionRedactor.configured_secrets()
    names = repository_names(page.items)

    %{
      items: Enum.map(page.items, &(&1 |> present(secrets) |> named(names))),
      total: page.total,
      page: page.page,
      pages: page.pages,
      mode: mode,
      searchable: all_count > 0 or Repo.exists?(base_query),
      views: views
    }
  end

  defp view_counts(query) do
    counted = query |> Activity.Query.bucket_counts() |> Repo.all() |> Map.new()

    Map.merge(%{"attention" => 0, "running" => 0, "done" => 0}, counted)
  end

  # An episode reads as the name Work gave it; before any turn has named it,
  # a scheduled run as its schedule and anything else as its first message.
  defp present(%{episode_title: title} = row, secrets) when is_binary(title) do
    item = present(%{row | episode_title: nil}, secrets)

    if generic_title?(title) and row.source_available,
      do: item,
      else: %{item | title: redacted(title, secrets, 240)}
  end

  defp present(row, secrets) do
    text = redacted(row.text, secrets, 12_000)
    source = source(row.source)
    subject = github_subject(row)
    kind = request_kind(row, subject, text)

    title =
      cond do
        is_binary(row.schedule_title) ->
          redacted(row.schedule_title, secrets, 240)

        text in [nil, ""] and not row.source_available ->
          "Message text no longer available"

        text in [nil, ""] or preview_marker?(text) ->
          source_title(row, source, subject, kind)

        true ->
          text
          |> SlackMarkdown.plain(Slack.Names.workspace_from_destination(row.conversation))
          |> String.slice(0, 200)
      end

    row
    |> Map.drop([
      :text,
      :ref,
      :conversation,
      :episode_state,
      :episode_title,
      :schedule_title,
      :task_kind,
      :github_request
    ])
    |> Map.merge(%{
      conversation: row.conversation,
      request_kind: kind,
      kind_label: kind_label(row.task_kind, kind, subject),
      title: title,
      source: source,
      href: Paths.request(row.id)
    })
  end

  defp generic_title?(title),
    do: preview_marker?(title) or Regex.match?(~r/^Run run-[[:alnum:]]+$/, title)

  defp preview_marker?(text),
    do: String.downcase(String.trim(text)) in ["(no preview available)", "[no preview available]"]

  defp source_title(%{source: "slack", conversation: ref}, _source, _subject, _kind),
    do: "Message in " <> scope_phrase(ref)

  defp source_title(_row, _source, {:pull_request, subject}, :review), do: "Review " <> subject
  defp source_title(_row, _source, {_kind, subject}, _request_kind), do: subject
  defp source_title(_row, source, nil, _kind), do: source <> " request"

  defp github_subject(%{source: "github", thread: thread}) when is_binary(thread) do
    case String.split(thread, ":", parts: 5) do
      ["github", _, "pull", number | _] -> github_number(number, :pull_request, "PR")
      ["github", _, "issue", number] -> github_number(number, :issue, "Issue")
      _other -> nil
    end
  end

  defp github_subject(_row), do: nil

  defp github_number(number, kind, label) do
    case Integer.parse(number) do
      {id, ""} when id > 0 -> {kind, "#{label} ##{id}"}
      _invalid -> nil
    end
  end

  defp request_kind(%{task_kind: "engineering"}, _subject, _text), do: :coding
  defp request_kind(%{task_kind: "incident"}, _subject, _text), do: :incident

  defp request_kind(%{schedule_title: title}, _subject, _text) when is_binary(title),
    do: :scheduled

  defp request_kind(%{github_request: "review"}, _subject, _text), do: :review
  defp request_kind(%{github_request: "coding"}, _subject, _text), do: :coding

  defp request_kind(row, subject, text) do
    # Only use the opening message, never the generated title. The text
    # recognizers are intentionally narrow so general discussion keeps its source icon.
    text = Regex.replace(~r/^(?:<@[[:alnum:]]+>[:,]?\s*)+/, text || "", "")

    cond do
      review_request?(text) -> :review
      coding_request?(text) -> :coding
      question?(text) -> :question
      subject -> elem(subject, 0)
      row.source in ~w(slack control_plane) -> :conversation
      true -> :integration
    end
  end

  @polite_request ~S"(?:please\s+)?(?:(?:can|could|would|will) you\s+)?"
  defp review_request?(text) do
    Regex.match?(~r/^#{@polite_request}(?:re-?)?review\b.*\b(?:pr|pull request|diff)\b/is, text)
  end

  defp coding_request?(text) do
    Regex.match?(
      ~r/^#{@polite_request}(?:fix|implement|refactor|add|update|remove|write)\b.*\b(?:code|tests?|bugs?|ci|branch|files?|function|implementation)\b/is,
      text
    )
  end

  defp question?(text) do
    String.ends_with?(text, ["?", "？"]) and
      Regex.match?(
        ~r/^(?:what|why|how|when|where|who|which|is|are|do|does|did|can|could|should|would|will)\b/i,
        text
      )
  end

  # Rows carry a repository's ref; a person reads its owner/repo name.
  defp repository_names(rows),
    do: if(Enum.any?(rows, & &1.repository), do: RepositoryNames.all(), else: %{})

  defp named(item, names), do: %{item | repository: RepositoryNames.name(names, item.repository)}

  defp redacted(text, secrets, max_bytes) do
    artifact = InspectionRedactor.artifact(text, secrets: secrets, max_bytes: max_bytes)
    if artifact.text, do: String.trim(artifact.text)
  end

  defp kind_label(task, kind, subject) do
    [purpose_label(task, kind), subject && elem(subject, 1)]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
    |> empty_as_nil()
  end

  defp empty_as_nil(""), do: nil
  defp empty_as_nil(label), do: label

  defp purpose_label("engineering", _kind), do: "Engineering task"
  defp purpose_label(_task, :incident), do: "Incident task"
  defp purpose_label(_task, :review), do: "Code review"
  defp purpose_label(_task, :question), do: "Question"
  defp purpose_label(_task, :coding), do: "Coding task"
  defp purpose_label(_task, :scheduled), do: "Scheduled run"
  defp purpose_label(_task, _kind), do: nil

  defp source("control_plane"), do: "Direct conversation"
  defp source("slack"), do: "Slack"
  defp source("github"), do: "GitHub"
  defp source(_), do: "Integration"

  defp filter(query, value) when value in ~w(attention running done),
    do: Activity.Query.by_bucket(query, value)

  defp filter(query, _), do: query

  defp conversation_filters(query, params) do
    Enum.reduce(
      [{"conversation", :conversation}, {"thread", :thread}, {"transport", :source}],
      query,
      fn
        {key, column}, query ->
          case params[key] do
            value when is_binary(value) and byte_size(value) in 1..512 ->
              Activity.Query.by_column(query, column, value)

            _ ->
              query
          end
      end
    )
  end

  defp criteria_filters(query, params) do
    Enum.reduce(~w(state repository), query, fn key, query ->
      case params[key] do
        value when is_binary(value) and value != "" -> criteria_filter(query, key, value)
        _ -> query
      end
    end)
  end

  defp criteria_filter(query, "state", value), do: Activity.Query.by_episode_state(query, value)

  # The repository the row shows; the filter matched the one the work checked
  # out, though the row showed the one its message came with (2026-10-04
  # review).
  defp criteria_filter(query, "repository", value),
    do: Activity.Query.by_repository(query, value)

  # What a row shows, as it shows it: the name Work gave the request, the
  # repository as owner/repo and the channel by its name. Refs alone missed
  # all three (2026-10-04 review).
  defp search(query, text) when is_binary(text) and byte_size(text) > 0 do
    Activity.Query.matching(
      query,
      Search.contains(text),
      repositories_named(text),
      Slack.Names.conversations_named(text)
    )
  end

  defp search(query, _), do: query

  # The names a row shows for its refs: a repository as owner/repo, a channel by its name.
  defp repositories_named(text) do
    needle = String.downcase(text)

    for {ref, name} <- RepositoryNames.all(),
        String.contains?(String.downcase(name), needle),
        do: ref
  end
end
