defmodule Ryker.Repo.Migrations.TrackSlackQueueMarker do
  use Ecto.Migration

  def change do
    alter table(:slack_thread_statuses) do
      add(:queue_marker_pending, :boolean, null: false, default: false)
    end
  end
end
