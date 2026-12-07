defmodule Ryker.Records.Record.Changeset do
  @moduledoc false
  use Ryker, :changeset
  alias Ryker.Crypto
  alias Ryker.Records.Record
  alias Ryker.Records.RecordPayload

  @fields [
    :continuation,
    :confirmed_at,
    :confirmed_by_actor_ref,
    :confirmed_episode_id,
    :confirmation_ref,
    :episode_id,
    :id,
    :kind,
    :operation_id,
    :payload,
    :payload_fingerprint,
    :ref,
    :status,
    :subject_ref,
    :turn_id
  ]

  @insert_required [
    :episode_id,
    :id,
    :kind,
    :operation_id,
    :payload,
    :payload_fingerprint,
    :ref,
    :status,
    :turn_id
  ]

  @spec insert(map(), DateTime.t()) :: Ecto.Changeset.t()
  def insert(attributes, %DateTime{} = now) do
    %Record{}
    |> cast(attributes, @fields)
    |> change(inserted_at: now, updated_at: now)
    |> validate_required(@insert_required)
    |> validate()
  end

  defp validate(changeset) do
    changeset
    |> validate_length(:ref, min: 1, max: 256, count: :codepoints)
    |> validate_length(:operation_id, min: 1, max: 80, count: :codepoints)
    |> validate_inclusion(:kind, RecordPayload.kinds())
    |> validate_length(:subject_ref, min: 1, max: 120, count: :codepoints)
    |> validate_format(:payload_fingerprint, Crypto.sha256_hex_pattern())
    |> unique_constraint(:ref)
    |> unique_constraint(:operation_id,
      name: :episode_state_records_turn_id_operation_id_index
    )
    |> unique_constraint(:subject_ref, name: :episode_state_record_goal_subject_index)
    |> foreign_key_constraint(:episode_id)
    |> foreign_key_constraint(:turn_id, name: :episode_state_record_turn_episode_fkey)
    |> check_constraint(:kind, name: :episode_state_record_identity_valid)
  end

  def review_diagnosis(record, actor, now) do
    change(record, diagnosis_confirmed_by: actor, diagnosis_reviewed_at: now, updated_at: now)
  end

  @spec confirm(Record.t(), map()) :: Ecto.Changeset.t()
  def confirm(%Record{} = record, attributes) do
    record
    |> cast(attributes, [
      :confirmed_at,
      :confirmed_by_actor_ref,
      :confirmed_episode_id,
      :confirmation_ref,
      :status
    ])
    |> validate_required([
      :confirmed_at,
      :confirmed_by_actor_ref,
      :confirmed_episode_id,
      :confirmation_ref,
      :status
    ])
    |> validate_inclusion(:status, [:confirmed])
    |> validate_length(:confirmation_ref, min: 1, max: 1_024, count: :codepoints)
    |> validate_length(:confirmed_by_actor_ref, min: 1, max: 1_024, count: :codepoints)
    |> foreign_key_constraint(:confirmed_episode_id)
    |> unique_constraint(:confirmed_episode_id)
    |> check_constraint(:status, name: :episode_state_record_confirmation_valid)
  end

  @spec confirm_resource(Record.t(), map()) :: Ecto.Changeset.t()
  def confirm_resource(%Record{} = record, attributes) do
    record
    |> cast(attributes, [:confirmed_at, :confirmed_by_actor_ref, :confirmation_ref, :status])
    |> validate_required([:confirmed_at, :confirmed_by_actor_ref, :confirmation_ref, :status])
    |> validate_inclusion(:status, [:confirmed])
    |> validate_length(:confirmation_ref, min: 1, max: 1_024, count: :codepoints)
    |> validate_length(:confirmed_by_actor_ref, min: 1, max: 1_024, count: :codepoints)
    |> check_constraint(:status, name: :episode_state_record_confirmation_valid)
  end

  def resolve_finding(record, target_id, actor_ref, now) do
    record
    |> answer(now)
    |> change(resolution_finding_id: target_id, finding_resolved_by: actor_ref)
    |> check_constraint(:resolution_finding_id, name: :finding_resolution_valid)
  end

  def link_finding(record, id, actor, now),
    do: change(record, related_finding_id: id, finding_linked_by: actor, updated_at: now)

  def restore_finding(record, now), do: change(record, finding_timeline_at: nil, updated_at: now)
  def unlink_finding(record, now), do: change(record, related_finding_id: nil, updated_at: now)

  def file_finding(record, actor, now),
    do: change(record, finding_timeline_at: now, finding_filed_by: actor, updated_at: now)

  @spec answer(Record.t(), DateTime.t()) :: Ecto.Changeset.t()
  def answer(%Record{} = record, %DateTime{} = now) do
    record
    |> change(status: :answered, updated_at: now)
    |> check_constraint(:status, name: :episode_state_record_identity_valid)
    |> check_constraint(:status, name: :episode_state_record_confirmation_valid)
  end

  @doc "Answers a wait that resumed, dropping the mark of an earlier failure to resume it."
  def answer_wait(%Record{wait_error: "resume_failed"} = record, now),
    do: record |> answer(now) |> put_change(:wait_error, nil)

  def answer_wait(%Record{} = record, now), do: answer(record, now)
end
