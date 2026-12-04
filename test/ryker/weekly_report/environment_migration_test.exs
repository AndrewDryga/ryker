defmodule Ryker.WeeklyReport.EnvironmentMigrationTest do
  use Ryker.MigrationCase
  alias Ecto.Adapters.SQL

  @previous_version 20_261_204_000_100
  @version 20_261_204_205_000

  test "an upgrade keeps the cadence and sent evidence and stops a pending unscoped report" do
    in_scratch_schema("report_environment", fn repo, prefix ->
      migrate!(repo, prefix, @previous_version)

      SQL.query!(repo, """
      INSERT INTO installation_settings (host_ref, revision, saved_by, saved_at, inserted_at)
      VALUES ('host', 1, 'control-plane:local', now(), now());
      """)

      SQL.query!(repo, """
      INSERT INTO report_settings
        (id, weekday, local_time, timezone, weekly_self_report_enabled, channel_ref)
      VALUES ('host', 3, '16:30', 'Etc/UTC', true, 'CLEGACY');
      """)

      SQL.query!(repo, """
      INSERT INTO environment_settings (ref, display_name, inserted_at, updated_at)
      VALUES ('core', 'Core', now(), now()), ('operations', 'Operations', now(), now());
      """)

      SQL.query!(repo, """
      INSERT INTO weekly_reports
        (id, week, due_at, period_start, timezone, delivery_ref, transport, conversation_ref,
         document, status, external_receipt, external_receipt_fingerprint, delivered_at,
         inserted_at, updated_at)
      VALUES
        (gen_random_uuid(), '2026-10-05', '2026-10-05 09:00', '2026-09-28 09:00', 'Etc/UTC',
         'sent-report', 'slack', 'slack:TOLD:CLEGACY', '{"message":"old sent report"}',
         'delivered', '{"message_ref":"123.000001"}', repeat('a', 64), '2026-10-05 09:01', now(), now()),
        (gen_random_uuid(), '2026-10-12', '2026-10-12 09:00', '2026-10-05 09:00', 'Etc/UTC',
         'pending-report', 'slack', 'slack:TOLD:CLEGACY', '{"message":"pending unscoped report"}',
         'pending', NULL, NULL, NULL, now(), now());
      """)

      assert @version in migrate!(repo, prefix, @version)

      assert %{rows: [[3, ~T[16:30:00], "Etc/UTC"]]} =
               SQL.query!(repo, "SELECT weekday, local_time, timezone FROM report_settings")

      assert %{rows: [["core", false, nil], ["operations", false, nil]]} =
               SQL.query!(repo, """
               SELECT ref, weekly_report_enabled, weekly_report_channel_ref
               FROM environment_settings ORDER BY ref
               """)

      assert %{
               rows: [
                 ["pending-report", "blocked", nil],
                 ["sent-report", "delivered", "123.000001"]
               ]
             } =
               SQL.query!(repo, """
               SELECT delivery_ref, status, external_receipt::jsonb->>'message_ref'
               FROM weekly_reports ORDER BY delivery_ref
               """)
    end)
  end
end
