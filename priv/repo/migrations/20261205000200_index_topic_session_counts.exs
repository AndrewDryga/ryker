defmodule Ryker.Repo.Migrations.IndexTopicSessionCounts do
  use Ecto.Migration
  @disable_ddl_transaction true
  @disable_migration_lock true

  def change do
    create(
      index(:episode_work_knowledge_exposures, [:knowledge_id, :session_id], concurrently: true)
    )
  end
end
