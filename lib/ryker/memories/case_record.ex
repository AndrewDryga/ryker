defmodule Ryker.Memories.CaseRecord do
  @moduledoc """
  One compact record of work that finished, kept without routine age expiry.

  A case is derived from the episode's own retained evidence and holds no raw
  payload: the problem, the occurrence identities it was reported under, the
  cause when it was actually established, what was attempted, how it ended,
  and the links back to the sources. It outlives the transcript it came from,
  so a matching incident a year later starts new work with the old fix in hand.
  """
  use Ryker, :schema

  schema "episode_case_records" do
    field(:case_ref, :string)
    field(:episode_id, :binary_id)
    field(:episode_key, :string)
    field(:execution_mode, Ecto.Enum, values: [:live, :shadow])
    field(:transport, :string)
    field(:conversation_ref, :string)
    field(:workspace_ref, :string)
    field(:repository_ref, :string)
    field(:environment_ref, :string)
    field(:environment_known, :boolean, default: true)
    field(:problem, :string)
    field(:occurrence_refs, {:array, :string}, default: [])
    field(:cause_reviewed, :boolean, default: true)
    field(:current, :boolean, default: true)
    field(:cause, :string)
    field(:attempted_actions, {:array, :string}, default: [])
    field(:outcome, :string)
    field(:links, {:array, :string}, default: [])
    field(:anchor_keys, {:array, :string}, default: [])
    field(:search_text, :string)
    field(:source_refs, {:array, :string}, default: [])
    field(:conversation_refs, {:array, :string}, default: [])
    field(:status, Ecto.Enum, values: [:active, :deleted], default: :active)
    field(:closed_at, :utc_datetime_usec)
    field(:content_fingerprint, :string)
    timestamps()
  end

  @type t :: %__MODULE__{}

  @doc "The cause, only after the evidence-based case review has checked it."
  def reviewed_cause(%__MODULE__{cause_reviewed: true, cause: cause}), do: cause
  def reviewed_cause(%__MODULE__{}), do: nil

  @doc "Whether content from this case must be withheld from storage, recall and display."
  def contains_credentials?(attributes) do
    attributes
    |> Map.take([
      :problem,
      :cause,
      :outcome,
      :attempted_actions,
      :search_text,
      :links,
      :anchor_keys,
      :occurrence_refs,
      :source_refs,
      :conversation_refs,
      :episode_key,
      :conversation_ref,
      :repository_ref,
      :environment_ref
    ])
    |> Ryker.InspectionRedactor.contains_credentials?()
  end
end
