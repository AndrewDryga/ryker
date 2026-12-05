defmodule Ryker.Knowledge.ConversationKnowledge do
  @moduledoc false
  use Ryker, :schema

  schema "conversation_knowledge" do
    field(:scope_key, :string)
    field(:topic_key, :string)
    field(:anchor_keys, {:array, :string}, default: [])
    field(:transport, :string)
    field(:workspace_ref, :string)
    field(:conversation_ref, :string)
    field(:repository_ref, :string)
    field(:environment_ref, :string)
    field(:environment_known, :boolean, default: true)
    field(:visibility, Ecto.Enum, values: [:public, :private, :direct, :conversation])
    field(:state, Ryker.CanonicalJSON.Type)
    field(:history_only, :boolean, default: false)
    field(:version, :integer)
    field(:source_generation, :integer)
    field(:source_dependencies, Ryker.CanonicalJSON.Type)
    field(:source_input_id, :binary_id)
    field(:source_episode_id, :binary_id)
    field(:latest_source_at, :utc_datetime_usec)
    field(:forgotten_at, :utc_datetime_usec)
    timestamps()
  end
end
