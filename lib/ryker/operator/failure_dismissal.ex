defmodule Ryker.Operator.FailureDismissal do
  @moduledoc "One failure a person left as it is: its identity and how it failed then."
  use Ryker, :schema

  @primary_key false
  schema "failure_dismissals" do
    field(:kind, :string, primary_key: true)
    field(:ref, :string, primary_key: true)
    field(:failure_summary, :string)
    field(:work_stop, :string)
    field(:left_by, :string)
    field(:left_at, :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}
end
