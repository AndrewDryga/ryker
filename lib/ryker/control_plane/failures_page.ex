defmodule Ryker.ControlPlane.FailuresPage do
  @moduledoc """
  Failures: the work Ryker could not finish on its own, and one failure's own
  page.

  On 2026-09-24 Andrew opened this page, saw two cards reading "Working-copy
  cleanup stopped" over a big "Resume cleanup" button, and asked what he was
  meant to learn, what the button does, whether it would work, and why Ryker
  could not do it by itself. Each row now answers those four questions in
  that order: its name says what stopped, its state says whether a retry
  should work, its text says who is affected and why Ryker stopped, and the
  line under its facts says what the button does before anyone presses it.
  An action that cannot work yet is never the row's button; the row says what
  has to change first and links to where to change it.

  The words come from `FailureExplanation`, which the confirmation pages read
  too, so the page and the confirmation cannot describe one action two ways.
  Rows are Kit rows grouped by impact: failures that leave someone without a
  reply come first, followed by automated notices and housekeeping.
  An open list or failure page redraws when anything that can stop, or be
  retried, changes (`subscriptions/0`).
  """
  use Phoenix.Component
  alias Phoenix.HTML.Safe
  alias Ryker.ControlPlane.{Components, FailureExplanation, FailureProjection, Kit, OutboundLink}
  alias Ryker.ControlPlane.ShortTime
  alias Ryker.ControlPlane.SlackMarkdown
  alias Ryker.UTCDateTime
  alias Ryker.Wording

  @doc """
  The topics an open Failures list or failure page listens to, as the context
  functions that subscribe to them (`Ryker.ControlPlane.WorkbenchLive`): every
  kind of work that can stop (messages and routing, requests and their
  sessions, replies, reactions and the weekly report, Emisar approvals, code
  changes, incident rooms, Slack controls, cards and statuses, learning), the
  workers and credentials a retry needs, the channels, and who retried what.
  """
  def subscriptions do
    [
      {Ryker.Ingress.Inbox, :subscribe_inputs, []},
      {Ryker.Episodes, :subscribe_episodes, []},
      {Ryker.Work.Custody, :subscribe_sessions, []},
      {Ryker.Delivery.PlatformActionCustody, :subscribe_platform_actions, []},
      {Ryker.Delivery.RoutingResponseCustody, :subscribe_routing_responses, []},
      {Ryker.WeeklyReport.Custody, :subscribe_reports, []},
      {Ryker.Emisar.Approvals, :subscribe_approvals, []},
      {Ryker.Publication.Custody, :subscribe_publications, []},
      {Ryker.Slack.IncidentRooms, :subscribe_rooms, []},
      {Ryker.Slack.InteractionAudits, :subscribe_interactions, []},
      {Ryker.Slack.TaskCards, :subscribe_task_cards, []},
      {Ryker.Slack.ThreadStatuses, :subscribe_thread_statuses, []},
      {Ryker.Slack.ChannelConfigurations, :subscribe_channels, []},
      {Ryker.Learning, :subscribe_learning, []},
      {Ryker.CoopFleet.ControlPlane.Workers, :subscribe_workers, []},
      {Ryker.Credentials, :subscribe, []},
      {Ryker.Operator.Actions, :subscribe_actions, []},
      {Ryker.Settings, :subscribe, []}
    ]
  end

  @doc "The one sentence under the page title."
  @spec description() :: String.t()
  def description,
    do: "Work Ryker couldn't finish by itself. Open one to see what happened and what you can do."

  @doc """
  The Failures list: the counts, then the failures grouped by who they affect.
  `options[:page_only]` says the rows are one page of more, and the counts
  then say they describe this page: they read as the whole list's while older
  failures were a page away (2026-10-04 review).
  """
  @spec list([map()], DateTime.t(), keyword()) :: iodata()
  def list(rows, now \\ DateTime.utc_now(), options \\ []) do
    explained = Enum.map(rows, &{&1, FailureExplanation.explain(&1, now)})

    groups = Enum.group_by(explained, fn {_row, explanation} -> explanation.impact end)

    %{
      __changed__: nil,
      groups: groups,
      counts: counts(explained, groups, now, Keyword.get(options, :page_only, false)),
      now: now
    }
    |> list_view()
    |> Safe.to_iodata()
  end

  defp sections do
    [
      {:people, "affects-people", "Affects people",
       "Requests that may need a reply, an update or a result.", "Failures that affect people"},
      {:automated, "automated-notices", "Automated notices",
       "Alerts and jobs with no recorded request from a person.", "Automated notices"},
      {:housekeeping, "housekeeping", "Housekeeping",
       "Background work such as cleanup and learning. No reply, update or result depends on these, but some need a decision from you.",
       "Housekeeping failures"}
    ]
  end

  defp list_view(assigns) do
    ~H"""
    <div class="failures-page">
      <%= if @groups == %{} do %>
        <Kit.empty
          icon={:check}
          title="Nothing needs you"
          text="When Ryker can't finish something by itself, like a reply, a Slack update or a cleanup, it shows up here with what you can do."
        />
      <% else %>
        <Kit.counts label="Failures" items={@counts} />
        <section
          :for={{impact, id, title, lede, label} <- sections()}
          :if={@groups[impact]}
          class="failures-group"
          aria-labelledby={id}
        >
          <Kit.section_head id={id} title={title} lede={lede} />
          <Kit.entity_list label={label}>
            <.row :for={{row, explanation} <- @groups[impact]} row={row} e={explanation} now={@now} />
          </Kit.entity_list>
        </section>
      <% end %>
    </div>
    """
  end

  @doc """
  The way to older failures and back, under the list.

  The list holds a hundred at a time, newest first. Past that, older failures
  are the next page; past the deepest page the list reads, the page says more
  exist instead of dropping them without a word.
  """
  @spec pager(pos_integer(), :none | :next_page | :unlisted) :: iodata()
  def pager(page, older) do
    listed = FailureProjection.page_size() * FailureProjection.maximum_page()

    %{__changed__: nil, page: page, older: older, listed: listed}
    |> pager_view()
    |> Safe.to_iodata()
  end

  defp pager_view(assigns) do
    ~H"""
    <nav :if={@page > 1 or @older != :none} class="pagination" aria-label="Failure pages">
      <a :if={@page > 1} href={failures_page(@page - 1)}>← Newer failures</a>
      <span>Page {@page}</span>
      <a :if={@older == :next_page} href={failures_page(@page + 1)}>Older failures →</a>
      <span :if={@older == :unlisted}>Only the newest {@listed} failures are listed.</span>
    </nav>
    """
  end

  defp failures_page(1), do: "/failures"
  defp failures_page(page), do: "/failures?page=#{page}"

  # The tile carries the row's tone: a person is needed, it failed, or it is
  # only housekeeping.
  defp tile_tone({tone, _word}) when tone in [:warn, :bad], do: tone
  defp tile_tone(_state), do: :off

  attr(:row, :map, required: true)
  attr(:e, :map, required: true)
  attr(:now, :any, required: true)

  # The row says what to do next, and the whole row opens the failure's page,
  # where its options are buttons.
  defp row(assigns) do
    title =
      assigns.row[:request_title] || FailureExplanation.place(assigns.row) || assigns.e.title

    assigns = assign(assigns, :title, title)

    ~H"""
    <Kit.entity_row
      name={@title}
      href={FailureExplanation.path(@row)}
      link_row
      icon={:incident}
      icon_tone={tile_tone(@e.state)}
      state={@e.state}
      text={if @title == @e.title, do: @e.summary, else: @e.title}
      meta={[@e.next, stopped(@row, @now), FailureExplanation.attempts(@row), request_link(@row)]}
      class="failure-row"
    />
    """
  end

  @doc "One failure's own page: what happened, what it affects, what was tried and what can be done."
  @spec detail(map(), DateTime.t()) :: iodata()
  def detail(row, now \\ DateTime.utc_now()) do
    explanation = FailureExplanation.explain(row, now)

    %{
      __changed__: nil,
      row: row,
      e: explanation,
      facts: facts(row, now),
      details: FailureExplanation.details(row),
      steps: FailureExplanation.cleanup_steps(row),
      report: get_in(row, [:work_recovery, :model_output])
    }
    |> detail_view()
    |> Safe.to_iodata()
  end

  defp detail_view(%{row: %{kind: "retention"}} = assigns) do
    ~H"""
    <div class="failure-page">
      <p :if={@facts != []} class="failure-status">
        <span :for={fact <- @facts} class="failure-status-fact">{fact}</span>
      </p>
      <Kit.section_card id="failure-summary" label="Cleanup status">
        <p class="failure-cleanup-cause">{List.first(@e.cause)}</p>
        <p class="failure-cleanup-impact">The worker may still have this session's files.</p>
        <div :if={@e.options != []} class="failure-cleanup-actions">
          <.option_action :for={option <- @e.options} option={option} />
        </div>
        <details class="failure-cleanup-details">
          <summary>Cleanup details</summary>
          <ol :if={@steps != []} class="failure-steps" aria-label="Cleanup steps">
            <li :for={step <- @steps} data-state={step.state}>
              <strong>{step.label}</strong> <span>{step.status}</span>
            </li>
          </ol>
          <p :for={paragraph <- Enum.drop(@e.cause, 1)}>{paragraph}</p>
          <p :for={option <- @e.options} :if={option[:note]}>{option.note}</p>
          <p :for={fact <- @details}><strong>{fact.label}</strong> {fact.value}</p>
        </details>
      </Kit.section_card>
    </div>
    """
  end

  # Andrew, 2026-09-28, of this page: "this is shitton of text without proper
  # design, page is not usable". Four headed runs of prose are now two cards:
  # what happened, in labelled rows a person can scan, then what they can do,
  # one row an option with its button. What the failure's own sources said is
  # a row of what happened; its references are on no page (Andrew,
  # 2026-10-03: ""Technical details" can be dropped?").
  defp detail_view(assigns) do
    ~H"""
    <div class="failure-page">
      <p class="failure-status">
        <Kit.state tone={elem(@e.state, 0)} word={elem(@e.state, 1)} />
        <span :for={fact <- @facts} class="failure-status-fact">{fact}</span>
      </p>

      <Kit.section_card id="failure-summary" title="What happened" class="failure-summary">
        <dl class="failure-rows">
          <div :if={@e.happened != []}>
            <dt>What stopped</dt>
            <dd>
              <p :for={paragraph <- @e.happened}>{paragraph}</p>
            </dd>
          </div>
          <div :if={@e.cause != []}>
            <dt>Why</dt>
            <dd>
              <p :for={paragraph <- @e.cause}>{paragraph}</p>
            </dd>
          </div>
          <div :if={@e.affects != []}>
            <dt>{if @e.impact == :automated, do: "What is affected", else: "Who is waiting"}</dt>
            <dd>
              <p :for={paragraph <- @e.affects}>{paragraph}</p>
            </dd>
          </div>
          <div :if={@e.tried != []}>
            <dt>What Ryker tried</dt>
            <dd>
              <p :for={paragraph <- @e.tried}>{paragraph}</p>
            </dd>
          </div>
          <div :if={@details != []}>
            <dt>Details</dt>
            <dd>
              <p :for={fact <- @details}>
                {fact.label}:
                <Kit.person :if={fact[:presentation] == :person} person={fact.value} /><span :if={
                  fact[:presentation] != :person
                }>{fact.value}</span>
              </p>
            </dd>
          </div>
        </dl>
        <details :if={@report} class="recovery-worker-report failure-report">
          <summary>The worker's last answer</summary>
          <p class="recovery-attribution">
            The worker wrote this. Ryker has not checked the claims in it.
          </p>
          <div class="recovery-model-output">
            {SlackMarkdown.html(@report)}
          </div>
        </details>
      </Kit.section_card>

      <Kit.section_card
        id="failure-options"
        title="What you can do"
        lede={@e.options_lede}
        class="failure-options"
      >
        <Kit.entity_list label="What you can do">
          <Kit.entity_row
            :for={option <- @e.options}
            name={option.label}
            state={option[:outlook]}
            text={option.effect}
            meta={List.wrap(option[:note])}
            class={["failure-option", (!option[:path] and !option[:href]) && "failure-option-passive"]}
          >
            <:actions :if={option[:path] || option[:href]}>
              <.option_action option={option} />
            </:actions>
          </Kit.entity_row>
        </Kit.entity_list>
      </Kit.section_card>
    </div>
    """
  end

  attr(:option, :map, required: true)

  defp option_action(assigns) do
    ~H"""
    <Components.action_button
      :if={@option[:path]}
      path={@option.path}
      label={@option.label}
      tone={if @option[:recommended], do: :primary, else: :secondary}
    />
    <a
      :if={@option[:href]}
      class={["ui-button", if(@option[:recommended], do: "primary", else: "secondary")]}
      href={@option.href}
      {OutboundLink.attributes(@option.href)}
    >{@option[:link] || @option.label}</a>
    """
  end

  # The facts every row and page leads with: the request it belongs to, where
  # it happened, when it stopped and how many times Ryker tried.
  defp facts(row, now) do
    Enum.reject(
      [
        request(row),
        FailureExplanation.place(row),
        stopped(row, now),
        FailureExplanation.attempts(row)
      ],
      &is_nil/1
    )
  end

  defp request_link(row) do
    case FailureExplanation.request(row) do
      %{href: href} -> anchor(%{href: href, text: "Open request"})
      %{text: text} -> text
      _missing -> nil
    end
  end

  defp request(row) do
    case FailureExplanation.request(row) do
      %{href: href, text: text} -> anchor(%{href: href, text: text})
      %{text: text} -> text
      nil -> nil
    end
  end

  defp stopped(%{updated_at: at}, now) when not is_nil(at),
    do: ShortTime.time(%{__changed__: nil, at: at, now: now, prefix: "stopped "})

  defp stopped(_row, _now), do: nil

  defp anchor(assigns), do: ~H|<a href={@href} {OutboundLink.attributes(@href)}>{@text}</a>|

  # "1 affects people · 2 housekeeping · 1 should work if retried · 10 h since
  # the oldest stopped": who is affected first, then what a person can do now.
  defp counts(explained, groups, now, page_only?) do
    people = Map.get(groups, :people, [])
    automated = Map.get(groups, :automated, [])
    housekeeping = Map.get(groups, :housekeeping, [])
    ready = Enum.count(explained, fn {_row, explanation} -> explanation.outlook == :ready end)

    [
      if(page_only?, do: %{value: length(explained), label: "on this page"}),
      if(people != [],
        do: %{
          value: length(people),
          label: Wording.word(length(people), "affects people", "affect people"),
          tone: :warn
        }
      ),
      if(automated != [],
        do: %{
          value: length(automated),
          label: Wording.word(length(automated), "automated notice", "automated notices")
        }
      ),
      if(housekeeping != [], do: %{value: length(housekeeping), label: "housekeeping"}),
      if(ready > 0, do: %{value: ready, label: "should work if retried"}),
      oldest(explained, now)
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp oldest(explained, now) do
    explained
    |> Enum.map(fn {row, _explanation} -> Map.get(row, :updated_at) end)
    |> Enum.reject(&is_nil/1)
    |> Enum.min_by(&DateTime.to_unix(UTCDateTime.to_utc(&1), :microsecond), fn -> nil end)
    |> case do
      nil -> nil
      at -> %{value: FailureExplanation.age(at, now), label: "since the oldest stopped"}
    end
  end
end
