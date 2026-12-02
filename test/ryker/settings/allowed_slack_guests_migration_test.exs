defmodule Ryker.Settings.AllowedSlackGuestsMigrationTest do
  use Ryker.MigrationCase
  alias Ecto.Adapters.SQL
  alias Ryker.Settings

  @version 20_261_202_181_030

  test "existing installations start with no guest grants and retain their operators" do
    {:ok, settings} = Settings.initialize("control-plane:local")

    {:ok, _saved} =
      Settings.save_slack(
        %{workspace_ref: "T123", operators: ["U123"]},
        settings.installation.revision,
        "control-plane:local"
      )

    assert migrate_down(@version) == :ok

    assert %{rows: [["T123", ["U123"]]]} =
             SQL.query!(Repo, "SELECT workspace_ref, operators FROM slack_settings")

    assert migrate_up(@version) == :ok

    assert %{rows: [["T123", ["U123"], []]]} =
             SQL.query!(
               Repo,
               "SELECT workspace_ref, operators, allowed_guests FROM slack_settings"
             )
  end
end
