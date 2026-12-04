defmodule Ryker.Settings.Report.Changeset do
  @moduledoc "Changes to the weekly report (`Ryker.Settings.Report`)."
  @behaviour Ryker.Settings.Section.Changeset
  use Ryker, :changeset
  alias Ryker.Settings.Report

  @fields ~w(weekday local_time timezone)a

  @impl true
  def fields, do: @fields

  @impl true
  def update(%Report{} = report, attributes, _snapshot) do
    report
    |> cast(attributes, @fields)
    |> validate_required(@fields)
    |> validate_inclusion(:weekday, 1..7)
    |> validate_timezone()
    |> stamp_saved()
  end

  defp stamp_saved(%{changes: changes} = changeset) when changes == %{}, do: changeset
  defp stamp_saved(changeset), do: put_change(changeset, :saved_at, DateTime.utc_now())

  defp validate_timezone(changeset) do
    validate_change(changeset, :timezone, fn :timezone, zone ->
      case DateTime.now(zone) do
        {:ok, _now} -> []
        {:error, _reason} -> [timezone: {"is not a known time zone", validation: :timezone}]
      end
    end)
  end
end
