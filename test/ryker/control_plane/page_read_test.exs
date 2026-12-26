defmodule Ryker.ControlPlane.PageReadTest do
  @moduledoc """
  What every part of a console page asks for, read once a page read.
  """
  use Ryker.DataCase, async: false
  alias Ryker.ControlPlane.{ConsolePeople, PageRead, ProductReadiness}
  alias Ryker.ControlPlane.{RepositoryNames, SettingsView}
  alias Ryker.QueryWork
  alias Ryker.Settings

  @people ~w(tailscale:andrew@example.com tailscale:dev@example.com cloudflare:ops@tenant.example)

  # Each part of a page asked again: the shell, the page and its header each
  # read the settings view, about 40 queries; each list read every
  # repository's name; and a page named each person with a query a row
  # (2026-10-04 review).
  test "a page read reads what its parts share once" do
    {:ok, _snapshot} = Settings.initialize("control-plane:local")

    {names, statements} =
      QueryWork.statements(fn ->
        PageRead.run(fn ->
          for _part <- 1..3 do
            {:ok, _view} = SettingsView.fetch()
            RepositoryNames.all()
          end

          for login <- @people, do: ConsolePeople.person("control_plane:user:" <> login).name
        end)
      end)

    assert names == @people |> Enum.map(&(&1 |> String.split(":", parts: 2) |> List.last()))
    assert QueryWork.count(statements, "integration_credentials") == 1
    assert QueryWork.count(statements, "removed_repository_names") == 1
    assert QueryWork.count(statements, "control_plane_people") == 1
  end

  # The setup count, Chat availability and model choices each loaded all
  # fourteen settings tables independently on the same page.
  test "the shell and page share one settings snapshot until the next refresh" do
    {:ok, _snapshot} = Settings.initialize("control-plane:local")

    {_result, statements} =
      QueryWork.statements(fn ->
        for _refresh <- 1..2 do
          PageRead.run(fn ->
            {:ok, _view} = SettingsView.fetch()
            ProductReadiness.current()
          end)
        end
      end)

    assert QueryWork.count(statements, "report_settings") == 2
  end

  test "the trace and its model cards read frozen work submissions once per page" do
    {:ok, %{episode: episode}} = Ryker.Episodes.apply(Ryker.Fixtures.Episodes.admit_input())

    {_result, statements} =
      QueryWork.statements(fn ->
        PageRead.run(fn ->
          {:ok, _} = Ryker.ControlPlane.EpisodeProjection.fetch(episode.key)
          Ryker.ControlPlane.ModelRequests.timeline(episode.key, %{})
        end)
      end)

    # Each retained turn can carry a multi-megabyte briefing. The model cards
    # used to fetch the same rows a second time immediately after the trace.
    reads =
      Enum.filter(statements, fn statement ->
        statement.sql =~ ~s(FROM "episode_work_turns" AS e0 WHERE) and
          statement.sql =~ ~s(."submission") and
          statement.sql =~ "ORDER BY" and statement.sql =~ "LIMIT"
      end)

    assert length(reads) == 1
  end

  test "outside a page read every read is fresh" do
    {_names, statements} =
      QueryWork.statements(fn ->
        RepositoryNames.all()
        RepositoryNames.all()
      end)

    assert QueryWork.count(statements, "removed_repository_names") == 2
  end
end
