defmodule Ryker.Learning.Batch do
  @moduledoc false
  use Ryker, :schema

  schema "conversation_learning_batches" do
    field(:scope_key, :string)
    field(:transport, :string)
    field(:conversation_ref, :string)
    field(:repository_ref, :string)
    field(:environment_ref, :string)
    field(:execution_mode, Ecto.Enum, values: [:live, :shadow])
    field(:policy, :string)
    field(:policy_digest, :string)
    field(:rebuild_target_id, :binary_id)
    field(:rebuild_target_version, :integer)
    field(:rebuild_target_generation, :integer)
    field(:rebuild_selection, Ryker.CanonicalJSON.Type)

    field(:status, Ecto.Enum,
      values: [:queued, :running, :applied, :no_change, :deferred, :superseded, :dropped]
    )

    field(:start_count, :integer, default: 0)
    field(:start_limit, :integer, default: 3)
    field(:budget_version, :integer, default: 0)
    field(:recovery, Ryker.CanonicalJSON.Type)
    field(:input_count, :integer)
    field(:lease_ref, Ecto.UUID)
    field(:lease_owner, :string)
    field(:lease_expires_at, :utc_datetime_usec)
    field(:heartbeat_at, :utc_datetime_usec)
    field(:next_attempt_at, :utc_datetime_usec)
    field(:error_code, :string)
    field(:completed_at, :utc_datetime_usec)
    timestamps()
  end

  @type t :: %__MODULE__{}
end
