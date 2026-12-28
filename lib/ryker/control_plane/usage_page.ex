defmodule Ryker.ControlPlane.UsagePage do
  @moduledoc """
  Usage as an operator's ledger: totals, subscriptions, and the work behind
  them. An open page redraws when usage is recorded or a price changes
  (`subscriptions/0`).
  """
  alias Phoenix.HTML.Safe
  alias Ryker.{Accounting, Settings}
  alias Ryker.ControlPlane.ChartAxis
  alias Ryker.ControlPlane.{Components, ConsolePeople, GitHubNames, Kit, Paths}
  alias Ryker.ControlPlane.{SettingsRows, ShortTime, Units}
  alias Ryker.ControlPlane.UsageChart
  alias Ryker.Episodes
  alias Ryker.Slack
  alias Ryker.Wording
  alias Ryker.Work

  # Every work type the projection can name; anything else is a missing identity.
  @work_kinds ~w(admission learning self_analysis repository_knowledge completion_review weekly_review conversational standard deep continuation resumed task event_wait schedule publication approval rerun_quota rerun_validation rerun_knowledge rerun_wait rerun)

  def work_kinds, do: @work_kinds

  @doc """
  The topics an open Usage page listens to, as the context functions that
  subscribe to them (`Ryker.ControlPlane.WorkbenchLive`): every execution's
  usage and the prices in the settings.
  """
  def subscriptions,
    do: [
      {Accounting, :subscribe_usage, []},
      {Settings, :subscribe, []}
    ]

  def render(snapshot) do
    totals = snapshot.totals

    [
      "<div class=\"usage-page\">",
      filters(snapshot),
      "<section class=\"usage-summary\" aria-label=\"Usage summary\"><div class=\"usage-headlines\">",
      stat("Cost", money(totals), "usage-cost"),
      stat("Requests", Wording.number(value(totals, :requests))),
      stat("Executions", Wording.number(totals.attempts)),
      stat("Total tokens", Units.compact(value(totals, :tokens))),
      "</div>",
      resolved_cost(snapshot[:resolved]),
      "<div class=\"usage-token-groups\"><div class=\"usage-token-group\" role=\"group\" aria-labelledby=\"usage-input-heading\">",
      "<div class=\"usage-group-heading\"><span class=\"usage-group-label\" id=\"usage-input-heading\">Input</span>",
      "<span class=\"usage-cache-rate\">Cache hit rate <strong>",
      e(percent(totals.cache_hit_rate)),
      "</strong></span></div>",
      stat("Fresh input", Units.compact(totals.input_tokens)),
      stat("Cached input", Units.compact(totals.cached_input_tokens)),
      "</div><div class=\"usage-token-group\" role=\"group\" aria-labelledby=\"usage-output-heading\">",
      "<div class=\"usage-group-heading\"><span class=\"usage-group-label\" id=\"usage-output-heading\">Output</span></div>",
      stat("Output", Units.compact(totals.output_tokens)),
      stat("Reasoning", Units.compact(totals.reasoning_tokens)),
      "</div></div></section>",
      "<div class=\"usage-charts\"><section class=\"usage-trend-panel\"><h2>Token usage over time</h2>",
      UsageChart.render(snapshot.days),
      "</section><section class=\"usage-timing-panel\"><h2>Where the time went</h2>",
      timing(totals),
      "</section></div>",
      outcomes(snapshot),
      automation(snapshot),
      performance(Map.get(snapshot, :performance, []), snapshot),
      section("By account", "profiles", Map.get(snapshot, :profiles, []), snapshot, :profile),
      section(
        "By model",
        "models",
        Map.get(snapshot, :models, snapshot.targets),
        snapshot,
        :model
      ),
      section("By channel", "channels", snapshot.channels, snapshot, :channel),
      section("By repository", "repositories", snapshot.repositories, snapshot, :repository),
      section("By work type", "work-types", Map.get(snapshot, :kinds, []), snapshot, :kind),
      section("By user", "users", Map.get(snapshot, :users, []), snapshot, :user),
      methodology(snapshot),
      "</div>"
    ]
  end

  defp resolved_cost(%{requests: count, amount: amount, estimated: estimated}) when count > 0 do
    [
      "<div class=\"usage-stat usage-resolved\"><span>",
      e(Units.money(Decimal.div(amount, count), estimated > 0)),
      " per resolved request · Based on priced work in this window for ",
      e(Wording.number(count)),
      " ",
      Wording.word(count, "completed request"),
      "</span></div>"
    ]
  end

  defp resolved_cost(_), do: []

  @outcomes [
    {:deployments, "Deployment checks",
     "Completed rollout and apply checks with inspected supporting evidence"},
    {:actionable, "Supported findings",
     "backed by inspected evidence or an operator’s confirmation"},
    {:without_findings, "No new finding",
     "Completed requests with no retained finding beyond checkpoints in this window"},
    {:superseded, "Superseded work", "Only turns replaced or cancelled before settlement"}
  ]

  def outcome_options,
    do: for({key, label, _detail} <- @outcomes, do: {Atom.to_string(key), label, nil})

  def outcome_name(value) do
    Enum.find_value(@outcomes, "Unknown outcome", fn {key, label, _} ->
      if Atom.to_string(key) == value, do: label
    end)
  end

  defp outcomes(%{impact: impact} = snapshot) when map_size(impact) > 0 do
    [
      ~s(<section class="usage-section" id="usage-outcomes"><h2>Work outcomes</h2>),
      ~s(<div class="table-wrap"><table class="usage-breakdown-table usage-users-table">),
      "<thead><tr><th>Outcome</th><th>Requests</th><th>Cost</th><th>Average</th></tr></thead><tbody>",
      for {key, label, detail} <- @outcomes, row = impact[key] do
        [
          ~s(<tr><td class="usage-identity">),
          entity_link(label, %{outcome: Atom.to_string(key)}, snapshot),
          secondary(
            if(key == :actionable,
              do: "#{Wording.count(row.units, "finding")} #{detail}",
              else: detail
            )
          ),
          "</td><td>",
          e(Wording.number(row.requests)),
          ~s(</td><td class="usage-money">),
          e(Units.cost(row)),
          ~s(</td><td class="usage-money">),
          e(average_cost(row)),
          average_unit(row, key),
          "</td></tr>"
        ]
      end,
      "</tbody></table></div>",
      secondary(
        "Groups overlap. Averages include only requests with priced work in this window."
      ),
      observations(snapshot),
      "</section>"
    ]
  end

  defp outcomes(snapshot), do: observations(snapshot)

  defp average_unit(%{priced_units: 0}, _key), do: []

  defp average_unit(_row, :actionable),
    do: secondary("per finding")

  defp average_unit(_row, _key), do: secondary("per request")

  defp average_cost(%{priced_units: 0}), do: "—"

  defp average_cost(row) do
    amount = Decimal.add(row.cost_usd, row.estimated_cost_usd)
    Units.money(Decimal.div(amount, row.priced_units), row.estimated > 0)
  end

  defp observations(snapshot), do: [repeats(snapshot[:lookups]), waiting(snapshot[:waiting])]

  defp repeats(%{reads: reads, repeats: repeated}) when reads > 0 do
    secondary(
      "#{Wording.number(repeated)} of #{Wording.number(reads)} Emisar and GitHub lookups repeated the same saved arguments in the same scope."
    )
  end

  defp repeats(_), do: []

  defp waiting(%{measured: count, queued_ms: queued, overlap_ms: overlap})
       when count > 0 and queued > 0 do
    secondary(
      "Requests from people spent #{Units.duration(queued)} in the worker queue. Recorded automation overlapped #{Units.duration(overlap)} of that time."
    )
  end

  defp waiting(_), do: []

  defp automation(%{automation: [_ | _] = rows} = snapshot),
    do: section("By automation source", "automation", rows, snapshot, :automation)

  defp automation(_), do: []

  defp performance([], _), do: []

  defp performance(rows, snapshot) do
    [
      "<section id=\"model-performance\" class=\"usage-section\"><h2>Model performance by work type</h2>",
      "<div class=\"table-wrap\"><table class=\"usage-performance-table\"><thead><tr><th scope=\"col\">Work type / model</th><th scope=\"col\">Executions</th><th scope=\"col\">Tokens</th><th scope=\"col\">Failed runs</th><th scope=\"col\">Response corrections</th><th scope=\"col\">Average model time</th><th scope=\"col\">Cost</th></tr></thead><tbody>",
      Enum.map(Enum.take(rows, 500), fn row ->
        [
          "<tr><td>",
          kind_link(
            row.work_kind,
            kind_name(row.work_kind),
            %{
              work_kind: row.work_kind,
              model: row.model,
              provider: row.provider,
              effort: row.effort
            },
            snapshot
          ),
          "<br><small>",
          e(Enum.join(Enum.reject([row.provider, row.model, row.effort], &is_nil/1), " · ")),
          "</small></td><td>",
          e(Wording.number(row.attempts)),
          "</td><td>",
          e(tokens(row, :tokens)),
          "</td><td>",
          e(Wording.number(row.unsuccessful)),
          "</td><td>",
          e(Wording.number(row.corrections)),
          "</td><td>",
          e(Units.duration(row.average_provider_ms)),
          "</td><td class=\"usage-money\">",
          e(money(row)),
          "</td></tr>"
        ]
      end),
      "</tbody></table></div></section>"
    ]
  end

  defp filters(snapshot) do
    mode = Map.get(snapshot, :mode, "live")

    [
      "<div class=\"usage-filters\"><nav class=\"windows\" aria-label=\"Usage window\">",
      Enum.map(~w(24h 7d 30d all), fn window ->
        filter_link(%{window: window, mode: mode}, window, window == snapshot.window)
      end),
      "</nav><nav class=\"windows usage-scope\" aria-label=\"Execution scope\">",
      Enum.map([{"all", "All work"}, {"live", "Live work"}, {"shadow", "Evaluations"}], fn {scope,
                                                                                            label} ->
        filter_link(%{window: snapshot.window, mode: scope}, label, scope == mode)
      end),
      "</nav></div>"
    ]
  end

  defp filter_link(params, label, selected) do
    [
      "<a href=\"/usage?",
      e(Paths.encode_query(params)),
      "\"",
      if(selected, do: " aria-current=\"page\"", else: ""),
      ">",
      e(label),
      "</a>"
    ]
  end

  defp stat(label, amount, class \\ "") do
    [
      "<div class=\"usage-stat ",
      class,
      "\"><span>",
      label,
      "</span><strong>",
      e(amount),
      "</strong></div>"
    ]
  end

  # A row without a saved identity counts in every total but gets no row or
  # note of its own.
  defp section(title, id, rows, snapshot, kind) do
    known = Enum.reject(rows, &missing_identity?(&1, kind))

    [
      "<section class=\"usage-breakdown\" id=\"usage-",
      id,
      "\"><div class=\"usage-section-heading\"><h2>",
      title,
      "</h2><span>",
      if(length(rows) > 500, do: "500+", else: Wording.number(length(known))),
      "</span></div>",
      if(known == [] and rows != [], do: "", else: breakdown(known, snapshot, kind)),
      truncation(rows),
      "</section>"
    ]
  end

  defp breakdown([], _, kind) do
    {title, text} = empty(kind)
    Kit.empty_html(variant: :hint, icon: :usage, title: title, text: text)
  end

  defp breakdown(rows, snapshot, kind) when kind in [:user, :automation] do
    label = if kind == :user, do: "User", else: "Source"

    [
      "<div class=\"table-wrap\"><table class=\"usage-breakdown-table usage-users-table\"><thead><tr><th>#{label}</th><th>Requests</th><th>Tokens</th><th>Cost</th></tr></thead><tbody>",
      Enum.map(Enum.take(rows, 500), fn row ->
        [
          "<tr><td class=\"usage-identity\">",
          identity(row, snapshot, kind),
          "</td><td>",
          primary(Wording.number(value(row, :requests)), ""),
          "</td><td>",
          primary(tokens(row, :tokens), ""),
          "</td><td class=\"usage-money\">",
          e(Units.cost(row, kind == :automation)),
          "</td></tr>"
        ]
      end),
      "</tbody></table></div>"
    ]
  end

  defp breakdown(rows, snapshot, kind) do
    [
      "<div class=\"table-wrap\"><table class=\"usage-breakdown-table usage-detail-table\">",
      "<colgroup><col class=\"usage-name-col\"></colgroup><colgroup><col class=\"usage-count-col\"></colgroup>",
      "<colgroup><col span=\"2\" class=\"usage-token-col\"></colgroup><colgroup><col span=\"2\" class=\"usage-token-col\"></colgroup>",
      "<colgroup><col class=\"usage-performance-col\"></colgroup><colgroup><col class=\"usage-cost-col\"></colgroup>",
      "<thead><tr class=\"usage-column-groups\"><th scope=\"col\" rowspan=\"2\">",
      heading(kind),
      "</th><th scope=\"col\" rowspan=\"2\">Usage</th><th scope=\"colgroup\" colspan=\"2\" class=\"usage-group-start\">Input</th><th scope=\"colgroup\" colspan=\"2\" class=\"usage-group-start\">Output</th>",
      "<th scope=\"col\" rowspan=\"2\" class=\"usage-group-start usage-performance\">Performance</th><th scope=\"col\" rowspan=\"2\" class=\"usage-group-start\">Cost</th></tr>",
      "<tr class=\"usage-metric-headings\"><th scope=\"col\" class=\"usage-group-start\">Fresh input</th><th scope=\"col\">Cached input</th><th scope=\"col\" class=\"usage-group-start\">Output</th><th scope=\"col\">Reasoning</th></tr></thead><tbody>",
      Enum.map(Enum.take(rows, 500), &row(&1, snapshot, kind)),
      "</tbody></table></div>"
    ]
  end

  defp row(row, snapshot, kind) do
    [
      "<tr><td class=\"usage-identity\">",
      identity(row, snapshot, kind),
      "</td><td>",
      usage(row),
      secondary(percent(share(row, snapshot.totals)) <> " of tokens"),
      "</td>",
      Enum.map([:input_tokens, :cached_input_tokens, :output_tokens, :reasoning_tokens], fn key ->
        [
          "<td class=\"usage-token-cell",
          if(key in [:input_tokens, :output_tokens], do: " usage-group-start", else: ""),
          "\">",
          e(tokens(row, key)),
          "</td>"
        ]
      end),
      "<td class=\"usage-group-start usage-performance\">",
      primary(percent(Map.get(row, :cache_hit_rate)), " cache"),
      secondary("Avg. model time: " <> Units.duration(Map.get(row, :average_provider_ms))),
      "</td><td class=\"usage-money usage-group-start\">",
      e(money(row)),
      "</td></tr>"
    ]
  end

  # A group leads with the requests its link lists on Activity. Work that
  # belongs to no request, such as learning, leads with how many times it ran.
  defp usage(%{requests: requests} = row) when requests > 0 do
    [
      primary(Wording.number(requests), " " <> Wording.word(requests, "request")),
      secondary(executions(row) <> " · " <> tokens(row, :tokens) <> " tokens")
    ]
  end

  defp usage(row) do
    [
      primary(Wording.number(row.attempts), " " <> Wording.word(row.attempts, "execution")),
      secondary(tokens(row, :tokens) <> " tokens")
    ]
  end

  defp executions(row),
    do: Wording.number(row.attempts) <> " " <> Wording.word(row.attempts, "execution")

  # What an empty breakdown means. Channels are Slack channels and users are
  # people in Slack or GitHub, so either is empty while Chat work ran; "No
  # activity in this period" there contradicted the totals above it.
  defp empty(:channel),
    do: {"No work came from a Slack channel in this period", "Chat is not listed by channel."}

  defp empty(:user) do
    {"No work came from a person in this period",
     "Chat lists a person only when they signed in, through Tailscale or Cloudflare Access."}
  end

  defp empty(_kind),
    do: {"No activity in this period", "Choose a longer window to see earlier work."}

  defp truncation(rows) do
    if(length(rows) > 500,
      do: "<p>Showing the 500 largest groups. Totals include all activity.</p>",
      else: ""
    )
  end

  defp missing_identity?(row, :profile), do: is_nil(row.profile)

  defp missing_identity?(row, :kind), do: row.work_kind not in @work_kinds

  defp missing_identity?(row, :user), do: is_nil(row.actor)

  defp missing_identity?(row, :model),
    do: is_nil(row.model) or (Map.has_key?(row, :target) and is_nil(row.target))

  defp missing_identity?(_, _), do: false

  defp identity(row, snapshot, :profile) do
    [
      entity_link(row.profile, %{profile: row.profile, provider: row.provider}, snapshot),
      secondary(row.provider)
    ]
  end

  defp identity(row, snapshot, :model) do
    [
      entity_link(
        Enum.join(Enum.reject([row.model, Map.get(row, :effort)], &is_nil/1), "/"),
        %{model: row.model, provider: row.provider, effort: Map.get(row, :effort)},
        snapshot
      ),
      secondary(row.provider || "Provider not saved")
    ]
  end

  defp identity(row, snapshot, :channel),
    do: entity_link(channel(row), %{channel: row.conversation_ref}, snapshot)

  defp identity(row, snapshot, :repository) do
    entity_link(
      row[:repository_name] || "No repository",
      %{repository: row.repository_ref || ""},
      snapshot
    )
  end

  defp identity(row, snapshot, :kind),
    do: kind_link(row.work_kind, kind_name(row.work_kind), %{work_kind: row.work_kind}, snapshot)

  defp identity(row, snapshot, :automation) do
    label =
      automation_name(
        row.origin_source,
        row.origin_workspace,
        row.origin_actor,
        row.verification,
        row[:github_actor_login]
      )

    entity_link(
      label,
      %{
        automation: row.origin_actor,
        origin_source: row.origin_source,
        origin_workspace: row.origin_workspace,
        verification: row.verification
      },
      snapshot
    )
  end

  defp identity(row, snapshot, :user) do
    [
      entity_link(
        user(row),
        %{actor: row.actor, actor_kind: "user", workspace: row.workspace, source: row.source},
        snapshot
      ),
      source_line(row)
    ]
  end

  def automation_name(source, workspace, actor, verification, login \\ nil) do
    origin = automation_source(source, workspace, actor, login)

    case verification do
      "terraform_apply" -> "Terraform apply · " <> origin
      "github_rollout" -> "GitHub rollout · " <> origin
      "deployment_readiness" -> "Deployment readiness · " <> origin
      "deployment" -> "Deployment · " <> origin
      _ -> origin
    end
  end

  defp automation_source("slack", workspace, actor, _login), do: Slack.name(workspace, actor)

  defp automation_source("github", workspace, _actor, login) when is_binary(login),
    do: "GitHub · #{workspace} · @#{login}"

  defp automation_source(route, workspace, _actor, _login)
       when route in ~w(webhook github) and is_binary(workspace),
       do: "#{source_name(route)} · #{workspace}"

  defp automation_source(source, _workspace, _actor, _login), do: source_name(source)

  # Where a user comes from, under the name in small grey text with the
  # place's mark. A Slack member's opens their profile; the name opens their
  # activity. Andrew, 2026-10-03, of "Slack" in the name's size and colour:
  # "style them properly, you can use an icon if you want".
  defp source_line(%{source: "slack", workspace: workspace, actor: actor} = row) do
    case Slack.Names.person(workspace, actor) do
      %{href: href} when is_binary(href) ->
        [
          "<span class=\"usage-secondary\"><a class=\"usage-source\" href=\"",
          e(href),
          "\" target=\"_blank\" rel=\"noopener noreferrer\">",
          source_icon(row.source),
          e(source_name(row.source)),
          "</a></span>"
        ]

      _no_profile ->
        source_mark(row.source)
    end
  end

  defp source_line(row), do: source_mark(row.source)

  defp source_mark(source),
    do: [
      "<span class=\"usage-secondary\"><span class=\"usage-source\">",
      source_icon(source),
      e(source_name(source)),
      "</span></span>"
    ]

  defp source_icon(source) do
    case Map.get(%{"slack" => :slack, "github" => :github, "webhook" => :plug}, source) do
      nil -> ""
      name -> Safe.to_iodata(Components.icon(%{__changed__: nil, name: name, class: nil}))
    end
  end

  # Learning spends on batches of conversation inputs, never on an episode.
  defp kind_link("learning", label, _params, _snapshot),
    do: ["<a title=\"Learning\" href=\"/memory/learning\">", e(label), "</a>"]

  # Self-analysis spends on requests people were unhappy with, one model call
  # each, and belongs to no request of its own.
  defp kind_link("self_analysis", label, _params, _snapshot),
    do: ["<a title=\"What to fix\" href=\"/feedback/fix\">", e(label), "</a>"]

  # Reading each repository for its RYKER.md belongs to no request either.
  defp kind_link("repository_knowledge", label, _params, _snapshot),
    do: ["<a title=\"Repositories\" href=\"/repositories\">", e(label), "</a>"]

  defp kind_link("weekly_review", label, _params, _snapshot),
    do: ["<a title=\"Weekly report\" href=\"/settings/report\">", e(label), "</a>"]

  defp kind_link(_kind, label, params, snapshot), do: entity_link(label, params, snapshot)

  defp entity_link(label, params, snapshot) do
    params =
      Map.new(params, fn {key, value} -> {"usage_#{key}", value || ""} end)
      |> Map.merge(%{
        "mode" => Map.get(snapshot, :mode, "live"),
        "usage_window" => snapshot.window
      })

    [
      "<a title=\"",
      e(label),
      "\" href=\"/activity?",
      e(Paths.encode_query(params)),
      "\">",
      e(label),
      "</a>"
    ]
  end

  defp heading(:profile), do: "Account"
  defp heading(:model), do: "Provider / model"
  defp heading(:channel), do: "Channel"
  defp heading(:repository), do: "Repository"
  defp heading(:kind), do: "Work type"

  # A work type names what the execution bought, not an internal taxonomy.
  # "Admission", "Standard work" and "Deep work" were the router's own words for
  # its compute tiers and told an operator reading a cost page nothing.
  def kind_name("admission"), do: "Routing"
  def kind_name("learning"), do: "Learning"
  def kind_name("self_analysis"), do: "Self-analysis"
  def kind_name("completion_review"), do: "Completion review"
  def kind_name("weekly_review"), do: "Weekly operational review"
  def kind_name("repository_knowledge"), do: "Repository knowledge"
  def kind_name("conversational"), do: "Conversation"
  def kind_name("standard"), do: "Investigation"
  def kind_name("deep"), do: "Deep investigation"
  def kind_name("continuation"), do: "Continuation"
  def kind_name("resumed"), do: "Resumed work"
  def kind_name("task"), do: "Task"
  def kind_name("event_wait"), do: "Event wait"
  def kind_name("rerun_quota"), do: "Rerun after provider limit"
  def kind_name("rerun_validation"), do: "Rerun after validation changed"
  def kind_name("rerun_knowledge"), do: "Rerun after evidence changed"
  def kind_name("rerun_wait"), do: "Rerun after wait changed"
  def kind_name("rerun"), do: "Other rerun"
  def kind_name("schedule"), do: "Scheduled run"
  def kind_name("publication"), do: "Publication follow-up"
  def kind_name("approval"), do: "Approval"
  def kind_name(value), do: Episodes.Words.label(value || "unclassified")

  # By channel lists Slack channels; a row from anywhere else is named by its
  # own reference rather than passed off as a Slack channel.
  defp channel(%{transport: "slack", conversation_ref: ref}) do
    Slack.Names.destination(if String.starts_with?(ref, "slack:"), do: ref, else: "slack:" <> ref)
  end

  defp channel(row), do: "#{row.transport}:#{row.conversation_ref}"

  defp user(%{source: "slack", workspace: workspace, actor: actor}),
    do: Slack.Names.name(workspace, actor)

  # Someone in Chat, by the name their sign-in gave them.
  defp user(%{source: "control_plane", actor: actor}),
    do: (ConsolePeople.person(actor) || %{name: actor}).name

  defp user(%{source: "github", actor: actor} = row),
    do: GitHubNames.label(actor, row[:github_actor_login])

  defp user(row), do: row.actor

  # Where a user comes from, said quietly under the name.
  defp source_name(nil), do: "Automation"
  defp source_name("slack"), do: "Slack"
  defp source_name("control_plane"), do: "Chat"
  defp source_name("github"), do: "GitHub"
  defp source_name("webhook"), do: "Webhook"
  defp source_name(source), do: Episodes.Words.label(source)

  defp timing(totals) do
    segments = [
      {"Waiting for a worker", value(totals, :queued_ms), "queue"},
      {"Model", value(totals, :provider_ms), "execution"},
      {"Checking the answer", value(totals, :host_ms), "host"}
    ]

    total = Enum.sum(Enum.map(segments, &elem(&1, 1)))

    if total == 0 do
      Kit.empty_html(
        variant: :bare,
        icon: :clock,
        title: "No timing recorded yet",
        text: "How long work waited and ran shows here once Ryker works."
      )
    else
      {arcs, _} =
        Enum.map_reduce(segments, 0, fn {label, ms, class}, offset ->
          portion = ms / total * 100

          arc = [
            "<circle class=\"timing-",
            class,
            "\" cx=\"80\" cy=\"80\" r=\"62\" pathLength=\"100\" stroke-dasharray=\"",
            ChartAxis.coord(portion),
            " ",
            ChartAxis.coord(100 - portion),
            "\" stroke-dashoffset=\"",
            ChartAxis.coord(-offset),
            "\"><title>",
            label,
            ": ",
            Units.duration(ms),
            "</title></circle>"
          ]

          {arc, offset + portion}
        end)

      [
        "<div class=\"usage-donut\"><div class=\"usage-donut-chart\"><svg viewBox=\"0 0 160 160\" role=\"img\" aria-label=\"Time spent waiting for a worker, in the model and checking the answer\"><title>Where the time went</title>",
        arcs,
        "</svg><div class=\"donut-label\"><strong class=\"donut-total\">",
        Units.duration(total),
        "</strong> <span class=\"donut-caption\">total time</span></div></div><dl>",
        Enum.map(segments, fn {label, ms, class} ->
          [
            "<div><dt><span class=\"timing-key timing-",
            class,
            "\"></span>",
            label,
            "</dt><dd>",
            Units.duration(ms),
            "<span>",
            e(percent(ms / total)),
            "</span></dd></div>"
          ]
        end),
        "</dl></div>"
      ]
    end
  end

  # The saved prices that made this period's estimates, read the way Settings
  # › Model prices reads them. A model priced at two rates in the period says
  # the day each began; reasoning gets a column only when a price charges it.
  defp methodology(snapshot) do
    case Map.get(snapshot, :prices, []) do
      [] -> []
      prices -> rates_used(prices)
    end
  end

  defp rates_used(prices) do
    repeated =
      prices
      |> Enum.frequencies_by(& &1.execution_target)
      |> Enum.flat_map(fn {target, count} -> if count > 1, do: [target], else: [] end)

    reasoning? = Enum.any?(prices, &(&1.reasoning_usd_per_million != nil))

    [
      "<details class=\"measurement-notes\" id=\"cost-method\"><summary>Rates used for estimates</summary>",
      "<div class=\"table-wrap\"><table class=\"usage-pricing-table\"><thead><tr><th>Model</th><th>Fresh input</th><th>Cache reads</th><th>Output</th>",
      if(reasoning?, do: "<th>Reasoning</th>", else: ""),
      "</tr></thead><tbody>",
      Enum.map(prices, fn price ->
        [
          "<tr><td>",
          e(price_model(price.execution_target)),
          if(price.execution_target in repeated,
            do: secondary("from " <> ShortTime.day(price.effective_from, Date.utc_today())),
            else: ""
          ),
          "</td><td>",
          e(rate(price.input_usd_per_million)),
          "</td><td>",
          e(rate(price.cached_input_usd_per_million)),
          "</td><td>",
          e(rate(price.output_usd_per_million)),
          "</td>",
          if(reasoning?,
            do: ["<td>", e(rate(price.reasoning_usd_per_million)), "</td>"],
            else: ""
          ),
          "</tr>"
        ]
      end),
      "</tbody></table></div><p class=\"usage-rates-note\">USD per million tokens. API-equivalent rates, not subscription charges. ",
      "<a href=\"/settings/prices\">Change these in Settings › Model prices</a></p>",
      "</details>"
    ]
  end

  defp price_model(target) do
    case Work.ExecutionTarget.parts(target) do
      %{model: model} -> model
      nil -> target
    end
  end

  defp rate(nil), do: "—"
  defp rate(price), do: SettingsRows.usd(price)

  defp value(row, key), do: Map.get(row, key) || 0

  defp share(row, total) do
    if(value(total, :tokens) > 0 and value(row, :usage_measured) > 0,
      do: value(row, :tokens) / total.tokens
    )
  end

  defp primary(value, suffix), do: ["<strong>", e(value), "</strong>", e(suffix)]
  defp secondary(text), do: ["<span class=\"usage-secondary\">", e(text), "</span>"]
  # One total with reported and estimated cost together; "Rates used for
  # estimates" says how the estimated part was priced.
  defp money(%{attempts: 0}), do: Units.money(Decimal.new(0))
  defp money(row), do: Units.cost(row, false)

  defp tokens(row, key) do
    if(Map.get(row, :usage_measured, Map.get(row, :measured, 0)) > 0,
      do: Units.compact(value(row, key)),
      else: "—"
    )
  end

  defp percent(nil), do: "—"
  defp percent(share) when share > 0 and share < 0.001, do: "<0.1%"
  defp percent(share), do: Units.decimal(share * 100) <> "%"
  defp e(nil), do: ""
  defp e(text), do: Plug.HTML.html_escape(to_string(text))
end
