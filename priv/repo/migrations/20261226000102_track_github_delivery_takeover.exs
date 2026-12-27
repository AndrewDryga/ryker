defmodule Ryker.Repo.Migrations.TrackGithubDeliveryTakeover do
  use Ecto.Migration

  def change do
    alter table(:github_repository_events) do
      add(:takeover_at, :utc_datetime_usec)
    end
  end
end
