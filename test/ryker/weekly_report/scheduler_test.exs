defmodule Ryker.WeeklyReport.SchedulerTest do
  @moduledoc """
  The weekly report posts unattended into a channel people read, so the rules
  about when it posts are the ones a person notices first when they break: a
  report twice in one week, a report the moment someone ticks the box, a
  report an hour off, or a burst of stale reports after an outage.
  """
  use Ryker.DataCase, async: false
  import Ecto.Query
  import ExUnit.CaptureLog
  import Ryker.TestHelpers, only: [eventually: 1, eventually: 2]
  alias Ryker.ControlPlane.{FailureExplanation, FailureProjection}
  alias Ryker.Delivery.{Adapters, Dispatcher}
  alias Ryker.Fixtures.WeeklyReports
  alias Ryker.Operator.Delivery, as: DeliveryOperator
  alias Ryker.Settings
  alias Ryker.Settings.Edit
  alias Ryker.Slack.Publisher, as: SlackPublisher
  alias Ryker.Slack.Renderer
  alias Ryker.TestSupport.FakeSlackAPI
  alias Ryker.TestSupport.TimeZones
  alias Ryker.WeeklyReport
  alias Ryker.WeeklyReport.{Report, Worker}

  @actor "control-plane:local"
  @workspace "T0REPORTS"
  @channel "C0REPORTS"

  defmodule Publisher do
    @behaviour Ryker.Delivery.Platform
    @behaviour Ryker.Delivery.MessagePublisher
    @behaviour Ryker.Delivery.ReactionPublisher
    alias Ryker.Work.DeliveryReceipt

    @impl true
    def transport, do: "slack"

    @impl true
    def publish_message(request, agent) do
      Agent.get_and_update(agent, fn state ->
        state = %{state | calls: state.calls ++ [request]}

        case state.responses do
          [{:error, _reason} = refusal | rest] ->
            {refusal, %{state | responses: rest}}

          _answer ->
            {DeliveryReceipt.new(
               request.ref,
               request.transport,
               request.conversation_ref,
               request.thread_ref,
               "1790900000.000100"
             ), state}
        end
      end)
    end

    @impl true
    def publish_reaction(_request, _agent), do: {:error, :not_a_reaction}
  end

  # -- When it is sent ---------------------------------------------------------------

  test "the report is queued once per calendar week at the chosen local time, and a restart inside the week posts nothing more" do
    connect!(%{weekday: 1, local_time: ~T[09:00:00]})
    zone!("Test/Plus2")
    last_saved!(~U[2026-09-30 10:00:00.000000Z])

    # Monday 08:59:59 two hours ahead of UTC: not yet.
    assert {:ok, {:waiting, ~U[2026-10-05 07:00:00.000000Z]}} =
             run_once(~U[2026-10-05 06:59:59Z])

    assert reports() == []

    # Monday 09:00:30 local: this week's report, covering the week before.
    assert {:ok, {:queued, [report], ~U[2026-10-12 07:00:00.000000Z]}} =
             run_once(~U[2026-10-05 07:00:30Z])

    assert report.week == ~D[2026-10-05]
    assert report.due_at == ~U[2026-10-05 07:00:00.000000Z]
    assert report.period_start == ~U[2026-09-28 07:00:00.000000Z]
    assert report.timezone == "Test/Plus2"
    assert report.conversation_ref == "slack:#{@workspace}:#{@channel}"
    assert report.delivery_ref == "weekly-report:core:2026-10-05"
    assert report.status == :pending

    assert report.document["message"] =~
             "Hey everyone 👋 Here's my weekly report for 28 Sep – 5 Oct in Core.\n"

    refute report.preview

    # A restart later that day, and later that week, finds the week sent.
    for now <- [~U[2026-10-05 07:00:31Z], ~U[2026-10-05 12:00:00Z], ~U[2026-10-09 18:00:00Z]] do
      assert {:ok, {:waiting, ~U[2026-10-12 07:00:00.000000Z]}} = run_once(now)
    end

    assert Enum.map(reports(), & &1.week) == [~D[2026-10-05]]

    # Next Monday is next week's report.
    assert {:ok, {:queued, [%{week: ~D[2026-10-12]}], _next}} = run_once(~U[2026-10-12 07:00:05Z])
    assert Enum.map(reports(), & &1.week) == [~D[2026-10-05], ~D[2026-10-12]]
  end

  test "environments post independently and a channel edit cannot retarget a frozen report" do
    settings = connect!(%{weekday: 1, local_time: ~T[09:00:00]})
    settings = WeeklyReports.environment!(settings, "operations")
    settings = WeeklyReports.environment!(settings, "quiet")
    WeeklyReports.joined!(@workspace, "COPS")
    WeeklyReports.joined!(@workspace, "CNEW")
    settings = WeeklyReports.save_destination!(settings, "operations", "COPS", true)
    WeeklyReports.save_destination!(settings, "quiet", "COPS", false)
    last_saved!(~U[2026-09-30 10:00:00.000000Z])

    now = ~U[2026-10-05 09:00:01Z]
    review_settings = %{policy: "ryker-weekly-review", policy_digest: String.duplicate("a", 64)}

    assert {:ok, {:waiting, ~U[2026-10-05 09:05:00.000000Z]}} =
             WeeklyReport.run_once(now: now, review_settings: review_settings)

    reviews = Repo.all(Ryker.WeeklyReport.Review)
    assert Enum.sort(Enum.map(reviews, & &1.environment_ref)) == ["core", "operations"]

    assert {:ok, {:queued, queued, _next}} = run_once(DateTime.add(now, 300))
    by_environment = Map.new(queued, &{&1.environment_ref, &1})
    assert map_size(by_environment) == 2

    WeeklyReports.save_destination!(Settings.fetch!(), "core", "CNEW", true)

    assert Repo.get!(Report, by_environment["core"].id).conversation_ref ==
             "slack:#{@workspace}:#{@channel}"

    assert Repo.get!(Report, by_environment["operations"].id).conversation_ref ==
             "slack:#{@workspace}:COPS"

    agent =
      start_supervised!(
        {Agent,
         fn -> %{calls: [], responses: [{:error, {:slack_api_error, "not_in_channel"}}]} end}
      )

    assert {:ok, {:blocked, :report, blocked_ref, _reason}} = deliver(agent)
    assert {:ok, {:delivered, :report, sent_ref}} = deliver(agent)
    refute blocked_ref == sent_ref

    assert {:ok, _} = Ryker.WeeklyReport.Custody.retry(blocked_ref)
    assert {:ok, {:delivered, :report, ^blocked_ref}} = deliver(agent)
    assert deliver(agent) == {:ok, :idle}
    assert {:ok, {:waiting, _next}} = run_once(DateTime.add(now, 301))
    assert length(reports()) == 2
  end

  # An unavailable review added an empty status disclaimer to the weekly Slack
  # report. Keep its diagnostic record without spending the reader's attention.
  test "an unavailable review is omitted after five minutes without replacing the frozen report" do
    connect!(%{weekday: 1, local_time: ~T[09:00:00]})
    last_saved!(~U[2026-09-30 10:00:00.000000Z])
    review_settings = %{policy: "ryker-weekly-review", policy_digest: String.duplicate("a", 64)}
    options = [now: ~U[2026-10-05 09:00:01Z], review_settings: review_settings]
    assert {:ok, {:waiting, ~U[2026-10-05 09:05:00.000000Z]}} = WeeklyReport.run_once(options)
    assert reports() == []
    assert Repo.aggregate(Ryker.WeeklyReport.Review, :count) == 1

    assert {:ok, {:queued, [report], _}} =
             WeeklyReport.run_once(Keyword.put(options, :now, ~U[2026-10-05 09:05:00Z]))

    assert report.document["message"] == """
           Hey everyone 👋 Here's my weekly report for 28 Sep – 5 Oct in Core.

           It was a quiet week: nobody asked me for anything.\
           """

    assert {:ok, {:waiting, _}} =
             WeeklyReport.run_once(Keyword.put(options, :now, ~U[2026-10-05 09:06:00Z]))

    assert Repo.get!(Report, report.id).document == report.document
    assert Repo.aggregate(Ryker.WeeklyReport.Review, :count) == 1
  end

  # The Go report recorded the boundary on its first sweep for the same
  # reason: a deployment that ticks the box and gets a report that second has
  # learned the bot posts whenever it likes.
  test "turning the report on never posts at once: the first report is the next send time" do
    connect!(%{weekday: 1, local_time: ~T[09:00:00]})
    last_saved!(~U[2026-10-05 09:30:00.000000Z])

    # Monday's send time passed half an hour before the report was turned on.
    assert {:ok, {:waiting, ~U[2026-10-12 09:00:00.000000Z]}} =
             run_once(~U[2026-10-05 10:00:00Z])

    assert reports() == []

    assert {:ok, {:queued, [%{week: ~D[2026-10-12]}], _next}} = run_once(~U[2026-10-12 09:00:01Z])
  end

  # The save the report waits from was read from the settings audit, which the
  # audit horizon prunes. With a short horizon, a report turned on after
  # Monday's send time posted that stale week once its save was pruned, days
  # before the first send time anyone had chosen (2026-10-04 review).
  test "turning the report on never posts at once, even after the audit has forgotten the save" do
    connect!(%{weekday: 1, local_time: ~T[09:00:00]})
    last_saved!(~U[2026-10-05 09:30:00.000000Z])
    Repo.delete_all(Edit)

    assert {:ok, {:waiting, ~U[2026-10-12 09:00:00.000000Z]}} =
             run_once(~U[2026-10-07 10:00:00Z])

    assert reports() == []
  end

  # The release shipped Elixir's UTC-only zone database, so the report could
  # be sent only on UTC's clock: every other zone was refused as unknown, and
  # the settings said "This release knows Etc/UTC only" (2026-10-04 review).
  test "the report is sent at the chosen local time in a real time zone, across a clock change" do
    connect!(%{weekday: 1, local_time: ~T[09:00:00], timezone: "Europe/Kyiv"})
    last_saved!(~U[2026-10-05 08:00:00.000000Z])

    # Monday 09:00 in Kyiv is 06:00 UTC on summer time.
    assert {:ok, {:waiting, ~U[2026-10-12 06:00:00.000000Z]}} =
             WeeklyReport.run_once(now: ~U[2026-10-06 12:00:00Z])

    # The clocks go back on 25 October, so the next Monday's 09:00 is 07:00 UTC.
    assert {:ok, {:queued, [%{due_at: due_at}], _next}} =
             WeeklyReport.run_once(now: ~U[2026-10-26 07:00:30Z])

    assert DateTime.compare(due_at, ~U[2026-10-26 07:00:00Z]) == :eq
  end

  test "a four-week outage posts one report, for the latest send time" do
    connect!(%{weekday: 1, local_time: ~T[09:00:00]})
    last_saved!(~U[2026-09-01 00:00:00.000000Z])

    assert {:ok, {:queued, [report], _next}} = run_once(~U[2026-11-04 12:00:00Z])
    assert report.week == ~D[2026-11-02]
    assert report.period_start == ~U[2026-10-26 09:00:00.000000Z]
    assert {:ok, {:waiting, _next}} = run_once(~U[2026-11-04 12:00:01Z])
    assert Enum.map(reports(), & &1.week) == [~D[2026-11-02]]
  end

  test "a report that is off, names no channel, or has no Slack to post to does nothing and logs nothing" do
    settings = connect!(%{weekday: 1, local_time: ~T[09:00:00]})
    last_saved!(~U[2026-09-01 00:00:00.000000Z])

    assert {:ok, off} =
             Settings.save_environment_report(
               "core",
               %{weekly_report_enabled: false, weekly_report_channel_ref: nil},
               settings.installation.revision,
               @actor
             )

    log =
      capture_log(fn ->
        assert run_once(~U[2026-11-04 12:00:00Z]) == {:ok, :off}
      end)

    assert log == ""
    assert reports() == []

    # On, but Slack was disconnected since: nothing can post it.
    assert {:ok, on} =
             Settings.save_environment_report(
               "core",
               %{weekly_report_enabled: true, weekly_report_channel_ref: @channel},
               off.installation.revision,
               @actor
             )

    assert {:ok, _disconnected} =
             Settings.save_slack(%{enabled: false}, on.installation.revision, @actor)

    last_saved!(~U[2026-09-01 00:00:00.000000Z])
    assert capture_log(fn -> assert run_once(~U[2026-11-04 12:00:00Z]) == {:ok, :off} end) == ""
    assert reports() == []
  end

  # -- How it is posted --------------------------------------------------------------

  test "the week's report posts through the delivery lane once, and a post Slack refuses waits on Failures with Post it again" do
    connect!(%{weekday: 1, local_time: ~T[09:00:00]})
    last_saved!(~U[2026-09-01 00:00:00.000000Z])
    assert {:ok, {:queued, [report], _next}} = run_once(~U[2026-10-05 09:00:01Z])

    agent = start_supervised!({Agent, fn -> %{calls: [], responses: []} end})

    assert deliver(agent) == {:ok, {:delivered, :report, "weekly-report:core:2026-10-05"}}
    assert [request] = Agent.get(agent, & &1.calls)
    assert request.kind == :message
    assert request.ref == "weekly-report:core:2026-10-05"
    assert request.conversation_ref == "slack:#{@workspace}:#{@channel}"
    assert request.thread_ref == nil
    assert request.document == %{"message" => report.document["message"]}

    # One Slack markdown block, as every reply is posted, well inside what
    # a markdown block holds; the channel sees the words the preview shows.
    assert {:ok, %{"blocks" => [%{"type" => "markdown", "text" => words}]}} =
             Renderer.render(request.document)

    assert words =~ "Hey everyone 👋 Here's my weekly report"
    assert String.length(words) < 12_000

    delivered = Repo.get!(Report, report.id)
    assert delivered.status == :delivered
    assert delivered.external_receipt["message_ref"] == "1790900000.000100"

    # Nothing is posted twice.
    assert deliver(agent) == {:ok, :idle}
    assert length(Agent.get(agent, & &1.calls)) == 1

    # Next week Slack refuses: Ryker is not in the channel any more.
    assert {:ok, {:queued, [refused], _next}} = run_once(~U[2026-10-12 09:00:01Z])

    Agent.update(agent, fn state ->
      %{state | responses: [{:error, {:slack_api_error, "not_in_channel"}}]}
    end)

    assert deliver(agent) ==
             {:ok,
              {:blocked, :report, "weekly-report:core:2026-10-12",
               {:slack_api_error, "not_in_channel"}}}

    assert Repo.get!(Report, refused.id).status == :blocked

    assert {:ok, failures} = FailureProjection.list(%{})
    assert [row] = Enum.filter(failures, &(&1.ref == "weekly-report:core:2026-10-12"))
    assert row.kind == "delivery"
    assert row.destination == "slack:#{@workspace}:#{@channel}"

    explanation = FailureExplanation.explain(row)
    assert explanation.title == "Posting the weekly report stopped"
    assert explanation.impact == :people
    assert Enum.any?(explanation.options, &(&1[:label] == "Post the report again"))

    # Post it again sends the same words to the same channel.
    assert {:ok, %{status: :pending, retry_generation: 1}} =
             DeliveryOperator.rearm("weekly-report:core:2026-10-12")

    assert deliver(agent) == {:ok, {:delivered, :report, "weekly-report:core:2026-10-12"}}
    assert List.last(Agent.get(agent, & &1.calls)).document == refused.document
  end

  # A report could exhaust every attempt waiting for Slack to allow the post.
  test "waiting for Slack preserves the report and its retry budget" do
    connect!(%{weekday: 1, local_time: ~T[09:00:00]})
    last_saved!(~U[2026-09-01 00:00:00.000000Z])
    assert {:ok, preview} = send_preview(~U[2026-10-07 12:00:00Z])
    wait = {:delivery_reconciliation_failed, {:slack_http_error, 429, ""}}
    agent = start_supervised!({Agent, fn -> %{calls: [], responses: [{:error, wait}]} end})
    assert {:ok, {:deferred, :report, ref, ^wait}} = deliver(agent)
    assert ref == preview.delivery_ref
    assert [%{attempt_count: 0, status: :pending, lease_ref: nil}] = reports()
    assert deliver(agent) == {:ok, :idle}
  end

  # Andrew, 2026-09-28: "why not to send real report to configured channel
  # as a preview?" The page's preview showed words in the console only; the
  # way to know what the channel gets is to post it there. A preview is the
  # report as it reads now, marked as a preview, posted through the same
  # custody, and never the week's report, so the scheduled one still posts.
  test "a preview posts the report to its channel now, marked as a preview, and the week's report still posts" do
    settings = connect!(%{weekday: 1, local_time: ~T[09:00:00]})
    last_saved!(~U[2026-09-01 00:00:00.000000Z])

    # The report need not be on: a preview is how a person sees it first.
    assert {:ok, _off} =
             Settings.save_environment_report(
               "core",
               %{weekly_report_enabled: false},
               settings.installation.revision,
               @actor
             )

    last_saved!(~U[2026-09-01 00:00:00.000000Z])

    assert {:ok, preview} = send_preview(~U[2026-10-07 12:00:00Z])
    assert preview.preview
    assert preview.week == ~D[2026-10-05]
    assert "weekly-report-preview:" <> _id = preview.delivery_ref
    assert preview.conversation_ref == "slack:#{@workspace}:#{@channel}"

    assert preview.document["message"] =~
             "Hey everyone 👋 Here's a preview of my weekly report for 30 Sep – 7 Oct in Core.\n"

    # Each preview is its own post.
    assert {:ok, again} = send_preview(~U[2026-10-07 12:05:00Z])
    refute again.delivery_ref == preview.delivery_ref

    agent = start_supervised!({Agent, fn -> %{calls: [], responses: []} end})
    assert {:ok, {:delivered, :report, ref}} = deliver(agent)
    assert ref == preview.delivery_ref

    # Slack refuses the second: it waits on Failures as a preview, not as the
    # week's report.
    Agent.update(agent, fn state ->
      %{state | responses: [{:error, {:slack_api_error, "not_in_channel"}}]}
    end)

    assert {:ok, {:blocked, :report, _ref, _reason}} = deliver(agent)
    assert {:ok, failures} = FailureProjection.list(%{})
    assert [row] = Enum.filter(failures, &(&1.ref == again.delivery_ref))
    assert FailureExplanation.explain(row).title == "Posting a weekly report preview stopped"

    # This week's report is still to be sent once the report is on.
    %{installation: %{revision: revision}} = Settings.fetch!()

    assert {:ok, _on} =
             Settings.save_environment_report(
               "core",
               %{weekly_report_enabled: true},
               revision,
               @actor
             )

    last_saved!(~U[2026-09-01 00:00:00.000000Z])

    assert {:ok, {:queued, [%{week: ~D[2026-10-05], preview: false}], _next}} =
             run_once(~U[2026-10-07 12:10:00Z])
  end

  test "a queued report cannot send if its Slack destination becomes shared" do
    connect!(%{})
    last_saved!(~U[2026-09-30 10:00:00.000000Z])
    assert {:ok, {:queued, [queued], _}} = run_once(~U[2026-10-05 09:00:01Z])

    @workspace
    |> Ryker.Slack.ChannelMembership.Query.by_channel(@channel)
    |> Repo.update_all(set: [external_shared: true])

    assert Ryker.WeeklyReport.Custody.request(queued) ==
             {:error, :weekly_report_destination_unavailable}

    assert send_preview(~U[2026-10-07 12:00:00Z]) == {:error, :no_channel}
  end

  test "a stale test button cannot send to another saved channel" do
    settings = connect!(%{})
    WeeklyReports.joined!(@workspace, "CNEW")
    WeeklyReports.save_destination!(settings, "core", "CNEW", false)

    assert send_preview(~U[2026-10-07 12:00:00Z]) == {:error, :report_destination_changed}
    assert reports() == []
  end

  test "a preview needs the report's channel and Slack connected" do
    settings = connect!(%{weekday: 1, local_time: ~T[09:00:00]})

    assert {:ok, _none} =
             Settings.save_environment_report(
               "core",
               %{weekly_report_enabled: false, weekly_report_channel_ref: nil},
               settings.installation.revision,
               @actor
             )

    assert send_preview(~U[2026-10-07 12:00:00Z]) == {:error, :no_channel}
    assert reports() == []
  end

  # The report is a top-level post, and the publisher looks for a copy an
  # earlier attempt may already have posted before it posts. A channel's
  # whole history is too long a walk: past 10,000 messages it ran out of
  # pages and the post stopped for good. A copy can only be newer than the
  # week's row, so the search starts there.
  test "the report's search for an earlier copy starts when the week's report was frozen" do
    connect!(%{weekday: 1, local_time: ~T[09:00:00]})
    last_saved!(~U[2026-09-01 00:00:00.000000Z])
    assert {:ok, {:queued, [report], _next}} = run_once(~U[2026-10-05 09:00:01Z])

    slack = start_supervised!({FakeSlackAPI, render: true})

    {:ok, adapters} =
      Adapters.new(%{
        "slack" => %{
          binding: %{workspaces: %{@workspace => %{api: FakeSlackAPI, client: slack}}},
          message_publisher: SlackPublisher,
          reaction_publisher: SlackPublisher
        }
      })

    assert Dispatcher.run_once(
             adapters: adapters,
             kind: :report,
             worker_ref: "delivery:weekly-report-test"
           ) == {:ok, {:delivered, :report, "weekly-report:core:2026-10-05"}}

    oldest = report.inserted_at |> DateTime.add(-3_600) |> DateTime.to_unix()
    state = FakeSlackAPI.state(slack)
    assert state.searched_since == ["#{oldest}.000000"]

    assert [%{channel: @channel, thread: nil, delivery_ref: "weekly-report:core:2026-10-05"}] =
             state.posts
  end

  # -- The worker --------------------------------------------------------------------

  test "the worker posts a report Ryker was down for when it starts, and a settings save wakes it" do
    connect!(%{weekday: Date.day_of_week(Date.utc_today()), local_time: ~T[00:00:00]})

    # Saved just now: this week's send time came before it, so nothing is due.
    worker = start_supervised!({Worker, %{longest_sleep_ms: 3_600_000}})
    :sys.get_state(worker)
    refute eventually(fn -> reports() != [] end, 300)

    # Moved back without a word to the worker: it sleeps on.
    last_saved!(DateTime.add(DateTime.utc_now(), -30, :day))
    refute eventually(fn -> reports() != [] end, 300)

    # Any settings save is announced, and the worker wakes and posts.
    %{installation: %{revision: revision}} = Settings.fetch!()
    assert {:ok, _saved} = Settings.save_learning(%{enabled: false}, revision, @actor)
    assert eventually(fn -> length(reports()) == 1 end)

    stop_supervised!(Worker)

    # A restart finds the week sent and posts nothing more.
    worker = start_supervised!({Worker, %{longest_sleep_ms: 3_600_000}})
    :sys.get_state(worker)
    refute eventually(fn -> length(reports()) > 1 end, 300)
  end

  # -- Helpers -------------------------------------------------------------------------

  defp run_once(now), do: WeeklyReport.run_once(now: now, time_zone_database: TimeZones)

  defp send_preview(now) do
    WeeklyReport.send_preview("core", "slack:#{@workspace}:#{@channel}",
      now: now,
      time_zone_database: TimeZones
    )
  end

  defp deliver(agent) do
    {:ok, adapters} =
      Adapters.new(%{
        "slack" => %{binding: agent, message_publisher: Publisher, reaction_publisher: Publisher}
      })

    Dispatcher.run_once(
      adapters: adapters,
      kind: :report,
      max_attempts: 3,
      worker_ref: "delivery:weekly-report-test"
    )
  end

  defp reports, do: Repo.all(from(report in Report, order_by: report.week))

  defp connect!(schedule) do
    {:ok, settings} = Settings.initialize(@actor)

    {:ok, settings} =
      Settings.put_repository(%{ref: "ryker"}, settings.installation.revision, @actor)

    {:ok, settings} =
      Settings.save_slack(
        %{
          enabled: true,
          workspace_ref: @workspace,
          bot_ref: "A0123456789",
          bot_user_ref: "U0123456789",
          operators: ["U1111111111"]
        },
        settings.installation.revision,
        @actor
      )

    settings = WeeklyReports.environment!(settings, "core")
    WeeklyReports.joined!(@workspace, @channel)
    {:ok, settings} = Settings.save_report(schedule, settings.installation.revision, @actor)
    WeeklyReports.save_destination!(settings, "core", @channel, true)
  end

  # The release refuses any zone but UTC when the report is saved; these
  # tests hand the schedule a database that knows others.
  defp zone!(zone), do: Repo.update_all(Settings.Report, set: [timezone: zone])

  defp last_saved!(at) do
    Repo.update_all(Settings.Report, set: [saved_at: at])
    Repo.update_all(Settings.Environment, set: [weekly_report_saved_at: at])
  end
end
