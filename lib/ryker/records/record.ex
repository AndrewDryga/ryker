defmodule Ryker.Records.Record do
  @moduledoc """
  One inert, typed record created by an active episode turn.

  A record can be cited by the model's small final result, but it grants no
  external authority by itself. Platform cards and confirmations remain
  host-owned transitions over this exact durable payload.
  """
  use Ryker, :schema

  schema "episode_state_records" do
    belongs_to(:episode, Ryker.Episodes.Episode)
    belongs_to(:turn, Ryker.Work.Turn)
    field(:ref, :string)
    field(:sequence, :integer, read_after_writes: true)
    field(:operation_id, :string)
    field(:kind, :string)
    field(:status, Ecto.Enum, values: [:open, :confirmed, :answered, :dismissed, :superseded])
    field(:resolution_finding_id, :binary_id)
    field(:related_finding_id, :binary_id)
    field(:diagnosis_confirmed_by, :string)
    field(:diagnosis_reviewed_at, :utc_datetime_usec)
    field(:directly_observed, :boolean, default: false)
    field(:finding_resolved_by, :string)
    field(:finding_filed_by, :string)
    field(:finding_linked_by, :string)
    field(:finding_timeline_at, :utc_datetime_usec)
    field(:wait_error, :string)
    field(:subject_ref, :string)
    field(:payload, Ryker.CanonicalJSON.Type)
    field(:payload_fingerprint, :string)
    field(:continuation, Ryker.CanonicalJSON.Type)
    field(:confirmed_episode_id, :binary_id)
    field(:confirmation_ref, :string)
    field(:confirmed_by_actor_ref, :string)
    field(:confirmed_at, :utc_datetime_usec)

    timestamps()
  end

  @type t :: %__MODULE__{
          id: Ecto.UUID.t() | nil,
          episode_id: Ecto.UUID.t() | nil,
          turn_id: Ecto.UUID.t() | nil,
          ref: String.t() | nil,
          sequence: pos_integer() | nil,
          operation_id: String.t() | nil,
          kind: String.t() | nil,
          status: :open | :confirmed | :answered | :dismissed | :superseded | nil,
          resolution_finding_id: Ecto.UUID.t() | nil,
          related_finding_id: Ecto.UUID.t() | nil,
          diagnosis_confirmed_by: String.t() | nil,
          diagnosis_reviewed_at: DateTime.t() | nil,
          finding_resolved_by: String.t() | nil,
          finding_filed_by: String.t() | nil,
          finding_linked_by: String.t() | nil,
          finding_timeline_at: DateTime.t() | nil,
          wait_error: String.t() | nil,
          subject_ref: String.t() | nil,
          payload: map() | nil,
          payload_fingerprint: String.t() | nil,
          continuation: map() | nil,
          confirmed_episode_id: Ecto.UUID.t() | nil,
          confirmation_ref: String.t() | nil,
          confirmed_by_actor_ref: String.t() | nil,
          confirmed_at: DateTime.t() | nil
        }

  @doc "The source excerpt and its verification digest stay private when evidence is displayed."
  @spec public_payload(String.t(), term()) :: term()
  def public_payload("evidence", %{} = payload),
    do: Map.drop(payload, ~w(source_excerpt source_excerpt_digest))

  def public_payload(_kind, payload), do: payload

  @doc "The record as the model and Slack's cards read it: its kind, payload, ref and status."
  @spec document(t()) :: map()
  def document(%__MODULE__{} = record) do
    %{
      "kind" => record.kind,
      "payload" => public_payload(record.kind, record.payload),
      "ref" => record.ref,
      "status" => Atom.to_string(record.status)
    }
  end
end
