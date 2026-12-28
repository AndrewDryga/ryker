defmodule Ryker.ControlPlane.UsagePageTest do
  use Ryker.DataCase, async: false
  alias Ryker.Accounting.Execution
  alias Ryker.ControlPlane.{Activity, Assets, ConsolePeople, ShortTime, UsagePage}
  alias Ryker.ControlPlane.{RequestFilters, UsageProjection}
  alias Ryker.Episodes
  alias Ryker.Fixtures.Episodes, as: EpisodeFixtures
  alias Ryker.Ingress.Inbox
  alias Ryker.Ingress.Input, as: ChatInput
  alias Ryker.QueryWork
  alias Ryker.Settings
  alias Ryker.Slack.Input
  alias Ryker.Work.{Session, Turn}
  require Phoenix.LiveViewTest

  @actor "control-plane:local"

  test "usage shows live work by default without an execution ledger or generic methodology" do
    html = UsageProjection.page(%{}) |> UsagePage.render() |> IO.iodata_to_binary()

    for label <- [
          "Requests",
          "Total tokens",
          "Fresh input",
          "Cached input",
          "Output",
          "Reasoning",
          "Cache hit rate",
          "By account",
          "Token usage over time",
          "By model",
          "By channel",
          "By repository",
          "By work type",
          "Where the time went"
        ] do
      assert html =~ label
    end

    refute html =~ "<h2>Measurement coverage"
    refute html =~ "Coop profiles"
    # The part of a model's name after the @ is the account it ran on, the
    # word Settings › Models and every other page use.
    refute html |> LazyHTML.from_fragment() |> LazyHTML.text() =~ ~r/profile/i
    refute html =~ "UTC · empty days"
    refute html =~ "id=\"cost-method\""
    refute html =~ "Individual executions"
    refute html =~ "Execution ledger"
    refute html =~ "Each execution contributes one cost"
    refute html =~ "Dates use UTC"
    assert html =~ "Evaluations"
    document = LazyHTML.from_document(html)

    assert document |> LazyHTML.query(".usage-scope [aria-current=page]") |> LazyHTML.text() ==
             "Live work"
  end

  test "model and effort form one readable label and average model time is explicit" do
    # Operators read 1.3m as a token count; the duration must name what it measures.
    snapshot = UsageProjection.page(%{})

    model =
      Map.merge(snapshot.totals, %{
        attempts: 1,
        usage_measured: 1,
        input_tokens: 41_500,
        cached_input_tokens: 800,
        output_tokens: 729,
        reasoning_tokens: 25,
        model: "gpt-5.6-sol",
        effort: "high",
        provider: "codex",
        average_provider_ms: 78_000
      })

    html = %{snapshot | models: [model]} |> UsagePage.render() |> IO.iodata_to_binary()
    assert html =~ "gpt-5.6-sol/high"
    assert html =~ "Avg. model time: 1 min 18 s"
    refute html =~ "High effort"
    refute html =~ "/ execution"

    document = LazyHTML.from_document(html)
    headers = LazyHTML.query(document, "#usage-models thead tr:last-child th")

    assert Enum.map(LazyHTML.to_tree(headers), &(LazyHTML.from_tree([&1]) |> LazyHTML.text())) ==
             ["Fresh input", "Cached input", "Output", "Reasoning"]

    cells = LazyHTML.query(document, "#usage-models tbody .usage-token-cell")

    assert Enum.map(LazyHTML.to_tree(cells), &(LazyHTML.from_tree([&1]) |> LazyHTML.text())) ==
             ["41.5k", "800", "729", "25"]

    assert LazyHTML.query(document, "#usage-models th[scope=colgroup]") |> LazyHTML.text() ==
             "InputOutput"

    # Broken group borders made Performance appear to belong to Output.
    assert LazyHTML.query(document, "#usage-models thead tr:first-child .usage-group-start")
           |> LazyHTML.text() == "InputOutputPerformanceCost"

    assert LazyHTML.query(document, "#usage-models colgroup col") |> LazyHTML.attribute("span") ==
             ["2", "2"]

    # Performance used to drift left while every neighboring numeric group was centered.
    assert LazyHTML.query(document, "#usage-models th.usage-performance") |> LazyHTML.text() ==
             "Performance"

    assert LazyHTML.query(document, "#usage-models td.usage-performance") |> LazyHTML.text() =~
             "Avg. model time: 1 min 18 s"
  end

  # The performance table compared runs and latency but omitted the resources
  # those exact groups used, forcing an operator to cross-reference other tables.
  test "model performance includes token and cost totals for the same work type and model" do
    for {input, cached, output, reasoning, cost} <- [
          {1_200, 300, 500, 200, "0.10"},
          {800, 200, 100, 50, "0.15"}
        ] do
      execution!("admission",
        usage_input_tokens: input,
        usage_cached_input_tokens: cached,
        usage_output_tokens: output,
        usage_reasoning_tokens: reasoning,
        usage_cost_recorded: true,
        usage_cost_usd: Decimal.new(cost)
      )
    end

    execution!("admission",
      execution_mode: "shadow",
      usage_input_tokens: 1_000_000,
      usage_cost_recorded: true,
      usage_cost_usd: Decimal.new("99")
    )

    table =
      UsageProjection.page(%{})
      |> UsagePage.render()
      |> IO.iodata_to_binary()
      |> LazyHTML.from_document()
      |> LazyHTML.query("#model-performance table")

    assert rows(table, "thead tr") == [
             [
               "Work type / model",
               "Executions",
               "Tokens",
               "Failed runs",
               "Response corrections",
               "Average model time",
               "Cost"
             ]
           ]

    # Reasoning is already included in output; it must not be counted twice.
    assert [[identity, "2", "3.1k", "0", "0", "—", "$0.25"]] = rows(table, "tbody tr")
    assert identity =~ "Routing"
    assert identity =~ "gpt-5.6-sol"
  end

  test "model performance distinguishes unknown usage from measured zero and combines cost sources" do
    snapshot = UsageProjection.page(%{})

    for {usage, expected_tokens, expected_cost} <- [
          {%{attempts: 1}, "—", "Not measured"},
          {%{attempts: 1, usage_measured: 1, costed: 1}, "0", "$0"},
          {%{
             attempts: 2,
             usage_measured: 2,
             tokens: 2_000,
             costed: 1,
             cost_usd: Decimal.new("0.25"),
             estimated: 1,
             estimated_cost_usd: Decimal.new("0.10")
           }, "2k", "$0.35"}
        ] do
      performance =
        snapshot.totals
        |> Map.merge(usage)
        |> Map.merge(%{
          work_kind: "admission",
          provider: "codex",
          model: "gpt-5.6-sol",
          effort: "medium",
          corrections: 0
        })

      table =
        %{snapshot | performance: [performance]}
        |> UsagePage.render()
        |> IO.iodata_to_binary()
        |> LazyHTML.from_document()
        |> LazyHTML.query("#model-performance table")

      assert [[_identity, _runs, ^expected_tokens, _failed, _corrections, _time, ^expected_cost]] =
               rows(table, "tbody tr")
    end
  end

  test "estimate rates do not repeat spend totals already shown in the usage breakdowns" do
    for effort <- ~w(medium high) do
      execution!("work",
        execution_target: "codex:gpt-5.6-sol/#{effort}@default",
        usage_input_tokens: 1_000,
        usage_cached_input_tokens: 9_000,
        usage_output_tokens: 500
      )
    end

    execution!("work",
      execution_target: "codex:gpt-5.6-terra/medium@default",
      usage_cached_input_tokens: 0,
      usage_output_tokens: 0,
      usage_cost_recorded: true,
      usage_cost_usd: Decimal.new("0.50")
    )

    document =
      UsageProjection.page(%{})
      |> UsagePage.render()
      |> IO.iodata_to_binary()
      |> LazyHTML.from_document()

    pricing = LazyHTML.query(document, "#cost-method")
    assert LazyHTML.text(pricing) =~ "Rates used for estimates"
    refute LazyHTML.text(pricing) =~ "$0.54"
    refute LazyHTML.text(pricing) =~ "$0.50"
    refute LazyHTML.text(pricing) =~ "executions"

    # Both efforts were priced by the one price saved for the model, and the
    # model that reported its own cost used none.
    assert rows(pricing, "tbody tr") == [["gpt-5.6-sol", "$4.00", "$0.40", "$20.00"]]

    # 2 × $0.0176 estimated + $0.50 reported.
    assert LazyHTML.query(document, ".usage-summary .usage-cost") |> LazyHTML.text() =~ "$0.54"
  end

  # Andrew, 2026-09-25: the rates table sat flush under "Rates used for
  # estimates" with its note glued under it in body text, and nothing said
  # where the rates are set. The table now opens 12px under the summary, the
  # note sits 8px under it in the secondary colour, and it ends with the way
  # to change them.
  test "the estimate rates end with the way to change them in Settings" do
    execution!("work", usage_cached_input_tokens: 0, usage_output_tokens: 0)

    document =
      UsageProjection.page(%{})
      |> UsagePage.render()
      |> IO.iodata_to_binary()
      |> LazyHTML.from_document()

    [note] =
      LazyHTML.query(document, "#cost-method > .table-wrap + p.usage-rates-note")
      |> Enum.to_list()

    assert note |> LazyHTML.text() |> String.split() |> Enum.join(" ") ==
             "USD per million tokens. API-equivalent rates, not subscription charges. " <>
               "Change these in Settings › Model prices"

    assert LazyHTML.query(note, "a[href='/settings/prices']") |> LazyHTML.text() ==
             "Change these in Settings › Model prices"

    css =
      Assets.call(
        Plug.Test.conn(:get, String.replace_prefix(Assets.path("workspace.css"), "/assets", "")),
        []
      ).resp_body

    [_, table] = Regex.run(~r/\.usage-page #cost-method > \.table-wrap \{([^}]+)\}/, css)
    assert table =~ "margin-top:12px"
    [_, rates] = Regex.run(~r/#cost-method > \.usage-rates-note \{([^}]+)\}/, css)
    assert rates =~ "margin-top:8px"
    assert rates =~ "color:var(--ryker-text-secondary)"
  end

  # Found in manual testing on 2026-09-26: edits to Model prices never changed
  # any estimate. "Rates used for estimates" listed rates compiled into Ryker,
  # so it showed prices nobody had saved and never one they had.
  test "the rates used for estimates are the saved prices that made them" do
    {:ok, _snapshot} = Settings.initialize(@actor)
    now = DateTime.utc_now()
    yesterday = Date.add(DateTime.to_date(now), -1)

    # The price saved from 5 Sep priced three days ago; a new one from
    # yesterday priced today.
    save_price!(%{
      execution_target: "codex:gpt-5.6-sol",
      input_usd_per_million: "5",
      cached_input_usd_per_million: "0.50",
      output_usd_per_million: "25",
      effective_from: yesterday,
      provenance: "https://developers.openai.com/api/docs/pricing"
    })

    # A newly signed-in provider whose price bills reasoning on its own.
    save_price!(%{
      execution_target: "claude:claude-sonnet-5",
      input_usd_per_million: "3",
      cached_input_usd_per_million: "0.30",
      output_usd_per_million: "15",
      reasoning_usd_per_million: "15",
      effective_from: "2026-09-01",
      provenance: "https://www.anthropic.com/pricing"
    })

    tokens = [usage_cached_input_tokens: 0, usage_output_tokens: 0, usage_reasoning_tokens: 0]

    execution!(
      "work",
      [
        execution_target: "codex:gpt-5.6-sol/medium@default",
        recorded_at: DateTime.add(now, -3, :day)
      ] ++ tokens
    )

    execution!("work", [execution_target: "codex:gpt-5.6-sol/high@default"] ++ tokens)
    execution!("work", [execution_target: "claude:claude-sonnet-5/high@default"] ++ tokens)

    # Luna reported its own cost, so no price of its made an estimate.
    execution!(
      "work",
      [
        execution_target: "codex:gpt-5.6-luna/low@default",
        usage_cost_recorded: true,
        usage_cost_usd: Decimal.new("0.01")
      ] ++ tokens
    )

    pricing =
      UsageProjection.page(%{})
      |> UsagePage.render()
      |> IO.iodata_to_binary()
      |> LazyHTML.from_document()
      |> LazyHTML.query("#cost-method")

    assert rows(pricing, "thead tr") == [
             ["Model", "Fresh input", "Cache reads", "Output", "Reasoning"]
           ]

    # A model priced at two rates in the period says the day each began.
    assert rows(pricing, "tbody tr") == [
             ["claude-sonnet-5", "$3.00", "$0.30", "$15.00", "$15.00"],
             [
               "gpt-5.6-sol" <> "from " <> ShortTime.day(~D[2026-09-05], Date.utc_today()),
               "$4.00",
               "$0.40",
               "$20.00",
               "—"
             ],
             [
               "gpt-5.6-sol" <> "from " <> ShortTime.day(yesterday, Date.utc_today()),
               "$5.00",
               "$0.50",
               "$25.00",
               "—"
             ]
           ]
  end

  test "an execution without a saved model is not presented as an unknown model" do
    # Four historical failures appeared as a model row with no useful measurements.
    snapshot = UsageProjection.page(%{})
    totals = %{snapshot.totals | attempts: 4}
    model = Map.merge(totals, %{model: nil, effort: nil, provider: "unrecorded"})

    html =
      %{snapshot | totals: totals, models: [model]} |> UsagePage.render() |> IO.iodata_to_binary()

    document = LazyHTML.from_document(html)
    refute html =~ "Unknown model"
    assert LazyHTML.query(document, "#usage-models tbody tr") |> LazyHTML.to_tree() == []
  end

  test "the page narrates no gaps: no missing token reports, unsaved identities or performance caveat" do
    # Andrew, 2026-09-19: "25 executions have no token report", "5 executions
    # without a saved work type" and the caveat under Model performance were
    # noise on a page he reads for totals. Unmeasured rows still show "—" and
    # "Not measured" where they appear; the page stops narrating the gaps.
    snapshot = UsageProjection.page(%{})
    totals = %{snapshot.totals | attempts: 4}
    row = Map.merge(totals, %{requests: 2})

    html =
      %{
        snapshot
        | totals: totals,
          models: [Map.merge(row, %{model: nil, effort: nil, provider: "unrecorded"})],
          profiles: [Map.merge(row, %{profile: nil, provider: "unrecorded", models: []})],
          kinds: [Map.put(row, :work_kind, "unclassified")],
          users: [Map.merge(row, %{actor: nil, source: "slack", workspace: "T123"})],
          performance: [
            Map.merge(row, %{
              work_kind: "standard",
              provider: "codex",
              model: "gpt-5.6-sol",
              effort: "medium",
              corrections: 0,
              unsuccessful: 0
            })
          ]
      }
      |> UsagePage.render()
      |> IO.iodata_to_binary()

    assert html =~ "Model performance by work type"
    refute html =~ "no token report"
    refute html =~ "without a saved"
    refute html =~ "answer-quality"
    refute html =~ "transport retries"
  end

  test "profiles are flat and missing metadata is not presented as a profile or work type" do
    # Old runs created fake profiles and work types that could not explain any activity.
    snapshot = UsageProjection.page(%{})
    row = Map.merge(snapshot.totals, %{attempts: 4, requests: 2})

    profiles = [
      Map.merge(row, %{
        profile: "emisar",
        provider: "codex",
        models: [Map.merge(row, %{model: "gpt-5.6-sol", provider: "codex", effort: "medium"})]
      }),
      Map.merge(row, %{profile: nil, provider: "unrecorded", models: []})
    ]

    html =
      %{snapshot | profiles: profiles, kinds: [Map.put(row, :work_kind, "unclassified")]}
      |> UsagePage.render()
      |> IO.iodata_to_binary()

    document = LazyHTML.from_document(html)

    assert length(LazyHTML.query(document, "#usage-profiles tbody > tr") |> LazyHTML.to_tree()) ==
             1

    assert LazyHTML.query(document, "#usage-profiles thead th[rowspan='2']")
           |> Enum.map(&LazyHTML.text/1)
           |> hd() == "Account"

    refute LazyHTML.text(document) =~ ~r/profile/i
    assert LazyHTML.query(document, "#usage-profiles details") |> LazyHTML.to_tree() == []
    refute html =~ "Unattributed profile"
    refute html =~ "Unclassified work"
    assert LazyHTML.query(document, "#usage-work-types tbody tr") |> LazyHTML.to_tree() == []
  end

  test "people focus on requests tokens and cost instead of provider internals" do
    snapshot = UsageProjection.page(%{})

    person =
      Map.merge(snapshot.totals, %{
        attempts: 2,
        requests: 1,
        actor: "andrew",
        source: "github",
        workspace: "emisar"
      })

    html = %{snapshot | users: [person]} |> UsagePage.render() |> IO.iodata_to_binary()
    document = LazyHTML.from_document(html)
    headers = document |> LazyHTML.query("#usage-users th") |> LazyHTML.to_tree()

    assert Enum.map(headers, fn node -> LazyHTML.from_tree([node]) |> LazyHTML.text() end) == [
             "User",
             "Requests",
             "Tokens",
             "Cost"
           ]

    assert document |> LazyHTML.query("#usage-users tbody tr") |> LazyHTML.text() =~ "andrew"
    refute document |> LazyHTML.query("#usage-users") |> LazyHTML.text() =~ "reasoning"
  end

  # The VA1 ledger and its Activity drilldown exposed two numeric GitHub account
  # references even though GitHub had named the people in the triggering events.
  test "GitHub usage and Activity show the last observed login while filtering by account ID" do
    actor = "github-user:42"
    opening = github_entry!(actor, %{"id" => 42, "login" => "previous-login"})
    renamed = github_entry!(actor, %{"id" => 42, "login" => "current-login"})
    github_entry!(actor, %{"id" => 58, "login" => "different-account"})
    unknown = github_entry!("github-user:59", %{"id" => 59})

    for entry <- [opening, unknown] do
      execution!("admission",
        source_id: entry.id,
        transport: "github",
        conversation_ref: entry.destination_conversation_ref
      )
    end

    # Retention keeps attribution and removes the body the username came with.
    [opening.id, renamed.id]
    |> Ryker.Ingress.Inbox.Entry.Query.by_ids()
    |> Repo.update_all(
      set: [content: %{"retention" => "pruned"}, operational_pruned_at: DateTime.utc_now()]
    )

    section =
      %{"window" => "all"}
      |> UsageProjection.page()
      |> UsagePage.render()
      |> IO.iodata_to_binary()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#usage-users")

    names = LazyHTML.query(section, ".usage-identity a")
    assert Enum.map(names, &LazyHTML.text/1) == ["@current-login", "GitHub user"]

    [href, _unknown] = LazyHTML.attribute(names, "href")
    params = URI.decode_query(URI.parse(href).query)
    assert params["usage_actor"] == actor
    assert Activity.list(params).total == 1

    filters =
      Phoenix.LiveViewTest.render_component(&RequestFilters.render/1, %{
        params: params,
        path: "/activity",
        menu: "usage_actor",
        values: UsageProjection.filter_options(params)
      })
      |> LazyHTML.from_fragment()

    assert filters |> LazyHTML.query(".filter-chip-value") |> LazyHTML.text() =~ "@current-login"

    assert filters
           |> LazyHTML.query(~s(button[phx-value-choice="github-user:42"]))
           |> LazyHTML.text() =~ "@current-login"
  end

  test "each user says quietly where they come from" do
    # Andrew, 2026-09-19: "By person" became "By user", and a name alone did not
    # say whether it belonged to a Slack member, a GitHub account or a webhook.
    snapshot = UsageProjection.page(%{})
    row = Map.merge(snapshot.totals, %{attempts: 1, requests: 1})

    users =
      for {source, actor} <- [{"slack", "U123"}, {"github", "andrew"}, {"webhook", "deploys"}],
          do: Map.merge(row, %{source: source, actor: actor, workspace: "T123"})

    html = %{snapshot | users: users} |> UsagePage.render() |> IO.iodata_to_binary()
    document = LazyHTML.from_document(html)
    assert LazyHTML.query(document, "#usage-users h2") |> LazyHTML.text() == "By user"
    refute html =~ "By person"

    sources =
      LazyHTML.query(document, "#usage-users tbody td.usage-identity .usage-secondary")
      |> Enum.map(&LazyHTML.text/1)

    assert sources == ["Slack", "GitHub", "Webhook"]

    # A Slack member reads as a person, never their ID, and "Slack" beneath
    # the name opens their profile, the way every person links to Slack
    # (Andrew, 2026-09-26). The name itself still opens their activity.
    [slack, github, _webhook] =
      document |> LazyHTML.query("#usage-users tbody td.usage-identity") |> Enum.to_list()

    refute LazyHTML.text(slack) =~ "U123"

    assert slack |> LazyHTML.query(".usage-secondary a") |> LazyHTML.attribute("href") == [
             "https://slack.com/app_redirect?team=T123&channel=U123"
           ]

    assert github |> LazyHTML.query(".usage-secondary a") |> Enum.empty?()

    # Small and grey with the place's mark, never the name's size and colour
    # (Andrew, 2026-10-03: ""slack" should not be same as large and same style
    # as username link to episodes, style them properly, you can use an icon").
    assert document |> LazyHTML.query("#usage-users .usage-source svg") |> Enum.count() == 3

    css =
      Assets.call(
        Plug.Test.conn(:get, String.replace_prefix(Assets.path("workspace.css"), "/assets", "")),
        []
      ).resp_body

    [_, link] = Regex.run(~r/td:first-child a\.usage-source \{([^}]+)\}/, css)
    assert link =~ "font-size:14px"
    assert link =~ "color:var(--ryker-text-secondary)"
  end

  test "profile names are escaped and reported and estimated executions contribute one total" do
    snapshot = UsageProjection.page(%{})

    row =
      Map.merge(snapshot.totals, %{
        attempts: 2,
        requests: 1,
        usage_measured: 1,
        provider: "codex",
        profile: "<script>profile</script>",
        models: [],
        costed: 1,
        cost_usd: Decimal.new("1.00"),
        estimated: 1,
        estimated_cost_usd: Decimal.new("0.25")
      })

    html = %{snapshot | profiles: [row]} |> UsagePage.render() |> IO.iodata_to_binary()
    assert html =~ "&lt;script&gt;profile&lt;/script&gt;"
    refute html =~ "<script>profile</script>"
    assert html =~ "$1.25"
    refute html =~ "reported +"
    refute html =~ "≈ $"
  end

  # A 33-minute total crossed the donut's inner ring. Keep totals in a bounded,
  # wrapping HTML label, not SVG text that cannot reflow as durations grow.
  test "timing totals can wrap inside the ring without shortening their duration" do
    snapshot = UsageProjection.page(%{})

    for {ms, duration} <- [
          {850, "850 ms"},
          {59_500, "59.5 s"},
          {1_990_000, "33 min 10 s"},
          {2_123_000, "35 min 23 s"},
          {35_999_940_000, "9999 h 59 min"}
        ] do
      totals = Map.merge(snapshot.totals, %{provider_ms: ms, queued_ms: 0, host_ms: 0, timed: 1})

      document =
        %{snapshot | totals: totals}
        |> UsagePage.render()
        |> IO.iodata_to_binary()
        |> LazyHTML.from_document()

      assert document |> LazyHTML.query(".usage-donut-chart .donut-total") |> LazyHTML.text() ==
               duration

      assert document |> LazyHTML.query(".usage-donut-chart .donut-caption") |> LazyHTML.text() ==
               "total time"

      # An already-open tab kept the previous stylesheet after a deploy and
      # showed "35 min 23 stotal time". Text must stay separated without CSS.
      assert document |> LazyHTML.query(".donut-label") |> LazyHTML.text() ==
               duration <> " total time"

      assert document |> LazyHTML.query(".usage-donut svg text") |> Enum.empty?()
    end

    css =
      Assets.call(
        Plug.Test.conn(:get, String.replace_prefix(Assets.path("workspace.css"), "/assets", "")),
        []
      ).resp_body

    assert css =~ ".donut-label"
    assert css =~ "overflow-wrap:anywhere"
  end

  test "unmeasured groups are not presented as zero tokens and tiny timing shares remain visible" do
    snapshot = UsageProjection.page(%{})

    row =
      Map.merge(snapshot.totals, %{attempts: 1, provider: "codex", profile: "emisar", models: []})

    totals =
      Map.merge(snapshot.totals, %{
        tokens: 100,
        provider_ms: 100_000,
        host_ms: 1,
        queued_ms: 100,
        timed: 1
      })

    html =
      %{snapshot | profiles: [row], totals: totals} |> UsagePage.render() |> IO.iodata_to_binary()

    assert html =~ "— tokens"
    assert html =~ "— of tokens"
    assert html =~ "Not measured"
    assert html =~ "<0.1%" or html =~ "&lt;0.1%"
    # QA re-test, 2026-09-26: the chart said "Host processing". It names the
    # parts the way the request timeline does.
    assert html =~ "Time spent waiting for a worker, in the model and checking the answer"

    for label <- ["Waiting for a worker", "Model", "Checking the answer"] do
      assert html =~ "</span>#{label}</dt>"
    end

    refute html =~ "Host processing"
  end

  test "work types people and sub-cent costs remain useful in populated breakdowns" do
    snapshot = UsageProjection.page(%{})

    row =
      Map.merge(snapshot.totals, %{
        attempts: 1,
        requests: 1,
        usage_measured: 1,
        tokens: 1_200_000,
        input_tokens: 1_100_000,
        cached_input_tokens: 50_000,
        output_tokens: 50_000,
        costed: 0,
        estimated: 1,
        estimated_cost_usd: Decimal.new("0.0012"),
        provider_ms: 3_600_000,
        average_provider_ms: 3_600_000,
        timed: 1
      })

    kinds =
      Enum.map(
        ~w(conversational standard deep continuation resumed task event_wait schedule publication approval unclassified),
        &Map.put(row, :work_kind, &1)
      )

    users =
      Enum.map(
        [{"github", "andrew"}, {"slack", "U123"}],
        fn {source, actor} ->
          Map.merge(row, %{source: source, actor: actor, workspace: "T123"})
        end
      )

    html =
      %{snapshot | totals: row, kinds: kinds, users: users}
      |> UsagePage.render()
      |> IO.iodata_to_binary()

    for label <- [
          "Conversation",
          "Investigation",
          "Deep investigation",
          "Continuation",
          "Resumed work",
          "Task",
          "Event wait",
          "Scheduled run",
          "Publication follow-up",
          "Approval",
          "andrew",
          "$0.0012",
          "1.2M",
          "1 h"
        ] do
      assert html =~ label
    end
  end

  test "learning executions are a named work type that opens the memory page" do
    # The background memory learner spends tokens on every batch it judges, and
    # an unnamed work type sent operators to an episode list that can never hold
    # a learning turn.
    snapshot = UsageProjection.page(%{})

    row =
      Map.merge(snapshot.totals, %{
        attempts: 1,
        requests: 1,
        usage_measured: 1,
        tokens: 5_640,
        input_tokens: 4_100,
        cached_input_tokens: 900,
        output_tokens: 640,
        reasoning_tokens: 120,
        provider_ms: 7_500,
        average_provider_ms: 7_500,
        timed: 1
      })

    kinds = [Map.put(row, :work_kind, "learning")]

    performance = [
      Map.merge(row, %{
        work_kind: "learning",
        provider: "codex",
        model: "gpt-5.6-luna",
        effort: "low",
        corrections: 0,
        unsuccessful: 0
      })
    ]

    html =
      %{snapshot | totals: row, kinds: kinds, performance: performance}
      |> UsagePage.render()
      |> IO.iodata_to_binary()

    assert html =~ "Learning"
    refute html =~ "without a saved work type"
    document = LazyHTML.from_document(html)

    assert LazyHTML.query(document, "#usage-work-types a") |> LazyHTML.attribute("href") ==
             ["/memory/learning"]

    assert LazyHTML.query(document, "#model-performance tbody a") |> LazyHTML.attribute("href") ==
             ["/memory/learning"]
  end

  # Self-analysis asks the learning models once per request people were
  # unhappy with; its spend reads as a work type of its own, never as
  # unclassified work, and opens the page that lists what it analyzed.
  test "completion review spend has its own work type" do
    execution!("completion_review", [])
    snapshot = UsageProjection.page(%{})
    assert [%{work_kind: "completion_review", attempts: 1}] = snapshot.kinds
    assert snapshot |> UsagePage.render() |> IO.iodata_to_binary() =~ "Completion review"
  end

  test "self-analysis spend reads as its own work type and opens What to fix" do
    execution!("improvement", [])

    snapshot = UsageProjection.page(%{})
    assert [%{work_kind: "self_analysis", attempts: 1}] = snapshot.kinds

    document = snapshot |> UsagePage.render() |> IO.iodata_to_binary() |> LazyHTML.from_document()
    assert document |> LazyHTML.query("#usage-work-types") |> LazyHTML.text() =~ "Self-analysis"

    assert LazyHTML.query(document, "#usage-work-types a") |> LazyHTML.attribute("href") ==
             ["/feedback/fix"]
  end

  test "every request count on Usage opens an Activity list of exactly that many requests" do
    # QA, 2026-09-25: "Routing 21 episodes" opened Activity at "25 items".
    # Usage counted the episodes its executions belonged to, while Activity
    # also lists every message routing read that never became one, so the
    # figure and the list it opened disagreed.
    {:ok, %{episode: episode}} = Episodes.apply(EpisodeFixtures.admit_input())
    execution!("admission", episode_id: episode.id)
    execution!("work", episode_id: episode.id)

    {:ok, input} =
      Input.new(%{
        actor: %{kind: :user, ref: "U123"},
        channel_ref: "C456",
        content: %{"text" => "Is checkout healthy?"},
        event_kind: :message,
        event_ref: "Ev-usage-counts",
        message_ref: "1787832099.000100",
        occurred_at: DateTime.utc_now(),
        revision: 1,
        thread_ref: nil,
        workspace_ref: "T123"
      })

    {:ok, %{entry: entry}} = Inbox.record(input)
    execution!("admission", source_id: entry.id)

    document =
      UsageProjection.page(%{})
      |> UsagePage.render()
      |> IO.iodata_to_binary()
      |> LazyHTML.from_document()

    counted =
      for row <- LazyHTML.query(document, ".usage-breakdown tbody tr"),
          [href] = row |> LazyHTML.query("td.usage-identity > a") |> LazyHTML.attribute("href"),
          String.starts_with?(href, "/activity?") do
        count = row |> LazyHTML.query("td:nth-child(2) strong") |> LazyHTML.text()
        name = row |> LazyHTML.query("td.usage-identity > a") |> LazyHTML.text()
        listed = Activity.list(URI.decode_query(URI.parse(href).query)).total

        assert String.to_integer(count) == listed,
               "#{name} says #{count} and opens #{href}, which lists #{listed}"

        name
      end

    assert "Routing" in counted
  end

  # A Work turn's spend belongs to the message that started it, which the
  # turn names by `ingress-turn:<message id>` (`Ryker.Admission`).
  test "a work turn's spend counts for the person whose message started it" do
    conversation = "control-plane:lab:" <> Ecto.UUID.generate()
    entry = chat_entry!(conversation, "tailscale:andrew@example.com")
    turn = turn!("ingress-turn:" <> entry.id)

    execution!("work",
      source_id: turn.id,
      transport: "control_plane",
      conversation_ref: conversation,
      usage_input_tokens: 700
    )

    assert [%{actor: "tailscale:andrew@example.com", attempts: 1}] =
             UsageProjection.page(%{}).users
  end

  # 1,467 reruns were reported as unclassified, hiding almost two fifths
  # of the cost. Link a replacement to its own predecessor, never its successor.
  test "rerun spend follows the saved transfer reason and opens the matching work type" do
    first = turn!("turn:event-wait:" <> Ecto.UUID.generate())
    rerun = "turn:rerun:" <> first.id
    reason = Ryker.ErrorDetail.detail(:work_validation_state_changed)

    {:ok, intent} =
      Ryker.Work.Cancellation.new_transfer(rerun, "transfer:rerun:" <> first.id, nil, reason)

    previous =
      Ecto.Changeset.change(first,
        last_error_code: "owner_transferred",
        last_error_detail: reason,
        cancellation_intent: intent
      )

    Repo.update!(previous)

    for ref <- [
          rerun,
          "turn:rerun:quota:1:0:" <> Ecto.UUID.generate(),
          "turn:rerun:2:" <> Ecto.UUID.generate(),
          "turn:rerun:missing"
        ] do
      turn =
        Repo.insert!(%Turn{
          episode_id: first.episode_id,
          session_id: first.session_id,
          turn_ref: ref,
          status: :pending
        })

      execution!("work",
        source_id: turn.id,
        episode_id: first.episode_id,
        usage_cost_recorded: true,
        usage_cost_usd: Decimal.new("0.25")
      )
    end

    snapshot = UsageProjection.page(%{})

    assert Map.new(snapshot.kinds, &{&1.work_kind, &1.attempts}) ==
             %{"rerun_validation" => 1, "rerun_quota" => 1, "rerun" => 2}

    assert Decimal.equal?(snapshot.totals.cost_usd, 1)
    html = snapshot |> UsagePage.render() |> IO.iodata_to_binary()
    assert html =~ "Rerun after validation changed"
    assert html =~ "usage_work_kind=rerun_validation"
    assert html =~ "Rerun after provider limit"
  end

  test "an evidence rerun can itself be replaced without losing the first cause" do
    first = turn!("turn:event-wait:" <> Ecto.UUID.generate())

    Enum.reduce([:work_knowledge_context_stale, :work_wait_state_changed], first, fn reason,
                                                                                     parent ->
      ref = "turn:rerun:" <> parent.id
      detail = Ryker.ErrorDetail.detail(reason)

      {:ok, intent} =
        Ryker.Work.Cancellation.new_transfer(ref, "transfer:rerun:" <> parent.id, nil, detail)

      Repo.update!(
        Ecto.Changeset.change(parent, last_error_detail: detail, cancellation_intent: intent)
      )

      child =
        Repo.insert!(%Turn{
          episode_id: parent.episode_id,
          session_id: parent.session_id,
          turn_ref: ref,
          status: :pending
        })

      execution!("work", source_id: child.id, episode_id: parent.episode_id)
      child
    end)

    assert Enum.sort(Enum.map(UsageProjection.page(%{}).kinds, & &1.work_kind)) ==
             ["rerun_knowledge", "rerun_wait"]
  end

  # A single release produced 13 reviews. Their retries and follow-ups lost
  # their automation source, and a second ledger row could double-count a read.
  test "automation costs include later work while repeated reads count each call once" do
    turn = opened_turn!(:bot, "github_rollout")

    followup =
      Repo.insert!(%Turn{
        episode_id: turn.episode_id,
        session_id: turn.session_id,
        turn_ref: "turn:event-wait:2",
        status: :superseded
      })

    for {work, generation, price} <- [
          {turn, "1", "2.10"},
          {turn, "2", "0.10"},
          {followup, "1", "0.80"}
        ] do
      work_execution!(work,
        generation: generation,
        usage_cost_recorded: true,
        usage_cost_usd: Decimal.new(price)
      )
    end

    for work <- [turn, followup] do
      for tool <- ["get_action", "run_action"] do
        assert Ryker.StateTools.CallLog.record(
                 %{turn: work},
                 tool,
                 %{"action" => "status"},
                 {:ok, %{}},
                 Repo.now!()
               ) == :ok
      end
    end

    work_execution!(turn, generation: "3", recorded_at: DateTime.add(Repo.now!(), -9, :day))
    snapshot = UsageProjection.page(%{})

    assert [%{verification: "github_rollout", requests: 1, attempts: 3, tokens: 30} = row] =
             snapshot.automation

    assert Decimal.equal?(row.cost_usd, "3.00")
    assert %{attempts: 1, cost_usd: cost} = snapshot.impact.superseded
    assert Decimal.equal?(cost, "0.80")
    assert %{reads: 2, repeats: 1} = snapshot.lookups
    html = snapshot |> UsagePage.render() |> IO.iodata_to_binary()
    assert html =~ "GitHub rollout"
    assert html =~ "$3.00"
    assert html =~ "Superseded work"
    document = LazyHTML.from_document(html)

    for selector <- [
          "#usage-automation .usage-identity > a",
          "#usage-outcomes .usage-identity > a"
        ] do
      [href] = document |> LazyHTML.query(selector) |> LazyHTML.attribute("href")
      params = URI.decode_query(URI.parse(href).query)
      assert Activity.list(params).total == 1
    end

    assert UsageProjection.page(%{"mode" => "shadow"}).automation == []
  end

  test "automation links distinguish configured routes and remove all source constraints at once" do
    params = %{
      "usage_origin_source" => "webhook",
      "usage_origin_workspace" => "release-reports",
      "usage_automation" => "release-reports",
      "usage_verification" => "",
      "usage_window" => "24h"
    }

    assigns = %{params: params, values: [], path: "/activity", menu: "usage_automation"}
    html = Phoenix.LiveViewTest.render_component(&RequestFilters.render/1, assigns)
    assert html =~ "Webhook · release-reports"
    assert RequestFilters.remove(params, "usage_automation") == %{"usage_window" => "24h"}

    assert UsagePage.automation_name("github", "changes", "github-user:1234", nil) ==
             "GitHub · changes"
  end

  test "an outcome chip offers all outcomes under the labels from Usage" do
    assigns = %{
      params: %{"usage_outcome" => "actionable"},
      values: [],
      path: "/activity",
      menu: "usage_outcome"
    }

    html = Phoenix.LiveViewTest.render_component(&RequestFilters.render/1, assigns)
    assert html =~ "Deployment checks"
    assert html =~ "Supported findings"
    assert html =~ "Superseded work"
  end

  test "deployment checks require inspected support on completed work and exclude readiness" do
    verified = opened_turn!(:bot, "terraform_apply")
    readiness = opened_turn!(:app, "deployment_readiness")
    unverified = opened_turn!(:bot, "github_rollout")
    uncited = opened_turn!(:bot, "deployment")

    for turn <- [verified, readiness, unverified, uncited] do
      work_execution!(turn, usage_cost_recorded: true, usage_cost_usd: Decimal.new("1.50"))
      close_request!(turn, turn == uncited)
    end

    [support | _] =
      for turn <- [verified, readiness, uncited] do
        record!(turn, "evidence", %{"relation" => "supports"}, true)
      end

    record!(unverified, "evidence", %{"relation" => "contradicts"}, true)
    record!(unverified, "evidence", %{"relation" => "supports"}, false)
    record!(unverified, "finding", %{"status" => "explained"}, true)
    record!(unverified, "finding", %{"status" => "explained"}, true)
    record!(unverified, "finding", %{"status" => "explained"}, false)
    record!(verified, "finding", %{"status" => "checkpoint"}, false)
    snapshot = UsageProjection.page(%{})
    assert %{requests: 1, cost_usd: cost} = snapshot.impact.deployments
    assert Decimal.equal?(cost, "1.5")
    assert %{requests: 1, priced_units: 2} = snapshot.impact.actionable
    assert %{requests: 3, cost_usd: quiet} = snapshot.impact.without_findings
    assert Decimal.equal?(quiet, "4.50")
    html = snapshot |> UsagePage.render() |> IO.iodata_to_binary()
    assert html =~ "Deployment checks"
    assert html =~ "Supported findings"
    assert html =~ "$0.75"
    assert html =~ "No new finding"

    # Current support disappears if a new observation corrects the citation.
    record!(
      verified,
      "evidence",
      %{"relation" => "contradicts", "supersedes" => [support.ref]},
      true
    )

    refute UsageProjection.page(%{}).impact[:deployments]
  end

  # An unpriced investigation contributes a finding, but dividing by it
  # would make the priced investigations look cheaper than they were.
  test "a supported finding with no price does not dilute a saved estimate" do
    priced = opened_turn!(:bot, nil)
    unpriced = opened_turn!(:bot, nil)

    work_execution!(priced,
      usage_input_tokens: 1_000,
      usage_cached_input_tokens: 9_000,
      usage_output_tokens: 500
    )

    work_execution!(unpriced, execution_target: "local:unknown")

    for turn <- [priced, unpriced] do
      record!(turn, "finding", %{"status" => "explained"}, true)
    end

    snapshot = UsageProjection.page(%{})
    assert %{requests: 2, units: 2, priced_units: 1, estimated: 1} = snapshot.impact.actionable
    html = snapshot |> UsagePage.render() |> IO.iodata_to_binary()
    assert html =~ "≈ $0.018"
    assert html =~ "2 findings"
  end

  # Concurrent bot jobs must not each be charged the same person's wait.
  test "human waits count only overlapping automation runtime, once per interval and within mode" do
    now = Repo.now!()

    for {kind, mode, queued, started, finished} <- [
          {:user, "live", -20, -10, -1},
          {:app, "live", -23, -22, -16},
          {:bot, "live", -19, -17, -14},
          {:bot, "live", -10, -8, -1},
          {:user, "shadow", -20, -10, -1}
        ] do
      turn = opened_turn!(kind, nil)

      work_execution!(turn,
        execution_mode: mode,
        timing_recorded: true,
        remote_queued_at: DateTime.add(now, queued),
        remote_started_at: DateTime.add(now, started),
        remote_finished_at: DateTime.add(now, finished),
        usage_queued_ms: (started - queued) * 1000,
        usage_provider_ms: (finished - started) * 1000
      )
    end

    # Human waits still count in a mode without any recorded bot work.
    assert %{measured: 2, queued_ms: 20_000, overlap_ms: 6_000} =
             UsageProjection.page(%{"mode" => "all"}).waiting
  end

  defp opened_turn!(kind, verification) do
    actor = %{user: "U123", bot: "B123", app: "A123"}[kind]
    id = Ecto.UUID.generate()

    {:ok, input} =
      Input.new(%{
        actor: %{kind: kind, ref: actor},
        channel_ref: "C456",
        content: %{"text" => "Is checkout healthy?"},
        event_kind: :message,
        event_ref: id,
        message_ref:
          "1787832099.#{System.unique_integer([:positive]) |> rem(1_000_000) |> Integer.to_string() |> String.pad_leading(6, "0")}",
        occurred_at: DateTime.utc_now(),
        revision: 1,
        thread_ref: nil,
        workspace_ref: "T123"
      })

    {:ok, %{entry: entry}} = Inbox.record(input)
    turn = turn!("ingress-turn:" <> entry.id)

    Repo.update!(
      Ecto.Changeset.change(entry,
        episode_id: turn.episode_id,
        status: :decided,
        decision_action: :start_episode,
        decision_ref: "decision:" <> id,
        decision_fingerprint: String.duplicate("a", 64),
        decision_document: %{"action" => "start_episode", "verification" => verification}
      )
    )

    turn
  end

  defp work_execution!(turn, attrs) do
    execution!(
      "work",
      [source_id: turn.id, episode_id: turn.episode_id, session_id: turn.session_id] ++ attrs
    )
  end

  defp close_request!(turn, reply?) do
    document =
      File.read!("testdata/elixir-eval/alert-controls-rejected-result.json") |> Jason.decode!()

    # A saved citation outside the delivered answer cannot substantiate it.
    delivery =
      if reply? do
        [
          delivery_ref: "delivery:" <> turn.id,
          delivery_document: document,
          delivery_fingerprint: Ryker.CanonicalJSON.digest(document),
          delivered_at: Repo.now!(),
          external_receipt: %{"ok" => true},
          external_receipt_fingerprint: Ryker.CanonicalJSON.digest(%{"ok" => true})
        ]
      else
        []
      end

    Repo.update!(
      Ecto.Changeset.change(
        turn,
        delivery ++
          [
            status: :settled,
            candidate: Jason.encode!(document),
            candidate_attempt: 1,
            candidate_sha256: Ryker.CanonicalJSON.digest(document),
            validation_intent: %{"decision" => "accept"},
            validation_intent_fingerprint: String.duplicate("e", 64),
            continuation: %{"kind" => "complete"},
            validation_receipt: "fixture:accepted-recorded-response",
            result_ref: "result:" <> turn.id,
            accepted_at: Repo.now!()
          ]
      )
    )

    episode = Repo.get!(Episodes.Episode, turn.episode_id)

    {:ok, _} =
      Episodes.apply(
        EpisodeFixtures.accept_result(%{
          episode_key: episode.key,
          expected_turn_ref: episode.owner_ref
        })
      )

    {:ok, _} = Episodes.apply(EpisodeFixtures.confirm_delivery(%{episode_key: episode.key}))
  end

  defp record!(turn, kind, payload, observed) do
    id = Ecto.UUID.generate()

    Repo.insert!(%Ryker.Records.Record{
      episode_id: turn.episode_id,
      turn_id: turn.id,
      kind: kind,
      operation_id: id,
      payload: payload,
      payload_fingerprint: Ryker.CanonicalJSON.digest(payload),
      directly_observed: observed,
      ref: "record:#{kind}:#{id}",
      status: :open
    })
  end

  test "cost per resolved request includes all its attempts and excludes unfinished and unrelated work" do
    {:ok, %{episode: episode}} = Episodes.apply(EpisodeFixtures.admit_input())
    {:ok, _} = Episodes.apply(EpisodeFixtures.accept_result())
    {:ok, _} = Episodes.apply(EpisodeFixtures.confirm_delivery())
    open = turn!("turn:after:" <> Ecto.UUID.generate())

    for {id, cost} <- [{episode.id, "0.10"}, {episode.id, "0.15"}, {open.episode_id, "5.00"}] do
      execution!("work",
        episode_id: id,
        usage_cost_recorded: true,
        usage_cost_usd: Decimal.new(cost)
      )
    end

    execution!("learning", usage_cost_recorded: true, usage_cost_usd: Decimal.new("9.00"))
    html = UsageProjection.page(%{}) |> UsagePage.render() |> IO.iodata_to_binary()
    assert html =~ "$0.25 per resolved request"
  end

  # Each execution found its message through a join on two ORed conditions,
  # one of them on a reference built from every message, which only a loop
  # can answer: every execution read every message in the inbox (2026-10-04
  # review). One equality on the message's id reads the inbox once at most.
  test "usage reads the inbox once at most, not once for every execution" do
    for _other <- 1..15, do: chat_entry!("control-plane:lab:" <> Ecto.UUID.generate(), "local")

    for _counted <- 1..3 do
      conversation = "control-plane:lab:" <> Ecto.UUID.generate()
      entry = chat_entry!(conversation, "tailscale:andrew@example.com")
      execution!("admission", source_id: entry.id, transport: "control_plane")
      work_execution!(opened_turn!(:bot, "deployment"), [])
    end

    {_snapshot, statements} = QueryWork.statements(fn -> UsageProjection.page(%{}) end)
    inbox = Repo.aggregate(Ryker.Ingress.Inbox.Entry, :count)
    assert QueryWork.most_rows_read(statements, "ingress_inbox_entries") <= inbox
  end

  test "learned memory coverage counts saved briefings once and excludes old and unsubmitted work" do
    usage = fn -> Ryker.ControlPlane.ConversationMemory.project(%{"kind" => "usage"}).usage end
    before = usage.()
    now = Ryker.Repo.now!()

    for {ref, topics, at} <- [
          {"included", [%{"source_ref" => "knowledge:a"}, %{"source_ref" => "knowledge:b"}], now},
          {"empty", [], now},
          {"expired-window", [%{"source_ref" => "knowledge:c"}], DateTime.add(now, -15, :day)}
        ] do
      turn = turn!(ref)

      submission = %{
        "context" => %{"operator_context" => %{"continuity" => %{"knowledge" => topics}}}
      }

      turn |> Ecto.Changeset.change(submission: submission, inserted_at: at) |> Repo.update!()
    end

    turn!("unsubmitted")
    assert usage.() == %{briefings: before.briefings + 2, with_topics: before.with_topics + 1}
  end

  defp turn!(turn_ref) do
    id = Ecto.UUID.generate()

    {:ok, %{episode: episode}} =
      Episodes.apply(
        EpisodeFixtures.admit_input(%{
          episode_id: id,
          episode_key: "usage:" <> id,
          native_input_id: "source:usage:" <> id,
          turn_ref: "turn:usage:" <> id
        })
      )

    session =
      Repo.insert!(%Session{
        id: Ecto.UUID.generate(),
        episode_id: episode.id,
        execution_kind: :work,
        policy: "engineering",
        policy_digest: String.duplicate("a", 64),
        external_ref: "episode:#{episode.id}:session:1",
        generation: 1,
        create_generation: 1
      })

    Repo.insert!(%Turn{
      id: Ecto.UUID.generate(),
      episode_id: episode.id,
      session_id: session.id,
      turn_ref: turn_ref,
      status: :pending
    })
  end

  test "work that runs without a request says how many runs, never zero requests" do
    # QA, 2026-09-25: Learning read "0 episodes / 16 executions" and one row
    # "1 episodes". Learning spends on conversations, not on requests.
    snapshot = UsageProjection.page(%{})
    row = Map.merge(snapshot.totals, %{attempts: 16, requests: 0, usage_measured: 1})

    kinds = [
      Map.put(row, :work_kind, "learning"),
      Map.merge(row, %{work_kind: "schedule", attempts: 1, requests: 1})
    ]

    document =
      %{snapshot | kinds: kinds}
      |> UsagePage.render()
      |> IO.iodata_to_binary()
      |> LazyHTML.from_document()

    usage =
      document
      |> LazyHTML.query("#usage-work-types tbody td:nth-child(2)")
      |> Enum.map(fn cell ->
        cell
        |> LazyHTML.to_html()
        |> String.replace(~r/<[^>]+>/, " ")
        |> String.split()
        |> Enum.join(" ")
      end)

    assert [learning, schedule] = usage
    assert learning =~ ~r/^16 executions\b/
    refute learning =~ "request"
    assert schedule =~ ~r/^1 request\b/
    refute Enum.any?(usage, &(&1 =~ "episode"))

    assert document |> LazyHTML.query(".usage-headlines") |> LazyHTML.text() =~ "Requests"
    refute document |> LazyHTML.query(".usage-summary") |> LazyHTML.text() =~ "Episodes"
  end

  test "a breakdown that leaves out Chat never says there was no activity" do
    # QA, 2026-09-25: "By channel 0" and "By user 0" each said "No activity in
    # this period" beside $2.15 of work, all of it from Chat, which neither
    # breakdown lists by design.
    execution!("admission",
      transport: "control_plane",
      conversation_ref: "control-plane:lab:" <> Ecto.UUID.generate()
    )

    document =
      UsageProjection.page(%{})
      |> UsagePage.render()
      |> IO.iodata_to_binary()
      |> LazyHTML.from_document()

    refute LazyHTML.text(document) =~ "No activity in this period"

    assert document |> LazyHTML.query("#usage-channels .kit-empty") |> LazyHTML.text() =~
             "Chat is not listed by channel"

    assert document |> LazyHTML.query("#usage-users .kit-empty") |> LazyHTML.text() =~
             "Chat lists a person only when they signed in, through Tailscale or Cloudflare Access"
  end

  # Chat's one shared operator is nobody in particular, but a person Tailscale Serve named is
  # somebody, and their work counts toward them like a Slack person's (2026-10-04).
  test "a person who used Chat through Tailscale is listed by user, by their name" do
    conversation = "control-plane:lab:" <> Ecto.UUID.generate()
    :ok = ConsolePeople.seen(%{login: "andrew@example.com", name: "Andrew Example"})

    for actor <- ["tailscale:andrew@example.com", "local-operator"] do
      entry = chat_entry!(conversation, actor)

      execution!("admission",
        transport: "control_plane",
        conversation_ref: conversation,
        source_id: entry.id
      )
    end

    users =
      UsageProjection.page(%{})
      |> UsagePage.render()
      |> IO.iodata_to_binary()
      |> LazyHTML.from_document()
      |> LazyHTML.query("#usage-users")
      |> LazyHTML.text()

    assert users =~ "Andrew Example"
    refute users =~ "local-operator"
  end

  # Two client teams sign in through Cloudflare Access instead (2026-10-04). Usage
  # counted only `tailscale:` people, so a team's Chat work was listed by nobody.
  test "a person who used Chat through Cloudflare Access is listed by user" do
    conversation = "control-plane:lab:" <> Ecto.UUID.generate()
    :ok = ConsolePeople.seen(%{login: "dev@tenant.example", name: "dev@tenant.example"})
    entry = chat_entry!(conversation, "cloudflare:dev@tenant.example")

    execution!("admission",
      transport: "control_plane",
      conversation_ref: conversation,
      source_id: entry.id
    )

    users =
      UsageProjection.page(%{})
      |> UsagePage.render()
      |> IO.iodata_to_binary()
      |> LazyHTML.from_document()
      |> LazyHTML.query("#usage-users")
      |> LazyHTML.text()

    assert users =~ "dev@tenant.example"
  end

  test "a chart or table wider than a phone shows that it scrolls" do
    # QA, 2026-09-25, at 390px: the token chart and every breakdown table were
    # cut at the screen edge with nothing saying they scroll sideways. Each
    # scrolling part now shades the side that has more, and only that side.
    css =
      Assets.call(
        Plug.Test.conn(:get, String.replace_prefix(Assets.path("workspace.css"), "/assets", "")),
        []
      ).resp_body

    for part <- [".chart-scroll", ".table-wrap"] do
      rules =
        ~r/([^{}]+)\{([^}]*)\}/
        |> Regex.scan(css, capture: :all_but_first)
        |> Enum.filter(fn [selector, _body] ->
          selector =~ ".usage-page" and String.contains?(selector, part)
        end)
        |> Enum.map_join(" ", &List.last/1)

      assert rules =~ ~r/background:[^;]*\blocal\b[^;]*\bscroll\b/s,
             "#{part} scrolls on Usage without a cue"
    end
  end

  test "Usage opens on the same work as Activity" do
    # QA, 2026-09-25: Usage opened on All work and Activity on Live work, so
    # the two pages counted different things until a scope was chosen.
    assert UsageProjection.page(%{}).mode == Activity.list(%{}).mode

    document =
      UsageProjection.page(%{})
      |> UsagePage.render()
      |> IO.iodata_to_binary()
      |> LazyHTML.from_document()

    assert document |> LazyHTML.query(".usage-scope [aria-current=page]") |> LazyHTML.text() ==
             "Live work"
  end

  defp save_price!(attributes) do
    {:ok, snapshot} =
      Settings.put_pricing_rate(attributes, Settings.fetch!().installation.revision, @actor)

    snapshot
  end

  defp rows(node, selector) do
    node
    |> LazyHTML.query(selector)
    |> Enum.map(fn row ->
      row |> LazyHTML.query("th, td") |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
    end)
  end

  # A message sent in Chat, as ConversationLab records one.
  defp chat_entry!(conversation, actor) do
    id = Ecto.UUID.generate()

    {:ok, input} =
      ChatInput.new(%{
        actor: %{kind: :user, ref: actor},
        content: %{"text" => "Is checkout healthy?"},
        destination: %{
          transport: "control_plane",
          conversation_ref: conversation,
          thread_ref: conversation
        },
        event_kind: :message,
        event_ref: "control-plane-event:" <> id,
        native_input_id: "control-plane-message:" <> id,
        occurred_at: DateTime.utc_now(),
        occurred_at_source: :ingress,
        revision: 1,
        source: %{kind: "control_plane", ref: "local"},
        source_capabilities: %{
          "post_slack_message" => %{"destination_refs" => [conversation]},
          "react" => %{"emoji_names" => nil}
        },
        source_item_ref: "control-plane-item:" <> id
      })

    {:ok, %{entry: entry}} = Inbox.record(input)
    entry
  end

  defp github_entry!(actor, sender) do
    id = Ecto.UUID.generate()

    {:ok, input} =
      ChatInput.new(%{
        actor: %{kind: :user, ref: actor},
        content: %{"payload" => %{"sender" => sender, "comment" => %{"body" => "Check this"}}},
        destination: %{
          transport: "github",
          conversation_ref: "github:demo:repository:99",
          thread_ref: "github:demo:pull:42"
        },
        event_kind: :message,
        event_ref: id,
        native_input_id: id,
        occurred_at: DateTime.utc_now(),
        occurred_at_source: :source,
        revision: 1,
        source: %{kind: "github", ref: "demo"},
        source_capabilities: %{},
        source_item_ref: id
      })

    {:ok, %{entry: entry}} = Inbox.record(input)
    entry
  end

  defp execution!(kind, attributes) do
    Repo.insert!(
      struct!(
        Execution,
        Map.merge(
          %{
            kind: kind,
            source_id: Ecto.UUID.generate(),
            generation: "1",
            transport: "slack",
            conversation_ref: "slack:T123:C456",
            execution_mode: "live",
            remote_ref: "usage-counts:" <> Ecto.UUID.generate(),
            status: "completed",
            execution_target: "codex:gpt-5.6-sol/medium@default",
            usage_recorded: true,
            usage_input_tokens: 10,
            recorded_at: DateTime.utc_now()
          },
          Map.new(attributes)
        )
      )
    )
  end
end
