defmodule Ryker.ControlPlane.SettingsLiveTest do
  use Ryker.DataCase, async: false
  import Ryker.ConsoleSignIn, only: [signed_in_conn: 0]
  import Ecto.Query, only: [from: 2]
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  alias Plug.Conn.Query
  alias Ryker.Accounting.Execution
  alias Ryker.ControlPlane.{Actions, Endpoint, Projection, SettingsPage, SettingsView, SetupPage}
  alias Ryker.{Credentials, IntegrationSetup}
  alias Ryker.Fixtures.{Answers, WeeklyReports}
  alias Ryker.QueryWork
  alias Ryker.Settings
  alias Ryker.Settings.{Installation, PricingRate}
  alias Ryker.Slack.{ChannelConfiguration, ChannelConfigurations, ChannelMembership}

  @endpoint Endpoint
  @actor "control-plane:local"
  @day 86_400

  setup do
    unavailable = start_supervised!({Agent, fn -> false end})

    projection =
      Map.update!(Projection.callbacks(), :settings, fn read ->
        fn ->
          if Agent.get(unavailable, & &1), do: {:error, :settings_unavailable}, else: read.()
        end
      end)

    start_supervised!({Endpoint,
     server: false,
     secret_key_base: String.duplicate("s", 64),
     pubsub_server: Ryker.PubSub.Server,
     live_view: [signing_salt: "settings-test"],
     check_origin: ["//localhost:4321"],
     url: [host: "localhost", port: 4321],
     control_plane: %{
       actions: Actions.callbacks(),
       projection: projection,
       observability: %{},
       csrf_secret: String.duplicate("s", 32),
       # Who Slack lists as the workspace's people, instead of asking Slack.
       slack_members: fn -> {:ok, [%{id: "U0123456789", name: "Andrew"}]} end
     }})

    %{unavailable: unavailable}
  end

  # The shell's setup count, the Repositories page and its header each read
  # the settings view, about 40 queries, every saved credential twice and a
  # GitHub key decrypted into a signer each time. An install without GitHub
  # never finishes setup, so its pages paid that on every read (2026-10-04
  # review).
  # The picker was still limited to 5.6 after the worker supported 6 and
  # 6.1, so owners could not choose the current models from Settings.
  test "current Codex models can be selected and saved" do
    initialize!()
    {:ok, view, _html} = open("/settings/models")

    for model <- ~w(gpt-6.1-sol gpt-6-astra gpt-6-sol gpt-6-luna) do
      assert has_element?(
               view,
               "select[name='deep_models[0][model]'] option[value='codex:#{model}']"
             )

      view
      |> form("#settings-request_models-form", %{
        "deep_models" => %{"0" => %{"model" => "codex:#{model}", "effort" => "high"}}
      })
      |> render_submit()

      assert Settings.fetch!().work.deep_models == ["codex:#{model}/high@default"]
    end
  end

  # A stale choice can silently drop the operator's reasoning effort when the browser
  # picks the first remaining option after a model change.
  test "switching away from Astra asks for a supported effort before saving" do
    initialize!()
    put_preset!("review", [role("critic", "consult", "codex:gpt-6.2-sol/high@default")])
    {:ok, view, _} = open("/settings/models")
    other = "#settings-other_models-form"
    effort = "select[name='code_review_models[0][effort]']"

    assert has_element?(view, "#{effort} option[value=persistent]", "Persistent")

    view
    |> form(other, %{"code_review_models" => %{"0" => %{"effort" => "persistent"}}})
    |> render_change()

    view
    |> form(other, %{
      "code_review_models" => %{"0" => %{"model" => "codex:gpt-6.2-sol"}},
      "code_review_preset" => "review"
    })
    |> render_change()

    assert has_element?(view, "#{other} input[name='code_review_models[0][effort]'][value='']")
    view |> form(other, %{"code_review_preset" => ""}) |> render_change()
    refute has_element?(view, "#{effort} option[value=persistent]")
    assert has_element?(view, "#{effort} option[value=''][selected]", "Choose an effort")
    assert has_element?(view, "#{effort} option[value=ultra]", "Ultra")

    view |> form(other) |> render_submit()
    assert Settings.fetch!().work.code_review_models == ["codex:gpt-6.3-astra/high@default"]
    assert has_element?(view, "#{effort} option[value=''][selected]")

    view
    |> form(other, %{"code_review_models" => %{"0" => %{"effort" => "ultra"}}})
    |> render_submit()

    assert Settings.fetch!().work.code_review_models == ["codex:gpt-6.2-sol/ultra@default"]
  end

  test "model usage refreshes beside each category without replacing a draft" do
    initialize!()
    now = DateTime.utc_now(:microsecond)

    execution =
      Repo.insert!(%Execution{
        kind: "admission",
        source_id: Ecto.UUID.generate(),
        generation: "1",
        transport: "slack",
        conversation_ref: "slack:T123:C456",
        execution_mode: "live",
        status: "completed",
        execution_target: "codex:gpt-6-luna/low@default",
        usage_recorded: true,
        usage_input_tokens: 10,
        recorded_at: now,
        remote_started_at: now
      })

    {:ok, view, _html} = open("/settings/models")
    usage = "#settings-request_models-routing_models .model-usage"
    assert has_element?(view, usage, "1 run in 7 days")
    assert has_element?(view, usage, "1 in 30 days")
    assert has_element?(view, usage <> " time[datetime='#{DateTime.to_iso8601(now)}']")

    assert has_element?(
             view,
             "#settings-request_models-deep_models .model-usage",
             "No runs recorded in 30 days"
           )

    view
    |> form("#settings-request_models-form", %{
      "routing_models" => %{"0" => %{"model" => "codex:gpt-6.1-sol", "effort" => "low"}}
    })
    |> render_change()

    Repo.insert!(%{execution | id: nil, source_id: Ecto.UUID.generate()})
    Ryker.PubSub.broadcast("usage", {:usage_recorded, execution.id})

    assert {Ryker.Accounting, :subscribe_usage, []} in Ryker.ControlPlane.WorkbenchLive.page_subscriptions(
             "/settings/models",
             %{},
             nil
           )

    send(view.pid, :reload_page)
    assert has_element?(view, usage, "2 runs in 7 days")

    assert has_element?(
             view,
             "select[name='routing_models[0][model]'] option[value='codex:gpt-6.1-sol'][selected]"
           )

    assert has_element?(view, "#settings-request_models-form[data-dirty=true]")
    assert Settings.fetch!().work.routing_models != ["codex:gpt-6.1-sol/low@default"]
  end

  test "a page read reads the settings view once" do
    {:ok, _snapshot} = Settings.initialize(@actor)
    {:ok, view, _html} = open("/repositories")

    {_html, statements} =
      QueryWork.statements(fn -> render_patch(view, "/repositories?q=api") end, from: view.pid)

    assert QueryWork.count(statements, "integration_credentials") == 1
  end

  # The settings events reached for the settings commands on any page, and
  # Chat and Activity have none: a stale tab or a hand-sent event crashed the
  # page (2026-10-04 review). Off the settings pages they change nothing.
  test "a settings event from a page without settings leaves that page alone" do
    for path <- ["/", "/activity"] do
      {:ok, view, _html} = open(path)

      for event <- ["initialize-settings", "send-weekly-report-preview"] do
        render_hook(view, event, %{})
        assert Process.alive?(view.pid), "#{path} #{event}"
      end
    end

    assert Repo.aggregate(Installation, :count) == 0
  end

  test "a database with no product settings offers setup instead of editors" do
    {:ok, view, html} = open()
    assert html =~ "Start setup"
    assert html =~ "Ryker has no settings yet"
    refute has_element?(view, ".settings-block form")

    view |> element("button[phx-click=initialize-settings]") |> render_click()

    assert has_element?(view, "ol.setup-steps li[aria-current=step] h3", "Connect Slack")

    assert has_element?(
             view,
             "li[aria-current=step] a[href='/integrations/slack']",
             "Connect Slack"
           )

    assert {:ok, %{installation: %{revision: 1}}} = Settings.fetch()
  end

  test "each settings page is titled with its sidebar name and what is running folds nothing away",
       %{unavailable: unavailable} do
    for {prepare, path, title} <- [
          {fn -> :ok end, "/setup", "Set up Ryker"},
          {fn -> initialize!() end, "/setup", "Set up Ryker"},
          {fn -> :ok end, "/integrations", "Integrations"},
          {fn -> :ok end, "/integrations/slack", "Slack"},
          {fn -> :ok end, "/integrations/github", "GitHub"},
          {fn -> :ok end, "/integrations/emisar", "Emisar"},
          {fn -> :ok end, "/integrations/webhooks", "Webhooks"},
          {fn -> :ok end, "/settings/models", "Models"},
          {fn -> :ok end, "/settings/retention", "Data retention"},
          {fn -> :ok end, "/settings/prices", "Model prices"},
          {fn -> :ok end, "/settings/report", "Weekly report"},
          {fn -> :ok end, "/settings/advanced", "Advanced"}
        ] do
      prepare.()
      {:ok, _view, html} = open(path)
      document = LazyHTML.from_document(html)
      headings = LazyHTML.query(document, "main h1")
      assert Enum.count(headings) == 1, title
      assert LazyHTML.text(headings) == title
      assert LazyHTML.query(document, "title") |> LazyHTML.text() == "#{title} · Ryker"

      assert LazyHTML.query(
               document,
               "main header.page-header > .page-heading > .page-title-line > h1"
             )
             |> Enum.count() == 1

      matching_headings =
        document
        |> LazyHTML.query("main h1, main h2")
        |> Enum.count(&(LazyHTML.text(&1) == title))

      assert matching_headings == 1, "#{path} repeats the page title inside its content"
    end

    document = open("/settings/advanced") |> elem(2) |> LazyHTML.from_document()
    # What is running is one plain card: no collapsibles, nothing to change.
    assert Enum.count(LazyHTML.query(document, "main #running-now")) == 1

    assert Enum.empty?(
             LazyHTML.query(
               document,
               "main #running-now details, main #running-now form, main #running-now button"
             )
           )

    Agent.update(unavailable, fn _ -> true end)
    {:ok, _view, html} = open()
    assert html =~ "Settings unavailable"
    page = LazyHTML.from_document(html)
    assert LazyHTML.query(page, "main h1") |> LazyHTML.text() == "Settings unavailable"
  end

  test "an unconnected integration says so, and GitHub access is derived from the repository" do
    initialize!()

    {:ok, connections, html} = open("/integrations/github")
    refute has_element?(connections, "input[name='connection[operator_login]']")
    assert has_element?(connections, ".github-connection-form fieldset", "GitHub App")
    refute html =~ "GitHub operator"

    for {path, title} <- [
          {"/integrations/slack", "Slack"},
          {"/integrations/github", "GitHub"},
          {"/integrations/emisar", "Emisar"}
        ] do
      {:ok, page, _html} = open(path)
      assert has_element?(page, "main h1", title)

      assert has_element?(
               page,
               ".settings-connection .state-word[data-tone=off]",
               "Not connected"
             )
    end

    # Emisar with no account leads to the page where one is connected, and
    # that page asks for the token and the address, and for a name only if the operator wants one:
    # Emisar cannot say which account a key belongs to (Andrew, 2026-10-01).
    {:ok, emisar, _html} = open("/integrations/emisar")
    assert has_element?(emisar, "a[href='/integrations/emisar/new']", "Connect an account")
    refute has_element?(emisar, "form[phx-submit=connect-emisar]")

    {:ok, emisar, _html} = open("/integrations/emisar/new")
    assert has_element?(emisar, "form[phx-submit=connect-emisar]", "Connect account")
    refute has_element?(emisar, "details form[phx-submit=connect-emisar]")
    refute has_element?(emisar, "input[name='connection[ref]']")
    assert has_element?(emisar, "input[name='connection[display_name]']:not([required])")

    assert get(signed_in_conn() |> Map.put(:host, "localhost"), "/settings/connections").status ==
             404

    {:ok, repositories, _html} = open("/repositories")
    assert has_element?(repositories, "a[href='/integrations/github']", "Connect GitHub")
  end

  test "the old settings addresses are gone, not redirected" do
    # Integrations moved out of Settings on 2026-09-24 and the old overview
    # became /setup. A pre-v1 move is a clean cut: no alias answers the old
    # addresses, so a stale link fails loudly instead of landing somewhere else.
    # /settings is now the Settings overview, a page of its own, not an alias
    # for the old one.
    initialize!()

    for path <- ~w(/settings/slack /settings/github /settings/emisar /settings/webhooks) do
      assert get(signed_in_conn() |> Map.put(:host, "localhost"), path).status == 404, path
    end

    for path <-
          ~w(/setup /integrations /integrations/slack /settings /settings/models /settings/advanced) do
      assert {:ok, _view, _html} = open(path)
    end
  end

  test "Settings has an overview of its pages, the way Integrations has one" do
    # QA 2026-09-26: /settings answered 404 while /integrations opened an
    # overview. Settings was the one group in the sidebar whose own address
    # found nothing, so a remembered or typed /settings read as a broken page.
    prices = length(initialize!().pricing_rates)
    assert prices > 1

    conn = signed_in_conn() |> Map.put(:host, "localhost") |> get("/settings")
    assert conn.status == 200

    {:ok, _view, html} = open("/settings")
    document = LazyHTML.from_document(html)

    assert LazyHTML.query(document, "main h1") |> LazyHTML.text() == "Settings"
    assert LazyHTML.query(document, "title") |> LazyHTML.text() == "Settings · Ryker"

    rows = LazyHTML.query(document, "main .settings-list .entity-row")

    assert rows |> LazyHTML.query(".entity-name a") |> LazyHTML.attribute("href") ==
             ~w(/settings/models /settings/retention /settings/prices /settings/report /settings/access /settings/advanced)

    assert rows |> LazyHTML.query(".entity-name a") |> texts() ==
             ["Models", "Data retention", "Model prices", "Weekly report", "Access", "Advanced"]

    # Each row says what its page sets, and where it is now.
    assert rows |> LazyHTML.query(".entity-text") |> Enum.count() == 6
    assert LazyHTML.query(document, "#setting-report .entity-meta") |> LazyHTML.text() =~ "Off"
    models = LazyHTML.query(document, "#setting-model .entity-meta") |> LazyHTML.text()
    assert models =~ "gpt-6.2-sol"
    assert models =~ "gpt-6.1-terra"

    assert LazyHTML.query(document, "#setting-pricing .entity-meta") |> LazyHTML.text() =~
             "#{prices} prices"

    # The sidebar's Settings group opens on its overview, as Integrations does,
    # and the overview alone is selected on its own address.
    settings_links = LazyHTML.query(document, "details#nav-settings a")

    assert LazyHTML.attribute(settings_links, "href") ==
             ~w(/settings /settings/models /settings/retention /settings/prices /settings/report /settings/access /settings/advanced)

    assert LazyHTML.query(document, "details#nav-settings a[aria-current=page]")
           |> LazyHTML.attribute("href") == ["/settings"]
  end

  # Andrew, 2026-09-27: the Weekly report setting saved and posted nothing.
  # The page is where he sees what it would say before he turns it on, so the
  # preview has to be the report's own words, and asking for it must neither
  # post nor record a week as sent.
  test "the Weekly report page previews this week's report in the page and posts nothing" do
    initialize!() |> WeeklyReports.environment!("core")

    asked =
      Answers.slack_message!(
        workspace: "TPREVIEW",
        work_profile: WeeklyReports.profile("core"),
        channel: "CPREVIEW",
        text: "Is staging healthy?",
        ts: "1790700001.000100"
      )

    Answers.quick_reply!(asked, "Yes, it is.", "1790700001.000200", DateTime.utc_now())

    {:ok, view, html} = open("/settings/report")
    document = LazyHTML.from_document(html)
    assert LazyHTML.query(document, "main h1") |> LazyHTML.text() == "Weekly report"

    assert has_element?(
             view,
             "#environment-report-core input[name='report[weekly_report_enabled]']"
           )

    assert has_element?(view, "#environment-report-core-channel")
    refute has_element?(view, "#weekly-report-text")

    view |> element("#environment-report-core a", "Preview") |> render_click()
    assert_patch(view, "/settings/report?environment=core&preview=week")

    text = view |> element("#weekly-report-text") |> render() |> LazyHTML.from_fragment()
    words = LazyHTML.text(text)

    assert words =~ "Hey everyone 👋 Here's my weekly report for"
    assert words =~ "This past week I handled 1 message"
    assert words =~ "It was a quick answer."

    # With no channel chosen there is nowhere to send it yet.
    refute has_element?(view, "#send-weekly-report-preview")
    assert has_element?(view, "#weekly-report-preview", "Save a joined Slack channel")

    # Nothing was posted, queued or recorded as sent.
    assert Repo.aggregate(Ryker.WeeklyReport.Report, :count) == 0

    # The preview is a link, so a reload shows it again.
    {:ok, reloaded, _html} = open("/settings/report?environment=core&preview=week")
    assert has_element?(reloaded, "#weekly-report-text", "handled 1 message")

    reloaded |> element("#weekly-report-preview a", "Hide preview") |> render_click()
    refute has_element?(reloaded, "#weekly-report-text")
  end

  # Andrew, 2026-09-28: "why not to send real report to configured channel
  # as a preview?" Reading the words in the console is not seeing what the
  # channel gets.
  test "the preview can be sent to the report's channel now, marked as a preview, without turning the report on" do
    snapshot = initialize!() |> WeeklyReports.environment!("core")

    {:ok, snapshot} =
      Settings.save_slack(
        %{
          enabled: true,
          workspace_ref: "T0123456789",
          bot_ref: "A0123456789",
          bot_user_ref: "U0123456789",
          operators: ["U1111111111"]
        },
        snapshot.installation.revision,
        @actor
      )

    joined!("CREPORT", nil)

    WeeklyReports.save_destination!(snapshot, "core", "CREPORT", false)

    {:ok, view, _html} = open("/settings/report?environment=core&preview=week")
    assert has_element?(view, "#send-weekly-report-preview", "Send test report to")

    view |> element("#send-weekly-report-preview") |> render_click()
    assert has_element?(view, "#weekly-report-sent", "Test report queued.")

    assert [report] = Repo.all(Ryker.WeeklyReport.Report)
    assert report.preview
    assert report.conversation_ref == "slack:T0123456789:CREPORT"
    assert report.document["message"] =~ "Here's a preview of my weekly report"
    refute Settings.environment(Settings.fetch!(), "core").weekly_report_enabled
  end

  # The report asked for "the channel's ID from Slack, under its name's
  # details" (2026-09-28), an ID nobody has to hand. It is chosen by name from
  # the channels Ryker is in, as a webhook source's channel is, and one saved
  # before Ryker left it stays on offer.
  test "the weekly report's channel is chosen from the channels Ryker is in" do
    initial = initialize!() |> WeeklyReports.environment!("core")

    assert {:ok, _connected} =
             Settings.save_slack(
               %{
                 enabled: true,
                 workspace_ref: "T0123456789",
                 bot_ref: "A0123456789",
                 bot_user_ref: "U0123456789",
                 operators: ["U1111111111"]
               },
               initial.installation.revision,
               @actor
             )

    joined!("CREPORT", nil)
    WeeklyReports.joined!("TOLD", "COLD")

    {:ok, view, _html} = open("/settings/report")

    refute has_element?(view, "#environment-report-core-channel option[value='COLD']")

    refute has_element?(
             view,
             "#environment-report-core input[name='report[weekly_report_channel_ref]']"
           )

    assert has_element?(
             view,
             "#environment-report-core-channel option[value='CREPORT']"
           )
  end

  test "saving a weekly report row updates only that environment while another preview is open" do
    snapshot =
      initialize!() |> WeeklyReports.environment!("core") |> WeeklyReports.environment!("labs")

    {:ok, snapshot} =
      Settings.save_slack(
        %{
          enabled: true,
          workspace_ref: "T0123456789",
          bot_ref: "A0123456789",
          bot_user_ref: "U0123456789",
          operators: ["U1111111111"]
        },
        snapshot.installation.revision,
        @actor
      )

    joined!("CREPORT", nil)
    WeeklyReports.save_destination!(snapshot, "core", "CREPORT", false)

    {:ok, view, _html} = open("/settings/report?environment=core&preview=week")

    view
    |> form("#environment-report-labs",
      report: %{weekly_report_enabled: "true", weekly_report_channel_ref: "CREPORT"}
    )
    |> render_submit()

    assert has_element?(view, "#environment-report-labs-feedback", "Report settings saved.")
    refute has_element?(view, "#environment-report-core-feedback")
    assert has_element?(view, "#weekly-report-preview h2", "Preview · Core")

    saved = Settings.fetch!()
    assert Settings.environment(saved, "labs").weekly_report_enabled
    refute Settings.environment(saved, "core").weekly_report_enabled
  end

  test "the sidebar leads back into setup until every required step is done" do
    {:ok, view, _html} = open("/integrations")
    assert has_element?(view, "a.setup-shortcut[href='/setup']", "0 of 6 steps done")
    assert has_element?(view, "a.mobile-setup-shortcut[href='/setup']", "Finish setup")

    initialize!()
    {:ok, view, _html} = open("/setup")

    assert has_element?(
             view,
             "a.setup-shortcut[href='/setup'][aria-current=page]",
             "Finish setup"
           )

    assert SettingsView.setup_progress() == %{done: 0, total: 6}
  end

  test "setup opens one step at a time and counts what is done" do
    initialize!()
    {:ok, view, _html} = open("/setup")

    assert has_element?(view, "#setup-progress-text", "0 of 6")

    assert has_element?(
             view,
             "ol.setup-steps > li:first-child[aria-current=step]",
             "Connect Slack"
           )

    # One step at a time: only the open step has a button.
    actions =
      render(view) |> LazyHTML.from_fragment() |> LazyHTML.query("ol.setup-steps .ui-button")

    assert Enum.count(actions) == 1
    assert has_element?(view, "ol.setup-steps > li[data-state=later]", "Connect GitHub")
    assert has_element?(view, "#setup-emisar[data-state=later]", "Connect Emisar")
  end

  # tenant, 2026-10-04: Andrew asked a real question in #emisar-test and Ryker answered it, then
  # asked him something back. Setup kept "Send a real request" open at 5 of 6: it counted only a
  # request whose conversation had ended, and that one was waiting for his answer. A reply
  # delivered in a set-up channel is the proof the step asks for, whatever comes after it.
  test "Setup's request step is done once Ryker has answered in a set-up channel, ended or not" do
    snapshot = initialize!()

    {:ok, _snapshot} =
      Settings.put_environment(
        %{ref: "production", display_name: "Production", repositories: []},
        snapshot.installation.revision,
        @actor
      )

    joined!("CINFRA", "production")

    asked =
      Answers.slack_message!(
        workspace: "T0123456789",
        channel: "CINFRA",
        text: "run a deep check for health of our infrastructure",
        ts: "1791029840.480119"
      )

    {:ok, view} = SettingsView.fetch()
    refute view.setup.steps.request

    %{episode: episode} =
      Answers.work_reply!(
        asked,
        "Arena needs attention first.",
        "1791061953.391349",
        DateTime.utc_now()
      )

    # Ryker's next reply asked a question, so the conversation waits for the person.
    Repo.update_all(from(saved in Ryker.Episodes.Episode, where: saved.id == ^episode.id),
      set: [state: :waiting_for_input, owner_kind: :input, owner_ref: "question-1"]
    )

    {:ok, view} = SettingsView.fetch()
    assert view.setup.steps.request
  end

  # Andrew, 2026-11-20, at 5 of 6 on Setup: "I already sent test message in different channel but
  # it wants me to use specific one, any message in slack channel succesfuly processed should
  # finish the onboarding". Only a Work reply in a channel with an environment counted, so a
  # quick reply, or a reply in any other channel, left the step open.
  test "Setup's request step is done by any reply Ryker delivered in Slack, a quick reply included" do
    snapshot = initialize!()

    {:ok, _snapshot} =
      Settings.put_environment(
        %{ref: "production", display_name: "Production", repositories: []},
        snapshot.installation.revision,
        @actor
      )

    joined!("CINFRA", "production")
    joined!("CRANDOM", nil)

    asked =
      Answers.slack_message!(
        workspace: "T0123456789",
        channel: "CRANDOM",
        text: "hi Ryker, are you there?",
        ts: "1791029840.480120"
      )

    {:ok, view} = SettingsView.fetch()
    refute view.setup.steps.request

    Answers.quick_reply!(asked, "Hi! I'm here.", "1791029841.000100", DateTime.utc_now())

    {:ok, view} = SettingsView.fetch()
    assert view.setup.steps.request

    step = Enum.find(SetupPage.steps(view), &(&1.key == :request))
    assert step.short =~ "any channel it is in"
  end

  test "Setup's channel step is done once a joined channel has an environment" do
    # Channels choose an environment now, not a repository. A channel Ryker
    # joined before any environment existed has none, and its work runs
    # without code or Emisar; the step stays open until one is chosen, and a
    # channel Ryker has left proves nothing about where its work runs.
    snapshot = initialize!()

    {:ok, _snapshot} =
      Settings.put_environment(
        %{ref: "production", display_name: "Production", repositories: []},
        snapshot.installation.revision,
        @actor
      )

    joined!("CINFRA", nil)
    left!("CGONE", "production")

    {:ok, view} = SettingsView.fetch()
    assert view.setup.steps.invited
    refute view.setup.steps.channel_environment
    assert view.setup.channel.channel_ref == "CINFRA"

    # The step leads to the channel's page, where the environment is chosen.
    step = Enum.find(SetupPage.steps(view), &(&1.key == :channel_environment))
    assert step.title == "Choose the channel's environment"
    assert step.action == %{label: "Choose an environment", href: "/channels/T0123456789/CINFRA"}

    {:ok, live, _html} = open("/setup")
    assert has_element?(live, "li[data-state=later] h3", "Choose the channel's environment")

    assert {:ok, %{status: :saved}} =
             ChannelConfigurations.select_environment(
               "T0123456789",
               "CINFRA",
               "production",
               @actor
             )

    {:ok, view} = SettingsView.fetch()
    assert view.setup.steps.channel_environment
    assert view.setup.configured_channels == 1

    {:ok, live, _html} = open("/setup")

    assert has_element?(
             live,
             "li[data-state=done] .setup-step-line",
             "Channel environment"
           )

    assert has_element?(live, "li[data-state=done] .setup-step-line", "works in Production")
  end

  test "the integrations overview reads as the state of each connection, not a grid of cards" do
    # The complete overview used to replace the checklist with eight framed
    # cards that said nothing about whether anything was working.
    snapshot = initialize!()

    {:ok, _snapshot} =
      Settings.put_repository(
        %{ref: "payments", display_name: "Payments"},
        snapshot.installation.revision,
        @actor
      )

    {:ok, view} = SettingsView.fetch()

    slack = %{view.snapshot.slack | enabled: true, workspace_name: "Acme", bot_name: "ryker"}

    view = %{
      view
      | github_connection: :ready,
        snapshot: %{view.snapshot | slack: slack},
        credentials:
          for(kind <- [:slack_app, :slack_bot], do: %{kind: kind, verification_status: :verified}),
        readiness: %{view.readiness | slack: %{state: :ready}}
    }

    document =
      render_component(&SettingsPage.render/1,
        view: {:ok, view},
        commands: %{},
        section: :integrations
      )
      |> LazyHTML.from_fragment()

    assert Enum.empty?(LazyHTML.query(document, ".settings-directory, .setup-steps"))

    connections = LazyHTML.query(document, ".integrations-list .entity-row")

    assert connections |> LazyHTML.query(".entity-name a") |> LazyHTML.attribute("href") ==
             ~w(/integrations/slack /integrations/github /integrations/emisar /integrations/webhooks)

    slack_row = LazyHTML.query(document, "#integration-slack")

    assert LazyHTML.query(slack_row, ".state-word[data-tone=on]") |> LazyHTML.text() ==
             "Connected"

    assert LazyHTML.text(slack_row) =~ "Acme"
  end

  test "an unreadable stored GitHub key blocks discovery and offers repair" do
    snapshot = initialize!()

    assert {:ok, _snapshot} =
             Settings.save_github(
               %{enabled: true, app_id: 1_234},
               snapshot.installation.revision,
               @actor
             )

    assert {:ok, _} =
             Credentials.put(
               :github_private_key,
               "primary",
               "not-a-private-key-long-enough",
               @actor
             )

    assert {:ok, _} =
             Credentials.verify(:github_private_key, "primary", :verified, @actor)

    assert {:ok, _} =
             Credentials.put(
               :github_webhook,
               "primary",
               "test-webhook-secret-long-enough",
               @actor
             )

    assert {:ok, _} = Credentials.verify(:github_webhook, "primary", :verified, @actor)

    {:ok, repositories, _html} = open("/repositories")
    refute has_element?(repositories, "button[phx-click=discover-github-repositories]")

    # The line above the repositories says what the GitHub page says, and its
    # one button goes straight to the repair form.
    assert has_element?(repositories, "#github-status .state-word[data-tone=bad]", "Needs repair")

    assert has_element?(
             repositories,
             "#github-status a[href='/integrations/github#github-app']",
             "Repair GitHub"
           )

    {:ok, github, _html} = open("/integrations/github")
    assert has_element?(github, "#github-app[open]", "Repair")
    assert has_element?(github, ".settings-connection .state-word[data-tone=bad]", "Needs repair")
    assert has_element?(github, "#github-app[open] form[phx-submit=connect-github]")
    refute has_element?(github, "button[phx-value-action=disconnect-github]")
  end

  test "each Emisar account says which environments use it, and pauses and resumes new work" do
    # Accounts used to be bound to repositories and work types through routes
    # set up on this page. An environment names its account now, so the
    # account's row says which environments send it their approvals, and the
    # environments that send none are counted with the way to fix them.
    snapshot = initialize!()

    {:ok, _snapshot} =
      Settings.put_emisar_connection(
        %{
          ref: "production",
          display_name: "Production approvals",
          rpc_url: "https://emisar.example/api/mcp/rpc",
          account_ref: "account-production",
          account_label: "Production",
          enabled_for_new_work: false,
          monitoring_enabled: true,
          verified_at: ~U[2026-09-19 12:00:00.000000Z]
        },
        snapshot.installation.revision,
        @actor
      )

    for {ref, name, account} <- [
          {"production", "Production", "production"},
          {"staging", "Staging", "production"},
          {"ops", "Ops chat", nil}
        ] do
      {:ok, _snapshot} =
        Settings.put_environment(
          %{ref: ref, display_name: name, repositories: [], emisar_connection_ref: account},
          Settings.fetch!().installation.revision,
          @actor
        )
    end

    {:ok, view, _html} = open("/integrations/emisar")

    refute has_element?(view, "select[name='binding[scope]']")
    refute render(view) =~ "approval route"
    assert has_element?(view, ".entity-row .entity-meta", "Used by Production and Staging")

    assert has_element?(
             view,
             ".section-head p",
             "1 environment without an Emisar account"
           )

    # The unassigned count used to put a second, unrelated action beside Add account.
    refute has_element?(view, "section[aria-label=Accounts] a[href='/environments']")
    assert has_element?(view, ".section-head a[href='/integrations/emisar/new']", "Add account")
    refute has_element?(view, "a", "without an Emisar account")

    assert has_element?(view, ".entity-row .state-word[data-tone=off]", "Paused")
    refute has_element?(view, "form[phx-submit=rename-emisar]")

    # Andrew, 2026-09-28: the whole row opens the account, as on Activity,
    # and everything that changes it, pausing included, is on its page.
    assert has_element?(view, "#emisar-account-production.entity-row-link")
    refute has_element?(view, "#emisar-account-production button")
    refute has_element?(view, "#emisar-account-production .entity-actions")

    {:ok, view, _html} =
      view
      |> element("#emisar-account-production .entity-name a", "Production approvals")
      |> render_click()
      |> follow_redirect(
        signed_in_conn() |> Map.put(:host, "localhost"),
        "/integrations/emisar/production/edit"
      )

    assert has_element?(view, "#emisar-new-work", "Paused, so Ryker sends it no new work.")

    view
    |> element("#emisar-new-work button[phx-click=enable-emisar]", "Resume")
    |> render_click()

    assert [%{enabled_for_new_work: true}] = Settings.fetch!().emisar_connections
    assert has_element?(view, "#emisar-new-work button[phx-click=disable-emisar]", "Pause")

    # Its address, a support detail, is one of its facts.
    assert has_element?(view, "main h1", "Edit Production approvals")
    assert has_element?(view, "nav.kit-back a[href='/integrations/emisar']", "Emisar")
    assert has_element?(view, ".kit-facts dd", "https://emisar.example/api/mcp/rpc")
    # A LiveView patch between accounts must mount a fresh hook for each draft,
    # especially a secret typed for an account the operator has since left.
    assert has_element?(view, "#emisar-rename-form-production[phx-hook=AccountField]")
    assert has_element?(view, "#emisar-key-form-production[phx-hook=AccountField]")
    assert has_element?(view, "form[phx-submit=rename-emisar] button[disabled]", "Save name")
    assert has_element?(view, "form[phx-submit=rotate-emisar] button[disabled]", "Replace key")

    view
    |> form("form[phx-submit=rename-emisar]", connection: %{display_name: "New approvals name"})
    |> render_submit()

    assert has_element?(
             view,
             "form[phx-submit=rename-emisar] [role=status]",
             "Emisar account name was updated."
           )

    assert has_element?(view, "form[phx-submit=rename-emisar] input[value='New approvals name']")
    refute has_element?(view, "form[phx-submit=rotate-emisar] .form-feedback")
    refute has_element?(view, ".page-feedback", "Emisar account name was updated.")
    assert has_element?(view, "form[phx-submit=rotate-emisar]", "Replace key")

    assert has_element?(
             view,
             "button[phx-click=disable-emisar-monitoring]",
             "Turn off"
           )
  end

  test "connecting an Emisar account happens on a page of its own, apart from the accounts" do
    # Andrew, 2026-09-27, of every add form opened above its list: "it blends
    # into the content ... we need a much better way to do forms like this,
    # properly designed". Connecting an account is its own page now, with its
    # form in one card and a way back, and the list never holds a form.
    snapshot = initialize!()
    {:ok, view, _html} = open("/integrations/emisar")

    # With no account yet, the list says so and leads to the form.
    assert has_element?(view, "section[aria-label=Accounts] .kit-empty", "No Emisar account yet")

    assert has_element?(
             view,
             "section[aria-label=Accounts] .kit-empty a[href='/integrations/emisar/new']",
             "Connect an account"
           )

    {:ok, _snapshot} =
      Settings.put_emisar_connection(
        %{
          ref: "production",
          display_name: "Production approvals",
          rpc_url: "https://emisar.example/api/mcp/rpc",
          account_ref: "account-production",
          enabled_for_new_work: true,
          monitoring_enabled: true,
          verified_at: ~U[2026-09-19 12:00:00.000000Z]
        },
        snapshot.installation.revision,
        @actor
      )

    {:ok, view, _html} = open("/integrations/emisar")
    refute has_element?(view, "form[phx-submit=connect-emisar]")

    view
    |> element("section[aria-label=Accounts] .section-head a", "Add account")
    |> render_click()

    assert_patch(view, "/integrations/emisar/new")

    assert has_element?(view, "main h1", "Connect an Emisar account")
    assert has_element?(view, "nav.kit-back a[href='/integrations/emisar']", "Emisar")
    assert has_element?(view, ".kit-form-card form[phx-submit=connect-emisar]")
    refute has_element?(view, ".entity-list")

    view |> element(".kit-form-card a", "Cancel") |> render_click()
    assert_patch(view, "/integrations/emisar")
    refute has_element?(view, "form[phx-submit=connect-emisar]")
  end

  # Andrew, 2026-09-27, of the empty Emisar key box: "for inputs where format
  # is known we should show placeholder showing it, eg `emk-...` here". An
  # empty box leaves the format to be learned from a refusal.
  test "a box whose format is known shows that format while it is empty" do
    initialize!()

    # Every form that asks for one, on the page each has of its own.
    for {path, placeholders} <- [
          {"/integrations/emisar/new",
           [
             {"#emisar-connect-token", "emk-…"},
             {"#emisar-connect-url", "https://emisar.dev/api/mcp/rpc"}
           ]},
          {"/integrations/slack",
           [
             {"input[name='connection[app_token]']", "xapp-…"},
             {"input[name='connection[bot_token]']", "xoxb-…"}
           ]},
          {"/integrations/github", [{"input[name='connection[app_id]']", "123456"}]},
          {"/integrations/webhooks/credentials/new",
           [
             {"#webhook-credential-name", "grafana"},
             {"#webhook-credential-secret", "32 characters or more"}
           ]},
          {"/settings/prices/new", [{"#settings-pricing-execution_target", "codex:gpt-6.2-sol"}]},
          {"/environments/new", [{"input[name='environment[display_name]']", "Production"}]}
        ] do
      {:ok, view, _html} = open(path)

      for {input, placeholder} <- placeholders do
        assert has_element?(view, "#{input}[placeholder='#{placeholder}']"),
               "#{path}: #{input} does not show #{placeholder}"
      end
    end

    # The key is what Emisar checks; Emisar never names an account for it.
    {:ok, view, _html} = open("/integrations/emisar/new")

    assert has_element?(
             view,
             "form[phx-submit=connect-emisar] .settings-help",
             "Ryker checks the key with Emisar, then stores it encrypted."
           )
  end

  # Andrew, 2026-09-27: an account connected with its default name read
  # "emisar.dev" as its name and again first in the line under it.
  test "an Emisar account named after its address says the address once" do
    snapshot = initialize!()

    {:ok, _snapshot} =
      Settings.put_emisar_connection(
        %{
          ref: "emisar-dev",
          display_name: "emisar.dev",
          rpc_url: "https://emisar.dev/api/mcp/rpc",
          account_ref: "key-" <> String.duplicate("a", 32),
          account_label: "emisar.dev",
          enabled_for_new_work: true,
          monitoring_enabled: true,
          verified_at: ~U[2026-09-27 09:00:00.000000Z]
        },
        snapshot.installation.revision,
        @actor
      )

    {:ok, view, _html} = open("/integrations/emisar")
    assert has_element?(view, ".entity-row .entity-name", "emisar.dev")
    refute has_element?(view, ".entity-row .entity-meta", "emisar.dev")

    # Given a name of its own, the account still says where it is.
    {:ok, _snapshot} =
      IntegrationSetup.rename_emisar("emisar-dev", "Production approvals", "control-plane:local")

    {:ok, view, _html} = open("/integrations/emisar")
    assert has_element?(view, ".entity-row .entity-name", "Production approvals")
    assert has_element?(view, ".entity-row .entity-meta", "emisar.dev")
  end

  test "an Emisar account is removed only after the question is answered, and its environments lose it" do
    snapshot = initialize!()

    {:ok, snapshot} =
      Settings.put_emisar_connection(
        %{
          ref: "production",
          display_name: "Production approvals",
          rpc_url: "https://emisar.example/api/mcp/rpc",
          account_ref: "account-production",
          enabled_for_new_work: true,
          monitoring_enabled: true,
          verified_at: ~U[2026-09-19 12:00:00.000000Z]
        },
        snapshot.installation.revision,
        @actor
      )

    {:ok, _snapshot} =
      Settings.put_environment(
        %{
          ref: "production",
          display_name: "Production",
          repositories: [],
          emisar_connection_ref: "production"
        },
        snapshot.installation.revision,
        @actor
      )

    {:ok, view, _html} = open("/integrations/emisar/production/edit")

    view |> element("button[phx-value-action=delete-emisar]") |> render_click()
    assert has_element?(view, "#confirm-delete-emisar", "Remove Production approvals?")

    assert has_element?(
             view,
             "#confirm-delete-emisar",
             "the environments that use it are left without an Emisar account"
           )

    assert [_account] = Settings.fetch!().emisar_connections

    view |> element("#confirm-delete-emisar button", "Cancel") |> render_click()
    refute has_element?(view, "#confirm-delete-emisar")
    assert [_account] = Settings.fetch!().emisar_connections

    view |> element("button[phx-value-action=delete-emisar]") |> render_click()
    view |> element("#confirm-delete-emisar button", "Remove account") |> render_click()

    # The account's page is gone with it, so the list says what happened.
    assert_patch(view, "/integrations/emisar")
    assert has_element?(view, ".form-feedback-success", "The Emisar account was removed.")
    assert Settings.fetch!().emisar_connections == []
    assert [%{ref: "production", emisar_connection_ref: nil}] = Settings.fetch!().environments
  end

  # Andrew, 2026-10-01, setting up the tenant workspace: "after new emisar account connected i see
  # form again maybe redirect me here: …/integrations/emisar". Connecting lands on the accounts,
  # says where to choose the new one for an environment, and offers no form.
  test "connecting an Emisar account lands on the accounts and says where to choose it" do
    initialize!()
    {:ok, view, _html} = open("/integrations/emisar/new")

    # Emisar cannot say which account a key belongs to, so the name is asked for with the key
    # (Andrew, 2026-10-01: "can it pick up emisar account name automatically? if not add optional
    # name field to setup form"); both accounts he connected read "emisar.dev" until renamed.
    view
    |> form("form[phx-submit=connect-emisar]", %{
      "connection" => %{
        "display_name" => "Tenant App, Inc.",
        "token" => "emisar-token-that-is-long-enough",
        "rpc_url" => "https://emisar.example/api/mcp/rpc"
      }
    })
    |> render_submit()

    assert_patch(view, "/integrations/emisar")
    assert has_element?(view, ".form-feedback-success", "Choose it for an environment")
    refute has_element?(view, "form[phx-submit=connect-emisar]")
    assert [%{display_name: "Tenant App, Inc."}] = Settings.fetch!().emisar_connections
  end

  test "disconnecting Slack asks what it will do and acts only on the answer" do
    # Disconnect Slack and Disconnect GitHub deleted the saved tokens on one
    # click, with nothing between the button and the loss.
    initialize!()
    connect_slack!()

    # Slack that was never switched on only has tokens to remove, and says so
    # (QA, 2026-09-25: "Finish connecting" sat beside a Disconnect button).
    {:ok, view, _html} = open("/integrations/slack")

    view
    |> element("button[phx-value-action=disconnect-slack]", "Remove the tokens")
    |> render_click()

    assert has_element?(view, "#confirm-disconnect-slack", "Remove the Slack tokens?")
    refute has_element?(view, "#confirm-disconnect-slack", "stops reading and replying")
    render_click(view, "cancel-settings-action", %{})

    {:ok, _snapshot} =
      Settings.save_slack(
        %{enabled: true, operators: ["U0123456789"]},
        Settings.fetch!().installation.revision,
        @actor
      )

    {:ok, view, _html} = open("/integrations/slack")

    view |> element("button[phx-value-action=disconnect-slack]", "Disconnect") |> render_click()

    assert has_element?(view, "#confirm-disconnect-slack", "Disconnect Slack?")
    assert has_element?(view, "#confirm-disconnect-slack", "the saved tokens are deleted")
    assert {:ok, _token} = Credentials.fetch(:slack_bot, "primary")

    # A disconnect that was never asked about only asks.
    render_click(view, "cancel-settings-action", %{})
    render_click(view, "disconnect-integration", %{"kind" => "slack"})
    assert has_element?(view, "#confirm-disconnect-slack", "Disconnect Slack?")
    assert {:ok, _token} = Credentials.fetch(:slack_bot, "primary")

    view |> element("#confirm-disconnect-slack button", "Disconnect Slack") |> render_click()

    assert Credentials.fetch(:slack_bot, "primary") == {:error, :credential_missing}
    refute Settings.fetch!().slack.enabled
    assert has_element?(view, ".form-feedback-success", "Slack is disconnected.")
  end

  # Andrew, 2026-11-21, of a new install's Slack page that asked only for two
  # tokens: "we need to show step by step setup guide ... and even slack
  # manifest to copy". Nothing on the page said where the tokens come from.
  test "Slack's page walks through creating the app from Ryker's manifest until Slack is connected" do
    initialize!()
    {:ok, view, _html} = open("/integrations/slack")
    guide = view |> element("#slack-setup-guide") |> render() |> LazyHTML.from_fragment()

    assert guide |> LazyHTML.query(".setup-step-title") |> texts() == [
             "Create the app from Ryker's manifest",
             "Make the app-level token",
             "Install the app",
             "Give it Ryker's icon",
             "Paste both tokens below"
           ]

    # The link opens Slack's Create New App with the manifest Ryker ships filled in.
    [href] = guide |> LazyHTML.query("a.slack-guide-create") |> LazyHTML.attribute("href")
    assert "https://api.slack.com/apps?new_app=1&manifest_yaml=" <> encoded = href
    assert URI.decode(encoded) == File.read!("priv/slack/app-manifest.yaml")

    # The same manifest, to paste by hand, with its copy button.
    assert guide |> LazyHTML.query("#slack-app-manifest pre.slack-manifest") |> LazyHTML.text() ==
             File.read!("priv/slack/app-manifest.yaml")

    assert has_element?(
             view,
             "#slack-app-manifest .copy-block-button[aria-label='Copy the manifest']"
           )

    assert has_element?(view, "#slack-guide-2 code", "connections:write")
    assert has_element?(view, "#slack-guide-4 a[href='/assets/brand/avatar.png'][download]")

    # Once the tokens are verified the guide gives way, and the manifest stays
    # for the next permission Ryker needs.
    connect_slack!()
    {:ok, view, _html} = open("/integrations/slack")
    refute has_element?(view, "#slack-setup-guide")
    assert has_element?(view, "#slack-app-manifest-update pre.slack-manifest")
  end

  test "the Slack tokens section shows its fields under its heading, not behind a fold" do
    # Andrew, 2026-09-25: the one section whose job is replacing the tokens
    # showed nothing to fill in. Both fields sat inside a closed "Replace the
    # tokens" disclosure that nobody thought to open.
    initialize!()
    connect_slack!()
    {:ok, view, _html} = open("/integrations/slack")

    section = "section[aria-label='Slack tokens']"
    refute has_element?(view, "#{section} details")
    assert has_element?(view, "#{section} > .section-head + form[phx-submit=connect-slack]")
    assert has_element?(view, "#{section} input[type=password][name='connection[app_token]']")
    assert has_element?(view, "#{section} input[type=password][name='connection[bot_token]']")
    assert has_element?(view, "#{section} form button[type=submit]", "Replace tokens")
  end

  # Operators with a working App could not find the missing sign-in step.
  test "GitHub setup expands missing steps and folds verified credentials" do
    initialize!()
    {:ok, first, _} = open("/integrations/github")
    assert has_element?(first, "#github-app[open] .github-connection-form")
    refute has_element?(first, "form[phx-submit=connect-github-actions]")

    connect_github!()
    {:ok, view, _} = open("/integrations/github")
    assert has_element?(view, "details#github-app:not([open]) .github-connection-form")
    assert has_element?(view, "#github-app #github-events")
    assert has_element?(view, "details#github-repositories[open] a[href='/repositories/new']")

    assert has_element?(
             view,
             "details#github-action-sign-in[open] form[phx-submit=connect-github-actions]"
           )

    refute has_element?(view, ".section-head h2", "Connection")
  end

  # Andrew, 2026-11-20, of the GitHub page: "secret for webhook we should show
  # right away and give a way to copy it before you save form". GitHub's form asks
  # for the secret while the App is created, before Ryker has anything to save,
  # and Ryker used to make it only after. The secret the page shows has to stay
  # the same through a reload, since it went into GitHub on the first visit, and
  # it has to be what the App's form sends back.
  test "the GitHub page shows the webhook secret before the App is connected and keeps it" do
    initialize!()
    {:ok, view, _html} = open("/integrations/github")

    secret =
      view
      |> element("#github-webhook-secret pre")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()
      |> String.trim()

    assert byte_size(secret) >= 32
    assert has_element?(view, "#github-webhook-secret button[aria-label='Copy webhook secret']")

    {:ok, again, _html} = open("/integrations/github")
    assert has_element?(again, "#github-webhook-secret pre", secret)

    assert has_element?(
             again,
             "form[phx-submit=connect-github] input[type=hidden][name='connection[webhook_secret]'][value='#{secret}']"
           )

    connect_github!()
    {:ok, connected, _html} = open("/integrations/github")
    refute has_element?(connected, "#github-webhook-secret")
    refute has_element?(connected, "input[name='connection[webhook_secret]']")
    assert has_element?(connected, "#github-app", "Keep the secret GitHub has")
  end

  # Showing the secret saves it before any App exists. GitHub's state was read
  # from any credential of its kinds, so that alone would have turned a GitHub
  # nobody had connected into "Needs repair" on every page that shows it.
  test "a webhook secret waiting for its App leaves GitHub not connected" do
    initialize!()
    {:ok, _secret} = IntegrationSetup.github_webhook_secret(@actor)
    {:ok, view, _html} = open("/integrations/github")
    assert has_element?(view, "#github-app summary .state-word[data-tone=off]", "Not connected")
    refute has_element?(view, ".state-word[data-tone=bad]")
  end

  # Andrew, 2026-11-20: "this guide is not logically ordered and all over the
  # place". It now asks for each thing where GitHub's form does, top to bottom,
  # then for what to bring back once GitHub has made the App.
  test "the GitHub guide follows GitHub's form from top to bottom" do
    initialize!()
    {:ok, view, _html} = open("/integrations/github")

    guide =
      view
      |> element("#github-app ol.github-guide")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()
      |> String.replace(~r/\s+/, " ")

    places =
      for label <- [
            "New GitHub App",
            "Redirect URI",
            "Webhook URL",
            "Repository permissions",
            "Subscribe to events",
            "Create GitHub App",
            "App ID",
            "Key pairs"
          ] do
        {position, _length} = :binary.match(guide, label)
        position
      end

    assert places == Enum.sort(places)
  end

  # The guide used to leave operators looking for a way to generate the already assigned ID.
  test "GitHub sign-in names the controls on GitHub and puts refusals next to Save" do
    initialize!()
    connect_github!()
    {:ok, view, _} = open("/integrations/github")
    assert has_element?(view, "#github-action-sign-in ol", "New secret")
    assert has_element?(view, "#github-action-sign-in ol", "Client ID")

    render_submit(view, "connect-github-actions", %{
      "connection" => %{"client_id" => "", "client_secret" => ""}
    })

    assert has_element?(view, "#github-action-sign-in .settings-actions [role=alert]")
  end

  test "the sign-in step folds only while Ryker can read the saved client secret" do
    initialize!()
    connect_github!()

    {:ok, _} =
      Settings.save_github(
        %{oauth_client_id: "client-one"},
        Settings.fetch!().installation.revision,
        @actor
      )

    {:ok, _} =
      Credentials.put(:github_oauth_secret, "primary", "test-oauth-secret-long-enough", @actor)

    {:ok, ready, _} = open("/integrations/github")
    assert has_element?(ready, "#github-action-sign-in:not([open]) summary", "Credentials saved")
    secret = Repo.get_by!(Ryker.Credential, kind: :github_oauth_secret, name: "primary")
    Repo.update!(Ecto.Changeset.change(secret, ciphertext: "unreadable"))
    {:ok, repair, _} = open("/integrations/github")
    assert has_element?(repair, "#github-action-sign-in[open] summary", "Set up sign-in")
  end

  test "GitHub App verification explains an invalid key beside the form" do
    initialize!()
    {:ok, view, _} = open("/integrations/github")

    render_submit(view, "connect-github", %{
      "connection" => %{"app_id" => "123", "private_key" => "invalid"}
    })

    assert has_element?(view, "#github-app[open] .form-feedback-error")
    refute has_element?(view, ".page-feedback.form-feedback-error")
  end

  # Andrew, 2026-10-03, on tenant's GitHub page with the App verified and no
  # repository added yet: "errors don't make sense". Turning pull requests on
  # said it "needs a connected GitHub App", which was connected: the check
  # wanted GitHub switched on, which happens when a repository is added. And
  # "ryker/" was refused as the start of branch names for its slash.
  test "pull requests can be turned on once the App is verified, with a prefix written with its slash" do
    initialize!()
    connect_github!()
    refute Settings.fetch!().github.enabled
    assert Settings.fetch!().repositories == []
    {:ok, view, _html} = open("/integrations/github")

    view
    |> form("#settings-publication-form", %{"enabled" => "true", "branch_prefix" => "ryker/"})
    |> render_submit()

    refute has_element?(view, "#settings-publication .settings-error")
    assert %{enabled: true, branch_prefix: "ryker"} = Settings.fetch!().publication
  end

  test "a connected GitHub App shows where its webhook points and disconnects only when asked" do
    initialize!()
    connect_github!()
    {:ok, view, _html} = open("/integrations/github")

    assert has_element?(
             view,
             ".settings-connection .state-word[data-tone=warn]",
             "Add a repository to start"
           )

    assert has_element?(
             view,
             "#github-repositories a[href='/repositories/new']",
             "Add repositories"
           )

    assert has_element?(view, ".copy-block pre", "http")
    assert has_element?(view, "a[href='https://github.com/apps/ryker-acme/installations/new']")
    assert has_element?(view, "#settings-publication .section-head h2", "Pull requests")
    assert has_element?(view, "#settings-publication-form input[name=branch_prefix]")

    # Andrew, 2026-11-21, of "681 events in the last day." between Replace
    # credentials and Disconnect: "text too close to button and looks ugly".
    # The count reads with "Connected as", ahead of the guide, and Disconnect
    # sits in the form's own row of buttons.
    step = view |> element("#github-app") |> render() |> LazyHTML.from_fragment()

    assert step
           |> LazyHTML.query(".settings-actions button")
           |> Enum.map(&String.trim(LazyHTML.text(&1))) == ["Replace credentials", "Disconnect"]

    ids = step |> LazyHTML.query("#github-events, .github-guide, form") |> Enum.map(&tag_or_id/1)
    assert ids == ["github-events", "ol", "form"]

    view |> element("button[phx-value-action=disconnect-github]", "Disconnect") |> render_click()
    assert has_element?(view, "#confirm-disconnect-github", "Disconnect GitHub?")
    assert {:ok, _key} = Credentials.fetch(:github_private_key, "primary")

    view |> element("#confirm-disconnect-github button", "Disconnect GitHub") |> render_click()

    assert Credentials.fetch(:github_private_key, "primary") == {:error, :credential_missing}
    assert has_element?(view, ".form-feedback-success", "GitHub is disconnected.")
    assert has_element?(view, ".settings-connection .state-word[data-tone=off]", "Not connected")
  end

  # Andrew, 2026-10-01, pasting the GitHub App's "Recent Deliveries": "many failed webhooks on gh,
  # you need to test gh integration more thoughtfully and deeply". GitHub cannot reach a callback
  # URL on this computer, so it lists every delivery as failed, and Ryker collects the same events
  # from GitHub every 30 seconds instead. The page said only "Paste this callback URL".
  test "a GitHub App on a local address says why GitHub lists failures and what Ryker received" do
    initialize!()
    connect_github!()

    for {disposition, reason} <- [
          {"routed", nil},
          {"metadata", "no_request_or_rule"},
          {"failed", "invalid_event"}
        ] do
      Repo.insert!(%Ryker.GitHub.Event{
        id: Ecto.UUID.generate(),
        delivery_ref: Ecto.UUID.generate(),
        binding_ref: "acme-ryker",
        repository_id: 1,
        event_name: "check_run",
        action: "completed",
        event_ref: Ecto.UUID.generate(),
        payload_digest: String.duplicate("a", 64),
        disposition: disposition,
        reason: reason,
        occurred_at: DateTime.utc_now(),
        processed_at: DateTime.utc_now()
      })
    end

    {:ok, view, _html} = open("/integrations/github")

    status =
      view
      |> element("#github-events")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()
      |> String.replace(~r/\s+/, " ")

    assert status =~ "GitHub can't reach this computer"
    assert status =~ "every 30 seconds"
    assert status =~ "3 events in the last day"
    assert status =~ "1 couldn't be read"
  end

  test "choosing who manages Ryker never changes how Ryker takes part in channels" do
    # Until 2026-09-24 saving the operators also wrote "only when mentioned" as
    # every channel's default, silently undoing the choice made under New
    # channels.
    initialize!()
    connect_slack!(:proactive)
    {:ok, view, _html} = open("/integrations/slack")

    view |> element("button", "Choose people") |> render_click()
    render_async(view)
    assert has_element?(view, "#slack-people label", "Search 1 person")
    view |> form("#slack-people") |> render_submit()

    slack = Settings.fetch!().slack
    assert slack.enabled
    assert slack.default_participation == :proactive
    assert has_element?(view, ".form-feedback-success", "Saved who can manage Ryker.")
  end

  test "new channels and incident rooms are set on the Slack page, in the words people choose" do
    initialize!()
    connect_slack!()
    {:ok, view, _html} = open("/integrations/slack")

    # The Channels page links here for its defaults.
    assert has_element?(view, "#new-channels h2", "New channels")
    assert has_element?(view, ".section-head h2", "Incident rooms")

    for {value, label, description} <- [
          {"mentions", "Only when mentioned", "Ryker replies when someone writes @Ryker."},
          {"proactive", "Join relevant conversations",
           "Ryker also replies when it can clearly help."},
          {"shadow", "Watch quietly", "Ryker reads and learns without replying."}
        ] do
      assert has_element?(
               view,
               ".settings-option input[type=radio][name=default_participation][value=#{value}]"
             )

      assert has_element?(view, ".settings-option strong", label)
      assert has_element?(view, ".settings-option small", description)
    end

    refute has_element?(view, "#settings-new-channels-form input[name=enabled]")

    # Andrew, 2026-09-27: "you can save on change no need to add button, and
    # edit confirmation can be way more subtle". What new channels do is one
    # choice: it saves as it changes, and a small Saved beside it says so.
    refute has_element?(view, "#settings-new-channels-form button")

    view
    |> form("#settings-new-channels-form", %{"default_participation" => "shadow"})
    |> render_change()

    assert Settings.fetch!().slack.default_participation == :shadow
    assert has_element?(view, "#settings-new-channels-saved .kit-saved-mark", "Saved")

    view
    |> form("#settings-incident-rooms-form", %{
      "channel_prefix" => "inc",
      "incident_private" => "false"
    })
    |> render_submit()

    slack = Settings.fetch!().slack
    assert slack.default_participation == :shadow
    assert slack.channel_prefix == "inc"
    refute slack.incident_private
    assert has_element?(view, "#settings-incident-rooms [role=status]", "Saved.")
  end

  # Andrew, 2026-09-26, on Integrations › Slack: "we need some vertical rhythm
  # and better design so long multi-section pages like that do not look like
  # a huge blob of text". Each part of a long page is its own card, with its
  # controls and the button that saves them, as on the Emisar portal's
  # settings. New channels and Incident rooms shared one Save under both;
  # each card saves its own now. The Channels page links to New channels by
  # its anchor.
  #
  # Andrew, 2026-09-27: "why some pages like this have islands while others
  # dont". Data retention and Advanced were cards while Models, Model prices
  # and both overviews sat bare on the page, and Instructions was bare while
  # a channel's page showed the same editor in a card. Every page here now
  # keeps every part, form and list in a card.
  test "each part of a long settings page is its own card with its own actions" do
    initialize!()
    connect_slack!()
    connect_github!()

    {:ok, _view, html} = open("/integrations/slack")
    slack = LazyHTML.from_document(html)

    assert LazyHTML.query(slack, "main section.kit-card > header.section-head h2") |> texts() ==
             [
               "Connection",
               "Who can manage Ryker",
               "Allowed guests",
               "New channels",
               "Incident rooms",
               "Slack tokens",
               "Ryker's Slack app manifest"
             ]

    assert LazyHTML.query(slack, "section.kit-card > header.section-head#new-channels h2")
           |> LazyHTML.text() == "New channels"

    # A card of one choice saves as it changes, so it has no button; the
    # switch under Who can manage Ryker is such a choice.
    for {card, action} <- [
          {"Who can manage Ryker", []},
          {"New channels", []},
          {"Incident rooms", ["Save changes"]},
          {"Slack tokens", ["Replace tokens"]}
        ] do
      assert slack
             |> LazyHTML.query("section.kit-card[aria-label='#{card}'] form button[type=submit]")
             |> texts() == action,
             card
    end

    for path <-
          ~w(/integrations /integrations/slack /integrations/github /integrations/emisar /integrations/webhooks /settings /settings/models /settings/retention /settings/prices /settings/advanced /instructions) do
      {:ok, _view, html} = open(path)
      document = LazyHTML.from_document(html)

      assert LazyHTML.query(document, "main .kit-card") |> Enum.count() > 0,
             "#{path} has no card"

      assert LazyHTML.query(document, "main .section-head") |> Enum.count() ==
               LazyHTML.query(document, "main .kit-card > .section-head") |> Enum.count(),
             "#{path} has a part outside a card"

      assert LazyHTML.query(document, "main form") |> Enum.count() ==
               LazyHTML.query(document, "main .kit-card form") |> Enum.count(),
             "#{path} has a form outside a card"

      assert LazyHTML.query(document, "main .entity-list") |> Enum.count() ==
               LazyHTML.query(document, "main .kit-card .entity-list") |> Enum.count(),
             "#{path} has a list outside a card"
    end

    # Models saves each of its cards on its own.
    {:ok, _view, html} = open("/settings/models")
    models = LazyHTML.from_document(html)

    cards = ["Requests", "Other work", "Presets", "Model accounts", "Local routing model"]

    assert LazyHTML.query(models, "main section.kit-card > header.section-head h2") |> texts() ==
             cards

    for card <- cards -- ["Presets"] do
      assert models
             |> LazyHTML.query("section.kit-card[aria-label='#{card}'] form button[type=submit]")
             |> texts() == ["Save changes"],
             card
    end

    # Presets is a list, each preset a page of its own.
    assert models
           |> LazyHTML.query("section.kit-card[aria-label=Presets] a.settings-editor-add")
           |> texts() == ["Add preset"]
  end

  test "instructions typed before setup do not stop the console from creating settings" do
    # The instructions page is reachable before setup. Until the YAML importer
    # was retired, a sentence saved there made this button refuse and point at
    # an import that had nothing to import.
    assert {:ok, _} = Ryker.Instructions.save(:global, "Existing guidance", 0, @actor)

    {:ok, view, _html} = open()
    view |> element("button[phx-click=initialize-settings]") |> render_click()

    refute has_element?(view, "[role=alert]")
    assert Repo.aggregate(Installation, :count) == 1
    assert {:ok, %{text: "Existing guidance"}} = Ryker.Instructions.get(:global)
  end

  # Andrew, 2026-11-21: "how do I use presets in models selector?!", then "cant you build a nice
  # ux here to build preset instead of copy-pasting yaml? Like one we have to select fallback
  # models". A preset was a file only a shell on the controller could add, then an export to paste.
  # Now its lead and each role pick their models with the rows every list of models uses, and the
  # page saves exactly the recipe Coop's export would have held. Until a preset can run, Code
  # reviews and Code changes offer nothing to choose and are not shown ("whats the point of
  # dropdowns that have only one option?").
  test "a preset built from model rows saves as Coop's recipe and is offered once it can run" do
    initialize!()
    list_accounts!(["codex@default", "claude@review"])
    other = "#settings-other_models-form"
    form = "#settings-model_presets-form"
    {:ok, view, _} = open("/settings/models")

    refute has_element?(view, "#{other} select[name=code_review_preset]")
    assert has_element?(view, "section[aria-label=Presets] .kit-empty", "No presets yet")
    view |> element("section[aria-label=Presets] a", "Add preset") |> render_click()
    assert_patch(view, "/settings/models/presets/new")
    assert has_element?(view, "main h1", "Add a preset")

    # The lead starts as Standard work's model; a role starts as a second opinion on it.
    assert has_element?(
             view,
             "#{form} select[name='lead[0][model]'] option[selected]",
             "gpt-6.2-sol"
           )

    view |> element("#{form} button", "Add role") |> render_click()

    assert has_element?(
             view,
             "#{form} select[name='roles[0][mode]'] option[selected]",
             "second opinion"
           )

    view
    |> form(form, %{
      "name" => "review",
      "roles" => %{
        "0" => %{"name" => "critic", "models" => %{"0" => %{"model" => "claude:claude-opus-5-5"}}}
      }
    })
    |> render_change()

    # Each role offers its model's efforts and accounts independently of the lead.
    role_effort = "#{form} select[name='roles[0][models][0][effort]']"
    assert has_element?(view, "#{role_effort} option[value=max]", "Max")
    refute has_element?(view, "#{role_effort} option[value=ultra]")
    assert has_element?(view, "#{form} select[name='lead[0][effort]'] option[value=ultra]")

    assert has_element?(
             view,
             "#{form} select[name='roles[0][models][0][account]'] option",
             "review"
           )

    view
    |> form(form, %{
      "lead" => %{"0" => %{"effort" => "ultra"}},
      "roles" => %{
        "0" => %{
          "models" => %{"0" => %{"effort" => "max", "account" => "review"}},
          "when" => "plan review, security"
        }
      }
    })
    |> render_submit()

    assert_patch(view, "/settings/models")
    assert has_element?(view, ".form-feedback-success", "review was added.")

    assert Settings.fetch!().work.presets == %{
             "review" => %{
               "targets" => ["codex:gpt-6.2-sol/ultra@default"],
               "preset" => %{
                 "version" => 1,
                 "name" => "review",
                 "lead_prompt" => "",
                 "roles" => [
                   %{
                     "name" => "critic",
                     "mode" => "consult",
                     "targets" => ["claude:claude-opus-5-5/max@review"],
                     "when" => ["plan review", "security"],
                     "prompt" => ""
                   }
                 ]
               }
             }
           }

    assert has_element?(view, "section[aria-label=Presets] .entity-row-link", "review")

    assert has_element?(
             view,
             "section[aria-label=Presets] .entity-row",
             "Lead gpt-6.2-sol · asks critic"
           )

    assert has_element?(view, "#{other} select[name=code_review_preset] option[value=review]")
    assert has_element?(view, "#{other} select[name=contributor_preset] option[value=review]")

    # Without one of its accounts it runs nowhere, so it is not offered and its row says why.
    list_accounts!(["codex@default"])
    {:ok, view, _} = open("/settings/models")
    refute has_element?(view, "#{other} select[name=code_review_preset]")

    assert has_element?(
             view,
             "section[aria-label=Presets] .state-word[title='Not offered until claude@review is listed under Model accounts']",
             "Not offered"
           )
  end

  # Repeated review rounds on a single PR made it costly to use a stronger model up front.
  # Selecting a preset hides the first review's controls, but must keep the operator's edits.
  test "initial PR reviews have their own models and keep edits while a preset covers every round" do
    initialize!()
    put_preset!("review", [role("critic", "consult", "codex:gpt-6.2-sol/high@default")])
    other = "#settings-other_models-form"
    review = "#settings-other_models-code_review_models"
    {:ok, view, _} = open("/settings/models")

    assert has_element?(view, "#{review} legend", "Initial PR reviews")
    assert has_element?(view, "#{review} option[value='codex:gpt-6.3-astra'][selected]")
    assert has_element?(view, "#{review} option[value=high][selected]")
    assert has_element?(view, "#{review} option[value=default][selected]")

    view
    |> form(other, %{
      "contributor_models" => %{"0" => %{"effort" => "high"}},
      "code_review_models" => %{"0" => %{"effort" => "persistent"}},
      "code_review_preset" => "review"
    })
    |> render_change()

    refute has_element?(view, review)
    assert has_element?(view, "#{other} .settings-help", "A preset covers every review round.")

    assert has_element?(
             view,
             "#{other} input[type=hidden][name='code_review_models[0][effort]'][value=persistent]"
           )

    assert has_element?(
             view,
             "#{other} select[name='contributor_models[0][effort]'] option[value=high][selected]"
           )

    view |> form(other, %{"code_review_preset" => ""}) |> render_change()
    assert has_element?(view, "#{review} option[value=persistent][selected]")

    view
    |> form(other, %{"code_review_preset" => "review", "contributor_preset" => "review"})
    |> render_change()

    refute has_element?(view, "#{other} select[name='contributor_models[0][model]']")
    view |> form(other) |> render_submit()
    work = Settings.fetch!().work
    assert work.code_review_preset == "review"
    assert work.code_review_models == ["codex:gpt-6.3-astra/persistent@default"]
    assert work.contributor_preset == "review"
    assert work.contributor_models == ["codex:gpt-6.2-sol/high@default"]
    assert work.standard_models == ["codex:gpt-6.2-sol/medium@default"]

    {:ok, view, _} = open("/settings/models")
    refute has_element?(view, review)
    view |> form(other, %{"code_review_preset" => ""}) |> render_submit()
    restored = Settings.fetch!().work
    assert restored.code_review_preset == nil
    assert restored.contributor_preset == "review"
    assert restored.contributor_models == work.contributor_models
    assert has_element?(view, "#{review} option[value=persistent][selected]")
    refute has_element?(view, "#{other} select[name='contributor_models[0][model]']")
  end

  # Every card on the Models page saves on its own, and each save hands the page a fresh view.
  # Until 2026-11-21 only Other work's save carried the presets, so saving Requests or Model
  # accounts took Code reviews and Code changes off the page until it was reloaded.
  test "saving another Models card keeps the presets on offer for reviews and code changes" do
    initialize!()
    list_accounts!(["codex@default", "claude@review"])
    put_preset!("review", [role("critic", "consult", "claude:claude-opus-5-5/high@review")])
    other = "#settings-other_models-form"
    {:ok, view, _} = open("/settings/models")
    assert has_element?(view, "#{other} select[name=code_review_preset] option[value=review]")

    view
    |> form("#settings-request_models-form", %{
      "routing_models" => %{"0" => %{"effort" => "high"}}
    })
    |> render_submit()

    assert Settings.fetch!().work.routing_models == ["codex:gpt-6.2-sol/high@default"]
    assert has_element?(view, "#{other} select[name=code_review_preset] option[value=review]")
  end

  # Code reviews only read, so a preset they run may not gain a role that changes files, and the
  # page says so at the roles rather than as a refusal of the whole form. Removing it is refused
  # the same way, naming the work that runs it, until that work runs something else.
  test "a preset that code reviews run stays read-only and stays until they run another" do
    initialize!()
    list_accounts!(["codex@default", "claude@review"])
    put_preset!("review", [role("critic", "consult", "claude:claude-opus-5-5/high@review")])
    save_work!(%{code_review_preset: "review"})
    form = "#settings-model_presets-form"

    # A new preset can't take a saved one's name.
    {:ok, view, _} = open("/settings/models/presets/new")
    view |> form(form, %{"name" => "review"}) |> render_submit()

    assert has_element?(
             view,
             "#{form} .settings-error",
             "A preset with this name is saved already."
           )

    {:ok, view, _} = open("/settings/models/presets/review/edit")
    assert has_element?(view, "main h1", "Edit review")
    assert has_element?(view, "#{form} input[name=name][readonly]")

    view |> form(form, %{"roles" => %{"0" => %{"mode" => "delegate"}}}) |> render_submit()
    assert has_element?(view, "#{form} .settings-error", "Code reviews run this preset")
    assert [%{"mode" => "consult"}] = Settings.fetch!().work.presets["review"]["preset"]["roles"]

    remove = fn view ->
      view
      |> element("#settings-model_presets-remove-card button", "Remove preset")
      |> render_click()

      view
      |> element("#settings-model_presets-remove button[phx-click=delete-item]")
      |> render_click()
    end

    remove.(view)

    assert has_element?(
             view,
             "#settings-model_presets-remove",
             "Code reviews run this preset. Choose other models for them under Other work first."
           )

    assert Map.has_key?(Settings.fetch!().work.presets, "review")

    save_work!(%{code_review_preset: nil})
    {:ok, view, _} = open("/settings/models/presets/review/edit")
    remove.(view)
    assert_patch(view, "/settings/models")
    assert has_element?(view, ".form-feedback-success", "review was removed.")
    assert Settings.fetch!().work.presets == %{}
  end

  test "each kind of work has its own models, chosen by model, effort and account" do
    # One model for every kind of work meant a quick chat reply and a deep
    # investigation paid for the same reasoning.
    initialize!()
    {:ok, view, _html} = open("/settings/models")

    # Ryker supplies these models to every worker, including separate VMs.
    refute has_element?(view, ".settings-notice", "separately managed workers")

    bundled_worker!()
    {:ok, view, _html} = open("/settings/models")
    refute has_element?(view, ".settings-notice")

    for {form, names} <- [
          {"#settings-request_models-form",
           ~w(routing_models conversation_models standard_models deep_models)},
          {"#settings-other_models-form",
           ~w(code_review_models contributor_models schedule_models incident_models learning_models)}
        ],
        name <- names,
        part <- ~w(model effort account) do
      assert has_element?(view, "#{form} select[name='#{name}[0][#{part}]']")
    end

    deep = "#settings-request_models-form select[name='deep_models[0]"
    assert has_element?(view, deep <> "[model]'] option[value='codex:gpt-6.2-sol'][selected]")
    assert has_element?(view, deep <> "[effort]'] option[value=xhigh][selected]", "Extra high")
    assert has_element?(view, deep <> "[account]'] option[value=default][selected]", "default")

    view
    |> form("#settings-request_models-form", %{
      "deep_models" => %{"0" => %{"model" => "codex:gpt-5.6-luna", "effort" => "high"}}
    })
    |> render_submit()

    work = Settings.fetch!().work
    assert work.deep_models == ["codex:gpt-5.6-luna/high@default"]
    assert work.standard_models == ["codex:gpt-6.2-sol/medium@default"]

    # A model no price covers is still runnable, but its cost is not priced.
    snapshot = Settings.fetch!()
    rate = Enum.find(snapshot.pricing_rates, &(&1.execution_target == "codex:gpt-5.6-luna"))

    {:ok, _snapshot} =
      Settings.delete_pricing_rate(rate.id, snapshot.installation.revision, @actor)

    {:ok, view, _html} = open("/settings/models")
    assert has_element?(view, ".settings-notice", "No price covers the model for Deep work")
    assert has_element?(view, ".settings-notice a[href='/settings/prices']", "Add a price")

    assert has_element?(
             view,
             deep <> "[model]'] option[value='codex:gpt-5.6-luna'][selected]",
             "gpt-5.6-luna (no price)"
           )
  end

  # Andrew, 2026-09-27: a small self-hosted routing model, tried in shadow
  # first. The card says in plain words what it does and how to run one on
  # the Mac that runs Ryker, and turning it on without somewhere to
  # send the prompt, or across the internet in plain http, is refused in
  # words that say what to type.
  test "the local routing model is set on the Models page in plain words and off until it has somewhere to ask" do
    initialize!()
    {:ok, view, _html} = open("/settings/models")

    card = "#settings-local_routing"
    assert has_element?(view, "#{card} header#local-routing h2", "Local routing model")

    assert has_element?(
             view,
             "#{card} .settings-form-help",
             "your own OpenAI-compatible server"
           )

    assert has_element?(view, "#{card} .settings-form-help", "structured output")

    assert has_element?(view, "#{card} input[name=local_routing_mode][value=off][checked]")
    assert has_element?(view, "#{card} .settings-option", "Compare in the background")

    assert has_element?(
             view,
             "#{card} input[name=local_routing_endpoint][placeholder='http://host.docker.internal:11434/v1']"
           )

    assert has_element?(
             view,
             "#{card} input[name=local_routing_model][placeholder='local-instruct']"
           )

    view
    |> form("#settings-local_routing-form", %{"local_routing_mode" => "shadow"})
    |> render_submit()

    assert has_element?(
             view,
             "#{card} .settings-error",
             "Enter the local model's endpoint, such as http://host.docker.internal:11434/v1."
           )

    assert has_element?(
             view,
             "#{card} .settings-error",
             "Enter the model's name as the server lists it, such as local-instruct."
           )

    view
    |> form("#settings-local_routing-form", %{
      "local_routing_mode" => "shadow",
      "local_routing_endpoint" => "http://llm.example.com/v1",
      "local_routing_model" => "local-instruct"
    })
    |> render_submit()

    assert has_element?(
             view,
             "#{card} .settings-error",
             "Use https for a server on another network."
           )

    assert Settings.fetch!().work.local_routing_mode == :off

    view
    |> form("#settings-local_routing-form", %{
      "local_routing_mode" => "shadow",
      "local_routing_endpoint" => "http://host.docker.internal:11434/v1",
      "local_routing_model" => "local-instruct"
    })
    |> render_submit()

    work = Settings.fetch!().work
    assert work.local_routing_mode == :shadow
    assert work.local_routing_endpoint == "http://host.docker.internal:11434/v1"
    assert work.local_routing_model == "local-instruct"
    refute has_element?(view, "#{card} .settings-error")
  end

  test "each kind of work says under its title where Ryker uses its models" do
    # Andrew, 2026-09-25: eight choices with a few words each ("Investigations
    # and tool-backed work.") left nobody able to tell which one moves which
    # cost. Each sentence was checked against the code that picks the model:
    # routing and the work class it chooses (a reply is Conversation, new or
    # continued work Standard or Deep), the confirmed task, the schedule,
    # incident-room and learning lanes, and the policies the bundled worker
    # writes (work with no repository runs every class on the installation's
    # conversation policy).
    #
    # Andrew, 2026-09-27: the sentences sat under the list of models, where
    # they read as a footnote to the last one: "move texts like: > Runs first
    # on every message ... to be under title not below table".
    initialize!()
    {:ok, view, _html} = open("/settings/models")

    for {name, used} <- [
          {"routing_models",
           "Runs first on every message and event Ryker picks up, from Slack, Chat, GitHub and " <>
             "webhooks. It decides whether to answer, start work, add it to earlier work or " <>
             "stay quiet, and picks Conversation, Standard or Deep work for it. It runs more " <>
             "often than anything else, so speed and price matter most here."},
          {"conversation_models",
           "Writes the replies Ryker can give straight away, without a longer investigation: " <>
             "answers from what it already knows, quick questions and small lookups. Where " <>
             "there is no repository to work in, it does the standard and deep work too."},
          {"standard_models",
           "Investigations that use tools: reading code, checking logs, running read-only " <>
             "commands and asking Emisar to run something. Routing picks it for most work " <>
             "that needs more than a quick answer. It also reads each repository to write " <>
             "its RYKER.md."},
          {"deep_models",
           "The same kind of work, when routing judges the request hard, ambiguous or risky."},
          {"code_review_models",
           "Ryker uses these models for the first review of a pull request. Automatic rechecks " <>
             "use Standard work."},
          {"contributor_models",
           "Tasks that change code, once a person confirms them. When pull requests are on, " <>
             "Ryker opens one for the change."},
          {"schedule_models",
           "Work that starts on its own when a schedule is due: the reminders and recurring " <>
             "checks people set up by asking Ryker."},
          {"incident_models",
           "Everything Ryker does in an incident room, the Slack channel it opens for an " <>
             "incident: the investigation and every reply there. It also runs an incident " <>
             "investigated in its own thread instead of a room."},
          {"learning_models",
           "Reads the messages Ryker picks up in the background, including ones it did not " <>
             "answer, and notes what is worth remembering about each conversation. It doesn't " <>
             "reply, and runs only while learning is on."}
        ] do
      card =
        if name in ~w(routing_models conversation_models standard_models deep_models),
          do: "request_models",
          else: "other_models"

      fieldset = "settings-#{card}-#{name}"
      id = fieldset <> "-help"

      # Straight under its title, above the models it explains, and read out
      # with them.
      assert has_element?(
               view,
               "fieldset##{fieldset}[aria-describedby='#{id}'] > legend + p##{id}.settings-help"
             ),
             name

      assert has_element?(
               view,
               "fieldset##{fieldset} > p##{id} + .model-usage + .settings-ladder-box"
             ),
             name

      assert view
             |> element("##{id}")
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.text()
             |> String.split()
             |> Enum.join(" ") == used
    end
  end

  test "every model choice lists the same models in one order, under their provider" do
    # QA, 2026-09-25: each select put its saved model first, so the same list
    # came in eight different orders and nothing said which one was in use.
    initialize!()
    snapshot = Settings.fetch!()

    {:ok, _snapshot} =
      Settings.save_work(
        %{deep_models: ["codex:gpt-5.6-luna/high@default"]},
        snapshot.installation.revision,
        @actor
      )

    {:ok, _view, html} = open("/settings/models")
    document = LazyHTML.from_document(html)
    selects = LazyHTML.query(document, ".settings-ladder select[name$='[model]']")
    assert Enum.count(selects) == 9

    orders =
      for select <- selects,
          do: select |> LazyHTML.query("option") |> LazyHTML.attribute("value")

    assert orders |> Enum.uniq() |> length() == 1

    assert hd(orders) ==
             ~w(codex:gpt-5.5 codex:gpt-5.6-luna codex:gpt-5.6-sol codex:gpt-5.6-terra codex:gpt-6-astra codex:gpt-6-luna codex:gpt-6-sol codex:gpt-6.1-sol codex:gpt-6.1-terra codex:gpt-6.2-astra codex:gpt-6.2-sol codex:gpt-6.3-astra claude:claude-fable-5-1 claude:claude-fable-5-2 claude:claude-haiku-5-5 claude:claude-opus-5-5 claude:claude-sonnet-5-5)

    deep =
      LazyHTML.query(
        document,
        "#settings-request_models-form select[name='deep_models[0][model]']"
      )

    assert deep |> LazyHTML.query("optgroup") |> LazyHTML.attribute("label") == [
             "Codex",
             "Claude"
           ]

    assert deep |> LazyHTML.query("option[selected]") |> LazyHTML.attribute("value") == [
             "codex:gpt-5.6-luna"
           ]

    efforts =
      LazyHTML.query(
        document,
        "#settings-request_models-form select[name='deep_models[0][effort]'] option"
      )

    assert LazyHTML.attribute(efforts, "value") == ~w(low medium high xhigh max)
    assert texts(efforts) == ["Low", "Medium", "High", "Extra high", "Max"]
  end

  # Andrew, 2026-09-26: "Can I have fallbacks between models/providers like
  # coop allows?" Each kind of work named one model, so a usage limit on its
  # account stopped that work until the limit reset, although Coop can move
  # down a list of models on its own.
  # Andrew, 2026-11-21: "can we also allow using fast mode?" Each model has a Fast box beside
  # its effort; ticked, Coop runs that model in its provider's fast mode (+fast).
  test "a model's Fast box saves it in fast mode, and unticking saves it at standard speed" do
    initialize!()
    requests = "#settings-request_models-form"
    fast = "#settings-request_models-routing_models-0-fast"

    # A +fast job waits for a worker that accepts one, so with none the box isn't offered.
    {:ok, view, _html} = open("/settings/models")
    refute has_element?(view, fast)

    worker = "settings-fast-worker"

    assert {:ok, _worker} =
             Ryker.Fixtures.CoopWorkers.authorize(
               worker,
               "workspace-main",
               Ryker.TestHelpers.digest(worker)
             )

    poll =
      put_in(usage_poll(worker, nil), ["worker", "capabilities"], [
        %{"name" => "fast-target", "version" => "1"}
      ])

    assert {:ok, _response} = Ryker.CoopFleet.ControlPlane.handle_poll_certificate(worker, poll)

    {:ok, view, _html} = open("/settings/models")
    refute has_element?(view, fast <> "[checked]")

    view
    |> form(requests, %{"routing_models" => %{"0" => %{"effort" => "ultra", "fast" => "true"}}})
    |> render_submit()

    assert Settings.fetch!().work.routing_models == ["codex:gpt-6.2-sol/ultra+fast@default"]

    {:ok, view, _html} = open("/settings/models")
    assert has_element?(view, fast <> "[checked]")
    view |> form(requests, %{"routing_models" => %{"0" => %{"fast" => ""}}}) |> render_submit()
    assert Settings.fetch!().work.routing_models == ["codex:gpt-6.2-sol/ultra@default"]
  end

  test "fallbacks are added, reordered and removed, and saved in the order shown" do
    initialize!()
    snapshot = Settings.fetch!()

    {:ok, _snapshot} =
      Settings.save_work(
        %{model_accounts: ["codex@default", "codex@personal"]},
        snapshot.installation.revision,
        @actor
      )

    {:ok, view, html} = open("/settings/models")

    # The rows no longer name the first choice and each fallback (Andrew,
    # 2026-09-27: "no need to say "First choice" and "Fallback 1""), so the
    # page says how a list is used, and each row shows its place in it.
    assert page_description(html) =~
             "Ryker uses the first model on each list, and the next only when the one above it " <>
               "hits a usage limit or its sign-in stops working."

    ladder = "button[phx-click=ladder][phx-value-field=routing_models]"
    routing = "#settings-request_models-routing_models"
    requests = "#settings-request_models-form"

    click = fn action, index ->
      view |> element(button(ladder, action, index)) |> render_click()
    end

    places = fn ->
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#{routing} li.settings-ladder-entry .settings-ladder-order")
      |> texts()
    end

    refute has_element?(view, button(ladder, "remove", 0))
    assert places.() == ["1"]

    # A fallback starts as the same model on the next account, as the row
    # under the first, where Add fallback was.
    click.("add", nil)
    assert places.() == ["1", "2"]
    refute render(view) =~ "First choice"
    refute render(view) =~ "Fallback 1"

    assert has_element?(
             view,
             "select[name='routing_models[1][account]'] option[value=personal][selected]"
           )

    view
    |> form(requests, %{
      "routing_models" => %{"1" => %{"model" => "codex:gpt-5.6-terra", "effort" => "low"}}
    })
    |> render_change()

    click.("up", 1)

    assert has_element?(
             view,
             "select[name='routing_models[0][model]'] option[value='codex:gpt-5.6-terra'][selected]"
           )

    view |> form(requests) |> render_submit()

    assert Settings.fetch!().work.routing_models == [
             "codex:gpt-5.6-terra/low@personal",
             "codex:gpt-6.2-sol/medium@default"
           ]

    # One model and at most three fallbacks. Both accounts are in use, so a
    # new fallback waits for its model to be chosen, and saving says so.
    click.("add", nil)
    click.("add", nil)
    assert places.() == ["1", "2", "3", "4"]
    refute has_element?(view, button(ladder, "add", nil))
    view |> form(requests) |> render_submit()

    assert has_element?(
             view,
             "#{routing} .settings-error",
             "Choose a model, a reasoning effort and an account for each one."
           )

    # The same model, effort and account twice is refused in words. Each
    # account choice lists its model's accounts once the model is chosen.
    luna = %{"model" => "codex:gpt-5.6-luna", "effort" => "low"}

    view
    |> form(requests, %{"routing_models" => %{"2" => luna, "3" => luna}})
    |> render_change()

    default = %{"account" => "default"}

    view
    |> form(requests, %{"routing_models" => %{"2" => default, "3" => default}})
    |> render_submit()

    assert has_element?(
             view,
             "#{routing} .settings-error",
             "The same model, effort and account is listed twice. Change one or remove it."
           )

    click.("remove", 3)
    click.("remove", 0)
    view |> form(requests) |> render_submit()

    assert Settings.fetch!().work.routing_models == [
             "codex:gpt-6.2-sol/medium@default",
             "codex:gpt-5.6-luna/low@default"
           ]
  end

  # QA, 2026-09-26: Add fallback copied the entry above it, account and all,
  # and Save refused the copy, so every new fallback had to be noticed and
  # changed before anything could be saved.
  test "a new fallback is never a copy of the one above it" do
    initialize!()
    snapshot = Settings.fetch!()

    {:ok, snapshot} =
      Settings.save_work(
        %{model_accounts: ["codex@default", "codex@personal", "codex@ops"]},
        snapshot.installation.revision,
        @actor
      )

    {:ok, _snapshot} =
      Settings.save_work(
        %{routing_models: ["codex:gpt-5.6-sol/medium@personal"]},
        snapshot.installation.revision,
        @actor
      )

    {:ok, view, _html} = open("/settings/models")
    add = "button[phx-click=ladder][phx-value-field=routing_models][phx-value-action=add]"
    entry = &"select[name='routing_models[#{&1}][#{&2}]'] option[selected]"

    chosen = fn index ->
      Enum.map(~w(model effort account), &selected(view, entry.(index, &1)))
    end

    # The same model on the next listed account the list does not use yet,
    # after the last one and then from the top.
    view |> element(add) |> render_click()
    assert chosen.(1) == ["codex:gpt-5.6-sol", "medium", "ops"]
    view |> element(add) |> render_click()
    assert chosen.(2) == ["codex:gpt-5.6-sol", "medium", "default"]

    # Every account is in use: the model waits to be chosen.
    view |> element(add) |> render_click()
    assert has_element?(view, entry.(3, "model"), "Choose a model")
    assert chosen.(3) == ["", "medium", ""]
  end

  # Andrew, 2026-11-20: "add support for all latest models". An installation started with
  # OpenAI's prices alone, so Claude was never offered until someone typed a price for it.
  test "the current Claude models are offered from the start, and another once its price is saved" do
    initialize!()
    {:ok, view, _html} = open("/settings/models")
    model = "select[name='routing_models[0][model]']"
    requests = "#settings-request_models-form"

    for current <-
          ~w(claude-fable-5-1 claude-fable-5-2 claude-haiku-5-5 claude-opus-5-5 claude-sonnet-5-5) do
      assert has_element?(
               view,
               model <> " optgroup[label=Claude] option[value='claude:#{current}']",
               current
             )
    end

    refute has_element?(view, model <> " option[value='claude:claude-opus-4-6']")
    assert has_element?(view, "#page-help", "Another model appears once its price is saved")

    snapshot = Settings.fetch!()

    {:ok, _snapshot} =
      Settings.put_pricing_rate(
        %{
          execution_target: "claude:claude-opus-4-6",
          input_usd_per_million: "5",
          cached_input_usd_per_million: "0.5",
          output_usd_per_million: "25",
          effective_from: ~D[2026-09-26],
          provenance: "https://www.anthropic.com/pricing"
        },
        snapshot.installation.revision,
        @actor
      )

    {:ok, view, _html} = open("/settings/models")

    assert has_element?(
             view,
             model <> " optgroup[label=Claude] option[value='claude:claude-opus-4-6']",
             "claude-opus-4-6"
           )

    view
    |> element("button[phx-click=ladder][phx-value-field=routing_models][phx-value-action=add]")
    |> render_click()

    view
    |> form(requests, %{
      "routing_models" => %{"1" => %{"model" => "claude:claude-opus-4-6"}}
    })
    |> render_change()

    # No Claude account is listed yet, and the choice says so.
    assert has_element?(
             view,
             "select[name='routing_models[1][account]'] option[value=''][selected]",
             "No Claude account yet"
           )

    view |> form(requests) |> render_submit()

    assert has_element?(
             view,
             "#settings-request_models-routing_models .settings-error",
             "Choose a model, a reasoning effort and an account for each one."
           )

    # Listing the account keeps the unsaved models above and offers it there.
    view |> element("button[phx-click=accounts][phx-value-action=add]") |> render_click()

    view
    |> form("#settings-model_accounts-form", %{"model_accounts" => %{"1" => "claude@work"}})
    |> render_submit()

    view
    |> form(requests, %{"routing_models" => %{"1" => %{"account" => "work"}}})
    |> render_submit()

    assert Settings.fetch!().work.routing_models == [
             "codex:gpt-6.2-sol/medium@default",
             "claude:claude-opus-4-6/medium@work"
           ]

    # A fallback no price covers is warned about like a first choice.
    bundled_worker!()
    snapshot = Settings.fetch!()
    rate = Enum.find(snapshot.pricing_rates, &(&1.execution_target == "claude:claude-opus-4-6"))

    {:ok, _snapshot} =
      Settings.delete_pricing_rate(rate.id, snapshot.installation.revision, @actor)

    {:ok, view, _html} = open("/settings/models")

    assert has_element?(
             view,
             ".settings-notice",
             "No price covers a fallback for Routing, so its cost will show as not priced."
           )

    assert has_element?(
             view,
             "select[name='routing_models[1][model]'] option[value='claude:claude-opus-4-6'][selected]",
             "claude-opus-4-6 (no price)"
           )
  end

  # Andrew's task, 2026-11-20: operators choosing a primary model or a fallback
  # need each account's remaining allowance and when it resets, as coop usage
  # shows it: "5-hour limit · 18% left · resets in 42 min". The worker reports
  # what its providers said in its poll; each account shows it once, under its
  # row, and every model on a used-up account says so beside the account.
  test "worker-reported limits identify the worker and cannot disable a central account" do
    initialize!()
    now = DateTime.utc_now(:second)
    resets = DateTime.add(now, 42 * 60 + 30) |> DateTime.to_iso8601()
    checked = DateTime.to_iso8601(now)
    worker = "settings-usage-worker"

    assert {:ok, _worker} =
             Ryker.Fixtures.CoopWorkers.authorize(
               worker,
               "workspace-main",
               Ryker.TestHelpers.digest(worker)
             )

    usage = %{
      "version" => 1,
      "accounts" => [
        %{
          "account" => "codex@default",
          "sign_in" => "signed_in",
          "checked_at" => checked,
          "attempted_at" => checked,
          "error" => nil,
          "plan" => "pro",
          "auth" => nil,
          "note" => nil,
          "limits" => [
            %{
              "name" => "5-hour",
              "used_percent" => 100,
              "remaining" => nil,
              "resets_at" => resets,
              "available" => false,
              "note" => nil
            },
            %{
              "name" => "Weekly",
              "used_percent" => 40,
              "remaining" => nil,
              "resets_at" => nil,
              "available" => true,
              "note" => nil
            }
          ],
          "reset_credits" => nil
        }
      ]
    }

    assert {:ok, _response} =
             Ryker.CoopFleet.ControlPlane.handle_poll_certificate(
               worker,
               usage_poll(worker, usage)
             )

    {:ok, view, _html} = open("/settings/models")
    limits = "#settings-model_accounts-model_accounts-0-limits"
    assert has_element?(view, limits, "Account access is missing")
    assert has_element?(view, "details summary", "Allowance reported by settings-usage-worker")

    report =
      view |> element(".settings-account-worker-report") |> render() |> LazyHTML.from_fragment()

    assert report |> LazyHTML.query("p") |> Enum.map(&words/1) == [
             "5-hour limit · used up · resets in 42 min",
             "Weekly limit · 60% left",
             "pro plan · checked just now"
           ]

    refute has_element?(view, "#settings-request_models-routing_models-0-used-up")

    # A worker that no longer reports the account leaves it without figures.
    Repo.update_all(Ryker.CoopFleet.Worker, set: [account_usage: nil])
    {:ok, view, _html} = open("/settings/models")
    assert has_element?(view, limits, "Account access is missing")
    refute has_element?(view, ".settings-account-worker-report")
    refute has_element?(view, "#settings-request_models-routing_models-0-used-up")
  end

  # A model may only select an account the operator has listed. Access to
  # that account is configured separately in the controller's Models page.
  test "an account not listed under Model accounts is refused in plain words" do
    initialize!()
    {:ok, view, _html} = open("/settings/models")

    assert has_element?(
             view,
             "#settings-model_accounts-model_accounts-help",
             "Save the account here, then set up its access."
           )

    # A form sent from a page that still offered an account since removed.
    view
    |> element("#settings-request_models-form")
    |> render_submit(%{"routing_models" => %{"0" => %{"account" => "personal"}}})

    assert has_element?(
             view,
             "#settings-request_models-routing_models .settings-error",
             "Choose an account listed under Model accounts. To use another account, add it " <>
               "under Model accounts and set up its access in Ryker."
           )

    assert Settings.fetch!().work.routing_models == ["codex:gpt-6.2-sol/medium@default"]

    # An account a saved model still uses cannot be renamed out of the list.
    view
    |> form("#settings-model_accounts-form", %{"model_accounts" => %{"0" => "codex@personal"}})
    |> render_submit()

    assert has_element?(
             view,
             "#settings-model_accounts .settings-error",
             "codex@default still runs gpt-6.2-sol for Routing, Standard work, Deep work, " <>
               "Contributor work, Scheduled work, Incident rooms and Learning, gpt-6.1-terra " <>
               "for Conversation, and gpt-6.3-astra for Initial PR reviews. Choose another " <>
               "account for those models above first, then remove codex@default."
           )

    assert Settings.fetch!().work.model_accounts == ["codex@default"]
  end

  # Andrew, 2026-09-27: a removal that answers inside its row "extends and
  # design breaks". Removing an account a saved model still runs on is refused
  # over the page, naming those models, and the row stays as it was.
  test "removing an account a saved model runs on is refused over the page, naming the models" do
    initialize!()
    {:ok, view, _html} = open("/settings/models")
    accounts = "#settings-model_accounts-model_accounts"

    view |> element("button[phx-click=accounts][phx-value-action=add]") |> render_click()

    view
    |> element("#{accounts}-0 button[phx-click=accounts][phx-value-action=remove]")
    |> render_click()

    question = "#{accounts}-refused[role=alertdialog]"
    assert has_element?(view, question, "codex@default cannot be removed yet")

    assert has_element?(
             view,
             question,
             "codex@default still runs gpt-6.2-sol for Routing"
           )

    # The row is as it was: still there, and saying nothing.
    assert has_element?(view, "#{accounts}-0-account[value='codex@default']")
    refute has_element?(view, "#{accounts}-0 .form-feedback")

    view |> element("#{accounts}-refused button", "OK") |> render_click()
    refute has_element?(view, question)
    assert Settings.fetch!().work.model_accounts == ["codex@default"]
  end

  # The value of the option a select shows as chosen; "" for its prompt.
  defp selected(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.attribute("value")
    |> List.first()
  end

  defp button(selector, action, nil), do: "#{selector}[phx-value-action=#{action}]"

  defp button(selector, action, index),
    do: "#{selector}[phx-value-action=#{action}][phx-value-index='#{index}']"

  test "a refused price says what to fill in and which price already has that day" do
    # QA, 2026-09-25: an empty source read as filled in behind its example,
    # "Where this price came from is required" did not say what to write, and
    # a second price for the same day said "Effective from is already taken
    # by another entry."
    initialize!()
    {:ok, view, _html} = open("/settings/prices")

    # A saved source that is a link opens it.
    assert has_element?(
             view,
             "#settings-pricing .entity-meta a[href='https://developers.openai.com/api/docs/pricing']"
           )

    view |> element(".page-action a", "Add price") |> render_click()
    assert_patch(view, "/settings/prices/new")
    refute has_element?(view, "#settings-pricing-provenance[placeholder]")

    view
    |> form("#settings-pricing-form", %{
      "execution_target" => "codex:gpt-5.6-sol",
      "input_usd_per_million" => "1",
      "cached_input_usd_per_million" => "0.1",
      "output_usd_per_million" => "2",
      "effective_from" => "2026-09-05",
      "provenance" => ""
    })
    |> render_submit()

    assert has_element?(
             view,
             "#settings-pricing .settings-error",
             "Add where this price came from, such as a link to the provider's price list."
           )

    assert has_element?(
             view,
             "#settings-pricing .settings-error",
             "gpt-5.6-sol already has a price from 5 Sep 2026. Choose another day, or edit that price."
           )
  end

  # Found in manual testing on 2026-09-26: a price saved as "claude-haiku",
  # without its provider, was accepted. No execution is named that way, so it
  # could never price anything, although the field asked for the provider and
  # model joined by a colon.
  test "a price without its provider is refused with how to write it" do
    initialize!()
    {:ok, view, _html} = open("/settings/prices/new")

    # The rates stay one even row; when to leave Reasoning empty is in the help panel.
    refute has_element?(view, "#settings-pricing-reasoning_usd_per_million-help")

    view
    |> form("#settings-pricing-form", %{
      "execution_target" => "claude-haiku",
      "input_usd_per_million" => "1",
      "cached_input_usd_per_million" => "0.1",
      "output_usd_per_million" => "5",
      "effective_from" => "2026-09-26",
      "provenance" => "https://www.anthropic.com/pricing"
    })
    |> render_submit()

    assert has_element?(
             view,
             "#settings-pricing .settings-field:has(#settings-pricing-execution_target) .settings-error",
             "Write the provider and model joined by a colon, like codex:gpt-6.2-sol."
           )

    refute Enum.any?(Settings.fetch!().pricing_rates, &(&1.execution_target == "claude-haiku"))
  end

  test "an incident room prefix that is refused says what a prefix may hold" do
    # QA, 2026-09-25: "Name starts with is not in the expected format."
    initialize!()
    connect_slack!()
    {:ok, view, _html} = open("/integrations/slack")

    view
    |> form("#settings-incident-rooms-form", %{"channel_prefix" => "Inc Rooms"})
    |> render_submit()

    assert has_element?(
             view,
             "#settings-incident-rooms .settings-error",
             "Use 1 to 20 lowercase letters, numbers, dashes or underscores, such as inc."
           )
  end

  test "new installations name incident rooms inc-, the way the demo room reads" do
    # QA, 2026-09-25: the default prefix was "ems" while every example room
    # read "#inc-…".
    initialize!()
    assert Settings.fetch!().slack.channel_prefix == "inc"
  end

  test "shortening a retention limit names what it would expose before it is applied" do
    initialize!()
    {:ok, view, _html} = open("/settings/retention")

    assert has_element?(
             view,
             "label[for=settings-retention-operational_data_seconds]",
             "Prompts, replies and tool activity"
           )

    assert has_element?(view, ".settings-days", "Kept for")
    assert has_element?(view, ".settings-form-help", "at least as long as the one above it")

    view
    |> form("#settings-retention-form", %{"operational_data_seconds" => "7"})
    |> render_submit()

    # It asks over the page, so the form never grows a second step inside it
    # (Andrew, 2026-09-27: removal confirmations are modals).
    question = "#settings-retention-impact[role=alertdialog]"
    assert has_element?(view, question, "Apply shorter limits?")
    assert has_element?(view, question, "Shorter limits delete older data")
    refute has_element?(view, "#settings-retention-form #settings-retention-impact")
    assert Settings.fetch!().retention.operational_data_seconds == 30 * @day

    # Cancel keeps what was typed, and saves nothing.
    view |> element("#settings-retention-impact button", "Cancel") |> render_click()
    refute has_element?(view, question)
    assert has_element?(view, "#settings-retention-operational_data_seconds[value='7']")
    assert Settings.fetch!().retention.operational_data_seconds == 30 * @day

    view |> form("#settings-retention-form") |> render_submit()
    view |> element("#settings-retention-impact button", "Apply shorter limits") |> render_click()

    assert Settings.fetch!().retention.operational_data_seconds == 7 * @day
    assert has_element?(view, "#settings-retention [role=status]", "Saved.")
  end

  # Andrew, 2026-09-27: "Do we have ... data collection to build/fine-tune our
  # own super-efficient self hosted model later?" Keeping routing examples is
  # the consent for that, off until someone turns it on, and the page offers
  # the file while they are kept.
  test "Data retention keeps routing examples for training only once turned on, and offers them" do
    initialize!()
    {:ok, view, _html} = open("/settings/retention")

    assert has_element?(
             view,
             "label[for=settings-retention-routing_examples_enabled]",
             "Keep routing examples for training"
           )

    assert has_element?(view, "#settings-retention-routing_examples_enabled:not([checked])")
    assert has_element?(view, "#settings-retention-routing_examples_seconds[value='365']")
    refute has_element?(view, "#download-routing-examples")

    view
    |> form("#settings-retention-form", %{"routing_examples_enabled" => "true"})
    |> render_submit()

    assert Settings.fetch!().retention.routing_examples_enabled

    assert has_element?(
             view,
             "a#download-routing-examples[href='/settings/retention/routing-examples.jsonl'][download]",
             "Download routing examples"
           )

    # Turning it off deletes what was kept, so it asks first, in its own words.
    view
    |> form("#settings-retention-form", %{"routing_examples_enabled" => "false"})
    |> render_submit()

    question = "#settings-retention-impact[role=alertdialog]"
    assert has_element?(view, question, "Stop keeping routing examples?")
    assert Settings.fetch!().retention.routing_examples_enabled

    view |> element("#settings-retention-impact button", "Stop keeping them") |> render_click()

    refute Settings.fetch!().retention.routing_examples_enabled
    refute has_element?(view, "#download-routing-examples")
  end

  # Andrew, 2026-10-02: train "not just from routing records but actual work records too". Work
  # examples carry a customer's code and command output, so keeping them is its own consent,
  # beside the routing one, with its own file.
  test "Data retention keeps work examples apart from routing examples, and offers them" do
    initialize!()
    {:ok, view, _html} = open("/settings/retention")

    assert has_element?(
             view,
             "label[for=settings-retention-work_examples_enabled]",
             "Keep work examples for training"
           )

    assert has_element?(view, "#settings-retention-work_examples_enabled:not([checked])")
    assert has_element?(view, "#settings-retention-work_examples_seconds[value='365']")
    refute has_element?(view, "#download-work-examples")

    view
    |> form("#settings-retention-form", %{"work_examples_enabled" => "true"})
    |> render_submit()

    retention = Settings.fetch!().retention
    assert {retention.work_examples_enabled, retention.routing_examples_enabled} == {true, false}

    assert has_element?(
             view,
             "a#download-work-examples[href='/settings/retention/work-examples.jsonl'][download]",
             "Download work examples"
           )

    refute has_element?(view, "#download-routing-examples")

    view
    |> form("#settings-retention-form", %{"work_examples_enabled" => "false"})
    |> render_submit()

    assert has_element?(
             view,
             "#settings-retention-impact[role=alertdialog]",
             "Stop keeping work examples?"
           )

    view |> element("#settings-retention-impact button", "Stop keeping them") |> render_click()
    refute Settings.fetch!().retention.work_examples_enabled
    refute has_element?(view, "#download-work-examples")
  end

  test "a retention limit out of order or out of range is refused with a reason to act on" do
    # An ordering refusal named no field of the form, so the page showed
    # nothing at all; a limit past ten years said only "was refused."
    initialize!()
    {:ok, view, _html} = open("/settings/retention")

    view
    |> form("#settings-retention-form", %{"audit_data_seconds" => "10"})
    |> render_submit()

    assert has_element?(view, "#settings-retention [role=alert]", "out of order")
    assert Settings.fetch!().retention.audit_data_seconds == 30 * @day

    view
    |> form("#settings-retention-form", %{
      "audit_data_seconds" => "4000",
      "episode_history_seconds" => "30"
    })
    |> render_submit()

    assert has_element?(
             view,
             "#settings-retention [role=alert]",
             "Audit trail must be between 1 and 3,650 days."
           )

    assert Settings.fetch!().retention.audit_data_seconds == 30 * @day
  end

  test "a model price is added, corrected and removed at the revision it was read at" do
    initialize!()
    {:ok, view, _html} = open("/settings/prices")

    assert has_element?(view, "#settings-pricing .entity-row .entity-name", "gpt-5.6-sol")
    assert has_element?(view, "#settings-pricing .entity-meta", "per million tokens")
    # Andrew, 2026-09-28 (T11): Prices reads as every list page does, its
    # count above the list and Add in the page's header; the list stays in
    # the page's one card, as every settings page keeps its parts.
    assert has_element?(view, ".page-action a[href='/settings/prices/new']", "Add price")
    assert has_element?(view, "#settings-pricing > .kit-counts .kit-count", ~r/\d+ prices/)
    assert has_element?(view, "#settings-pricing > .kit-card .entity-row .entity-icon")
    refute has_element?(view, "#settings-pricing .settings-editor-add")

    view |> element(".page-action a", "Add price") |> render_click()
    assert_patch(view, "/settings/prices/new")

    view
    |> form("#settings-pricing-form", %{
      "execution_target" => "codex:test-model",
      "input_usd_per_million" => "1.25",
      "cached_input_usd_per_million" => "0.13",
      "output_usd_per_million" => "10",
      "effective_from" => "2026-09-01",
      "provenance" => "provider price list"
    })
    |> render_submit()

    # A saved price returns to the list, which names it, as its removal does.
    assert_patch(view, "/settings/prices")
    assert has_element?(view, ".form-feedback-success", "test-model was added.")

    rate =
      Enum.find(Settings.fetch!().pricing_rates, &(&1.execution_target == "codex:test-model"))

    assert %PricingRate{} = rate
    assert Decimal.equal?(rate.input_usd_per_million, Decimal.new("1.25"))
    assert rate.revision == 2

    assert has_element?(
             view,
             "#settings-pricing .entity-meta",
             ~r/\$1\.25 in\s*·\s*\$0\.13 cached\s*·\s*\$10\.00 out per million tokens/
           )

    # The whole row opens the price's own page.
    assert has_element?(view, "#settings-pricing .entity-row-link", "test-model")
    refute has_element?(view, "#settings-pricing .entity-row button")

    {:ok, view, _html} =
      view
      |> element(~s{#settings-pricing .entity-name a[href="/settings/prices/#{rate.id}/edit"]})
      |> render_click()
      |> follow_redirect(conn(), "/settings/prices/#{rate.id}/edit")

    assert has_element?(view, "main h1", "Edit test-model")

    view
    |> form("#settings-pricing-form", %{"output_usd_per_million" => "12"})
    |> render_submit()

    assert_patch(view, "/settings/prices")
    assert has_element?(view, ".form-feedback-success", "test-model was saved.")

    corrected = Enum.find(Settings.fetch!().pricing_rates, &(&1.id == rate.id))
    assert Decimal.equal?(corrected.output_usd_per_million, Decimal.new("12"))
    assert corrected.id == rate.id
    assert corrected.revision == 2

    # Remove is the price page's last card. It asks first and says what it
    # does; only its own button removes, and the list then says so.
    {:ok, view, _html} = open("/settings/prices/#{rate.id}/edit")

    view
    |> element(
      ~s{#settings-pricing-remove-card button[phx-click=ask-remove][phx-value-item="#{rate.id}"]},
      "Remove price"
    )
    |> render_click()

    assert has_element?(view, "#settings-pricing-remove", "Remove test-model?")
    assert has_element?(view, "#settings-pricing-remove", "not priced")
    assert Enum.any?(Settings.fetch!().pricing_rates, &(&1.id == rate.id))

    view
    |> element(~s{#settings-pricing-remove button[phx-click=delete-item]})
    |> render_click()

    refute Enum.any?(Settings.fetch!().pricing_rates, &(&1.id == rate.id))

    assert length(Settings.fetch!().pricing_rates) ==
             length(Ryker.Accounting.Pricing.settings_defaults())

    assert Settings.fetch!().installation.revision == 4
    assert_patch(view, "/settings/prices")
    assert has_element?(view, ".form-feedback-success", "test-model was removed.")
    refute has_element?(view, "#settings-pricing-remove")
  end

  test "a remove that was never asked about only asks" do
    initialize!()
    [rate | _rates] = Settings.fetch!().pricing_rates
    {:ok, view, _html} = open("/settings/prices/#{rate.id}/edit")

    view
    |> with_target("#settings-pricing")
    |> render_click("delete-item", %{"item" => rate.id})

    assert has_element?(view, "#settings-pricing-remove")
    assert Enum.any?(Settings.fetch!().pricing_rates, &(&1.id == rate.id))
  end

  # Andrew, 2026-09-27, of Settings › Model prices: "this is another add form
  # that is fully broken and looks horrible, it doesn't even have visual
  # separation from rest of the page". Adding a price and editing one each
  # open a page of their own, with the form in one card under a title that
  # says what it does and a way back; the list itself never holds a form.
  test "Add price and a row's Edit open the form on a page of its own, apart from the list" do
    initialize!()
    [rate | _rates] = Settings.fetch!().pricing_rates
    {:ok, view, _html} = open("/settings/prices")

    refute has_element?(view, "#settings-pricing-form")
    view |> element(".page-action a", "Add price") |> render_click()
    assert_patch(view, "/settings/prices/new")

    assert has_element?(view, "main h1", "Add a price")
    assert has_element?(view, "nav.kit-back a[href='/settings/prices']", "All model prices")
    assert has_element?(view, ".kit-form-card #settings-pricing-form")
    refute has_element?(view, ".entity-list")
    refute has_element?(view, ".settings-collection-bar")

    view |> element("#settings-pricing-form a", "Cancel") |> render_click()
    assert_patch(view, "/settings/prices")
    refute has_element?(view, "#settings-pricing-form")

    {:ok, view, _html} =
      view
      |> element(~s{#settings-pricing .entity-name a[href="/settings/prices/#{rate.id}/edit"]})
      |> render_click()
      |> follow_redirect(conn(), "/settings/prices/#{rate.id}/edit")

    assert has_element?(view, ".kit-form-card #settings-pricing-form input[name=item_key]")
    refute has_element?(view, ".entity-list")

    # An address for a price that is gone says so instead of an empty form.
    {:ok, view, _html} = open("/settings/prices/#{Ecto.UUID.generate()}/edit")
    assert has_element?(view, "#form-not-found", "That price was not found")
    refute has_element?(view, "#settings-pricing-form")
  end

  test "the Advanced page explains workers without a policy configuration step" do
    # Andrew, 2026-09-25: "even I don't know what a workspace or an execution
    # policy is; the page doesn't explain that in simple language, so users
    # will never understand any of it." The words changed, not the data: the
    # same install choice and policy rows, named for what they do.
    initialize!()

    worker =
      "Ryker runs its work on a worker: a machine with your code checked out that runs the " <>
        "model and its tools."

    {:ok, _view, html} = open("/settings/advanced")

    # Without the bundled worker, the page never claims one is set up.
    assert page_description(html) ==
             worker <>
               " This installation uses workers you run yourself; choose their install below. " <>
               "Ryker supplies the code and settings for each job."

    bundled_worker!()
    {:ok, view, html} = open("/settings/advanced")

    assert page_description(html) ==
             worker <>
               " The bundled worker on this host is set up for you; change these only if you " <>
               "run your own workers."

    assert html |> LazyHTML.from_document() |> LazyHTML.query("main .section-head h2") |> texts() ==
             [
               "Where work runs",
               "Tasks that change code",
               "Running now"
             ]

    assert has_element?(view, "label[for=settings-work-workspace_ref]", "Worker install")

    assert has_element?(
             view,
             "#settings-work-workspace_ref-help",
             "Which worker install runs Ryker's work. A worker reports its install name when it connects."
           )

    refute has_element?(view, "#settings-policies")

    # Saving the unset choice stops all routing and Work, since Ryker assembles no Work lane
    # without a worker install; the option said only "Not set" (manual test, 2026-10-10).
    assert has_element?(
             view,
             "#settings-work-workspace_ref option[value='']",
             "Not set: Ryker takes no work"
           )

    # Where the page speaks, it uses none of the worker's own terms.
    for selector <- ["header.page-header", "#settings-work"],
        term <- ["workspace", "Workspace", "execution polic", "Execution polic"] do
      refute view |> element(selector) |> render() |> LazyHTML.from_fragment() |> LazyHTML.text() =~
               term,
             "#{selector} says #{term}"
    end
  end

  test "routing sessions kept ready are set from 0 to 5 and anything else is refused in words" do
    # Andrew, 2026-09-26: routing a plain "hi" spent 5.6 s of its 28.6 s
    # creating a session, so Ryker keeps some started. How many is his to
    # choose, 0 turns it off, and a number the pool cannot keep must be
    # refused in words rather than saved or shown as a field error code.
    initialize!()
    {:ok, view, _html} = open("/settings/advanced")

    assert has_element?(
             view,
             "label[for=settings-work-ready_routing_sessions]",
             "Routing sessions kept ready"
           )

    assert has_element?(
             view,
             "#settings-work-ready_routing_sessions-help",
             "Ryker starts this many routing sessions ahead of time so a new message is " <>
               "answered sooner. Each is used for one message only. 0 turns this off."
           )

    assert has_element?(view, "input[name=ready_routing_sessions][min='0'][max='5'][value='1']")

    view |> form("#settings-work-form", %{"ready_routing_sessions" => "0"}) |> render_submit()
    assert Settings.fetch!().work.ready_routing_sessions == 0

    for refused <- ["6", "-1", ""] do
      view
      |> form("#settings-work-form", %{"ready_routing_sessions" => refused})
      |> render_submit()

      assert has_element?(
               view,
               "#settings-work .settings-error",
               "Choose a whole number from 0 to 5."
             )

      assert Settings.fetch!().work.ready_routing_sessions == 0
    end
  end

  # LiveView handles Back and server-side navigation itself, so the leave
  # guard could not ask before they threw away a settings form's unsaved
  # values, which lived only in its component (2026-10-04 review). The
  # browser keeps the draft (`settings-draft.mjs`) and offers it back when
  # the form shows again.
  test "a settings draft the browser kept comes back, and never saves over a change made since" do
    initialize!()
    workspace = Settings.fetch!().work.workspace_ref

    fields =
      &%{
        "workspace_ref" => workspace,
        "ready_routing_sessions" => &1,
        "ready_work_sessions" => "2"
      }

    # Another section was saved meanwhile; this one reads the same, so the
    # draft saves against the newer revision.
    {:ok, view, _html} = open("/settings/advanced")
    began = kept_draft(view, "#settings-work-form", fields.("3"))
    learning!()

    {:ok, view, _html} = open("/settings/advanced")
    view |> with_target("#settings-work") |> render_hook("restore", began)
    assert_reply(view, %{restored: true})
    assert has_element?(view, "#settings-work-form[data-dirty=true] input[value='3']")
    view |> form("#settings-work-form") |> render_submit()
    assert Settings.fetch!().work.ready_routing_sessions == 3

    # Someone saved this section since the draft began: its save meets the
    # conflict and leaves their value.
    {:ok, view, _html} = open("/settings/advanced")
    began = kept_draft(view, "#settings-work-form", fields.("4"))

    {:ok, _snapshot} =
      Settings.save_work(
        %{workspace_ref: workspace, ready_routing_sessions: 2},
        Settings.fetch!().installation.revision,
        @actor
      )

    {:ok, view, _html} = open("/settings/advanced")
    view |> with_target("#settings-work") |> render_hook("restore", began)
    assert_reply(view, %{restored: true})
    # A refresh after a save elsewhere does not let it catch up either.
    learning!()
    send(view.pid, :reload_page)
    view |> form("#settings-work-form") |> render_submit()
    assert has_element?(view, "[role=alert]", "changed since you started editing")
    assert Settings.fetch!().work.ready_routing_sessions == 2

    # A draft that reads like what is saved brings nothing back, and one
    # never lands on a form already being changed.
    {:ok, view, _html} = open("/settings/advanced")

    view
    |> with_target("#settings-work")
    |> render_hook("restore", kept_draft(view, "#settings-work-form", fields.("2")))

    assert_reply(view, %{restored: false})
    refute has_element?(view, "#settings-work-form[data-dirty=true]")

    view |> form("#settings-work-form", %{"ready_routing_sessions" => "1"}) |> render_change()
    view |> with_target("#settings-work") |> render_hook("restore", began)
    assert_reply(view, %{restored: false})
    assert has_element?(view, "#settings-work-form input[value='1']")
  end

  test "an unreadable settings database is not an installation without settings", %{
    unavailable: unavailable
  } do
    initialize!()
    Agent.update(unavailable, fn _ -> true end)

    {:ok, view, html} = open()

    assert html =~ "Settings unavailable"
    refute has_element?(view, ".settings-block form")
    refute html =~ "Start setup"
    assert Repo.aggregate(Installation, :count) == 1
  end

  test "a half-migrated settings database reads as unavailable, not as a fresh install" do
    initialize!()
    Repo.delete_all(Ryker.Settings.Slack)

    {:ok, view, html} = open()

    assert html =~ "Settings unavailable"
    refute html =~ "Start setup"
    refute has_element?(view, "button[phx-click=initialize-settings]")
    assert Repo.aggregate(Installation, :count) == 1
  end

  test "a value whose shape does not fit its control is refused, not matched by accident" do
    # The socket accepts whatever a client sends. A map where a prefix belongs
    # must be a refusal, not a FunctionClauseError that takes the page down.
    initialize!()

    assert Actions.callbacks().save_settings.(
             :incident_rooms,
             %{"channel_prefix" => %{"a" => "b"}},
             1,
             nil
           ) == {:error, {:invalid_settings, [{:channel_prefix, :invalid}]}}

    assert Actions.callbacks().save_settings.(:not_a_section, %{}, 1, nil) ==
             {:error, {:invalid_settings, [{:section, :unknown}]}}

    assert Settings.fetch!().slack.channel_prefix == "inc"
    assert Settings.fetch!().installation.revision == 1
  end

  defp open(path \\ "/setup"), do: live(conn(), path)

  defp conn, do: signed_in_conn() |> Map.put(:host, "localhost")

  defp page_description(html) do
    html
    |> LazyHTML.from_document()
    |> LazyHTML.query("main .page-description")
    |> LazyHTML.text()
  end

  defp texts(nodes), do: Enum.map(nodes, &(&1 |> LazyHTML.text() |> String.trim()))

  # The Compose distribution names its bundled worker's root; the rest of the
  # test runs as that installation.
  # Returns the directory the worker shares with Ryker, empty at first.
  defp bundled_worker! do
    shared = Path.join(System.tmp_dir!(), "ryker-shared-#{System.unique_integer([:positive])}")
    File.mkdir_p!(shared)

    previous =
      for name <- ~w(RYKER_BUNDLED_COOP_ROOT RYKER_BUNDLED_COOP_SHARED),
          do: {name, System.get_env(name)}

    System.put_env("RYKER_BUNDLED_COOP_ROOT", System.tmp_dir!())
    System.put_env("RYKER_BUNDLED_COOP_SHARED", shared)

    on_exit(fn ->
      Enum.each(previous, &restore_env/1)
      File.rm_rf!(shared)
    end)

    shared
  end

  defp restore_env({name, nil}), do: System.delete_env(name)
  defp restore_env({name, value}), do: System.put_env(name, value)

  # An element's words as a reader sees them, with the markup's spacing folded.
  defp words(html), do: html |> LazyHTML.text() |> String.split() |> Enum.join(" ")

  defp tag_or_id(node) do
    case LazyHTML.attribute(node, "id") do
      [id] when id != "" -> id
      _none -> node |> LazyHTML.tag() |> hd()
    end
  end

  defp usage_poll(worker, usage) do
    %{
      "acknowledged_command_ids" => [],
      "command_results" => [],
      "event_batches" => [],
      "poll_ref" => "poll:#{worker}:#{System.unique_integer([:positive])}",
      "version" => 2,
      "worker" => %{
        "account_usage" => usage,
        "build_version" => "coop-test",
        "capabilities" => [],
        "capacity" => %{
          "cooldown_until" => nil,
          "session_slots_free" => 1,
          "session_slots_total" => 1,
          "state" => "eligible",
          "turn_slots_free" => 1,
          "turn_slots_total" => 1,
          "workspace_slots_free" => 1,
          "workspace_slots_total" => 1
        },
        "clock_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
        "id" => worker,
        "protocol_version" => "2",
        "sandbox_digest" => String.duplicate("a", 64),
        "state" => "eligible",
        "workspace_ref" => "workspace-main"
      }
    }
  end

  defp initialize! do
    {:ok, snapshot} = Settings.initialize(@actor)
    snapshot
  end

  defp save_work!(attributes) do
    {:ok, snapshot} =
      Settings.save_work(attributes, Settings.fetch!().installation.revision, @actor)

    snapshot
  end

  defp list_accounts!(accounts), do: save_work!(%{model_accounts: accounts})

  defp put_preset!(name, roles) do
    {:ok, snapshot} =
      Settings.put_work_preset(
        %{name: name, lead: ["codex:gpt-6.2-sol/medium@default"], lead_prompt: "", roles: roles},
        Settings.fetch!().installation.revision,
        @actor
      )

    snapshot
  end

  defp role(name, mode, target),
    do: %{"name" => name, "mode" => mode, "targets" => [target], "when" => [], "prompt" => ""}

  # What the browser keeps of a form while its page is away
  # (`settings-draft.mjs`): the revision and saved values it began from, and
  # its fields as the form sends them.
  defp kept_draft(view, selector, fields) do
    html = view |> element(selector) |> render()
    [_match, revision] = Regex.run(~r/data-revision="(\d+)"/, html)
    [_match, baseline] = Regex.run(~r/data-baseline="([^"]+)"/, html)
    %{"revision" => revision, "baseline" => baseline, "form" => Query.encode(fields)}
  end

  # A save to another section, which moves the installation's revision.
  defp learning! do
    enabled = Settings.fetch!().learning.enabled

    {:ok, _snapshot} =
      Settings.save_learning(
        %{enabled: not enabled},
        Settings.fetch!().installation.revision,
        @actor
      )
  end

  defp joined!(channel, environment), do: channel!(channel, environment, :joined)
  defp left!(channel, environment), do: channel!(channel, environment, :left)

  defp channel!(channel, environment, status) do
    now = DateTime.utc_now()

    %{
      channel_ref: channel,
      generation: 1,
      id: Ecto.UUID.generate(),
      joined_at: now,
      left_at: if(status == :left, do: now),
      private: false,
      external_shared: false,
      status: status,
      workspace_ref: "T0123456789"
    }
    |> ChannelMembership.Changeset.insert()
    |> Repo.insert!()

    %{
      alert_policy: :reply,
      channel_ref: channel,
      environment_ref: environment,
      id: Ecto.UUID.generate(),
      revision: 1,
      saved_at: now,
      workspace_ref: "T0123456789"
    }
    |> ChannelConfiguration.Changeset.insert()
    |> Repo.insert!()
  end

  # A verified GitHub App as Connect leaves it before any repository is added.
  defp connect_github! do
    key = :public_key.generate_key({:rsa, 2_048, 65_537})
    pem = :public_key.pem_encode([:public_key.pem_entry_encode(:RSAPrivateKey, key)])
    snapshot = Settings.fetch!()

    {:ok, _snapshot} =
      Settings.save_github(
        %{app_id: 1_234, app_slug: "ryker-acme", bot_actor_id: 99, bot_login: "ryker-acme[bot]"},
        snapshot.installation.revision,
        @actor
      )

    {:ok, _} = Credentials.put(:github_private_key, "primary", pem, @actor)
    {:ok, _} = Credentials.verify(:github_private_key, "primary", :verified, @actor)

    {:ok, _} =
      Credentials.put(:github_webhook, "primary", "test-webhook-secret-long-enough", @actor)

    {:ok, _} = Credentials.verify(:github_webhook, "primary", :verified, @actor)
    :ok
  end

  # A verified Slack identity and tokens, as Connect leaves them before anyone
  # has chosen who manages Ryker.
  defp connect_slack!(participation \\ :mentions) do
    snapshot = Settings.fetch!()

    {:ok, _snapshot} =
      Settings.save_slack(
        %{
          workspace_ref: "T0123456789",
          workspace_name: "Acme",
          bot_ref: "A0123456789",
          bot_user_ref: "U0123456789",
          bot_name: "ryker",
          default_participation: participation
        },
        snapshot.installation.revision,
        @actor
      )

    for kind <- [:slack_app, :slack_bot] do
      {:ok, _} = Credentials.put(kind, "primary", "xoxb-test-token-long-enough", @actor)
      {:ok, _} = Credentials.verify(kind, "primary", :verified, @actor)
    end

    :ok
  end
end
