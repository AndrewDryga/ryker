defmodule Ryker.Repo.Migrations.AllowSlackStopNotices do
  use Ecto.Migration

  def up do
    alter table(:episode_work_turns) do
      add(:operator_stop, :text)
    end

    alter table(:slack_thread_statuses) do
      add(:origin_turn_ref, :text)
    end

    alter table(:slack_thread_status_receipts) do
      add(:sent_at, :utc_datetime_usec)
      add(:origin_turn_ref, :text)
    end

    create table(:slack_session_stop_notices, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:workspace_ref, :text, null: false)
      add(:channel_ref, :text, null: false)
      add(:thread_ref, :text, null: false)
      add(:ref, :text, null: false)
      add(:actor, :text, null: false)
      add(:next_attempt_at, :utc_datetime_usec, null: false)
      add(:delivered_at, :utc_datetime_usec)
      timestamps(updated_at: false, type: :utc_datetime_usec)
    end

    create(unique_index(:slack_session_stop_notices, [:ref]))
    create(index(:slack_session_stop_notices, [:inserted_at, :id]))

    create(
      index(:slack_session_stop_notices, [:workspace_ref, :next_attempt_at],
        where: "delivered_at IS NULL"
      )
    )

    replace_identity(
      "OR (tool = 'slack_stop_notice' AND transport = 'slack' AND kind = 'message')"
    )
  end

  def down do
    replace_identity("")

    drop(table(:slack_session_stop_notices))

    alter table(:slack_thread_status_receipts) do
      remove(:sent_at)
      remove(:origin_turn_ref)
    end

    alter table(:slack_thread_statuses) do
      remove(:origin_turn_ref)
    end

    alter table(:episode_work_turns) do
      remove(:operator_stop)
    end
  end

  defp replace_identity(host_notice) do
    drop(constraint(:platform_actions, :platform_actions_identity_valid))

    create(
      constraint(:platform_actions, :platform_actions_identity_valid,
        check: """
        char_length(action_ref) BETWEEN 1 AND 256
        AND char_length(host_slot) BETWEEN 1 AND 256
        AND (tool IN ('post_slack_message', 'post_slack_update', 'set_slack_reaction', 'set_github_reaction') OR (tool = 'github_blocked_notice' AND transport = 'github' AND kind = 'message') #{host_notice})
        AND (tool <> 'post_slack_update' OR kind = 'message')
        AND kind IN ('message', 'reaction')
        AND char_length(transport) BETWEEN 1 AND 1024
        AND char_length(conversation_ref) BETWEEN 1 AND 1024
        AND (thread_ref IS NULL OR char_length(thread_ref) BETWEEN 1 AND 1024)
        AND (source_item_ref IS NULL OR char_length(source_item_ref) BETWEEN 1 AND 1024)
        AND char_length(intent_fingerprint) = 64
        AND attempt_count >= 0
        AND retry_generation >= 0
        """
      )
    )
  end
end
