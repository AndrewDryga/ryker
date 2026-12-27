defmodule Ryker.GitHub.Event do
  @moduledoc "Durable receipt and disposition for one authenticated GitHub delivery."
  use Ryker, :schema

  schema "github_repository_events" do
    belongs_to(:episode, Ryker.Episodes.Episode)
    field(:timeline_notice, :map)
    field(:delivery_ref, :string)
    field(:binding_ref, :string)
    field(:repository_id, :integer)
    field(:event_name, :string)
    field(:action, :string)
    field(:event_ref, :string)
    field(:payload_digest, :string)
    field(:disposition, :string)
    field(:reason, :string)
    field(:denial_thread, :string)
    field(:denial_reserved_at, :utc_datetime_usec)
    field(:occurred_at, :utc_datetime_usec)
    field(:takeover_at, :utc_datetime_usec)
    field(:processed_at, :utc_datetime_usec)
    field(:duplicate_count, :integer, default: 0)
    field(:last_duplicate_at, :utc_datetime_usec)
    timestamps(updated_at: false)
  end
end
