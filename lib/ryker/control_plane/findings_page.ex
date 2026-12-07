defmodule Ryker.ControlPlane.FindingsPage do
  @moduledoc """
  Findings (`/memory/findings`): the conclusions Ryker saved in its
  investigations, newest first. Ryker writes these itself. A person can mark
  one Ryker could not explain as explained, or forget one that is wrong;
  either asks first and stops Ryker using it (`Ryker.Records.Findings`). The
  page redraws when a finding is written or changes (`subscriptions/0`).

  Andrew, 2026-09-28: the list was "REALLY heavy, too much text and nobody
  will be able to use it", with a collapsible in every row, and it needed "a
  toggle filter to see only explained, unexplained, etc". The list is one
  line a finding (its conclusion, how it stands, its scope and when) under a
  toggle of the views it has; each row opens the finding's own page
  (`?finding=`), with the whole conclusion, why, the evidence behind it, the
  investigation, and what a person can do.
  """
  use Phoenix.Component
  import Ryker.ControlPlane.Components, only: [action_button: 1, filter_toolbar: 1, pager: 1]
  alias Phoenix.HTML.Safe
  alias Ryker.ControlPlane.{FindingsProjection, Kit, MemoryFormat, Paths}
  alias Ryker.Records
  alias Ryker.Slack

  @path "/memory/findings"
  # A conclusion runs to a few hundred characters; a row shows its start.

  @doc """
  The topics an open Findings page listens to, as the context functions that
  subscribe to them (`Ryker.ControlPlane.WorkbenchLive`): the records
  investigations write, findings among them.
  """
  def subscriptions, do: [{Records, :subscribe_records, []}]

  @doc "The query keys the Findings page reads."
  def query_keys, do: ["page", "q", "view"]

  @doc "Where one finding's page is."
  @spec path(String.t()) :: String.t()
  def path(id), do: Paths.query(@path, %{"finding" => id})

  @doc """
  The heading of one finding's page: the start of its conclusion as plain text,
  which the browser shows as the page title too, and the way back.
  """
  @spec heading(map()) :: map()
  def heading(finding),
    do: %{
      title: MemoryFormat.excerpt(finding.what, Slack.workspace(), 90),
      description: nil,
      back: {"All findings", @path}
    }

  @doc "The Findings body for a `FindingsProjection.list/1` view."
  @spec html(map()) :: iodata()
  def html(view), do: %{__changed__: nil, view: view} |> render() |> Safe.to_iodata()

  @doc "One finding's page body, for a `FindingsProjection.fetch/1` finding."
  @spec finding_html(map()) :: iodata()
  def finding_html(finding),
    do: %{__changed__: nil, item: finding} |> finding() |> Safe.to_iodata()

  def render(assigns) do
    assigns =
      assigns
      |> assign(:filed_count, get_in(assigns.view, [:views, "filed"]) || 0)
      |> assign(:q, Map.get(assigns.view, :q, ""))
      |> assign(:selected, Map.get(assigns.view, :view))

    ~H"""
    <div class="memory-view memory-findings">
      <Kit.counts label="Findings" items={counts(@view, @q, @selected)} />
      <Kit.toolbar :if={
        @view.total > 0 or @q != "" or not is_nil(@selected) or
          @filed_count > 0
      }>
        <.filter_toolbar
          id="findings-search"
          path={path_for(nil, "", nil)}
          label="Search findings"
          placeholder="Search findings"
          query={@q}
          filtered={@q != ""}
          hidden={if @selected, do: [{"view", @selected}], else: []}
          clear={if @selected, do: path_for(@selected, "", nil)}
        />
        <Kit.segmented
          :if={views(@view, @q, @selected) != []}
          label="Which findings"
          options={views(@view, @q, @selected)}
          patch
        />
      </Kit.toolbar>
      <Kit.entity_list :if={@view.items != []} label="Findings">
        <Kit.entity_row
          :for={item <- @view.items}
          id={"finding-" <> item.id}
          icon={:search}
          name={MemoryFormat.row_label(item.what)}
          href={path(item.id)}
          link_row
          state={state(item)}
          meta={[item.scope, MemoryFormat.time(item.at)]}
        />
      </Kit.entity_list>
      <Kit.empty
        :if={@view.items == [] and @q != ""}
        icon={:search}
        title={"No findings match \"#{@q}\""}
        text="Try other words, or clear the search to see every finding."
      />
      <Kit.empty
        :if={@view.items == [] and @q == "" and is_nil(@selected)}
        icon={:book}
        title={
          if @filed_count > 0, do: "All findings are filed on timelines", else: "No findings yet"
        }
        text={
          if @filed_count > 0,
            do: "Open Filed on timeline to review or restore them.",
            else:
              "When Ryker investigates a problem, it saves what it concluded here, with the evidence behind it."
        }
      />
      <Kit.empty
        :if={@view.items == [] and @q == "" and not is_nil(@selected)}
        icon={:book}
        title={"No findings are #{String.downcase(view_label(@selected))}"}
        text="Choose All to see every finding."
      />
      <.pager
        page={@view.page}
        pages={@view.pages}
        path={&path_for(@selected, @q, &1)}
        label="Finding pages"
      />
    </div>
    """
  end

  # One finding: how it stands, the whole conclusion and why, where it
  # applies, the evidence behind it, then what a person can do, forgetting
  # last.
  defp finding(assigns) do
    ~H"""
    <%!-- Inside the memory view like a topic's page: a section straight under
    the page was boxed by the secondary pages' rule, with 52px of empty space
    above Evidence (Andrew, 2026-09-28). --%>
    <div class="memory-view memory-finding-page">
      <article class="memory-topic memory-finding" id={"finding-" <> @item.id}>
        <Kit.status_line id="finding-status" state={state(@item) || unclassified()}>
          <span>{MemoryFormat.time(@item.at, "found ")}</span>
        </Kit.status_line>
        <Kit.facts
          id="finding-facts"
          facts={[
            {"Why", MemoryFormat.inline(@item.reason)},
            {"Scope", @item.scope},
            {"Investigation", MemoryFormat.link("Open the investigation", @item.path)}
          ]}
        />
        <div :if={@item.what && @item.what != heading(@item).title} class="memory-source-text">
          <h3>Full finding</h3>
          <div class="memory-topic-text">{MemoryFormat.inline(@item.what)}</div>
        </div>
      </article>
      <p :if={@item.status == :answered && !Map.get(@item, :resolution)}>
        {if Map.get(@item, :resolution_recorded),
          do: "The supporting finding is no longer available.",
          else: "This finding was marked explained without recording what happened."}
      </p>
      <section :if={Map.get(@item, :resolution)} class="memory-section">
        <h3>Recorded explanation</h3>
        <a href={path(@item.resolution.id)}>{MemoryFormat.inline(@item.resolution.what)}</a>
        <p>The linked finding contains the supporting evidence.</p>
      </section>
      <section
        :if={Map.get(@item, :related_to) || Map.get(@item, :occurrences, []) != []}
        class="memory-section"
      >
        <h3>Related findings</h3>
        <a :if={@item.related_to} href={path(@item.related_to)}>Open the grouped finding</a>
        <p :for={related <- @item.occurrences}>
          <a href={path(related.id)}>{MemoryFormat.inline(related.what)}</a>
        </p>
      </section>
      <section :if={@item.evidence != []} id="evidence" class="memory-section">
        <Kit.section_head
          title="Evidence"
          lede="The observations Ryker cited and where they came from."
        />
        <div class="entity-list" role="list" aria-label="Evidence">
          <MemoryFormat.row
            :for={{evidence, index} <- Enum.with_index(@item.evidence, 1)}
            id={"evidence-#{index}"}
            name={MemoryFormat.inline(evidence.text)}
            meta={[
              Map.get(evidence, :basis),
              Map.get(evidence, :source),
              MemoryFormat.link(evidence.label, evidence.path)
            ]}
          />
        </div>
      </section>
      <section
        :if={
          @item.status == :open and @item.classification == "unexplained" and
            !Map.get(@item, :timeline_only)
        }
        id="mark-explained"
        class="kit-card"
        aria-label="Mark explained"
      >
        <Kit.section_head
          title="Mark explained"
          lede="When you know why it happened. Ryker then stops bringing it up as an open question."
        >
          <:actions>
            <.action_button
              path={action_path(@item.id, "mark-explained")}
              label="Mark explained"
              modal={false}
              tone={:primary}
            />
          </:actions>
        </Kit.section_head>
      </section>
      <section
        :if={@item.status == :open && Map.get(@item, :timeline_only) == false}
        class="memory-section"
      >
        <.action_button path={action_path(@item.id, "timeline")} label="Keep on timeline only" />
      </section>
      <section
        :if={@item.status == :open && Map.has_key?(@item, :related_to) && !@item.related_to}
        class="memory-section"
      >
        <.action_button
          path={action_path(@item.id, "group")}
          label="Group with related finding"
          modal={false}
        />
      </section>
      <section :if={@item.status == :open && Map.get(@item, :filed)} class="memory-section">
        <.action_button path={action_path(@item.id, "restore")} label="Restore to Findings" />
      </section>
      <section :if={@item.status == :open && Map.get(@item, :related_to)} class="memory-section">
        <.action_button path={action_path(@item.id, "ungroup")} label="Ungroup finding" />
      </section>
      <section :if={review = Map.get(@item, :diagnosis_review)} class="memory-section">
        <% {title, description} = diagnosis_review_text(review.action, @item) %>
        <Kit.section_head title={title} lede={description}>
          <:actions>
            <.action_button
              path={action_path(@item.id, review.action)}
              label={
                if review.action == "confirm-diagnosis",
                  do: "Confirm diagnosis",
                  else: "Withdraw confirmation"
              }
              modal={false}
            />
          </:actions>
        </Kit.section_head>
      </section>
      <Kit.remove_card
        :if={@item.status == :open}
        id="forget-finding"
        title="Forget finding"
        text="Ryker stops using it: later requests no longer read it. The investigation keeps it in its history."
        path={action_path(@item.id, "forget")}
      />
    </div>
    """
  end

  defp diagnosis_review_text("confirm-diagnosis", _item) do
    {"Review diagnosis",
     "Check the cited observations. Confirming the cause makes it reusable in future investigations with the same access."}
  end

  defp diagnosis_review_text("withdraw-diagnosis", %{evidence_current: false}) do
    {"Previous confirmation",
     "The cited evidence changed. This finding can no longer support a reusable case. You can withdraw the earlier confirmation."}
  end

  defp diagnosis_review_text("withdraw-diagnosis", _item) do
    {"Operator-confirmed diagnosis",
     "A signed-in operator confirmed this cause for future investigations. Withdrawing the confirmation removes that decision."}
  end

  # How many findings the list holds, then how many are not explained yet.
  defp counts(view, search, selected) do
    unexplained = Map.get(view, :unexplained, 0)

    [
      Kit.list_total(view.total, {"finding", "findings"}, search != "" or not is_nil(selected)),
      unexplained > 0 && is_nil(selected) &&
        %{
          value: unexplained,
          label: "not explained yet",
          tone: :warn,
          href: path_for("unexplained", search, nil)
        }
    ]
    |> Enum.filter(& &1)
  end

  # All, then each view that has a finding, in a fixed order; the chosen one
  # stays even when a search empties it.
  defp views(view, search, selected) do
    present =
      Enum.filter(
        FindingsProjection.views(),
        &(Map.get(Map.get(view, :views, %{}), &1, 0) > 0 or &1 == selected)
      )

    if present == [] do
      []
    else
      [{"All", path_for(nil, search, nil), is_nil(selected)}] ++
        Enum.map(present, &{view_label(&1), path_for(&1, search, nil), &1 == selected})
    end
  end

  defp view_label("unexplained"), do: "Not explained yet"
  defp view_label("explained"), do: "Explained"
  defp view_label("expected"), do: "Expected"
  defp view_label("out_of_scope"), do: "Out of scope"
  defp view_label("filed"), do: "Filed on timeline"
  defp view_label("forgotten"), do: "Forgotten"

  defp path_for(view, search, page) do
    [{"view", view}, {"q", search}, {"page", page}]
    |> Enum.reject(fn {_key, value} -> value in [nil, "", 1] end)
    |> Paths.encode_query()
    |> case do
      "" -> @path
      query -> @path <> "?" <> query
    end
  end

  # Asking first, then back to this finding's page (`Ryker.ControlPlane.Router`).
  defp action_path(id, action), do: "/actions/finding/#{id}/#{action}"

  # What a person settled comes first; otherwise how Ryker classified it. Each
  # says what it means on hover and focus.
  defp state(%{timeline_only: true}),
    do: {:off, "Timeline only", "This observation is kept with the original investigation."}

  defp state(%{status: :dismissed}) do
    {:off, "Forgotten",
     "Someone forgot this finding, so Ryker no longer uses it. The investigation keeps it in its history."}
  end

  defp state(%{status: :answered}) do
    {:on, "Marked explained",
     "Someone marked this finding explained, so Ryker no longer treats it as an open question."}
  end

  defp state(%{classification: "explained", evidence_current: false}),
    do: {:warn, "Evidence changed", "This finding's original explanation needs fresh evidence."}

  defp state(%{classification: "explained", confirmed_diagnosis: true}) do
    {:on, "Operator-confirmed diagnosis",
     "A signed-in operator confirmed this diagnosis for future investigations."}
  end

  defp state(%{classification: "explained", directly_observed: false}) do
    {:warn, "Reported explanation",
     "Ryker recorded this explanation. It still needs an independent check."}
  end

  defp state(%{classification: "unexplained"}),
    do: {:warn, "Not explained yet", "Ryker could not say why this happened yet."}

  defp state(%{classification: "explained"}),
    do: {:on, "Explained", "The evidence Ryker cites shows why it happened."}

  defp state(%{classification: "expected"}),
    do: {:off, "Expected", "Ryker's reason says why this is normal."}

  defp state(%{classification: "out_of_scope"}),
    do: {:off, "Out of scope", "Ryker's reason says why it looked no further."}

  defp state(_item), do: nil

  defp unclassified,
    do: {:off, "Not classified", "Ryker saved this without saying how it stands."}
end
