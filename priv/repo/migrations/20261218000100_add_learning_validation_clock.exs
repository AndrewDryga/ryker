defmodule Ryker.Repo.Migrations.AddLearningValidationClock do
  use Ecto.Migration

  def change do
    alter table(:conversation_learning_runs) do
      add(:validation_started_at, :utc_datetime_usec)
      add(:start_refunded_at, :utc_datetime_usec)
    end
  end
end
