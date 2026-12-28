defmodule Ryker.Repo.Migrations.PinDeploymentVerification do
  use Ecto.Migration

  def change do
    alter table(:episode_work_sessions) do
      add(:verification, :map)
    end
  end
end
