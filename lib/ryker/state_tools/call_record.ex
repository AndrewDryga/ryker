defmodule Ryker.StateTools.CallRecord do
  @moduledoc false
  use Ryker, :schema

  schema "episode_work_state_tool_calls" do
    belongs_to(:turn, Ryker.Work.Turn)
    field(:tool, :string)
    field(:status, :string)
    field(:arguments, Ryker.CanonicalJSON.Type)
    field(:error, Ryker.CanonicalJSON.Type)
    field(:github_review, :map)
    field(:diagnostic_sources, :map)
    field(:emisar_run, Ryker.CanonicalJSON.Type)
    field(:answered_at, :utc_datetime_usec)
    field(:called_at, :utc_datetime_usec)
  end

  @type t :: %__MODULE__{
          id: Ecto.UUID.t() | nil,
          turn_id: Ecto.UUID.t() | nil,
          tool: String.t() | nil,
          status: String.t() | nil,
          arguments: term(),
          error: term(),
          github_review: map() | nil,
          emisar_run: map() | nil,
          answered_at: DateTime.t() | nil,
          called_at: DateTime.t() | nil
        }
end
