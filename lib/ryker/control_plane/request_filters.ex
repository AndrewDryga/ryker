defmodule Ryker.ControlPlane.RequestFilters do
  @moduledoc """
  The Activity filter bar: one chip per applied filter and a menu to add one.

  Every filter is an exact match, so there is no operator to choose. Choosing a
  value applies it at once as a URL parameter, which keeps the view shareable;
  filters only change this view, never execution state.

  The menu offers the filters a person uses. Usage, the timeline and the
  channel pages link here with a few more, such as an account or a Slack
  thread; each of those still reads as a chip in plain words and can be
  removed. A parameter that only narrows another, such as the workspace of a
  chosen user, is part of that filter's chip and leaves with it.
  """
  use Phoenix.Component
  import Ryker.ControlPlane.Components
  alias Phoenix.LiveView.JS
  alias Ryker.ControlPlane.{Activity, GitHubNames, UsagePage, UsageProjection}
  alias Ryker.Episodes
  alias Ryker.Slack
  alias Ryker.UTCDateTime
  alias Ryker.Work

  @efforts ~w(none minimal low medium high xhigh max ultra persistent)

  # A list of recorded values grows with use, so past a handful it opens as a
  # search over its most recent few instead of every value at once.
  @searchable [:conversation, :user, :channel, :automation]
  @shown_values 8

  # Every filter a view can carry, in chip order, with the words its chip shows.
  @fields [
    {"conversation", "Conversation", :conversation},
    {"thread", "Slack thread", :thread},
    {"transport", "Source", ~w(slack github control_plane)},
    {"repository", "Repository", :text},
    {"state", "State", ~w(working waiting_for_input waiting_for_event complete cancelled)},
    {"usage_work_kind", "Work type", :work_kind},
    {"usage_model", "Model", :text},
    {"usage_effort", "Reasoning effort", @efforts},
    {"usage_profile", "Account", :text},
    {"usage_provider", "Provider", :text},
    {"usage_actor", "User", :user},
    {"usage_outcome", "Outcome", :outcome},
    {"usage_automation", "Automation", :automation},
    {"usage_origin_source", "Automation source", :text},
    {"usage_origin_workspace", "Automation workspace", :text},
    {"usage_verification", "Verification", :text},
    {"usage_channel", "Channel", :channel},
    {"usage_repository", "Repository", :text},
    {"usage_source", "Source", ~w(slack github webhook control_plane)},
    {"usage_actor_kind", "Sender", ~w(user app bot system)},
    {"usage_workspace", "Workspace", :text},
    {"usage_window", "Usage period", ~w(24h 7d 30d all)}
  ]

  # What "+ Filter" offers, by group and in order.
  @menu [
    {"Request", ~w(conversation transport repository state)},
    {"Usage", ~w(usage_model usage_effort usage_work_kind usage_actor)}
  ]

  # Parameters that only narrow another filter: they read as part of its
  # chip and are removed with it, unless another chip still needs them.
  @companions %{
    "conversation" => ~w(thread),
    "usage_actor" => ~w(usage_actor_kind usage_workspace usage_source),
    "usage_automation" => ~w(usage_origin_source usage_origin_workspace usage_verification),
    "usage_model" => ~w(usage_provider),
    "usage_profile" => ~w(usage_provider)
  }

  @keys Enum.map(@fields, &elem(&1, 0))
  def keys, do: @keys

  @doc "The view's parameters with one filter set; an empty value removes it."
  def set(params, key, ""), do: remove(params, key)

  def set(params, key, value)
      when key in @keys and is_binary(value) and byte_size(value) <= 512 do
    params = params |> base() |> Map.put(key, value)

    cond do
      # The user list holds people only, so a chosen account never also matches
      # a bot that retained the same actor string.
      key == "usage_actor" -> Map.put(params, "usage_actor_kind", "user")
      # A thread belongs to its conversation and never carries over to another.
      key == "conversation" -> Map.delete(params, "thread")
      true -> params
    end
  end

  def set(params, _key, _value), do: base(params)

  @doc "The view's parameters without one filter and the parameters that only narrow it."
  def remove(params, key) do
    params = params |> base() |> Map.delete(key)

    claimed =
      for {primary, parts} <- @companions, Map.has_key?(params, primary), part <- parts, do: part

    Map.drop(params, Map.get(@companions, key, []) -- claimed)
  end

  defp base(params), do: params |> UsageProjection.link_params() |> Map.delete("page")

  attr(:params, :map, required: true)

  attr(:values, :list,
    required: true,
    doc: "Recorded rows that name conversations, users and channels"
  )

  attr(:path, :string, required: true)

  attr(:menu, :string,
    default: nil,
    doc: "\"fields\", a filter key, or nil when the menu is closed"
  )

  attr(:disabled, :boolean, default: false)

  attr(:search, :map,
    default: %{},
    doc: "What has been typed into each long value list's search, by filter key"
  )

  def render(assigns) do
    params = UsageProjection.link_params(assigns.params)
    chips = chips(params, assigns.values)

    assigns =
      assign(assigns,
        params: params,
        chips: chips,
        groups: menu_groups(params),
        adding: assigns.menu == "fields",
        cleared: chips != [] or params["q"] not in [nil, ""]
      )

    ~H"""
    <div class="filter-toolbar-controls" id="request-filters">
      <span
        :for={chip <- @chips}
        class="filter-chip-wrap"
        phx-click-away={if @menu == chip.key, do: "filter-menu-close"}
      >
        <span class="filter-chip filter-control" data-filter={chip.key}>
          <button
            type="button"
            class="filter-chip-edit"
            disabled={@disabled}
            phx-click="filter-menu"
            phx-value-key={chip.key}
            aria-expanded={to_string(@menu == chip.key)}
            aria-label={"#{chip.name}. Change"}
          ><span class="filter-chip-key">{chip.label}</span><span class="filter-chip-value">{chip.value}</span></button><button
            type="button"
            class="filter-chip-remove"
            disabled={@disabled}
            phx-click="remove-filter"
            phx-value-key={chip.key}
            aria-label={"Remove the #{chip.noun} filter"}
          ><.icon name={:close} /></button>
        </span>
        <.popover
          :if={@menu == chip.key && !@disabled}
          field={field(chip.key)}
          current={@params[chip.key]}
          values={@values}
          params={@params}
          search={@search[chip.key]}
          return={"[data-filter=#{chip.key}] .filter-chip-edit"}
        />
      </span>
      <span class="filter-add-wrap" phx-click-away={if @adding, do: "filter-menu-close"}>
        <button
          id="filter-add"
          type="button"
          class="filter-add filter-control"
          disabled={@disabled}
          phx-click="filter-menu"
          phx-value-key="fields"
          aria-expanded={to_string(@adding)}
        ><.icon name={:plus} />Filter</button>
        <.menu
          :if={@adding && !@disabled}
          groups={@groups}
          values={@values}
          params={@params}
          search={@search}
        />
      </span>
      <.link :if={@cleared && !@disabled} class="filter-clear" patch={@path}>Clear</.link>
    </div>
    """
  end

  # The menu's fields not already applied, by group; a group left empty goes.
  defp menu_groups(params) do
    for {group, keys} <- @menu,
        fields = for(key <- keys, not is_binary(params[key]), do: field(key)),
        fields != [],
        do: {group, fields}
  end

  attr(:groups, :list, required: true)
  attr(:values, :list, required: true)
  attr(:params, :map, required: true)
  attr(:search, :map, required: true)

  # The field list stays put; each field's values sit in a hidden panel beside
  # it, which the FilterMenu hook shows on hover, focus or click. Choosing a
  # field never replaces the list without a way back.
  defp menu(assigns) do
    assigns = assign(assigns, :available, Enum.flat_map(assigns.groups, &elem(&1, 1)))

    ~H"""
    <div
      id="filter-popover"
      class="filter-popover filter-cascade"
      role="dialog"
      aria-label="Add a filter"
      phx-hook="FilterMenu"
      phx-window-keydown={JS.push("filter-menu-close") |> JS.focus(to: "#filter-add")}
      phx-key="Escape"
    >
      <div class="filter-fields">
        <section :for={{group, fields} <- @groups}>
          <h3>{group}</h3>
          <button
            :for={{key, label, _type} <- fields}
            type="button"
            class="filter-field"
            data-field={key}
            aria-haspopup="true"
            aria-expanded="false"
            aria-controls={"filter-values-#{key}"}
          ><span>{label}</span><.icon name={:chevron} /></button>
        </section>
      </div>
      <div
        :for={{key, label, _type} = field <- @available}
        id={"filter-values-#{key}"}
        class="filter-values"
        data-field={key}
        role="group"
        aria-label={label}
        hidden
      >
        <button type="button" class="filter-back" data-back><.icon name={:chevron} />{label}</button>
        <.values field={field} current={nil} values={@values} params={@params} search={@search[key]} />
      </div>
    </div>
    """
  end

  attr(:field, :any, required: true)
  attr(:current, :any, default: nil)
  attr(:values, :list, required: true)
  attr(:params, :map, required: true)
  attr(:search, :string, default: nil)
  attr(:return, :string, required: true, doc: "Where focus goes when Escape closes the popover")

  # Editing an applied filter: that field's values alone, the current one marked.
  defp popover(assigns) do
    {_key, label, _type} = assigns.field
    assigns = assign(assigns, :label, label)

    ~H"""
    <div
      id="filter-popover"
      class="filter-popover"
      role="dialog"
      aria-label={"#{@label} filter"}
      phx-mounted={JS.focus_first()}
      phx-window-keydown={JS.push("filter-menu-close") |> JS.focus(to: @return)}
      phx-key="Escape"
    >
      <h3>{@label}</h3>
      <.values field={@field} current={@current} values={@values} params={@params} search={@search} />
    </div>
    """
  end

  attr(:field, :any, required: true)
  attr(:current, :any, default: nil)
  attr(:values, :list, required: true)
  attr(:params, :map, required: true)
  attr(:search, :string, default: nil)

  # A value applies as soon as it is chosen. It travels as "choice": LiveView's
  # client overwrites a clicked button's "value" with the button's own, empty one.
  # A long list shows a search and its most recent few; typing searches them all.
  defp values(assigns) do
    {key, label, type} = assigns.field

    choices =
      if type == :text,
        do: [],
        else: choices(type, assigns.values, assigns.current, assigns.params)

    searchable = type in @searchable and length(choices) > @shown_values
    query = if searchable, do: String.trim(assigns.search || ""), else: ""
    matches = matching(choices, query)
    shown = if searchable, do: shown(matches, assigns.current), else: matches

    assigns =
      assign(assigns,
        key: key,
        label: label,
        type: type,
        choices: choices,
        searchable: searchable,
        query: query,
        shown: shown,
        more: length(matches) - length(shown)
      )

    ~H"""
    <form :if={@type == :text} class="filter-text" phx-submit="set-filter">
      <input type="hidden" name="key" value={@key} />
      <label class="sr-only" for={"filter-value-#{@key}"}>{@label}</label>
      <input
        id={"filter-value-#{@key}"}
        name="choice"
        value={@current || ""}
        maxlength="512"
        autocomplete="off"
        placeholder={"Full #{String.downcase(@label)}"}
      />
      <button type="submit" class="ui-button primary" phx-disable-with="Applying…">Apply</button>
    </form>
    <form
      :if={@searchable}
      class="filter-search"
      role="search"
      phx-change="filter-values-search"
      phx-submit="filter-values-search"
    >
      <input type="hidden" name="key" value={@key} />
      <label class="sr-only" for={"filter-search-#{@key}"}>Find a {String.downcase(@label)}</label>
      <input
        id={"filter-search-#{@key}"}
        type="search"
        name="q"
        value={@query}
        maxlength="200"
        autocomplete="off"
        phx-debounce="150"
        placeholder={"Find a #{String.downcase(@label)}"}
      />
    </form>
    <div :if={@type != :text} class="filter-choices">
      <button
        :for={{value, name, tag} <- @shown}
        type="button"
        phx-click="set-filter"
        phx-value-key={@key}
        phx-value-choice={value}
        aria-pressed={to_string(value == @current)}
        title={name}
      ><span class="filter-choice-name">{name}</span><span :if={tag} class="filter-choice-tag">{tag}</span></button>
      <p :if={@more > 0} class="filter-more">{@more} more. Type to find one.</p>
      <p :if={@shown == [] and @query != ""} class="filter-empty">Nothing matches "{@query}".</p>
      <p :if={@choices == []} class="filter-empty">Nothing recorded yet.</p>
    </div>
    """
  end

  defp field(key), do: List.keyfind(@fields, key, 0)

  # One chip per filter; a parameter that only narrows another applied
  # filter is part of that one's chip.
  defp chips(params, values) do
    folded =
      for {primary, parts} <- @companions, is_binary(params[primary]), part <- parts, do: part

    for {key, label, type} <- @fields, is_binary(params[key]), key not in folded do
      chip(key, label, value_label(type, params[key], params, values), params)
    end
  end

  # A conversation's chip says what it is: a Slack channel reads "Channel
  # #emisar-test", and only a real thread filter, which is part of that chip,
  # reads "Thread in #emisar-test". "Conversation #emisar-test" read as one
  # thread while it listed the whole channel (Andrew, 2026-10-16). A chat, a
  # direct message or a pull request stays a conversation.
  defp chip("conversation", _label, value, %{"thread" => thread}) when is_binary(thread),
    do: %{
      key: "conversation",
      label: "Thread in",
      value: value,
      name: "Thread in " <> value,
      noun: "Thread"
    }

  defp chip("conversation", label, value, params) do
    case Activity.destination_scope(params["conversation"]) do
      %{kind: :channel} ->
        %{
          key: "conversation",
          label: "Channel",
          value: value,
          name: "Channel " <> value,
          noun: "Channel"
        }

      _other ->
        plain_chip("conversation", label, value)
    end
  end

  defp chip(key, label, value, _params), do: plain_chip(key, label, value)

  defp plain_chip(key, label, value),
    do: %{key: key, label: label, value: value, name: "#{label}: #{value}", noun: label}

  # A retained link can still carry an empty value for a field that was never
  # recorded; it reads as "none" so the chip can be seen and removed.
  defp value_label(_type, "", _params, _values), do: "none"
  defp value_label(:text, value, _params, _values), do: value
  defp value_label(:outcome, value, _params, _values), do: UsagePage.outcome_name(value)

  defp value_label(:automation, value, params, values) do
    row =
      Enum.find(values, &(&1[:actor] == value and &1[:source] == params["usage_origin_source"]))

    UsagePage.automation_name(
      params["usage_origin_source"],
      params["usage_origin_workspace"],
      value,
      params["usage_verification"],
      row[:github_actor_login]
    )
  end

  # A chat is named the way the menu named it, never only "Direct conversation".
  defp value_label(:conversation, value, _params, values) do
    case Enum.find(values, &(Map.get(&1, :conversation_ref) == value)) do
      %{conversation_label: label} when is_binary(label) -> label
      _other -> Slack.destination_name(value)
    end
  end

  defp value_label(:thread, value, _params, _values), do: thread_label(value)
  defp value_label(:channel, value, _params, _values), do: Slack.destination_name(value)
  defp value_label(:user, value, params, values), do: user_label(value, params, values)
  defp value_label(_choices, value, _params, _values), do: choice_label(value)

  # A Slack thread is known by the time its first message was posted.
  defp thread_label(value) do
    with [seconds | _fraction] <- String.split(value, ".", parts: 2),
         {seconds, ""} <- Integer.parse(seconds),
         {:ok, started} <- DateTime.from_unix(seconds) do
      "started " <> UTCDateTime.readable(started)
    else
      _other -> "this thread"
    end
  end

  defp user_label(value, %{"usage_source" => "slack", "usage_workspace" => workspace}, _values),
    do: Slack.name(workspace, value)

  defp user_label("github-user:" <> _id = value, _params, rows) do
    case Enum.find(rows, &(&1[:source] == "github" and &1[:actor] == value)) do
      nil -> GitHubNames.label(value, nil)
      row -> user_name(row)
    end
  end

  # A person the loaded choices no longer list is still a person, never their
  # bare Slack ID (Andrew, 2026-09-26); Ryker serves one workspace.
  defp user_label(value, _params, values) do
    case Enum.find(values, &(Map.get(&1, :actor) == value and Map.get(&1, :source) == "slack")) do
      %{workspace: workspace} ->
        Slack.name(workspace, value)

      nil ->
        if Slack.person_ref?(value), do: Slack.person(Slack.workspace(), value).name, else: value
    end
  end

  # Each value as {value, name, tag}: a conversation names where it is in a
  # quiet word beside its name ("Chat", "Slack"); other values need none.
  # An actor change keeps the originating workspace, channel integration
  # and check type of the link. Only offer actors inside that same scope.
  defp choices(:automation, rows, selected, params) do
    actors =
      for row <- rows,
          row[:source] == params["usage_origin_source"],
          row[:workspace] == params["usage_origin_workspace"],
          row[:actor_kind] in ~w(app bot system),
          do: row.actor

    Enum.map(
      Enum.uniq([selected | actors]),
      &{&1, value_label(:automation, &1, params, rows), nil}
    )
  end

  defp choices(type, rows, selected, params) do
    options =
      type
      |> options(rows)
      |> Enum.reject(fn {value, _name, _tag} -> value in [nil, ""] end)
      |> Enum.uniq_by(&elem(&1, 0))

    if selected in [nil, ""] or Enum.any?(options, &(elem(&1, 0) == selected)),
      do: options,
      else: options ++ [{selected, value_label(type, selected, params, rows), nil}]
  end

  defp options(:conversation, rows) do
    rows
    |> Enum.filter(&Map.has_key?(&1, :conversation_label))
    |> Enum.map(
      &{&1.conversation_ref, &1[:conversation_name] || &1.conversation_label,
       &1[:conversation_source]}
    )
  end

  defp options(:user, rows) do
    rows
    |> Enum.filter(&(&1[:actor_kind] == "user" and &1[:source] != "control_plane"))
    |> Enum.map(&{&1.actor, user_name(&1), nil})
  end

  defp options(:channel, rows) do
    rows
    |> Enum.filter(&(&1[:transport] == "slack"))
    |> Enum.map(&{&1.conversation_ref, Slack.destination_name(&1.conversation_ref), nil})
  end

  # The usage page's kinds, asked for when the menu renders: written into the
  # field list, they made this module part of Ryker's one compile cycle
  # (2026-10-08).
  defp options(:outcome, _rows), do: UsagePage.outcome_options()
  defp options(:work_kind, rows), do: options(UsagePage.work_kinds(), rows)
  defp options(values, _rows), do: Enum.map(values, &{&1, choice_label(&1), nil})

  defp user_name(%{source: "slack"} = row), do: Slack.name(row.workspace, row.actor)

  defp user_name(%{source: "github", actor: actor} = row),
    do: GitHubNames.label(actor, row[:github_actor_login])

  defp user_name(row), do: row.actor

  # Typed words find a value by its name or where it is, in any case.
  defp matching(choices, ""), do: choices

  defp matching(choices, query) do
    query = String.downcase(query)

    Enum.filter(choices, fn {_value, name, tag} ->
      String.contains?(String.downcase("#{name} #{tag}"), query)
    end)
  end

  # The most recent few, and the value a chip holds even when it is older.
  defp shown(matches, current) do
    {shown, rest} = Enum.split(matches, @shown_values)

    case Enum.find(rest, &(elem(&1, 0) == current)) do
      nil -> shown
      held -> shown ++ [held]
    end
  end

  defp choice_label(value) when value in @efforts, do: Work.effort_name(value)
  defp choice_label("control_plane"), do: "Direct conversation"
  defp choice_label("github"), do: "GitHub"
  defp choice_label("24h"), do: "Last 24 hours"
  defp choice_label("7d"), do: "Last 7 days"
  defp choice_label("30d"), do: "Last 30 days"
  defp choice_label("all"), do: "All time"
  # The filter must offer the same words the breakdown shows, or "Investigation"
  # in the table and "Standard" in the menu look like two different things.
  defp choice_label(value) do
    if value in UsagePage.work_kinds(),
      do: UsagePage.kind_name(value),
      else: Episodes.label(value)
  end
end
