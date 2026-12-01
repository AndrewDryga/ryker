defmodule Ryker.Repo.Migrations.KeepGithubActorLogins do
  use Ecto.Migration

  def up do
    alter table(:ingress_inbox_entries) do
      add(:github_actor_login, :string, size: 44)
    end

    # Sender attribution survives operational retention with the account ID.
    # The comment or pull request author can differ from the event sender.
    execute(~S"""
    UPDATE ingress_inbox_entries AS input
    SET github_actor_login = input.content::jsonb #>> '{payload,sender,login}'
    WHERE source_kind = 'github'
      AND jsonb_typeof(input.content::jsonb #> '{payload,sender,id}') = 'number'
      AND jsonb_typeof(input.content::jsonb #> '{payload,sender,login}') = 'string'
      AND actor_ref = 'github-user:' || (input.content::jsonb #>> '{payload,sender,id}')
      AND (input.content::jsonb #>> '{payload,sender,id}') ~ '^[1-9][0-9]*$'
      AND (input.content::jsonb #>> '{payload,sender,login}')
        ~ '^[A-Za-z0-9][A-Za-z0-9_-]{0,38}([[]bot[]])?$'
    """)
  end

  def down do
    alter table(:ingress_inbox_entries) do
      remove(:github_actor_login)
    end
  end
end
