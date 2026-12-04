defmodule Ryker.Settings.Report do
  @moduledoc """
  The shared day, time and time zone for weekly reports. Each Work
  environment has its own delivery settings.
  """
  use Ryker, :schema

  @primary_key {:id, :string, autogenerate: false}

  schema "report_settings" do
    field(:weekday, :integer, default: 1)
    field(:local_time, :time, default: ~T[09:00:00])
    field(:timezone, :string, default: "Etc/UTC")
    # The cadence never takes effect for a send time that has already passed.
    field(:saved_at, :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}
end
