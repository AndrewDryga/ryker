defmodule Ryker.Repo.Migrations.BindDiagnosticObservations do
  use Ecto.Migration

  def up do
    alter table(:episode_work_state_tool_calls) do
      add(:diagnostic_sources, :map)
    end

    alter table(:episode_state_records) do
      add(:directly_observed, :boolean, default: false, null: false)
    end

    # The old case copied every citation into its checked actions, including unrelated
    # reports. Withhold it until the retained work is reviewed under current custody.
    execute("""
    UPDATE episode_kernel_episodes e SET case_reviewed = false
    WHERE e.state = 'complete' AND e.history_pruned_at IS NULL AND EXISTS
      (SELECT 1 FROM episode_case_records c WHERE c.episode_id = e.id AND c.status = 'active')
    """)

    execute("UPDATE episode_case_records SET current = false WHERE status = 'active' AND current")
  end

  def down do
    alter(table(:episode_state_records), do: remove(:directly_observed))
    alter(table(:episode_work_state_tool_calls), do: remove(:diagnostic_sources))
  end
end
