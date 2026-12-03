defmodule Ryker.ControlPlane.BehaviorPage do
  @moduledoc """
  Rules (/rules), and the preferences and guidance people saved from
  conversations (the lower half of /instructions), with a page for each rule and Kit rows with the
  existing confirmed Pause, Resume and Delete actions.

  Every entry here is created only by asking Ryker and confirming what it
  proposes, so the pages offer no create button; how to ask is in each
  page's help panel (`PageHelp`).
  A row names the entry, says what it does, then one line of facts; nothing
  in a list is a raw enum, reference or JSON. An open page redraws when what
  it lists changes (`subscriptions/1`).
  """
  use Phoenix.Component
  alias Ryker.{Behaviors, ConversationRef, Instructions, Text, UTCDateTime}
  alias Ryker.ControlPlane.{Components, Kit, OutboundLink, Paths, ShortTime}
  alias Ryker.Episodes
  alias Ryker.Slack
  alias Ryker.Wording

  @doc """
  The topics an open Rules or Instructions page listens to, as the context
  functions that subscribe to them (`Ryker.ControlPlane.WorkbenchLive`):
  rules, preferences and guidance and their use; for Instructions also the
  saved instructions and the channels that add their own.
  """
  def subscriptions(:rules), do: [{Behaviors, :subscribe_behaviors, []}]

  def subscriptions(:instructions) do
    [
      {Instructions, :subscribe_instructions, []},
      {Behaviors, :subscribe_behaviors, []},
      {Slack.ChannelConfigurations, :subscribe_channels, []},
      {Slack.IncidentRooms, :subscribe_rooms, []}
    ]
  end

  attr(:view, :map, required: true, doc: "BehaviorLibrary.list(:standing_assignment, params)")
  attr(:now, :any, default: nil)

  @doc "The /rules directory: search, Current/Past and links to each rule."
  def rules(assigns) do
    assigns =
      assign(assigns,
        now: assigns[:now] || DateTime.utc_now(),
        q: assigns.view.params["q"] || "",
        past: assigns.view.params["view"] == "past"
      )

    ~H"""
    <div class="behavior-page rules-view">
      <Kit.toolbar :if={@view.counts != %{} or @q != ""}>
        <Components.filter_toolbar
          id="behavior-search"
          path="/rules"
          label="Search rules"
          placeholder="Search rules"
          query={@q}
          filtered={@q != ""}
          hidden={if @past, do: [{"view", "past"}], else: []}
          clear={rules_url(@view, q: "")}
        />
        <Kit.segmented
          label="Show current or past rules"
          options={[
            {"Current", rules_url(@view, view: "current"), !@past},
            {"Past", rules_url(@view, view: "past"), @past}
          ]}
        />
      </Kit.toolbar>
      <Kit.entity_list :if={@view.items != []} label="Rules">
        <.entry :for={item <- @view.items} item={item} now={@now} />
      </Kit.entity_list>
      <Kit.empty
        :if={@view.items == []}
        icon={if @q != "", do: :search, else: :bolt}
        title={rules_empty(@view)}
        text={rules_empty_text(@view)}
      >
        <a :if={@q != ""} class="ui-button secondary" href={rules_url(@view, q: "")}>
          Clear the search
        </a>
      </Kit.empty>
      <Components.pager
        page={@view.page}
        pages={@view.pages}
        path={&rules_url(@view, page: &1)}
        label="Rule pages"
        summary={Wording.count(@view.total, "rule")}
      />
    </div>
    """
  end

  attr(:view, :map, required: true)
  attr(:now, :any, default: nil)

  @doc "One rule's full instructions, conditions and its own recent matches."
  def detail(assigns) do
    assigns =
      assign(assigns,
        item: assigns.view.rule,
        conditions: conditions(assigns.view.rule),
        now: assigns[:now] || DateTime.utc_now()
      )

    ~H"""
    <div class="behavior-page rule-view">
      <Kit.status_line state={state(@item.status)} />
      <p class="entity-meta">
        <%= for fact <- Enum.reject(facts(@item, @now), &is_nil/1) do %>
          <span class="rule-fact">{fact}</span>
        <% end %>
      </p>
      <section class="rule-instructions" aria-labelledby="rule-instructions">
        <Kit.section_head id="rule-instructions" title="What it asks for" />
        <p class="rule-task">{text(@item) || "This rule's instructions are no longer available."}</p>
      </section>
      <section :if={@conditions != []} class="rule-conditions" aria-labelledby="rule-conditions">
        <Kit.section_head id="rule-conditions" title="Conditions" />
        <ul>
          <li :for={condition <- @conditions}>{condition}</li>
        </ul>
      </section>
      <section class="behavior-matches" aria-labelledby="rule-matches">
        <Kit.section_head
          id="rule-matches"
          title="Recent matches"
          lede="The latest messages that matched this rule, newest first."
        />
        <Kit.entity_list :if={@view.runs != []} label="Recent matches">
          <Kit.entity_row
            :for={run <- @view.runs}
            name={outcome(run)}
            href={run.episode_id && Paths.request(run.episode_id)}
            link_row
            meta={[when_fact(run.at, @now)]}
          />
        </Kit.entity_list>
        <Kit.empty
          :if={@view.runs == []}
          variant={:hint}
          icon={:activity}
          title="No matches yet"
          text="Messages that match this rule will appear here."
        />
      </section>
    </div>
    """
  end

  @doc "Pause, Resume and the original conversation for a rule's page heading."
  def actions(item) do
    %{__changed__: nil, item: item}
    |> controls()
    |> Phoenix.HTML.Safe.to_iodata()
    |> IO.iodata_to_binary()
  end

  attr(:channels, :list, required: true, doc: "Channels with instructions of their own")

  attr(:saved, :map,
    required: true,
    doc: "BehaviorLibrary.list([:preference, :guidance], params)"
  )

  attr(:now, :any, default: nil)

  @doc """
  The /instructions cards under the global editor's: the channels that add
  instructions of their own, then the preferences and guidance people
  confirmed in conversations. Each part of the page is a card, as on a
  channel's page and in Settings.
  """
  def instructions(assigns) do
    assigns =
      assign(assigns,
        now: assigns[:now] || DateTime.utc_now(),
        channel_rows: channel_rows(assigns.channels)
      )

    ~H"""
    <div class="behavior-page">
      <Kit.section_card
        class="instructions-channels"
        anchor="channels"
        title="For specific channels"
        lede="Added to the instructions above, in that channel only."
      >
        <:actions>
          <a class="ui-button secondary behavior-add" href="/channels"><Components.icon name={:plus} />Add for a channel</a>
        </:actions>
        <Kit.entity_list :if={@channel_rows != []} label="Channel instructions">
          <Kit.entity_row
            :for={row <- @channel_rows}
            id={row.id}
            name={row.name}
            href={row.href}
            link_row
            text={row.quote}
          />
        </Kit.entity_list>
        <Kit.empty
          :if={@channel_rows == []}
          variant={:hint}
          icon={:hash}
          title="No channel has its own instructions yet"
          text="When something should apply in one channel only, open that channel and add instructions there."
        />
      </Kit.section_card>
      <Kit.section_card
        class="instructions-saved"
        anchor="saved"
        title="Saved from conversations"
        lede="Preferences and guidance people confirmed in chat or Slack."
      >
        <Kit.toolbar>
          <Kit.segmented
            label="Show preferences, guidance or both"
            options={[
              {"All", saved_url(@saved, show: "all"), @saved.params["show"] == "all"},
              {"Preferences", saved_url(@saved, show: "preferences"),
               @saved.params["show"] == "preferences"},
              {"Guidance", saved_url(@saved, show: "guidance"), @saved.params["show"] == "guidance"}
            ]}
          />
          <Kit.segmented
            label="Show current or past entries"
            options={[
              {"Current", saved_url(@saved, view: "current"), @saved.params["view"] != "past"},
              {"Past", saved_url(@saved, view: "past"), @saved.params["view"] == "past"}
            ]}
          />
        </Kit.toolbar>
        <Kit.entity_list :if={@saved.items != []} label="Saved from conversations">
          <.entry :for={item <- @saved.items} item={item} now={@now} />
        </Kit.entity_list>
        <Kit.empty
          :if={@saved.items == []}
          variant={:hint}
          icon={:chat}
          title={saved_empty(@saved)}
          text={saved_empty_text(@saved)}
        />
        <Components.pager
          page={@saved.page}
          pages={@saved.pages}
          path={&saved_url(@saved, page: &1)}
          label="Saved entry pages"
          summary={Wording.count(@saved.total, "entry")}
        />
      </Kit.section_card>
    </div>
    """
  end

  attr(:item, :map, required: true)
  attr(:now, :any, required: true)

  # One rule, preference or guidance entry. Pause or Resume stays visible;
  # Delete and the link to where it was agreed sit in the "⋯" menu. Every
  # control is a GET to the existing confirmation page, so opening the menu
  # or a disclosure changes nothing.
  defp entry(assigns) do
    item = assigns.item
    text = text(item)
    long = is_binary(text) and long?(text)

    assigns =
      assign(assigns,
        id: "behavior-" <> item.ref,
        name: subject(item),
        text: if(long, do: preview(text), else: text),
        full: if(long and item.kind != :standing_assignment, do: text),
        manageable: item.status in ["active", "disabled"],
        source: source_url(item)
      )

    ~H"""
    <Kit.entity_row
      id={@id}
      name={@name}
      href={if @item.kind == :standing_assignment, do: Paths.rule(@item.ref)}
      link_row={@item.kind == :standing_assignment}
      icon={:bolt}
      state={state(@item.status)}
      text={@text}
      meta={facts(@item, @now)}
    >
      <:details :if={@full}>
        <details class="behavior-more behavior-full" id={@id <> "-full"}>
          <summary phx-no-format><span class="behavior-closed">Show all</span><span class="behavior-open">Show less</span></summary>
          <p class="behavior-full-text">{@full}</p>
        </details>
      </:details>
      <:actions :if={@manageable || @source}>
        <.controls item={@item} />
      </:actions>
    </Kit.entity_row>
    """
  end

  attr(:item, :map, required: true)

  defp controls(assigns) do
    assigns =
      assign(assigns,
        id: "behavior-" <> assigns.item.ref,
        name: subject(assigns.item),
        manageable: assigns.item.status in ["active", "disabled"],
        source: source_url(assigns.item)
      )

    ~H"""
    <Components.action_button
      :if={@manageable}
      path={action(@item, if(@item.status == "active", do: "disabled", else: "active"))}
      label={if @item.status == "active", do: "Pause", else: "Resume"}
    />
    <details :if={@manageable || @source} class="behavior-menu" id={@id <> "-menu"}>
      <summary phx-no-format><span class="behavior-menu-glyph" aria-hidden="true">⋯</span><span class="sr-only">More actions for {@name}</span></summary>
      <div class="behavior-menu-items">
        <a
          :if={@source}
          href={@source}
          {OutboundLink.attributes(@source, nil, rel: "noopener noreferrer")}
        >Open original conversation</a>
        <Components.action_button
          :if={@manageable}
          path={action(@item, "deleted")}
          label="Delete"
          tone={:danger}
        />
      </div>
    </details>
    """
  end

  @doc """
  The name a person knows an entry by: a rule's title, a preference as
  "Reply length: Concise", and guidance by its subject. Confirmation pages
  ask "Pause <name>?" with it.
  """
  def subject(%{kind: :standing_assignment, payload: %{"title" => title}}), do: title

  def subject(%{kind: :preference, payload: %{"key" => key, "value" => value}}),
    do: preference_key(key) <> ": " <> preference_value(value)

  def subject(%{kind: :guidance, payload: %{"subject" => subject}}), do: subject

  # Deleted or replaced, an entry keeps no words (`Ryker.Behaviors.redact!/3`).
  def subject(%{kind: kind}), do: kind_word(kind)

  defp preference_key("response_detail"), do: "Reply length"
  defp preference_key("health_check_depth"), do: "Health checks"
  defp preference_key("response_location"), do: "Where to reply"
  defp preference_key(key), do: Episodes.label(key)

  defp preference_value("follow_context"), do: "Where the conversation is"
  defp preference_value("prefer_thread"), do: "In the thread"
  defp preference_value("prefer_channel"), do: "In the channel"
  defp preference_value(value), do: Episodes.label(value)

  # What the entry tells Ryker to do, in its own stored words. A preference
  # is its name alone.
  defp text(%{kind: :standing_assignment, payload: payload}), do: payload["task"]
  defp text(%{kind: :guidance, payload: payload}), do: payload["text"] || payload["summary"]
  defp text(_item), do: nil

  defp state("active"), do: {:on, "On"}
  defp state("disabled"), do: {:off, "Paused"}
  defp state("expired"), do: {:off, "Expired"}
  defp state("deleted"), do: {:off, "Deleted"}
  defp state("superseded"), do: {:off, "Replaced"}
  defp state(status), do: {:off, Episodes.label(status)}

  # A long entry opens from a preview of its own first lines. Nothing is
  # summarised: the disclosure holds the stored text verbatim, and a short
  # entry gets no empty control.
  @preview_limit 200
  @preview_lines 2

  defp long?(text),
    do: String.length(text) > @preview_limit or length(String.split(text, "\n")) > @preview_lines

  defp preview(text) do
    head = text |> String.split("\n") |> Enum.take(@preview_lines) |> Enum.join("\n")

    cut =
      if String.length(head) > @preview_limit,
        do: head |> String.slice(0, @preview_limit) |> String.replace(~r/\s+\S*\z/u, ""),
        else: head

    String.trim_trailing(cut) <> "…"
  end

  # The one line of facts. A rule says when it acts, the repository it works
  # in, when it stops and how often it ran; a saved entry says what it is,
  # where it applies, how often it was used and when it stops.
  defp facts(%{kind: :standing_assignment} = item, now) do
    [
      trigger(item),
      if(item[:repository_name], do: rich(["uses ", {:strong, item.repository_name}])),
      expiry(item, now),
      usage(item, now)
    ]
  end

  defp facts(item, now) do
    [kind_word(item.kind), where(item), usage(item, now), expiry(item, now)]
  end

  defp kind_word(:standing_assignment), do: "Rule"
  defp kind_word(:preference), do: "Preference"
  defp kind_word(:guidance), do: "Guidance"

  defp trigger(%{payload: %{"source_kind" => source} = payload} = item) do
    matching = if payload["filter"] in [nil, %{}], do: "a ", else: "a matching "

    rich(["When " <> matching <> source_event(source) <> " arrives" | place(item)])
  end

  # A deleted or replaced rule keeps no trigger to describe.
  defp trigger(_item), do: nil

  defp source_event("github"), do: "GitHub event"
  defp source_event("slack"), do: "Slack event"
  defp source_event("webhook"), do: "webhook"
  defp source_event(source) when is_binary(source), do: Episodes.label(source) <> " event"

  defp place(%{scope_kind: :conversation, scope_ref: "slack:" <> _ = scope}),
    do: [" in ", {:strong, Slack.destination_name(scope)}]

  defp place(%{scope_kind: :conversation}), do: [" in a direct conversation"]

  defp place(%{scope_kind: :repository, scope_name: repository}),
    do: [" in ", {:strong, repository}]

  defp place(%{scope_kind: :workspace}), do: [" anywhere in the workspace"]
  defp place(_item), do: []

  # Where a preference or guidance entry applies.
  defp where(%{scope_kind: :workspace}), do: "everywhere"

  defp where(%{scope_kind: :conversation, scope_ref: "slack:" <> _ = scope}),
    do: rich(["in ", {:strong, Slack.destination_name(scope)}])

  defp where(%{scope_kind: :conversation}), do: "in a direct conversation"

  defp where(%{scope_kind: :repository, scope_name: repository}),
    do: rich(["for ", {:strong, repository}])

  # Guidance for one person names them, linked to their Slack profile.
  defp where(%{
         scope_kind: :operator,
         scope_ref: "slack:user:" <> person,
         workspace_ref: "slack:" <> workspace
       }),
       do: rich(["for ", {:person, Slack.person(workspace, person)}])

  defp where(%{scope_kind: :operator}), do: "for one person"
  defp where(_item), do: nil

  defp expiry(%{status: "expired", expires_at: %DateTime{} = at}, now),
    do: rich([{:time, at, "stopped " <> ShortTime.day(at, now)}])

  defp expiry(%{status: status, expires_at: %DateTime{} = at}, now)
       when status in ["active", "disabled"],
       do: rich([{:time, at, "stops " <> ShortTime.day(at, now)}])

  defp expiry(_item, _now), do: nil

  defp usage(%{use_count: count} = item, now) when is_integer(count) and count > 0 do
    times = if count == 1, do: "used once", else: "used #{count} times"

    case item.last_used_at do
      %DateTime{} = at ->
        rich([times <> if(count == 1, do: ", ", else: ", last "), {:time, at, ago(at, now)}])

      _never_recorded ->
        times
    end
  end

  defp usage(_item, _now), do: "not used yet"

  # A source-event rule matches the event's fields exactly; its conditions
  # are the one technical detail a person may need, so they sit in a closed
  # disclosure as field-is-value lines.
  defp conditions(%{kind: :standing_assignment, payload: %{"filter" => filter}})
       when is_map(filter) and map_size(filter) > 0,
       do: filter |> flatten([]) |> Enum.map(&condition/1)

  defp conditions(%{kind: :standing_assignment, payload: %{"filter" => filter}})
       when is_binary(filter),
       do: [filter]

  defp conditions(_item), do: []

  defp flatten(value, path) when is_map(value) and map_size(value) > 0 do
    value
    |> Enum.sort()
    |> Enum.flat_map(fn {key, nested} -> flatten(nested, path ++ [key]) end)
  end

  defp flatten(value, path), do: [{Enum.join(path, "."), value}]

  defp condition({field, value}) do
    rich([
      {:code, field},
      " is ",
      {:code, if(is_binary(value), do: value, else: Jason.encode!(value))}
    ])
  end

  defp action(item, status), do: Paths.action("behavior", item.ref, to_string(status))

  defp outcome(%{outcome: :pending}), do: "Waiting for Ryker"
  defp outcome(%{outcome: :superseded}), do: "Replaced by a newer message"
  defp outcome(%{action: :ignore}), do: "No reply needed"
  defp outcome(%{action: :start_episode}), do: "Started work"
  defp outcome(%{action: :continue_episode}), do: "Continued earlier work"
  defp outcome(%{action: :reply}), do: "Replied"
  defp outcome(%{action: :react}), do: "Reacted"
  defp outcome(%{action: :quick_reply}), do: "Answered right away"
  defp outcome(%{action: :ask}), do: "Asked for clarification"
  defp outcome(_run), do: "Handled"

  defp when_fact(%DateTime{} = at, now), do: rich([{:time, at, ago(at, now)}])
  defp when_fact(_at, _now), do: nil

  defp rules_empty(%{params: %{"q" => search}}) when search != "",
    do: "No rules match \"#{search}\""

  defp rules_empty(%{params: params, counts: counts}) do
    cond do
      counts == %{} -> "No rules yet"
      params["view"] == "past" -> "No past rules"
      true -> "No rules are on or paused"
    end
  end

  defp rules_empty_text(%{params: %{"q" => search}}) when search != "",
    do: "Try other words, or clear the search to see every rule."

  defp rules_empty_text(%{params: params, counts: counts}) do
    cond do
      counts == %{} ->
        "A rule shows up here once someone asks Ryker for one and confirms it."

      params["view"] == "past" ->
        "Rules show up here after they expire, are deleted or are replaced."

      true ->
        "Rules that expired, were deleted or were replaced are under Past."
    end
  end

  defp saved_empty(%{params: params, counts: counts}) do
    noun =
      case params["show"] do
        "preferences" -> "preferences"
        "guidance" -> "guidance"
        _all -> "preferences or guidance"
      end

    cond do
      counts == %{} and params["show"] == "all" -> "Nothing saved yet"
      counts == %{} -> "No #{noun} yet"
      params["view"] == "past" -> "No past #{noun}"
      true -> "No current #{noun}"
    end
  end

  defp saved_empty_text(%{params: params, counts: counts}) do
    cond do
      counts == %{} ->
        "Entries show up here once someone asks Ryker to remember one and confirms it."

      params["view"] == "past" ->
        "Entries show up here after they expire, are deleted or are replaced."

      true ->
        "Entries that expired, were deleted or were replaced are under Past."
    end
  end

  defp rules_url(view, changes) do
    kept = Map.take(view.params, ["q", "view"])
    url("/rules", kept, changes, "")
  end

  defp saved_url(view, changes) do
    kept = Map.take(view.params, ["show", "view"])
    url("/instructions", kept, changes, "#saved")
  end

  # A shareable address holding only what differs from the page's defaults.
  # Changing a filter starts again at page one.
  defp url(path, params, changes, fragment) do
    query =
      params
      |> Map.merge(Map.new(changes, fn {key, value} -> {Atom.to_string(key), value} end))
      |> Enum.reject(fn {key, value} ->
        value in [nil, "", 1] or {key, value} in [{"view", "current"}, {"show", "all"}]
      end)
      |> Enum.sort()
      |> Paths.encode_query()

    if query == "", do: path <> fragment, else: path <> "?" <> query <> fragment
  end

  defp channel_rows(channels) do
    channels
    |> Enum.map(fn channel ->
      name = Slack.name(channel.workspace_ref, channel.channel_ref)
      page = Paths.channel(channel.workspace_ref, channel.channel_ref)

      %{
        id: "channel-instructions-#{channel.workspace_ref}-#{channel.channel_ref}",
        name: name,
        quote: "\"" <> clamp(channel.text) <> "\"",
        href: page <> "#instructions-slack:#{channel.workspace_ref}:#{channel.channel_ref}"
      }
    end)
    |> Enum.sort_by(&String.downcase(&1.name))
  end

  # One or two lines of a channel's instructions; the whole text is one
  # click away on the channel's page.
  @quote_limit 160
  defp clamp(text) do
    one_line = text |> String.split() |> Enum.join(" ")
    Text.shorten_to_word(one_line, @quote_limit)
  end

  # A fact with emphasised references, code or a time in it. Every text part
  # is escaped here; the :safe tuple tells the Kit it is already HTML.
  defp rich(parts), do: {:safe, Enum.map(parts, &rich_part/1)}
  defp rich_part({:strong, text}), do: ["<strong>", escape(text), "</strong>"]
  defp rich_part({:code, text}), do: ["<code>", escape(text), "</code>"]

  defp rich_part({:person, person}), do: Kit.person_html(person)

  defp rich_part({:time, %DateTime{} = at, text}) do
    [
      ~s(<time datetime="),
      DateTime.to_iso8601(at),
      ~s(" title="),
      escape(UTCDateTime.readable(at)),
      ~s(">),
      escape(text),
      "</time>"
    ]
  end

  defp rich_part(text) when is_binary(text), do: escape(text)
  defp escape(text), do: Plug.HTML.html_escape(to_string(text))

  # The same words as ShortTime on the other manage pages: minutes and hours
  # for today, "yesterday", then the date.
  defp ago(at, now) do
    seconds = DateTime.diff(now, at)

    cond do
      seconds < 60 -> "just now"
      seconds < 3_600 -> "#{div(seconds, 60)} min ago"
      seconds < 86_400 -> "#{div(seconds, 3_600)} h ago"
      Date.diff(DateTime.to_date(now), DateTime.to_date(at)) == 1 -> "yesterday"
      true -> ShortTime.day(at, now)
    end
  end

  @doc false
  def source_url(%{source_conversation_ref: "control-plane:lab:" <> id}) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> Paths.conversation(id)
      :error -> nil
    end
  end

  def source_url(
        %{source_conversation_ref: "slack:" <> _rest = ref, source_message_ref: stamp} = item
      ) do
    case ConversationRef.parse_slack(ref) do
      {:ok, team, channel} ->
        Slack.archive_url(team, channel, stamp, Map.get(item, :source_thread_ref))

      :error ->
        nil
    end
  end

  def source_url(_), do: nil
end
