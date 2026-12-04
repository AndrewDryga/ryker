defmodule Ryker.Fixtures.WeeklyReports do
  @moduledoc false
  import ExUnit.Assertions
  alias Ryker.Repo
  alias Ryker.Settings
  alias Ryker.Slack.ChannelMembership

  @actor "control-plane:local"

  def profile(environment_ref) do
    %{
      policy: "answers",
      policy_digest: String.duplicate("a", 64),
      repository_ref: nil,
      environment_ref: environment_ref,
      parallel_goal_limit: 3
    }
  end

  def environment!(snapshot, ref) do
    assert {:ok, saved} =
             Settings.put_environment(
               %{ref: ref, display_name: String.capitalize(ref)},
               snapshot.installation.revision,
               @actor
             )

    saved
  end

  def joined!(workspace, channel) do
    Repo.insert!(%ChannelMembership{
      workspace_ref: workspace,
      channel_ref: channel,
      status: :joined,
      generation: 1,
      joined_at: Repo.now!(),
      private: false,
      external_shared: false
    })
  end

  def save_destination!(snapshot, ref, channel, enabled) do
    assert {:ok, saved} =
             Settings.save_environment_report(
               ref,
               %{weekly_report_enabled: enabled, weekly_report_channel_ref: channel},
               snapshot.installation.revision,
               @actor
             )

    saved
  end
end
