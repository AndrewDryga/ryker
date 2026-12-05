defmodule Ryker.Repo.Migrations.KeepReviewedTopicsInHistory do
  use Ecto.Migration

  def change do
    alter table(:conversation_knowledge) do
      add(:history_only, :boolean, null: false, default: false)
    end
  end
end
