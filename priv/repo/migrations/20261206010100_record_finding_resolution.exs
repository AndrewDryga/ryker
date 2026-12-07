defmodule Ryker.Repo.Migrations.RecordFindingResolution do
  use Ecto.Migration

  def change do
    alter table(:episode_state_records) do
      add(
        :resolution_finding_id,
        references(:episode_state_records, type: :binary_id, on_delete: :nilify_all)
      )

      add(
        :related_finding_id,
        references(:episode_state_records, type: :binary_id, on_delete: :nilify_all)
      )

      add(:finding_resolved_by, :text)
      add(:finding_filed_by, :text)
      add(:finding_linked_by, :text)
      add(:finding_timeline_at, :utc_datetime_usec)
    end

    create table(:finding_reviews, primary_key: false) do
      add(:id, :binary_id, primary_key: true)

      add(
        :finding_id,
        references(:episode_state_records, type: :binary_id, on_delete: :delete_all),
        null: false
      )

      add(:target_id, :binary_id)
      add(:action, :text, null: false)
      add(:actor_ref, :text, null: false)
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create(index(:finding_reviews, [:finding_id]))

    create(
      index(:episode_state_records, [:resolution_finding_id],
        where: "resolution_finding_id IS NOT NULL"
      )
    )

    create(
      index(:episode_state_records, [:related_finding_id],
        where: "related_finding_id IS NOT NULL"
      )
    )

    create(
      constraint(:episode_state_records, :finding_relation_valid,
        check: "related_finding_id IS NULL OR (kind = 'finding' AND related_finding_id <> id)"
      )
    )

    create(
      constraint(:episode_state_records, :finding_resolution_valid,
        check:
          "resolution_finding_id IS NULL OR (kind = 'finding' AND status = 'answered' AND resolution_finding_id <> id AND finding_resolved_by IS NOT NULL)"
      )
    )
  end
end
