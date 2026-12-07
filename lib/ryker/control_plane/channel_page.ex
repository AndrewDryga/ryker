defmodule Ryker.ControlPlane.ChannelPage do
  @moduledoc """
  One channel's page under the shared header: how Ryker takes part here, the
  channel's instructions, what applies here, what Ryker knows, schedules,
  recent work and usage, each in its own Kit section card, then removing
  Ryker from the channel. The channel's
  environment, the code and Emisar account its work uses, is chosen here.

  The live shell places the channel's instruction editor, which draws its own
  card, between `lead/1` and `render/1`, so the page reads in that order. The
  page never shows a raw Slack ID or ref; "Open in Slack" is the way to the
  channel itself. Every list keeps its own page
  parameter and anchor, so paging one never resets another. An open page
  redraws when anything it shows changes (`subscriptions/2`).
  """
  use Phoenix.Component
  alias Ryker.{Behaviors, Continuity, Episodes, Instructions, Knowledge, Learning, Memories}
  alias Ryker.ControlPlane.{Activity, Actor, ChannelScope, ChannelsPage, Components, Kit, Paths}
  alias Ryker.ControlPlane.{ShortTime, Units}
  alias Ryker.{ConversationRef, Schedules, Settings, Text}
  alias Ryker.Slack
  alias Ryker.Wording

  @doc """
  The topics an open channel page listens to, as the context functions that
  subscribe to them (`Ryker.ControlPlane.WorkbenchLive`): the channel's own
  settings and its conversation (the requests, messages and usage it lists);
  the schedules and incident rooms from it; what Ryker learned, remembers
  and was told there; and the environments it can choose.
  """
  def subscriptions(workspace_ref, channel_ref)
      when is_binary(workspace_ref) and is_binary(channel_ref) do
    [
      {Slack.ChannelConfigurations, :subscribe_channel, [workspace_ref, channel_ref]},
      {Episodes, :subscribe_conversation,
       ["slack", ConversationRef.slack(workspace_ref, channel_ref)]},
      {Schedules, :subscribe_schedules, []},
      {Slack.IncidentRooms, :subscribe_rooms, []},
      {Continuity, :subscribe_continuity, []},
      {Knowledge, :subscribe_knowledge, []},
      {Learning, :subscribe_learning, []},
      {Memories, :subscribe_memories, []},
      {Behaviors, :subscribe_behaviors, []},
      {Instructions, :subscribe_instructions, []},
      {Settings, :subscribe, []}
    ]
  end

  def subscriptions(_workspace_ref, _channel_ref), do: []

  attr(:view, :map, required: true)
  attr(:now, :any, default: nil)
  attr(:editor, :boolean, default: true, doc: "Whether the live editor follows the lead")

  attr(:notice, :any,
    default: nil,
    doc:
      "What the last choice on this page did: {:saved, setting, key, note} or " <>
        "{:error, setting, message}, where setting is the choice's field name; or nil"
  )

  @doc """
  The channel's state and how Ryker takes part here. Without the live
  editor, it also says the channel's instructions could not be loaded, in
  the card the editor would have drawn.
  """
  def lead(assigns) do
    assigns =
      assigns
      |> defaults()
      |> assign_new(:notice, fn -> nil end)

    ~H"""
    <div class="channel-page channel-lead">
      <.taking_part view={@view} now={@now} notice={@notice} />
      <Kit.section_card
        :if={!@editor}
        class="channel-section"
        anchor="channel-instructions"
        title="Instructions"
        lede={instructions_lede()}
      >
        <p class="channel-note">
          This channel's instructions could not be loaded. Reload the page to edit them.
        </p>
      </Kit.section_card>
    </div>
    """
  end

  attr(:view, :map, required: true)
  attr(:now, :any, default: nil)

  @doc "Everything after the instructions editor, and removing Ryker from the channel last."
  def render(assigns) do
    assigns = defaults(assigns)

    ~H"""
    <div class="channel-page">
      <.applies view={@view} base={@base} now={@now} />
      <.knows view={@view} base={@base} now={@now} />
      <.schedules view={@view} base={@base} now={@now} />
      <.work view={@view} base={@base} now={@now} />
      <.usage usage={@view.usage} />
      <Kit.remove_card
        :if={leavable?(@view)}
        id="leave-channel"
        title="Leave channel"
        text="Ryker leaves the channel in Slack and stops reading and replying there. What it did and learned here stays, and its settings come back if you invite it again."
        phx-click="confirm-settings-action"
        phx-value-action="leave-channel"
        phx-value-ref={@view.scope.workspace_ref <> "/" <> @view.scope.channel_ref}
      />
    </div>
    """
  end

  # Andrew, 2026-09-28: "no way to remove a channel". Ryker can leave a
  # channel it is in; a direct message has nothing to leave.
  defp leavable?(%{channel: %{membership: %{status: :joined}, kind: kind}}),
    do: kind != :direct_message

  defp leavable?(_view), do: false

  @doc "What the channel's Instructions card says under its title."
  @spec instructions_lede() :: String.t()
  def instructions_lede,
    do: "What Ryker should do differently in this channel."

  defp defaults(assigns) do
    assigns
    |> assign_new(:now, fn -> nil end)
    |> assign_new(:editor, fn -> true end)
    |> then(&assign(&1, now: &1.now || DateTime.utc_now(), base: base_path(&1.view.scope)))
  end

  @doc """
  The channel's name for the page heading: Slack's name for it, or, until
  Slack has named an incident room's channel, the name Ryker gave that
  channel, as the room's own page shows it.
  """
  @spec title(map()) :: String.t()
  def title(%{scope: %{workspace_ref: workspace, channel_ref: channel}} = view),
    do: ChannelsPage.channel_name(workspace, channel, view.channel.incident_room)

  @doc """
  The channel's state beside its title (Andrew, 2026-09-28: under the
  description it was "hard to see"), as {tone, word}, or nil.
  """
  @spec header_state(map()) :: {atom(), String.t()} | nil
  def header_state(view), do: state(view)

  @doc "Slack's page for the channel, which the title opens."
  @spec slack_url(map()) :: String.t()
  def slack_url(view), do: slack_link(view.scope)

  @doc "The one-sentence description the route hands to the shared page header."
  @spec description(map()) :: String.t()
  def description(view), do: kind_sentence(view) <> membership_sentence(view.channel.membership)

  # When Ryker joined or left, or the channel went, which used to be a row of
  # the settings card with its own Open in Slack link; the title opens Slack.
  defp membership_sentence(%{status: :joined, joined_at: %DateTime{} = at}),
    do: " Ryker joined on #{day(at)}."

  defp membership_sentence(%{status: :left, left_at: %DateTime{} = at}),
    do: " Ryker left on #{day(at)}."

  defp membership_sentence(%{status: :deleted, deleted_at: %DateTime{} = at}),
    do: " The channel was deleted on #{day(at)}."

  defp membership_sentence(_membership), do: ""

  defp day(at), do: Calendar.strftime(at, "%-d %b %Y")

  defp kind_sentence(view) do
    workspace = workspace_words(view.scope.workspace_ref)
    membership = view.channel.membership || %{}

    shared =
      if Map.get(membership, :external_shared) == true,
        do: ", shared with another organization",
        else: ""

    case view.channel.kind do
      :direct_message ->
        "A direct message in #{workspace}."

      kind ->
        "#{kind_words(Map.get(membership, :private), kind)} in #{workspace}#{shared}."
    end
  end

  # The workspace by the name Slack gave it, or just "Slack" until it has:
  # the page never shows a workspace's ID outside Details.
  defp workspace_words(workspace) do
    if Slack.named_destination?(ConversationRef.slack(workspace, workspace)),
      do: Slack.name(workspace, workspace),
      else: "Slack"
  end

  defp kind_words(true, kind), do: "A private " <> kind_word(kind)
  defp kind_words(false, kind), do: "A public " <> kind_word(kind)
  defp kind_words(_unrecorded, :incident_room), do: "An incident room"
  defp kind_words(_unrecorded, _channel), do: "A channel"

  defp kind_word(:incident_room), do: "incident room"
  defp kind_word(_channel), do: "channel"

  defp state(view) do
    room = view.channel.incident_room

    ChannelsPage.state(
      view.channel.membership && view.channel.membership.status,
      is_map(room) and room.status != :closed and room.channel_state not in [:archived, :deleted],
      view.scope.channel_ref
    )
  end

  attr(:view, :map, required: true)
  attr(:now, :any, required: true)
  attr(:notice, :any, default: nil)

  defp taking_part(assigns) do
    assigns =
      assign(assigns,
        configuration: assigns.view.channel.configuration,
        room: assigns.view.channel.incident_room,
        environment: assigns.view.channel.environment
      )

    ~H"""
    <Kit.section_card
      id="taking-part"
      class="channel-section"
      title="Channel settings"
      lede={taking_part_lede(@configuration, @environment)}
    >
      <dl class="channel-facts">
        <.fact label="Conversations">
          <%= cond do %>
            <% @configuration && @view.participation -> %>
              <.choice
                id="channel-participation"
                event="set-channel-participation"
                name="participation"
                label="Conversations"
                options={participation_options()}
                value={Atom.to_string(@view.participation.value)}
                view={@view}
                notice={@notice}
              >
                <span :if={@view.participation.source != :channel} class="channel-fact-note">
                  the workspace default
                </span>
              </.choice>
            <% @view.participation -> %>
              {ChannelsPage.participation(@view.participation.value)}
              <span class="channel-fact-note">· {decided(@view.participation.source)}</span>
            <% true -> %>
              Could not be read right now
          <% end %>
        </.fact>
        <.fact label="Alerts">
          <.choice
            :if={@configuration}
            id="channel-alerts"
            event="set-channel-alerts"
            name="alert_policy"
            label="Alerts"
            options={alert_options()}
            value={Atom.to_string(@configuration.alert_policy)}
            view={@view}
            notice={@notice}
          >
            <span :if={@view.participation[:value] == :shadow} class="channel-fact-note">
              while Ryker watches quietly, it waits to be asked
            </span>
          </.choice>
          <%= if !@configuration do %>
            {alerts(@configuration, @view.participation)}
          <% end %>
        </.fact>
      </dl>
      <%!-- The environment and what it decides for this channel read as one group
      (Andrew, 2026-09-28): the code its work uses, and the Emisar account. --%>
      <dl class="channel-facts channel-environment-group">
        <.fact :if={@environment.source != :incident_room} label="Environment">
          <.choice
            :if={@configuration}
            id="channel-environment"
            event="select-channel-environment"
            name="environment"
            label="Environment"
            options={environment_options(@view.environments)}
            value={@environment.ref || ""}
            view={@view}
            notice={@notice}
          />
          <%= if !@configuration do %>
            <%= if @environment.name do %>
              <strong>{@environment.name}</strong>
              <span class="channel-fact-note">· the default environment</span>
            <% else %>
              None, and no environment is the default
            <% end %>
          <% end %>
        </.fact>
        <.fact label="Code">
          <%= case {@environment.source, @environment.repositories} do %>
            <% {_source, []} -> %>
              None, so Ryker does not read code here
            <% {:incident_room, [%{set_up: false} = writable | _read_only]} -> %>
              <strong>{writable.name}</strong><span class="channel-fact-note">
                · from the incident room, and no longer set up in Ryker, so work there cannot read it
              </span>
            <% {:incident_room, [writable | _read_only]} -> %>
              Changes
              <strong>{writable.name}</strong><span class="channel-fact-note">
                · from the incident room
              </span>
            <% {_source, repositories} -> %>
              <details :if={length(repositories) > 2} class="channel-repository-details">
                <summary>{repository_summary(repositories)}</summary>
                <.repository_list repositories={repositories} />
              </details>
              <.repository_list :if={length(repositories) <= 2} repositories={repositories} />
          <% end %>
        </.fact>
        <.fact :if={@environment.source != :incident_room} label="Emisar">
          <%= if @environment.emisar do %>
            <strong>{@environment.emisar}</strong>
          <% else %>
            None, so Ryker cannot act on running systems here
          <% end %>
        </.fact>
      </dl>
      <dl class="channel-facts">
        <.fact :if={@room} label="Incident room">
          <a href={Paths.incident_room(@room.ref)}>{@room.title}</a>
          <span class="channel-fact-note">· {room_status(@room.status)}</span>
          <a :if={@room.episode_id} href={Paths.request(@room.episode_id)}>
            Investigation
          </a>
        </.fact>
        <.fact :if={invited?(@configuration)} label="Invites to incident rooms">
          <.invited configuration={@configuration} workspace={@view.scope.workspace_ref} />
        </.fact>
        <.fact label="Last changed">
          <.saved configuration={@configuration} workspace={@view.scope.workspace_ref} />
        </.fact>
      </dl>
    </Kit.section_card>
    """
  end

  defp repository_summary(repositories) do
    default = Enum.find(repositories, & &1.default)
    read_only = Enum.count(repositories, &(&1.access == :read_only))

    [
      Wording.count(length(repositories), "repository", "repositories"),
      default && "Default: #{default.name}",
      read_only > 0 && "#{read_only} read only"
    ]
    |> Enum.filter(& &1)
    |> Enum.join(" · ")
  end

  defp repository_list(assigns) do
    ~H"""
    <ul class="channel-repositories">
      <li :for={repository <- @repositories}>
        <a href={Paths.repository(repository.ref)}>{repository.name}</a>
        <span :if={access_words(repository)} class="channel-fact-note">
          {access_words(repository)}
        </span>
      </li>
    </ul>
    """
  end

  # Which repository work here may change, in words; the environment's default
  # is the one a task starts in.
  defp access_words(%{access: :read_write, default: true}), do: "Read and write · default"
  defp access_words(%{access: :read_write}), do: "Read and write"
  defp access_words(%{access: :read_only}), do: "Read only"
  defp access_words(_repository), do: nil

  # What the section lets a person do here. An instruction never stands
  # without its control: the QA re-test (2026-09-26) found "Choose the
  # environment here." above an incident room that has none to choose.
  defp taking_part_lede(configuration, _environment) when is_map(configuration) do
    "Change how Ryker takes part here. Each choice saves at once, and Ryker's welcome " <>
      "message in the channel shows it too."
  end

  defp taking_part_lede(nil, %{source: :incident_room}) do
    "An incident room works in the code it was opened with, so there is no environment to choose."
  end

  defp taking_part_lede(nil, _environment) do
    "Ryker keeps settings only for channels it is in. Once it joins this one, choose its environment here."
  end

  attr(:id, :string, required: true, doc: "The form's id; its select is id <> \"-choice\"")
  attr(:event, :string, required: true, doc: "What the LiveView saves the choice with")
  attr(:name, :string, required: true, doc: "The setting, as the notice names it")
  attr(:label, :string, required: true)
  attr(:options, :list, required: true, doc: "[{value, words}] in the order shown")
  attr(:value, :string, required: true)
  attr(:view, :map, required: true)
  attr(:notice, :any, default: nil)
  slot(:inner_block, doc: "A quiet note after the choice, such as where the value comes from")

  # One of the channel's settings, changed in place and saved as it changes,
  # through the same save the channel's setup in Slack uses (Andrew,
  # 2026-09-27: "why all stuff like 'Joins relevant conversations' cant be
  # all dropdowns so I can edit settings in-place?"). The form names the
  # revision it was drawn from, so a change made in Slack since is never saved
  # over; the page redraws with it instead.
  defp choice(assigns) do
    assigns = assign(assigns, :configuration, assigns.view.channel.configuration)

    ~H"""
    <form id={@id} class="channel-setting" phx-change={@event} phx-submit={@event}>
      <input type="hidden" name="workspace" value={@view.scope.workspace_ref} />
      <input type="hidden" name="channel" value={@view.scope.channel_ref} />
      <input type="hidden" name="configuration" value={@configuration.id} />
      <input type="hidden" name="revision" value={@configuration.revision} />
      <label class="sr-only" for={@id <> "-choice"}>{@label}</label>
      <select id={@id <> "-choice"} name={@name}>
        <option :for={{value, words} <- @options} value={value} selected={value == @value}>
          {words}
        </option>
      </select>
      {render_slot(@inner_block)}
      <Kit.saved
        id={@id <> "-saved"}
        key={saved_key(@notice, @name)}
        note={saved_note(@notice, @name)}
      />
    </form>
    <Components.form_feedback
      :if={refusal(@notice, @name)}
      id={@id <> "-error"}
      message={refusal(@notice, @name)}
      tone={:error}
    />
    """
  end

  defp saved_key({:saved, name, key, _note}, name), do: key
  defp saved_key(_notice, _name), do: nil

  defp saved_note({:saved, name, _key, note}, name), do: note
  defp saved_note(_notice, _name), do: nil

  defp refusal({:error, name, message}, name), do: message
  defp refusal(_notice, _name), do: nil

  defp participation_options do
    for(
      value <- [:mentions, :proactive, :shadow],
      do: {Atom.to_string(value), ChannelsPage.participation(value)}
    )
  end

  defp alert_options do
    for(
      value <- [:reply, :offer, :automatic],
      do: {Atom.to_string(value), alerts(%{alert_policy: value}, nil)}
    )
  end

  defp environment_options(environments),
    do: Enum.map(environments, &{&1.ref, &1.name}) ++ [{"", "No environment"}]

  attr(:label, :string, required: true)
  slot(:inner_block, required: true)

  defp fact(assigns) do
    ~H"""
    <div>
      <dt>{@label}</dt>
      <dd>{render_slot(@inner_block)}</dd>
    </div>
    """
  end

  defp decided(:channel), do: "set for this channel"
  defp decided(_installation), do: "workspace default"

  # The same sentences the channel's Slack card uses: watching quietly never
  # starts an investigation, and an unconfigured channel replies in thread.
  defp alerts(_configuration, %{value: :shadow}), do: "Waits to be asked about alerts"

  defp alerts(%{alert_policy: :offer}, _participation),
    do: "Offers to investigate, in the thread or an incident room"

  defp alerts(%{alert_policy: :automatic}, _participation),
    do: "Opens an incident room automatically"

  defp alerts(_reply, _participation), do: "Investigates in the alert's thread"

  defp room_status(:requested), do: "being set up"
  defp room_status(:ready), do: "open"
  defp room_status(:blocked), do: "needs attention"
  defp room_status(:closed), do: "closed"

  defp invited?(%{invite_user_refs: users, invite_user_group_refs: groups}),
    do: users != [] or groups != []

  defp invited?(_configuration), do: false

  attr(:configuration, :map, required: true)
  attr(:workspace, :string, required: true)

  # The people by name, each linked to their Slack profile, then user groups.
  defp invited(assigns) do
    assigns =
      assign(assigns,
        people:
          Enum.map(assigns.configuration.invite_user_refs, &Slack.person(assigns.workspace, &1)),
        groups: Enum.map(assigns.configuration.invite_user_group_refs, &("user group " <> &1))
      )

    ~H"""
    <Kit.people people={@people} more={@groups} />
    """
  end

  # Slack's own page for the channel, in the app when it is installed. The
  # page shows no Slack IDs (Andrew, 2026-09-28): whether a channel is private
  # or shared is in the description under the title.
  defp slack_link(scope), do: Slack.app_redirect(scope.workspace_ref, scope.channel_ref)

  attr(:configuration, :map, default: nil)
  attr(:workspace, :string, required: true)

  defp saved(%{configuration: nil} = assigns),
    do: ~H"Never changed; this channel follows the defaults"

  # Who saved it: a Slack person by name, linked to their profile, or Ryker's
  # own pages, which read "by Slack reference" until 2026-09-26, with the
  # person who saved there.
  defp saved(assigns) do
    actor = assigns.configuration.actor_ref
    person = if Slack.person_ref?(actor), do: Slack.person(assigns.workspace, actor)
    assigns = assign(assigns, by: saved_by(actor, person), person: person)

    ~H"""
    Saved {Components.timestamp(@configuration.saved_at)}{@by}
    <Kit.person :if={@person} person={@person} />
    """
  end

  defp saved_by("control-plane:" <> _console = actor, _person) do
    case Actor.login(actor) do
      nil -> " in Ryker"
      login -> " in Ryker by #{login}"
    end
  end

  defp saved_by(_actor, nil), do: ""
  defp saved_by(_actor, _person), do: " by"

  attr(:view, :map, required: true)
  attr(:base, :string, required: true)
  attr(:now, :any, required: true)

  defp applies(assigns) do
    assigns =
      assign(
        assigns,
        :empty,
        Enum.all?(
          [:rules, :preferences, :guidance, :memory],
          &(Map.fetch!(assigns.view, &1).total == 0)
        )
      )

    ~H"""
    <Kit.section_card
      id="applies"
      class="channel-section"
      title="What applies here"
      lede="Rules, saved instructions and facts that reach this channel, and where each one comes from."
    >
      <Kit.empty
        :if={@empty}
        variant={:hint}
        icon={:pen}
        title="Nothing else applies here yet"
        text="Ryker follows the instructions above and its defaults."
      />
      <.relation id="rules" base={@base} params={@view.params} relation={@view.rules} many="rules">
        <Kit.entity_row
          :for={item <- @view.rules.items}
          id={"rule-" <> item.ref}
          name={item.title}
          href={item.library_path}
          link_row
          state={lifecycle(item.status)}
          text={clamp(item.task)}
          meta={[
            "Rule for this channel",
            watches(item.source_kind),
            item.repository && uses(item.repository, @view),
            used(item, @now),
            expiry(item.expires_at, @now)
          ]}
        />
      </.relation>
      <.relation
        id="preferences"
        base={@base}
        params={@view.params}
        relation={@view.preferences}
        many="preferences"
      >
        <Kit.entity_row
          :for={item <- @view.preferences.items}
          id={"preference-" <> item.ref}
          name={Episodes.label(item.key || "Preference")}
          href={item.library_path}
          link_row
          text={Episodes.label(item.value || "Not recorded")}
          meta={["Preference", from(item, @view), used(item, @now), expiry(item.expires_at, @now)]}
        />
      </.relation>
      <.relation
        id="guidance"
        base={@base}
        params={@view.params}
        relation={@view.guidance}
        many="guidance entries"
      >
        <Kit.entity_row
          :for={item <- @view.guidance.items}
          id={"guidance-" <> item.ref}
          name={item.title}
          href={item.library_path}
          link_row
          text={item.summary}
          meta={[
            "Guidance",
            from(item, @view),
            only_here(item.visibility),
            used(item, @now),
            expiry(item.expires_at, @now)
          ]}
        >
          <:details>
            <p
              :if={item.text && item.text != item.summary}
              id={"guidance-" <> item.ref <> "-text"}
              class="channel-entry-text"
            >
              {item.text}
            </p>
          </:details>
        </Kit.entity_row>
      </.relation>
      <.relation id="memory" base={@base} params={@view.params} relation={@view.memory} many="facts">
        <Kit.entity_row
          :for={item <- @view.memory.items}
          id={"memory-" <> item.ref}
          name={item.subject}
          href={item.library_path}
          link_row
          text={item.value || "Not recorded"}
          meta={[
            "Fact",
            from(item, @view),
            item.applicability,
            only_here(item.visibility),
            recalled(item),
            expiry(item.expires_at, @now)
          ]}
        />
      </.relation>
    </Kit.section_card>
    """
  end

  attr(:view, :map, required: true)
  attr(:base, :string, required: true)
  attr(:now, :any, required: true)

  defp knows(assigns) do
    ~H"""
    <Kit.section_card
      id="knows"
      class="channel-section"
      title="What Ryker knows"
      lede="Topics Ryker learned in this channel and what it remembers about its recent conversations."
    >
      <.learning_health learning={@view.learning} continuity={@view.continuity} />
      <Kit.empty
        :if={@view.knowledge.total == 0 and @view.summaries.total == 0}
        variant={:hint}
        icon={:book}
        title="Ryker has not learned anything here yet"
        text="It learns from the conversations it can read, even when it does not reply."
      />
      <.relation
        id="knowledge"
        base={@base}
        params={@view.params}
        relation={@view.knowledge}
        one="learned topic"
        many="learned topics"
      >
        <Kit.entity_row
          :for={item <- @view.knowledge.items}
          id={"knowledge-" <> item.id}
          name={item.title}
          href={item.path}
          link_row
          state={if item.available == false, do: {:off, "Not in use"}}
          text={clamp(item.text)}
          meta={[
            "Learned topic",
            if(item.available == false, do: "a source changed, was removed or expired"),
            ShortTime.time(%{__changed__: nil, at: item.updated_at, now: @now, prefix: "updated "})
          ]}
        />
      </.relation>
      <.relation
        id="summaries"
        base={@base}
        params={@view.params}
        relation={@view.summaries}
        one="conversation summary"
        many="conversation summaries"
      >
        <%!-- Andrew, 2026-09-28: no collapsibles in lists. A summary's row
        opens its own page, with what was decided, what is open and why it
        is not used. --%>
        <Kit.entity_row
          :for={item <- @view.summaries.items}
          id={"summary-" <> item.ref}
          name={item.title}
          href={item.path}
          link_row
          state={summary_state(item)}
          text={clamp(item.text)}
          meta={[
            "Conversation summary",
            if(item.thread_ref, do: "in a thread", else: "in the channel"),
            item.repository_ref && uses(item.repository_ref, @view),
            recalled(item),
            ShortTime.time(%{__changed__: nil, at: item.updated_at, now: @now, prefix: "updated "})
          ]}
        />
      </.relation>
    </Kit.section_card>
    """
  end

  defp summary_state(%{recall_warning: :missing_source_history}) do
    {:off, "Not in use",
     "No complete record of the messages behind it was saved. It is kept so you can read it."}
  end

  defp summary_state(%{recall_warning: :invalid_source_history}),
    do: {:off, "Not in use", "The record of the messages behind it is invalid."}

  defp summary_state(_item), do: nil

  attr(:learning, :map, required: true)
  attr(:continuity, :map, required: true)

  defp learning_health(assigns) do
    ~H"""
    <p
      :if={
        !@learning.enabled or @learning.waiting > 0 or @learning.waiting_for_work > 0 or
          @learning.needs_attention > 0 or
          @continuity.drafts > 0 or @continuity.handover_failures > 0
      }
      class="channel-health"
    >
      <span :if={!@learning.enabled}>Learning is off</span>
      <span :if={@learning.waiting > 0}>
        {Wording.count(@learning.waiting, "message")} waiting to be learned from
      </span>
      <span :if={@learning.waiting_for_work > 0}>
        {Wording.count(
          @learning.waiting_for_work,
          "message waiting for its request",
          "messages waiting for their requests"
        )} to finish
      </span>
      <span :if={@learning.needs_attention > 0}>
        {Wording.count(@learning.needs_attention, "learning batch needs", "learning batches need")} attention.
        <a href="/memory/learning">Review batches</a>
      </span>
      <span :if={@continuity.drafts > 0}>
        {Wording.count(@continuity.drafts, "conversation update")} being saved
      </span>
      <span :if={@continuity.handover_failures > 0}>
        {Wording.count(@continuity.handover_failures, "conversation update")} could not be saved.
        <a href="/memory/learning#context-not-saved">Review updates</a>
      </span>
    </p>
    """
  end

  attr(:view, :map, required: true)
  attr(:base, :string, required: true)
  attr(:now, :any, required: true)

  defp schedules(assigns) do
    ~H"""
    <Kit.section_card
      id="schedules"
      class="channel-section"
      title="Schedules"
      lede="Work Ryker runs on a schedule and posts here."
    >
      <Kit.empty
        :if={@view.schedules.total == 0}
        variant={:hint}
        icon={:clock}
        title="Nothing is scheduled here"
        text="Ask Ryker in the channel to run something at a set time, and confirm what it proposes."
      />
      <.relation
        id="schedule-list"
        anchor="schedules"
        base={@base}
        params={@view.params}
        relation={@view.schedules}
        many="schedules"
      >
        <Kit.entity_row
          :for={item <- @view.schedules.items}
          id={"schedule-" <> item.ref}
          name={item.title}
          href={Paths.schedule(item.ref)}
          link_row
          state={schedule_state(item.status)}
          meta={[
            if(item.status == :active and item.next_occurrence_at,
              do:
                ShortTime.time(%{
                  __changed__: nil,
                  at: item.next_occurrence_at,
                  now: @now,
                  prefix:
                    if(DateTime.compare(item.next_occurrence_at, @now) == :lt,
                      do: "was due ",
                      else: "next run "
                    )
                })
            )
          ]}
        />
      </.relation>
    </Kit.section_card>
    """
  end

  attr(:view, :map, required: true)
  attr(:base, :string, required: true)
  attr(:now, :any, required: true)

  defp work(assigns) do
    assigns =
      assign(
        assigns,
        :activity,
        Activity.conversation_path("slack", assigns.view.scope.conversation_ref)
      )

    ~H"""
    <Kit.section_card
      id="episodes"
      class="channel-section"
      title="Recent work"
      lede="What Ryker worked on here, newest first."
    >
      <:actions :if={@view.episodes.total > 0}>
        <a href={@activity}>
          {if @view.episodes.total == 1,
            do: "Open in Activity",
            else: "All #{@view.episodes.total} conversations"}
        </a>
      </:actions>
      <Kit.empty
        :if={@view.episodes.total == 0}
        variant={:hint}
        icon={:activity}
        title="Ryker has not worked here yet"
        text="Mention Ryker in the channel to ask it for something."
      />
      <.relation
        id="episode-list"
        anchor="episodes"
        base={@base}
        params={@view.params}
        relation={@view.episodes}
        many="conversations"
      >
        <Kit.entity_row
          :for={item <- @view.episodes.items}
          id={"episode-" <> item.id}
          name={item.title || "Untitled request"}
          href={Paths.request(item.id)}
          link_row
          state={episode_state(item.state)}
          meta={[
            if(item.thread_ref, do: "in a thread", else: "in the channel"),
            if(item.execution_mode == :shadow, do: "evaluation run"),
            ShortTime.time(%{__changed__: nil, at: item.updated_at, now: @now, prefix: "updated "})
          ]}
        />
      </.relation>
    </Kit.section_card>
    """
  end

  attr(:usage, :map, required: true)

  defp usage(assigns) do
    assigns = assign(assigns, :priced, assigns.usage.costed + assigns.usage.estimated)

    ~H"""
    <Kit.section_card
      id="usage"
      class="channel-section"
      title="Usage"
      lede={window(@usage.window) <> ", " <> mode(@usage.mode) <> "."}
    >
      <:actions>
        <a href={@usage.link}>Requests</a>
        <a href={@usage.usage_path} aria-label="Usage & cost by channel">Usage &amp; cost</a>
      </:actions>
      <Kit.empty
        :if={@usage.executions == 0}
        variant={:hint}
        icon={:usage}
        title="No model work here in this window"
        text="What Ryker's work in this channel costs shows here once it runs."
      />
      <%= if @usage.executions > 0 do %>
        <dl class="channel-usage-headlines">
          <div>
            <dt>Runs</dt>
            <dd class="channel-usage-value">{Wording.number(@usage.executions)}</dd>
            <dd class="channel-usage-note">
              {@usage.measured} of {@usage.executions} reported tokens
            </dd>
          </div>
          <div>
            <dt>Cost</dt>
            <dd class={["channel-usage-value", @priced > 0 && "channel-usage-cost"]}>
              {if @priced > 0, do: Units.cost(@usage), else: "Not recorded"}
            </dd>
            <dd :if={@priced > 0} class="channel-usage-note">
              {@priced} of {@usage.executions} priced{if @usage.estimated > 0,
                do: " · #{@usage.estimated} estimated"}
            </dd>
          </div>
        </dl>
        <div :if={@usage.measured > 0} class="channel-token-groups">
          <.usage_tokens
            group="Input"
            values={[
              {"Fresh input", @usage.input_tokens},
              {"Cached input", @usage.cached_input_tokens}
            ]}
          />
          <.usage_tokens
            group="Output"
            values={[
              {"Output", @usage.output_tokens},
              {"Reasoning", @usage.reasoning_tokens}
            ]}
          />
        </div>
      <% end %>
    </Kit.section_card>
    """
  end

  attr(:group, :string, required: true)
  attr(:values, :list, required: true)

  defp usage_tokens(assigns) do
    ~H"""
    <div class="channel-token-group" role="group" aria-label={@group}>
      <p class="usage-group-label">{@group}</p>
      <dl class="channel-token-metrics">
        <div :for={{label, value} <- @values}>
          <dt>{label}</dt>
          <dd class="channel-usage-value">{Wording.number(value)}</dd>
        </div>
      </dl>
    </div>
    """
  end

  attr(:id, :string, required: true)
  attr(:anchor, :string, default: nil, doc: "Where the pager lands; the id by default")
  attr(:relation, :map, required: true)
  attr(:one, :string, default: nil)
  attr(:many, :string, required: true)
  attr(:base, :string, required: true)
  attr(:params, :map, required: true)
  slot(:inner_block, required: true)

  # One paged list in a section: its rows, then its own pager, which carries
  # every other list's page and lands back on this list.
  defp relation(assigns) do
    assigns =
      assign(assigns,
        anchor: assigns[:anchor] || assigns.id,
        recent: Map.get(assigns.relation, :recent, false)
      )

    ~H"""
    <div :if={@relation.total > 0} id={@id} class="channel-relation">
      <Kit.entity_list label={@many}>
        {render_slot(@inner_block)}
      </Kit.entity_list>
      <.link
        :if={@recent and @relation.total > length(@relation.items)}
        patch={page_path(@base, @params, @relation, 1, @anchor)}
        class="channel-learned-link"
      >
        View all {Wording.count(@relation.total, @one, @many)}
        <Components.icon name={:arrow} />
      </.link>
      <Components.pager
        :if={!@recent}
        page={@relation.page}
        pages={@relation.pages}
        path={&page_path(@base, @params, @relation, &1, @anchor)}
        label={"Pages of " <> @many}
        summary={"#{@relation.total} #{@many}"}
      />
    </div>
    """
  end

  defp base_path(%ChannelScope{} = scope),
    do: Paths.channel(scope.workspace_ref, scope.channel_ref)

  # One pager link carries every other section's resolved page and lands on
  # its own anchor, so paging summaries never resets episodes.
  defp page_path(base, params, relation, page, anchor) do
    params =
      if page > 1 or relation.key in ~w(summary_page knowledge_page),
        do: Map.put(params, relation.key, Integer.to_string(page)),
        else: Map.delete(params, relation.key)

    Paths.query(base, params) <> "#" <> anchor
  end

  # A row says what a thing is in a few lines; the whole text is one click
  # away, on the thing's own page or in the row's Details.
  @clamp 280

  defp clamp(text) when is_binary(text) and text != "", do: Text.shorten_to_word(text, @clamp)

  defp clamp(_empty), do: nil

  defp lifecycle("active"), do: {:on, "On"}
  defp lifecycle("disabled"), do: {:off, "Paused"}
  defp lifecycle(other), do: {:off, Episodes.label(other)}

  defp schedule_state(:active), do: {:on, "On"}
  defp schedule_state(:paused), do: {:off, "Paused"}
  defp schedule_state(:completed), do: {:off, "Finished"}
  defp schedule_state(status), do: {:off, Episodes.label(status)}

  defp episode_state(state) do
    word = Episodes.label(state)

    case to_string(state) do
      value when value in ~w(pending working delivery_pending) -> {:busy, word}
      value when value in ~w(blocked waiting_for_input) -> {:warn, word}
      "not_started" -> {:bad, word}
      _finished_or_waiting -> {:off, word}
    end
  end

  defp watches("github"), do: "watches GitHub events"
  defp watches("slack"), do: "watches Slack events"
  defp watches("slack_message"), do: "watches Slack messages"
  defp watches(nil), do: nil
  defp watches(trigger), do: "watches " <> String.downcase(Episodes.label(trigger))

  defp from(%{scope: :conversation}, _view), do: "set for this channel"

  defp from(%{scope: :repository, scope_ref: ref}, view),
    do: from_repository(%{__changed__: nil, ref: repository_name(ref, view)})

  defp from(%{scope: :workspace}, _view), do: "from the whole workspace"
  defp from(%{scope: :global}, _view), do: "from every workspace"

  defp from_repository(assigns), do: ~H"from repository <strong>{@ref}</strong>"

  # A repository by the name people know it by, owner/repo, never its ref
  # (andrewdryga-emisar read on this page on 2026-09-28).
  defp uses(repository, view),
    do: uses_repository(%{__changed__: nil, ref: repository_name(repository, view)})

  defp uses_repository(assigns), do: ~H"uses <strong>{@ref}</strong>"

  defp repository_name(ref, view), do: Map.get(Map.get(view, :repository_names, %{}), ref, ref)

  defp only_here(visibility)
       when visibility in ["conversation", "private", :conversation, :private],
       do: "only in this channel"

  defp only_here(_wider), do: nil

  defp used(%{use_count: 0}, _now), do: "not used yet"

  defp used(%{use_count: count, last_used_at: at}, now) do
    times = if count == 1, do: "used once", else: "used #{count} times"

    if at,
      do: ShortTime.time(%{__changed__: nil, at: at, now: now, prefix: times <> ", last "}),
      else: times
  end

  defp recalled(%{recall_count: 0}), do: "not recalled yet"
  defp recalled(%{recall_count: 1}), do: "recalled once"
  defp recalled(%{recall_count: count}), do: "recalled #{count} times"
  defp recalled(_item), do: nil

  defp expiry(nil, _now), do: nil

  defp expiry(at, now),
    do: ShortTime.time(%{__changed__: nil, at: at, now: now, prefix: "expires "})

  defp window("24h"), do: "Last 24 hours"
  defp window("30d"), do: "Last 30 days"
  defp window("all"), do: "All time"
  defp window(_default), do: "Last 7 days"

  defp mode("live"), do: "live work only"
  defp mode("shadow"), do: "evaluation runs only"
  defp mode(_all), do: "live work and evaluation runs"
end
