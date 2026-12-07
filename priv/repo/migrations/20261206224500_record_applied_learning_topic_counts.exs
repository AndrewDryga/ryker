defmodule Ryker.Repo.Migrations.RecordAppliedLearningTopicCounts do
  use Ecto.Migration

  def change do
    alter table(:conversation_learning_runs) do
      add(:applied_topic_count, :integer)
    end
  end
end
