defmodule Ryker.Repo.Migrations.AllowGithubBlockedNotices do
  use Ecto.Migration

  def up,
    do:
      replace_identity(
        "OR (tool = 'github_blocked_notice' AND transport = 'github' AND kind = 'message')"
      )

  def down, do: replace_identity("")

  defp replace_identity(host_notice) do
    drop(constraint(:platform_actions, :platform_actions_identity_valid))

    create(
      constraint(:platform_actions, :platform_actions_identity_valid,
        check: """
        char_length(action_ref) BETWEEN 1 AND 256
        AND char_length(host_slot) BETWEEN 1 AND 256
        AND (tool IN ('post_slack_message', 'post_slack_update', 'set_slack_reaction', 'set_github_reaction') #{host_notice})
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
