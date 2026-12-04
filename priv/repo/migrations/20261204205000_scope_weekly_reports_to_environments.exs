defmodule Ryker.Repo.Migrations.ScopeWeeklyReportsToEnvironments do
  use Ecto.Migration

  def up do
    alter table(:environment_settings) do
      add(:weekly_report_enabled, :boolean, null: false, default: false)
      add(:weekly_report_workspace_ref, :text)
      add(:weekly_report_channel_ref, :text)
      add(:weekly_report_saved_at, :utc_datetime_usec)
    end

    create(
      constraint(:environment_settings, :environment_weekly_report_destination_valid,
        check: """
        ((weekly_report_workspace_ref IS NULL AND weekly_report_channel_ref IS NULL)
          OR (weekly_report_workspace_ref ~ '^T[A-Z0-9]+$'
              AND weekly_report_channel_ref ~ '^[CG][A-Z0-9]+$'
              AND weekly_report_workspace_ref IS NOT NULL AND weekly_report_channel_ref IS NOT NULL))
        AND (NOT weekly_report_enabled OR weekly_report_channel_ref IS NOT NULL)
        """
      )
    )

    drop(constraint(:report_settings, :report_settings_valid))

    alter table(:report_settings) do
      remove(:weekly_self_report_enabled)
      remove(:channel_ref)
    end

    create(
      constraint(:report_settings, :report_settings_valid,
        check: "weekday BETWEEN 1 AND 7 AND char_length(timezone) BETWEEN 1 AND 64"
      )
    )

    alter table(:weekly_reports) do
      add(:environment_ref, :text)
      add(:named_source_conversation_refs, {:array, :text}, default: [], null: false)
    end

    alter table(:weekly_report_reviews) do
      add(:environment_ref, :text)
    end

    drop(unique_index(:weekly_reports, [:week]))

    create(
      unique_index(:weekly_reports, [:environment_ref, :week],
        where: "NOT preview AND environment_ref IS NOT NULL"
      )
    )

    create(
      unique_index(:weekly_reports, [:week],
        name: :weekly_reports_legacy_week_index,
        where: "NOT preview AND environment_ref IS NULL"
      )
    )

    execute("""
    UPDATE weekly_reports
    SET status = 'blocked',
        last_error_code = 'weekly_report_unscoped',
        last_error_detail = 'Select a Work environment for future weekly reports.',
        lease_ref = NULL, lease_owner = NULL, lease_expires_at = NULL, next_attempt_at = NULL
    WHERE status = 'pending'
    """)
  end

  def down do
    execute("""
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM weekly_reports WHERE environment_ref IS NOT NULL)
        OR EXISTS (SELECT 1 FROM weekly_report_reviews WHERE environment_ref IS NOT NULL)
        OR EXISTS (SELECT 1 FROM environment_settings WHERE weekly_report_saved_at IS NOT NULL)
      THEN
        RAISE EXCEPTION 'Restore the pre-upgrade controller backup to roll back scoped reports';
      END IF;
    END $$;
    """)

    drop(unique_index(:weekly_reports, [:environment_ref, :week]))
    drop(unique_index(:weekly_reports, [:week], name: :weekly_reports_legacy_week_index))
    create(unique_index(:weekly_reports, [:week], where: "NOT preview"))

    alter table(:weekly_reports) do
      remove(:named_source_conversation_refs)
      remove(:environment_ref)
    end

    alter table(:weekly_report_reviews) do
      remove(:environment_ref)
    end

    drop(constraint(:environment_settings, :environment_weekly_report_destination_valid))

    alter table(:environment_settings) do
      remove(:weekly_report_enabled)
      remove(:weekly_report_workspace_ref)
      remove(:weekly_report_channel_ref)
      remove(:weekly_report_saved_at)
    end

    drop(constraint(:report_settings, :report_settings_valid))

    alter table(:report_settings) do
      add(:weekly_self_report_enabled, :boolean, null: false, default: false)
      add(:channel_ref, :text)
    end

    create(
      constraint(:report_settings, :report_settings_valid,
        check: """
        weekday BETWEEN 1 AND 7 AND char_length(timezone) BETWEEN 1 AND 64
        AND (channel_ref IS NULL OR channel_ref ~ '^[A-Z0-9]{1,255}$')
        AND (NOT weekly_self_report_enabled OR channel_ref IS NOT NULL)
        """
      )
    )
  end
end
