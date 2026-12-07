defmodule Ryker.Repo.Migrations.ReviewCompletedCases do
  use Ecto.Migration

  def up do
    alter table(:episode_kernel_episodes) do
      add(:case_reviewed, :boolean, default: false, null: false)
    end

    alter table(:episode_case_records) do
      add(:cause_reviewed, :boolean, default: false, null: false)
      add(:current, :boolean, default: true, null: false)
    end

    # Preserve old records. Still-retained work is reviewed from its original
    # evidence in batches. After transcript expiry its old first-explained cause
    # cannot be verified, and incomplete lineage cannot be shared safely.
    execute("""
    UPDATE episode_case_records c SET current = false
    WHERE c.status = 'active' AND (
      cardinality(c.source_refs) NOT BETWEEN 1 AND 63 OR
      c.conversation_refs IS DISTINCT FROM ARRAY[c.conversation_ref]::text[] OR
      EXISTS (SELECT 1 FROM episode_kernel_episodes e
              WHERE e.id = c.episode_id AND e.history_pruned_at IS NULL))
    """)

    execute("""
    UPDATE episode_case_records SET search_text =
      left(concat_ws(' ', problem, outcome, array_to_string(attempted_actions, ' ')), 4096)
    WHERE status = 'active' AND current
    """)

    create(
      index(:episode_kernel_episodes, [:id],
        name: :episode_pending_case_review,
        where: "state = 'complete' AND history_pruned_at IS NULL AND NOT case_reviewed"
      )
    )
  end

  def down do
    drop(index(:episode_kernel_episodes, [:id], name: :episode_pending_case_review))

    alter table(:episode_case_records) do
      remove(:cause_reviewed)
      remove(:current)
    end

    alter(table(:episode_kernel_episodes), do: remove(:case_reviewed))
  end
end
