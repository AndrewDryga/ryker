defmodule Ryker.Repo.Migrations.ConfirmReportedDiagnoses do
  use Ecto.Migration

  def change do
    alter table(:finding_reviews) do
      add(:source_revision, :text)
    end

    create(
      constraint(:finding_reviews, :diagnosis_requires_revision,
        check:
          "action NOT IN ('confirm_diagnosis', 'withdraw_diagnosis') OR (source_revision IS NOT NULL AND source_revision ~ '^[0-9a-f]{64}$')"
      )
    )

    alter table(:episode_state_records) do
      add(:diagnosis_confirmed_by, :text)
      add(:diagnosis_reviewed_at, :utc_datetime_usec)
    end

    create(
      unique_index(:episode_state_records, [:episode_id],
        name: :episode_one_confirmed_diagnosis,
        where: "diagnosis_confirmed_by IS NOT NULL"
      )
    )

    create(
      constraint(:episode_state_records, :diagnosis_review_requires_finding,
        check: """
        (diagnosis_reviewed_at IS NULL AND diagnosis_confirmed_by IS NULL)
        OR (diagnosis_reviewed_at IS NOT NULL AND kind = 'finding' AND
            (payload::jsonb->>'status') IS NOT DISTINCT FROM 'explained')
        """
      )
    )
  end
end
