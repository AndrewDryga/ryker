defmodule Ryker.Repo.Migrations.IndexCurrentEvidenceCorrections do
  use Ecto.Migration

  def change do
    create(
      index(:episode_state_records, [:episode_id],
        name: :episode_evidence_corrections,
        where:
          "kind = 'evidence' AND status IN ('open', 'confirmed') AND payload::jsonb -> 'supersedes' <> '[]'::jsonb"
      )
    )
  end
end
