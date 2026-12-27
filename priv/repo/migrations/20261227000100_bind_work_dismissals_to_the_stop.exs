defmodule Ryker.Repo.Migrations.BindWorkDismissalsToTheStop do
  use Ecto.Migration

  def up do
    alter table(:failure_dismissals) do
      add(:work_stop, :text)
    end

    # Bind only an acknowledgement made after both the stop and its current
    # owner were last updated. Keep the wording, actor and time as recorded.
    execute("""
    UPDATE failure_dismissals AS d
       SET work_stop = encode(sha256(convert_to(jsonb_build_array(
             t.id::text, e.semantic_version, t.last_error_code, t.last_error_detail
           )::text, 'UTF8')), 'hex')
      FROM episode_kernel_episodes AS e
      JOIN episode_work_turns AS t ON t.episode_id = e.id AND t.turn_ref = e.owner_ref
     WHERE d.kind = 'work' AND d.ref = e.key AND e.state = 'working' AND e.owner_kind = 'turn'
       AND t.status = 'blocked' AND t.delivery_ref IS NULL AND t.lease_ref IS NULL
       AND t.delivered_at IS NULL AND t.remote_operation_kind IS NULL
       AND t.slack_write_started_at IS NULL
       AND e.updated_at <= d.left_at AND t.updated_at <= d.left_at
       AND (d.failure_summary = t.last_error_code OR
            (t.last_error_code = 'work_execution_blocked' AND
             (split_part(t.last_error_detail, ':', 1) = d.failure_summary OR
              'work_retry_exhausted:' || substring(t.last_error_detail from
                '^work_retry_exhausted: [{]:work_retry_exhausted, [{]:([a-z_]{1,80})[,}]') = d.failure_summary)))
    """)
  end

  def down do
    alter table(:failure_dismissals) do
      remove(:work_stop)
    end
  end
end
