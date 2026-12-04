defmodule Ryker.Repo.Migrations.RetainThreadUpdateSourceExposures do
  use Ecto.Migration

  def change do
    alter table(:episode_work_source_exposures) do
      add(:thread_update, :boolean, null: false, default: false)
    end

    # Older sessions can have observed a reply before routing queued it.
    # Mark only exposures backed by a submitted briefing or disclosure receipt.
    execute(
      """
      WITH observed AS (
        SELECT t.session_id, CASE WHEN pg_input_is_valid(observed_update.item->>'input_id', 'uuid')
          THEN (observed_update.item->>'input_id')::uuid END AS input_id
        FROM episode_work_turns t
        CROSS JOIN LATERAL jsonb_array_elements(
          coalesce(t.submission::jsonb #> '{context,thread_updates}', '[]'::jsonb)
        ) observed_update(item)
        WHERE t.coop_turn_id IS NOT NULL
        UNION
        SELECT t.session_id, CASE WHEN pg_input_is_valid(disclosure.input_id, 'uuid')
          THEN disclosure.input_id::uuid END
        FROM episode_work_turns t
        CROSS JOIN LATERAL jsonb_array_elements_text(
          coalesce(t.thread_update_checkpoint::jsonb -> 'exposed_ids', '[]'::jsonb) ||
          coalesce(t.thread_update_checkpoint::jsonb -> 'reconsidered_ids', '[]'::jsonb)
        ) disclosure(input_id)
        WHERE t.thread_update_checkpoint IS NOT NULL
      )
      UPDATE episode_work_source_exposures exposure SET thread_update = TRUE
      FROM observed
      WHERE exposure.session_id = observed.session_id
        AND exposure.source_input_id = observed.input_id
        AND NOT exposure.automatic_context
      """,
      "SELECT 1"
    )
  end
end
