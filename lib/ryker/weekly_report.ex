defmodule Ryker.WeeklyReport do
  @moduledoc """
  Each Work environment can send a weekly Slack report. Reports share one
  installation schedule and each environment opts into its own destination.

  **What it says.** The PRs Ryker opened that week and the ones already
  merged, every PR still waiting for review, how many messages it handled,
  how long a typical reply took and how many were quick answers, the
  questions it is waiting on people to answer, anything stuck, and a closing
  line on how people took its answers, what it learned and what the week's
  work cost (an estimate at API prices when the provider reported no price)
  (`Ryker.WeeklyReport.Digest`). It names no Slack request it merely
  answered and gives no completion rate.

  **How it is made.** The ordinary report reads saved facts only. At its scheduled
  time, one source-free model review may suggest up to three operational
  improvements from already-delivered public answers in this workspace. This
  uses the learning models with provider-only network access, never changes
  infrastructure, and never replaces Ryker's self-improvement Flywheel. The
  ordinary report waits at most five minutes; an unavailable review is omitted.
  A queued report's contents never change except explicit deletion
  or retention redaction of its source evidence.

  **Its week.** A report covers the seven days before it is sent: from the
  same day and local time a week earlier up to the send time
  (`Ryker.WeeklyReport.Schedule`), so each week's report starts where the
  last one ended. A preview covers the seven days before now.

  **When it is sent.** At most once per calendar week (Monday to Sunday in
  the report's zone), and never for a send time that passed before the
  settings were last saved: turning it on does not post at once, it posts at
  the next send time. A send Ryker was down for is posted when it is back, if
  it is still the latest one; a longer outage posts one report, not one for
  every week missed. The week's row (`Ryker.WeeklyReport.Report`) is written
  when the report falls due, so a restart never posts a week twice, and it is
  the post's delivery custody (`Ryker.WeeklyReport.Custody`): retries, and a
  refusal on Failures, like every other post.

  **A preview.** Settings › Weekly report shows what a report sent now would
  say (`preview/1`), and can send it to the chosen channel now
  (`send_preview/1`), titled as a preview. A preview goes through the same
  custody as the week's report and is not the week's report: the scheduled
  one still posts.
  """
  alias Ryker.Config
  alias Ryker.ConversationRef
  alias Ryker.Repo
  alias Ryker.Settings
  alias Ryker.Slack
  alias Ryker.UTCDateTime
  alias Ryker.WeeklyReport.{Custody, Digest, Facts, ReviewCustody, ReviewEvidence, Schedule}

  @week_seconds 7 * 86_400

  @doc "Internal — fences report copying and publication against evidence revocation."
  defdelegate with_evidence(callback), to: ReviewCustody

  @doc """
  The report for `week` (`from`, `to` and its `timezone`), read at `:now`.
  Options: `:now`, `:base_url` for the links (the console's address by
  default), `:time_zone_database` and `:preview`, which titles it as one.
  """
  @spec compose(map(), keyword()) :: Digest.t()
  def compose(week, options \\ []) do
    now = Keyword.get_lazy(options, :now, &DateTime.utc_now/0)

    base_url = Keyword.get_lazy(options, :base_url, &base_url/0)
    preview = Keyword.get(options, :preview, false)

    week =
      week
      |> Map.put_new_lazy(:workspace_ref, &current_slack_workspace/0)
      |> Map.put_new_lazy(:environment_name, fn -> environment_name(week.environment_ref) end)

    review = Keyword.get_lazy(options, :review, fn -> saved_review(week) end)

    week
    |> Facts.read(now)
    |> Map.put(:operational_review, review)
    |> Digest.render(base_url, database(options), preview)
  end

  @doc """
  What a report sent now would say: the seven days before now, in the saved
  report's time zone. Nothing is posted or recorded.
  """
  @spec preview(String.t(), keyword()) :: Digest.t() | nil
  def preview(environment_ref, options \\ []) do
    # Messages are stamped by the database's clock, so the week ends by it too: a
    # host clock behind the database's left out a message answered a moment earlier.
    now = Keyword.get_lazy(options, :now, &Repo.now!/0)

    zone =
      case Repo.fetch(Settings.Report.Query.select_timezone()) do
        {:ok, zone} when is_binary(zone) -> zone
        {:error, :not_found} -> "Etc/UTC"
      end

    if Repo.exists?(Settings.Environment.Query.by_ref(environment_ref)) do
      week = last_seven_days(now, zone, environment_ref)
      options = Keyword.merge(options, now: now, review: nil)
      compose(week, options)
    end
  end

  @doc """
  Sends a preview to the chosen channel now: the seven days before now,
  titled as a preview, queued for delivery like the week's report and never
  counted as it. The report need not be on; it needs a channel and Slack
  connected, and says `{:error, :no_channel}` otherwise.
  """
  @spec send_preview(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def send_preview(environment_ref, expected_destination, options \\ []) do
    now = Keyword.get_lazy(options, :now, &Repo.now!/0)
    database = database(options)

    with {:ok, configured} <- destination(environment_ref),
         :ok <- expected_test_destination(configured, expected_destination),
         zone = configured.schedule.timezone,
         {:ok, local} <- DateTime.shift_zone(now, zone, database) do
      week = last_seven_days(now, zone, environment_ref)
      options = Keyword.merge(options, now: now, time_zone_database: database, preview: true)
      # A preview does not run a review or copy a saved review into an untracked post.
      with_evidence(fn -> freeze_preview(week, configured, local, options) end)
    end
  end

  defp freeze_preview(week, configured, local, options) do
    digest = compose(week, Keyword.put(options, :review, nil))
    Settings.lock_weekly_report_configuration()

    with {:ok, current} <- destination(configured.environment_ref),
         :ok <- expected_test_destination(current, configured.conversation_ref) do
      Custody.enqueue(%{
        conversation_ref: configured.conversation_ref,
        due_at: week.to,
        environment_ref: configured.environment_ref,
        message: digest.text,
        named_source_conversation_refs: digest.named_source_conversation_refs,
        period_start: week.from,
        preview: true,
        timezone: week.timezone,
        week: local |> DateTime.to_date() |> Date.beginning_of_week()
      })
    end
  end

  defp expected_test_destination(%{conversation_ref: ref}, ref), do: :ok

  defp expected_test_destination(_configuration, _expected),
    do: {:error, :report_destination_changed}

  defp last_seven_days(now, zone, environment_ref) do
    %{
      from: DateTime.add(now, -@week_seconds, :second),
      to: now,
      timezone: zone,
      environment_ref: environment_ref
    }
  end

  @doc "Queues each due Work environment report independently and returns the next wake time."
  def run_once(options \\ []) do
    now = Keyword.get_lazy(options, :now, &DateTime.utc_now/0)
    database = database(options)

    with {:ok, report} <- Repo.fetch(Settings.Report.Query.all()),
         {:ok, %Settings.Slack{enabled: true} = slack} <- Repo.fetch(Settings.Slack.Query.all()) do
      Settings.Environment.Query.for_weekly_reports()
      |> Repo.all()
      |> Enum.flat_map(&due_environment(&1, report, slack, now, database, options))
      |> summarize()
    else
      _unavailable -> {:ok, :off}
    end
  end

  defp due_environment(environment, report, slack, now, database, options) do
    case destination(environment, report, slack) do
      {:ok, configured} -> [due(configured, now, database, options)]
      {:error, :no_channel} -> []
    end
  end

  defp summarize([]), do: {:ok, :off}

  defp summarize(outcomes) do
    with nil <- Enum.find(outcomes, &match?({:error, _}, &1)) do
      {reports, wakes} =
        Enum.reduce(outcomes, {[], []}, fn
          {:ok, {:waiting, wake}}, {reports, wakes} -> {reports, [wake | wakes]}
          {:ok, {:queued, report, wake}}, {reports, wakes} -> {[report | reports], [wake | wakes]}
        end)

      case reports do
        [] -> {:ok, {:waiting, UTCDateTime.earliest(wakes)}}
        reports -> {:ok, {:queued, Enum.reverse(reports), UTCDateTime.earliest(wakes)}}
      end
    end
  end

  @doc "Internal — the due review interval for ReviewWorker, or :off outside its preparation window."
  def review_period(environment_ref, options \\ []) do
    now = Keyword.get_lazy(options, :now, &Repo.now!/0)
    database = database(options)

    with {:ok, configured} <- configured(environment_ref),
         {:ok, latest} <- Schedule.latest(configured.schedule, now, database),
         false <- Custody.recorded?(environment_ref, latest.week),
         true <- after_last_save?(latest.at, configured.saved_at),
         {:ok, previous} <- Schedule.previous(latest, configured.schedule, database),
         deadline = DateTime.add(latest.at, 300),
         true <- DateTime.before?(now, deadline) do
      {:ok,
       %{
         week: report_week(previous, latest, configured),
         conversation_ref: configured.conversation_ref,
         saved_at: configured.saved_at,
         deadline_at: deadline
       }}
    else
      _not_due -> :off
    end
  end

  @doc "Whether the saved report configuration still authorizes this review."
  def review_current?(review) do
    case configured(review.environment_ref) do
      {:ok, configured} ->
        configured.conversation_ref == review.conversation_ref and
          configured.saved_at == review.settings_saved_at

      :off ->
        false
    end
  end

  defp saved_review(week) do
    with {:ok, configured} <- destination(week.environment_ref),
         {:ok, review} <- ReviewCustody.fetch_for_report(week, configured.conversation_ref) do
      public_review(review)
    else
      _none -> nil
    end
  end

  defp public_review(%{status: :applied, pruned_at: nil, forgotten_at: nil} = review) do
    if ReviewEvidence.publishable?(review.manifest, review.conversation_ref),
      do: %{
        id: review.id,
        status: :available,
        recommendations: review.recommendations,
        manifest: review.manifest
      },
      else: %{id: review.id, status: :unavailable}
  end

  defp public_review(review), do: %{id: review.id, status: :unavailable}

  @doc false
  defdelegate revoke_transport_in_transaction(ids), to: ReviewCustody

  @doc false
  defdelegate submission_allowed?(session_id), to: ReviewCustody

  @doc "Internal — removes operational-review copies when RoutingExamples forgets source messages."
  defdelegate forget_in_transaction(identities, keys), to: ReviewCustody

  @doc "Internal — removes operational-review copies when a source channel is revoked."
  defdelegate forget_conversation_in_transaction(conversation), to: ReviewCustody

  defp configured(environment_ref) do
    case destination(environment_ref) do
      {:ok, %{enabled: true} = configured} -> {:ok, configured}
      _off -> :off
    end
  end

  defp destination(environment_ref) when is_binary(environment_ref) do
    with {:ok, environment} <- Repo.fetch(Settings.Environment.Query.by_ref(environment_ref)),
         {:ok, report} <- Repo.fetch(Settings.Report.Query.all()),
         {:ok, slack} <- Repo.fetch(Settings.Slack.Query.all()) do
      destination(environment, report, slack)
    else
      _unavailable -> {:error, :no_channel}
    end
  end

  defp destination(_unscoped), do: {:error, :no_channel}

  defp destination(
         %Settings.Environment{
           weekly_report_workspace_ref: workspace,
           weekly_report_channel_ref: channel
         } = environment,
         report,
         %Settings.Slack{enabled: true, workspace_ref: workspace}
       )
       when is_binary(workspace) and is_binary(channel) do
    if joined?(workspace, channel) do
      {:ok,
       %{
         conversation_ref: ConversationRef.slack(workspace, channel),
         enabled: environment.weekly_report_enabled,
         environment_ref: environment.ref,
         environment_name: environment.display_name,
         workspace_ref: workspace,
         saved_at: later_report_save(report.saved_at, environment.weekly_report_saved_at),
         schedule: %{
           weekday: report.weekday,
           local_time: report.local_time,
           timezone: report.timezone
         }
       }}
    else
      {:error, :no_channel}
    end
  end

  defp destination(_environment, _report, _slack), do: {:error, :no_channel}

  defp joined?(workspace, channel) do
    workspace
    |> Slack.ChannelMembership.Query.by_channel(channel)
    |> Slack.ChannelMembership.Query.joined_internal()
    |> Repo.exists?()
  end

  defp later_report_save(nil, configured), do: configured
  defp later_report_save(schedule, nil), do: schedule

  defp later_report_save(schedule, configured) do
    if DateTime.after?(schedule, configured), do: schedule, else: configured
  end

  defp report_week(previous, latest, configured) do
    %{
      from: previous.at,
      to: latest.at,
      timezone: configured.schedule.timezone,
      environment_ref: configured.environment_ref,
      environment_name: configured.environment_name,
      workspace_ref: configured.workspace_ref
    }
  end

  defp due(%{schedule: schedule} = configured, now, database, options) do
    with {:ok, latest} <- Schedule.latest(schedule, now, database),
         {:ok, next} <- Schedule.next(schedule, now, database) do
      recorded = Custody.recorded?(configured.environment_ref, latest.week)

      if recorded or not after_last_save?(latest.at, configured.saved_at) do
        {:ok, {:waiting, next.at}}
      else
        queue(latest, configured, now, database, options, next)
      end
    end
  end

  defp queue(latest, configured, now, database, options, next) do
    with {:ok, previous} <- Schedule.previous(latest, configured.schedule, database) do
      week = report_week(previous, latest, configured)

      deadline = DateTime.add(latest.at, 300)

      period = %{
        week: week,
        conversation_ref: configured.conversation_ref,
        saved_at: configured.saved_at,
        deadline_at: deadline
      }

      review = scheduled_review(period, now, Keyword.get(options, :review_settings))

      deadline = DateTime.add(latest.at, 300)
      waiting? = not is_nil(review) and is_nil(review.remote_stopped_at)

      if waiting? and DateTime.before?(now, deadline) do
        {:ok, {:waiting, deadline}}
      else
        queue_report(week, latest, configured, now, database, options, next, review)
      end
    end
  end

  defp scheduled_review(period, now, settings) do
    result =
      if is_map(settings) and DateTime.before?(now, period.deadline_at),
        do: ReviewCustody.prepare(period, settings),
        else: ReviewCustody.fetch_for_report(period.week, period.conversation_ref)

    case result do
      {:ok, review} -> review
      {:error, _unavailable} -> nil
    end
  end

  defp queue_report(week, latest, configured, now, database, options, next, review) do
    with_evidence(fn ->
      review = if review, do: ReviewCustody.current_for_copy(review.id)
      queue_frozen_report(week, latest, configured, now, database, options, next, review)
    end)
  end

  defp queue_frozen_report(week, latest, configured, now, database, options, next, review) do
    summary = review_summary(review, options)

    options = Keyword.merge(options, now: now, time_zone_database: database, review: summary)
    digest = compose(week, options)

    report = %{
      conversation_ref: configured.conversation_ref,
      due_at: latest.at,
      environment_ref: configured.environment_ref,
      message: digest.text,
      named_source_conversation_refs: digest.named_source_conversation_refs,
      period_start: week.from,
      timezone: configured.schedule.timezone,
      week: latest.week,
      review_id: if(is_map(summary) and summary.status == :available, do: summary[:id])
    }

    Settings.lock_weekly_report_configuration()

    persisted =
      if configured(configured.environment_ref) == {:ok, configured},
        do: Custody.enqueue(report),
        else: {:error, :weekly_report_settings_changed}

    case persisted do
      {:ok, :already_queued} -> {:ok, {:waiting, next.at}}
      {:ok, report} -> {:ok, {:queued, report, next.at}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp review_summary(nil, options) do
    if Keyword.has_key?(options, :review_settings), do: %{status: :unavailable}
  end

  defp review_summary(review, _options), do: public_review(review)

  # A send time that passed before the report settings were last saved
  # belongs to a schedule nobody had chosen yet: turning the report on, or
  # moving its day, never posts at once.
  defp after_last_save?(_at, nil), do: true
  defp after_last_save?(at, saved_at), do: DateTime.after?(at, saved_at)

  defp current_slack_workspace do
    case Repo.fetch(Settings.Slack.Query.all()) do
      {:ok, %Settings.Slack{enabled: true, workspace_ref: workspace}} -> workspace
      _unavailable -> nil
    end
  end

  defp environment_name(environment_ref) do
    case Repo.fetch(Settings.Environment.Query.by_ref(environment_ref)) do
      {:ok, environment} -> environment.display_name
      {:error, :not_found} -> environment_ref
    end
  end

  # The console's address the report's links start with.
  defp base_url, do: Config.get_env(:control_public_url, "http://127.0.0.1:4321")

  defp database(options),
    do: Keyword.get_lazy(options, :time_zone_database, &Calendar.get_time_zone_database/0)
end
