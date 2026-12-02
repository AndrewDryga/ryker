defmodule Ryker.Repo.Migrations.IndexSlackThreadMentions do
  use Ecto.Migration

  def change do
    create(
      index(
        :ingress_inbox_entries,
        [
          :destination_conversation_ref,
          :destination_thread_ref,
          :slack_bot_user_ref,
          :occurred_at
        ],
        name: :ingress_slack_thread_mentions,
        where: "slack_audience = 'mention' AND actor_kind = 'user' AND execution_mode = 'live'"
      )
    )
  end
end
