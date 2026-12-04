defmodule Ryker.Settings.ReportTest do
  use Ryker.DataCase, async: false
  alias Ryker.Fixtures.{Answers, WeeklyReports}
  alias Ryker.Settings

  @actor "control-plane:local"
  @workspace "T123"
  @channel "C123"

  setup do
    {:ok, snapshot} = Settings.initialize(@actor)
    snapshot = WeeklyReports.environment!(snapshot, "core")
    %{snapshot: WeeklyReports.environment!(snapshot, "operations")}
  end

  test "the shared schedule exists and each environment starts off", %{snapshot: snapshot} do
    assert snapshot.report.weekday == 1
    assert snapshot.report.local_time == ~T[09:00:00]
    assert snapshot.report.timezone == "Etc/UTC"

    assert Enum.all?(snapshot.environments, fn environment ->
             not environment.weekly_report_enabled and
               is_nil(environment.weekly_report_channel_ref)
           end)
  end

  test "a report cannot be enabled without Slack and a joined channel", %{snapshot: snapshot} do
    assert save(snapshot, "core", %{weekly_report_enabled: true}) ==
             {:error, {:invalid_settings, [weekly_report_channel_ref: :required]}}

    destination = %{weekly_report_enabled: true, weekly_report_channel_ref: @channel}
    not_joined = {:error, {:invalid_settings, [weekly_report_channel_ref: :not_joined]}}
    assert save(snapshot, "core", destination) == not_joined

    snapshot = connect_slack!(snapshot)
    assert save(snapshot, "core", destination) == not_joined
  end

  test "a saved report only changes the selected environment", %{snapshot: snapshot} do
    snapshot = connect_slack!(snapshot)
    WeeklyReports.joined!(@workspace, @channel)

    saved = WeeklyReports.save_destination!(snapshot, "core", @channel, true)
    core = Settings.environment(saved, "core")
    operations = Settings.environment(saved, "operations")

    assert core.weekly_report_enabled
    assert core.weekly_report_workspace_ref == @workspace
    assert core.weekly_report_channel_ref == @channel
    assert core.weekly_report_saved_at
    refute operations.weekly_report_enabled
    assert operations.weekly_report_channel_ref == nil
    assert saved.report == snapshot.report

    assert {:ok, off} = save(saved, "core", %{weekly_report_enabled: false})
    refute Settings.environment(off, "core").weekly_report_enabled
    assert Settings.environment(off, "core").weekly_report_channel_ref == @channel
  end

  test "changing the schedule preserves off destinations", %{snapshot: snapshot} do
    assert {:ok, saved} =
             Settings.save_report(
               %{weekday: 5, local_time: ~T[16:30:00], timezone: "Etc/UTC"},
               snapshot.installation.revision,
               @actor
             )

    assert saved.report.weekday == 5
    assert saved.report.local_time == ~T[16:30:00]
    assert saved.environments == snapshot.environments
    assert saved.installation.revision == snapshot.installation.revision + 1
  end

  test "unknown days and time zones cannot become send times", %{snapshot: snapshot} do
    for {attributes, error} <- [
          {%{weekday: 0}, {:weekday, :inclusion}},
          {%{weekday: 8}, {:weekday, :inclusion}},
          {%{timezone: "Mars/Olympus"}, {:timezone, :timezone}},
          {%{timezone: "europe/berlin"}, {:timezone, :timezone}}
        ] do
      assert {:error, {:invalid_settings, errors}} =
               Settings.save_report(attributes, snapshot.installation.revision, @actor)

      assert error in errors
    end

    assert Settings.fetch!().report == snapshot.report
  end

  test "the schedule cannot be cleared and legacy destination writes are rejected", %{
    snapshot: snapshot
  } do
    revision = snapshot.installation.revision

    assert {:error, {:invalid_settings, errors}} =
             Settings.save_report(
               %{weekday: nil, local_time: nil, timezone: nil},
               revision,
               @actor
             )

    assert Enum.sort(errors) == [local_time: :required, timezone: :required, weekday: :required]

    assert Settings.save_report(%{"channel" => @channel}, revision, @actor) ==
             {:error, {:invalid_settings, [{"channel", :unknown}]}}
  end

  test "a deleted environment's ref cannot be reused while its work is retained",
       %{snapshot: snapshot} do
    Answers.slack_message!(
      workspace: @workspace,
      channel: @channel,
      text: "Read the service README.",
      ts: "1790200088.000100",
      work_profile: WeeklyReports.profile("core")
    )

    assert {:ok, removed} =
             Settings.delete_environment("core", snapshot.installation.revision, @actor)

    assert Settings.put_environment(
             %{ref: "core", display_name: "Different work"},
             removed.installation.revision,
             @actor
           ) == {:error, {:invalid_settings, [ref: :retained_history]}}
  end

  defp save(snapshot, ref, attributes),
    do: Settings.save_environment_report(ref, attributes, snapshot.installation.revision, @actor)

  defp connect_slack!(snapshot) do
    assert {:ok, saved} =
             Settings.save_slack(
               %{
                 enabled: true,
                 workspace_ref: @workspace,
                 bot_ref: "B123",
                 bot_user_ref: "U123",
                 operators: ["U456"]
               },
               snapshot.installation.revision,
               @actor
             )

    saved
  end
end
