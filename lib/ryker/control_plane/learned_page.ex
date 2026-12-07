defmodule Ryker.ControlPlane.LearnedPage do
  @moduledoc """
  Learned (`/memory/learned`): the topics Ryker keeps current by reading
  conversations, and the summaries it saves when work in a conversation ends,
  each with the messages it learned from.

  Each topic's row opens its sub-page (`heading/1` gives the shell its title
  and the way back to all topics): whether Ryker uses it, its full text, its
  facts, the picker that relearns it from messages a person chooses when its
  own messages are gone, its update history, each update with the message it
  came from and the learning card on the Timeline that wrote it, and
  forgetting it, last. A record's source messages are a sub-page the
  same way, leading back to the record they support. An open page redraws
  when a topic, a summary or what they were learned from changes
  (`subscriptions/0`).
  """
  use Phoenix.Component
  import Ryker.ControlPlane.Components, only: [action_button: 1, filter_toolbar: 1, pager: 1]
  alias Phoenix.HTML.Safe
  alias Ryker.ControlPlane.{ConversationMemory, Kit, MemoryFormat, Paths, RelearnPanel}
  alias Ryker.Wording

  @doc """
  The topics an open Learned page listens to, as the context functions that
  subscribe to them (`Ryker.ControlPlane.WorkbenchLive`): the topics, the
  summaries, the learning notes and relearning behind them, and the facts
  forgetting a message takes with it.
  """
  def subscriptions do
    [
      {Ryker.Knowledge, :subscribe_knowledge, []},
      {Ryker.Continuity, :subscribe_continuity, []},
      {Ryker.Learning, :subscribe_learning, []},
      {Ryker.Memories, :subscribe_memories, []}
    ]
  end

  @doc "The query keys the Learned page reads."
  def query_keys, do: ConversationMemory.query_keys()

  @doc """
  The shell's heading for a sub-page of Learned, or nil for the lists, which
  keep the page's own title. One topic is titled by its name and leads back
  to all topics; the messages behind a record lead back to that record. A
  topic that does not exist is `:not_found`.
  """
  @spec heading(map()) :: map() | :not_found | nil
  def heading(%{kind: "knowledge", selected: id, items: [item | _]}) when is_binary(id) do
    %{title: item.title, description: nil, back: {"All topics", "/memory/learned"}, action: nil}
  end

  def heading(%{kind: "knowledge", selected: id}) when is_binary(id), do: :not_found

  def heading(%{kind: "context", selected: id, items: [item | _]}) when is_binary(id) do
    %{
      title: item.title,
      description: nil,
      back: {"All summaries", "/memory/learned?kind=context"},
      action: nil
    }
  end

  def heading(%{kind: "context", selected: id}) when is_binary(id), do: :not_found

  def heading(%{kind: "sources", source_parent: %{} = parent}) do
    %{
      title: "Messages behind \"#{parent.title}\"",
      description: "What Ryker learned this from. Each message opens where it was said.",
      back: {parent.back_label, parent.back_path},
      action: nil
    }
  end

  def heading(%{kind: "usage"}),
    do: %{
      title: "Memory usage",
      description: nil,
      back: {"All topics", "/memory/learned"},
      action: nil
    }

  def heading(_view), do: nil

  @doc """
  The Learned body for a `ConversationMemory` view, with `relearn_error`, why
  the last relearning was refused, inside the relearning panel.
  """
  @spec html(map(), String.t() | nil, String.t() | nil) :: iodata()
  def html(view, csrf_secret, relearn_error \\ nil) do
    %{__changed__: nil, view: view, csrf_secret: csrf_secret, relearn_error: relearn_error}
    |> render()
    |> Safe.to_iodata()
  end

  def render(%{view: %{kind: "usage"}} = assigns) do
    ~H"""
    <article class="kit-card">
      <h2>Learned topics in Work briefings</h2>
      <p :if={@view.usage.briefings == 0}>No saved Work briefings in the last 14 days.</p>
      <p :if={@view.usage.briefings > 0}>
        <strong>{Float.round(100 * @view.usage.with_topics / @view.usage.briefings, 1)}%</strong>
        ({@view.usage.with_topics} of {@view.usage.briefings}) included learned topics in the last 14 days.
      </p>
      <p>
        Each saved briefing counts once. A separate evaluation measures whether the recalled topics helped the answer.
      </p>
    </article>
    """
  end

  def render(assigns) do
    assigns =
      assigns
      |> assign_new(:live_picker, fn -> false end)
      |> assign_new(:csrf_secret, fn -> nil end)

    ~H"""
    <div class="memory-view memory-learned">
      <.sources :if={@view.kind == "sources"} view={@view} />
      <.topic
        :if={@view.kind == "knowledge" and not is_nil(@view.selected)}
        view={@view}
        csrf_secret={@csrf_secret}
        relearn_error={@relearn_error}
        live_picker={@live_picker}
      />
      <.topics :if={@view.kind == "knowledge" and is_nil(@view.selected)} view={@view} />
      <.summary :if={@view.kind == "context" and not is_nil(@view.selected)} view={@view} />
      <.summaries :if={@view.kind == "context" and is_nil(@view.selected)} view={@view} />
    </div>
    """
  end

  # A topic's row: its name and whether Ryker uses it, then its words and
  # facts. Andrew, 2026-09-27: why Ryker stopped using a topic was a sentence
  # under the row; the reason is the state's hint now. The whole row opens
  # the topic, where it is relearned or forgotten (Andrew, 2026-09-28: "same
  # issue on many other pages").
  defp topics(assigns) do
    ~H"""
    <.tools view={@view} />
    <Kit.entity_list :if={@view.items != []} class="memory-excerpts" label="Topics">
      <Kit.entity_row
        :for={item <- @view.items}
        id={"topic-" <> item.id}
        icon={:book}
        name={item.title}
        href={ConversationMemory.topic_path(item.id)}
        link_row
        state={topic_state(item)}
        text={MemoryFormat.excerpt(item.text, item.workspace)}
        meta={topic_facts(item)}
      />
    </Kit.entity_list>
    <.nothing view={@view} />
    <.pager
      page={@view.page}
      pages={@view.pages}
      path={&list_path(@view, "knowledge", &1)}
      label="Topic pages"
    />
    """
  end

  # A summary's row: its title and whether Ryker uses it, the start of what it
  # says, and where and when. Andrew, 2026-09-28: the list printed every
  # summary whole, with its decisions and open work ("you forgot about those
  # when working on design?!"); the rest is on the summary's own page.
  defp summaries(assigns) do
    ~H"""
    <.tools view={@view} />
    <p :if={Enum.any?(@view.items, &(&1[:recall_warning] == :checking))} role="status">
      Checking source history…
    </p>
    <p :if={Enum.any?(@view.items, &(&1[:recall_warning] == :unavailable))} role="status">
      Source history could not be checked. Open a summary to inspect its sources.
    </p>
    <Kit.entity_list
      :if={@view.items != []}
      class="memory-excerpts"
      label="Conversation summaries"
    >
      <Kit.entity_row
        :for={item <- @view.items}
        id={"summary-" <> item.id}
        icon={:chat}
        name={item.title}
        href={ConversationMemory.summary_path(item.id)}
        link_row
        state={summary_state(item)}
        text={MemoryFormat.excerpt(item.text, item.workspace)}
        meta={[
          item.conversation,
          item.repository,
          MemoryFormat.time(item.changed_at, "Updated ")
        ]}
      />
    </Kit.entity_list>
    <.nothing view={@view} />
    <.pager
      page={@view.page}
      pages={@view.pages}
      path={&list_path(@view, "context", &1)}
      label="Summary pages"
    />
    """
  end

  # One summary's page under the shell's heading: whether Ryker uses it, what
  # it says, what was decided and what is open, then its facts.
  defp summary(assigns) do
    assigns = assign(assigns, :item, List.first(assigns.view.items))

    ~H"""
    <%= if @item do %>
      <article class="memory-topic memory-summary" id={"summary-" <> @item.id}>
        <Kit.status_line id="summary-status" state={summary_state(@item) || summary_in_use()}>
          <span>{MemoryFormat.time(@item.changed_at, "updated ")}</span>
        </Kit.status_line>
        <div :if={@item.text not in [nil, ""]} class="memory-topic-text">
          <p>{MemoryFormat.inline(@item.text, @item.workspace)}</p>
        </div>
        <div :if={@item.groups != []} class="memory-summary-groups">
          <div :for={{label, values} <- @item.groups}>
            <p class="memory-summary-label">{label}</p>
            <ul>
              <li :for={value <- values}>{MemoryFormat.inline(value, @item.workspace)}</li>
            </ul>
          </div>
        </div>
        <p :if={summary_warning(@item)} class="memory-note">{summary_warning(@item)}</p>
        <p :if={@item[:maintenance_error]} class="memory-note">
          Ryker could not update this summary: {@item.maintenance_error}
          <span :if={@item[:maintenance_retry_at]}>
            {MemoryFormat.time(@item.maintenance_retry_at, "Next try ")}.
          </span>
        </p>
        <Kit.facts id="summary-facts" facts={summary_facts(@item)} />
      </article>
    <% end %>
    """
  end

  # One topic's page under the shell's heading (`heading/1`): whether Ryker
  # uses it, its text, its facts, the way to relearn it when its messages are
  # gone, its update history, then forgetting it. Andrew, 2026-09-27: "this
  # page is not properly designed" — it opened under the list's title with
  # its own smaller heading, and Forget and the reason it was not used sat
  # between its facts and a collapsed relearning form.
  defp topic(assigns) do
    assigns = assign(assigns, :item, List.first(assigns.view.items))

    ~H"""
    <%= if @item do %>
      <article class="memory-topic" id={"topic-" <> @item.id}>
        <Kit.status_line id="topic-status" state={topic_status(@item)}>
          <span>{MemoryFormat.time(@item.changed_at, "updated ")}</span>
          <a :if={@view.history != []} href="#history">
            {Wording.count(@item.version, "update")}
          </a>
        </Kit.status_line>
        <div class="memory-topic-text markdown-preview">
          {MemoryFormat.markdown(@item.text, @item.workspace)}
        </div>
        <Kit.facts id="topic-facts" facts={topic_page_facts(@item)} />
        <.action_button
          :if={@item.available and is_nil(@item[:forgotten_at]) and !@item[:withheld]}
          path={
            Paths.action(
              "knowledge",
              @item.id,
              if(@item[:history_only], do: "restore", else: "archive")
            )
          }
          label={if @item[:history_only], do: "Use in briefings", else: "Keep as history"}
        />
      </article>
      <%= if @view.rebuild do %>
        <.live_component
          :if={@live_picker}
          module={RelearnPanel}
          id={@view.rebuild.scope}
          panel={@view.rebuild}
          error={@relearn_error}
        />
        <RelearnPanel.render
          :if={!@live_picker}
          panel={RelearnPanel.prepare(@view.rebuild, @csrf_secret)}
          error={@relearn_error}
        />
      <% end %>
      <section :if={@view.history != []} id="history" class="memory-section">
        <Kit.section_head
          title="Update history"
          lede="Newest first. Each update keeps what Ryker knew then, the message it learned it from, and how it was learned."
        />
        <div class="entity-list" role="list" aria-label="Updates">
          <MemoryFormat.row
            :for={revision <- @view.history}
            id={"update-#{revision.version}"}
            name={"Update #{revision.version}"}
            meta={[
              MemoryFormat.time(revision.at, "Learned "),
              MemoryFormat.time(revision.source_at, "From a message sent "),
              MemoryFormat.external("Open message", revision.source),
              MemoryFormat.link("How this was learned", revision.learning_path)
            ]}
          >
            <div class="entity-text markdown-preview">
              {MemoryFormat.markdown(revision.text, @item.workspace)}
            </div>
          </MemoryFormat.row>
        </div>
        <.pager
          page={@view.history_page}
          pages={@view.history_pages}
          path={&history_path(@view, &1)}
          label="Update history pages"
          earlier="← Newer updates"
          later="Older updates →"
        />
      </section>
      <Kit.remove_card
        :if={is_nil(@item[:forgotten_at])}
        id="forget-topic"
        title="Forget topic"
        text="Ryker erases its text and history, stops using it in answers and never learns from its messages again."
        path={forget_path(@item.id)}
      />
    <% end %>
    """
  end

  # A forgotten topic says so; one whose messages changed says it is not used.
  # A topic in use carries no state in the list, where that is the rule, and
  # says so on its own page.
  defp topic_state(%{forgotten_at: %DateTime{}}) do
    {:off, "Forgotten",
     "Someone chose to forget it: its text and history are erased, and Ryker never learns from its messages again."}
  end

  defp topic_state(%{withheld: true}) do
    {:off, "Private details",
     "This topic contains contact details or credentials and is withheld from automatic recall."}
  end

  defp topic_state(%{available: false}) do
    {:warn, "Not used",
     "Ryker stopped using this in answers because a message it learned from changed, was removed or expired."}
  end

  defp topic_state(%{history_only: true}),
    do: {:off, "History only", "Available in search and omitted from automatic briefings."}

  defp topic_state(_item), do: nil

  defp topic_status(item) do
    topic_state(item) ||
      {:on, "In use", "Ryker uses this topic as context when it answers in this conversation."}
  end

  defp forget_path(id), do: "/actions/knowledge/#{id}/forget"

  # The messages behind a topic or a summary, under the shell's heading
  # (`heading/1`), which leads back to the record they support.
  defp sources(assigns) do
    ~H"""
    <Kit.toolbar>
      <.filter_toolbar
        id="learned-search"
        path="/memory/learned"
        label="Search these messages"
        placeholder="Search these messages"
        query={@view.q}
        filtered={@view.q != ""}
        hidden={[{"kind", "sources"}, {"related_to", @view.related_to}]}
        clear={sources_path(@view.related_to, "")}
      />
    </Kit.toolbar>
    <div :if={@view.items != []} class="entity-list" role="list" aria-label="Source messages">
      <MemoryFormat.row
        :for={item <- @view.items}
        id={"source-" <> item.id}
        name={item.conversation}
        href={item.conversation_path}
        meta={[
          MemoryFormat.time(item.at),
          MemoryFormat.external("Open message", item.source),
          MemoryFormat.link("Open request", item.request_path),
          retention(item)
        ]}
      >
        <div class="entity-text markdown-preview">
          {MemoryFormat.markdown(item.text, item.workspace)}
        </div>
      </MemoryFormat.row>
    </div>
    <.nothing view={@view} />
    <.pager
      page={@view.page}
      pages={@view.pages}
      path={&sources_path(@view.related_to, @view.q, &1)}
      label="Source message pages"
    />
    """
  end

  # The one search box and the two views, on one line above the list.
  defp tools(assigns) do
    ~H"""
    <Kit.toolbar>
      <.filter_toolbar
        id="learned-search"
        path="/memory/learned"
        label="Search what Ryker learned"
        placeholder={if @view.kind == "context", do: "Search summaries", else: "Search topics"}
        query={@view.q}
        filtered={@view.q != ""}
        disabled={Enum.sum(Map.values(@view.counts)) == 0}
        hidden={if @view.kind == "context", do: [{"kind", "context"}], else: []}
        clear={list_path(%{@view | q: ""}, @view.kind, 1)}
      />
      <Kit.segmented
        label="What Ryker learned"
        options={[
          {"Topics", list_path(@view, "knowledge", 1), @view.kind == "knowledge"},
          {"Conversation summaries", list_path(@view, "context", 1), @view.kind == "context"},
          {"Memory usage", "/memory/learned?kind=usage", false}
        ]}
      />
    </Kit.toolbar>
    """
  end

  defp nothing(assigns) do
    ~H"""
    <Kit.empty
      :if={@view.items == [] and @view.q != ""}
      icon={:search}
      title={"Nothing matches \"#{@view.q}\""}
      text="Try other words, or clear the search."
    />
    <Kit.empty
      :if={@view.items == [] and @view.q == ""}
      icon={:book}
      title={empty_title(@view.kind)}
      text={empty_text(@view.kind)}
    />
    """
  end

  defp empty_title("knowledge"), do: "Nothing learned yet"
  defp empty_title("context"), do: "No conversation summaries yet"
  defp empty_title("sources"), do: "No source messages are left"

  defp empty_text("knowledge") do
    "Ryker reads conversations in the background and keeps topics here once it has learned something useful."
  end

  defp empty_text("context") do
    "When Ryker finishes work in a conversation, it saves a short summary so the next request can pick up where it stopped."
  end

  defp empty_text("sources") do
    "The messages behind this were removed or have expired. What Ryker learned stays readable."
  end

  # A topic's facts in its row: where it came from, when it changed and what
  # backs it.
  defp topic_facts(item) do
    [
      MemoryFormat.link(item.conversation, item.conversation_path),
      item.repository,
      MemoryFormat.time(item.changed_at, "Updated "),
      source_link(item),
      MemoryFormat.link(
        Wording.count(item.version, "update"),
        ConversationMemory.topic_path(item.id) <> "#history"
      )
    ]
  end

  # A topic's facts on its own page, one per line. A forgotten topic keeps
  # only where it was learned: what backed it is erased.
  defp topic_page_facts(%{forgotten_at: %DateTime{}} = item),
    do: [{"Learned in", MemoryFormat.link(item.conversation, item.conversation_path)}]

  defp topic_page_facts(item) do
    [
      {"Learned in", MemoryFormat.link(item.conversation, item.conversation_path)},
      {"Repository", item.repository},
      {"Latest message", MemoryFormat.time(item.source_at)},
      {"Kept until", kept_until(item)},
      {"Learned from", source_link(item)},
      {"Recorded in", Wording.count(item.work_session_count, "Work session")},
      {"Request", MemoryFormat.link("Open request", item.request_path)}
    ]
  end

  defp kept_until(%{expires_at: %DateTime{} = at}), do: MemoryFormat.time(at)
  defp kept_until(_item), do: "No automatic expiry"

  defp source_link(%{
         source_path: path,
         direct_source_count: direct,
         inherited_source_count: context
       })
       when is_binary(path) do
    support = Wording.count(direct, "direct source")

    label =
      if context > 0,
        do: support <> " · " <> Wording.count(context, "context message"),
        else: support

    MemoryFormat.link(label, path)
  end

  defp source_link(_item), do: nil

  defp messages_link(%{source_path: path, source_count: count}) when is_binary(path),
    do: MemoryFormat.link(Wording.count(count, "message"), path)

  defp messages_link(_item), do: nil

  defp summary_warning(%{recall_warning: :missing_source_history}) do
    "Not used in answers: no complete record of the messages behind it was saved. It is kept so you can read it."
  end

  defp summary_warning(%{recall_warning: :invalid_source_history}),
    do: "Not used in answers: the record of the messages behind it is invalid."

  defp summary_warning(_item), do: nil

  # A summary Ryker cannot use says why on hover; one in use says so only on
  # its own page, as a topic does.
  defp summary_state(item) do
    case summary_warning(item) do
      nil -> nil
      warning -> {:warn, "Not used", warning}
    end
  end

  defp summary_in_use do
    {:on, "In use", "Ryker uses this summary to pick up where work in this conversation stopped."}
  end

  defp summary_facts(item) do
    [
      {"Conversation", MemoryFormat.link(item.conversation, item.conversation_path)},
      {"Repository", item.repository},
      {"Latest message", MemoryFormat.time(item.source_at)},
      {"Kept until", summary_kept(item)},
      {"Learned from", messages_link(item)},
      {"Request", MemoryFormat.link("Open request", item.request_path)}
    ]
  end

  defp summary_kept(%{recall_warning: :invalid_source_history}), do: "Unknown"
  defp summary_kept(%{recall_warning: :missing_source_history}), do: "No automatic expiry"
  defp summary_kept(item), do: kept_until(item)

  # Retention is only stated when it is known: a summary without a valid
  # source record has no expiry to promise.
  defp retention(%{recall_warning: :missing_source_history}), do: "No automatic expiry"
  defp retention(%{recall_warning: :invalid_source_history}), do: "Expiry unknown"
  defp retention(%{expires_at: %DateTime{} = at}), do: MemoryFormat.time(at, "Kept until ")
  defp retention(_item), do: "No automatic expiry"

  defp list_path(view, kind, page) do
    query =
      [{"kind", if(kind == "context", do: "context")}, {"q", view.q}, {"page", page}]
      |> Enum.reject(fn {key, value} -> value in [nil, ""] or {key, value} == {"page", 1} end)

    case Paths.encode_query(query) do
      "" -> "/memory/learned"
      encoded -> "/memory/learned?" <> encoded
    end
  end

  defp sources_path(related_to, search, page \\ 1) do
    query =
      [{"kind", "sources"}, {"related_to", related_to}, {"q", search}, {"page", page}]
      |> Enum.reject(fn {key, value} -> value in [nil, ""] or {key, value} == {"page", 1} end)

    Paths.query("/memory/learned", query)
  end

  defp history_path(view, page) do
    "/memory/learned?" <>
      Paths.encode_query(%{"item" => view.selected, "history_page" => page}) <> "#history"
  end
end
