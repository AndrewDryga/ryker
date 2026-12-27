defmodule Ryker.Repo.Migrations.RecordLearningRecovery do
  use Ecto.Migration

  def change do
    alter table(:conversation_learning_batches) do
      add(:recovery, :text)
    end
  end
end
