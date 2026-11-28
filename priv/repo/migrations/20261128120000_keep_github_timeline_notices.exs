defmodule Ryker.Repo.Migrations.KeepGithubTimelineNotices do
  use Ecto.Migration

  def change do
    alter table(:github_repository_events) do
      add(:episode_id, references(:episode_kernel_episodes, type: :uuid, on_delete: :nilify_all))
      add(:timeline_notice, :map)
    end

    create(
      unique_index(:github_repository_events, [:binding_ref, :payload_digest],
        name: :github_timeline_notice_identity,
        where: "episode_id IS NOT NULL"
      )
    )

    create(
      index(:github_repository_events, [:episode_id, :occurred_at],
        where: "episode_id IS NOT NULL"
      )
    )
  end
end
