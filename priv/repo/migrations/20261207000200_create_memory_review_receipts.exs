defmodule Ryker.Repo.Migrations.CreateMemoryReviewReceipts do
  use Ecto.Migration

  def change do
    create table(:memory_review_receipts, primary_key: false) do
      add(:digest, :text, primary_key: true)
      add(:action, :text, null: false)

      add(
        :finding_id,
        references(:episode_state_records, type: :binary_id, on_delete: :delete_all)
      )

      add(
        :topic_id,
        references(:conversation_knowledge, type: :binary_id, on_delete: :delete_all)
      )

      add(:target_id, :binary_id)
      add(:actor_ref, :text, null: false)
      add(:after_digest, :text, null: false)
      add(:undo_digest, :text)
      add(:undone_by, :text)
      timestamps(type: :utc_datetime_usec)
    end

    create(index(:memory_review_receipts, [:finding_id]))
    create(index(:memory_review_receipts, [:topic_id]))

    create(
      constraint(:memory_review_receipts, :memory_review_inverse_receipt,
        check: "(undone_by IS NULL) = (undo_digest IS NULL)"
      )
    )

    create(
      constraint(:memory_review_receipts, :memory_review_typed_source,
        check: """
        (action = 'topic_to_history' AND topic_id IS NOT NULL AND finding_id IS NULL AND target_id IS NULL)
        OR (action = 'finding_to_timeline' AND finding_id IS NOT NULL AND topic_id IS NULL AND target_id IS NULL)
        OR (action = 'review_occurrence' AND finding_id IS NOT NULL AND topic_id IS NULL AND target_id IS NOT NULL AND target_id <> finding_id)
        """
      )
    )
  end
end
