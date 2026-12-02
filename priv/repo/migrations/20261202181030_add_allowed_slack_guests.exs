defmodule Ryker.Repo.Migrations.AddAllowedSlackGuests do
  use Ecto.Migration

  def change do
    alter table(:slack_settings) do
      add(:allowed_guests, {:array, :text}, null: false, default: [])
    end
  end
end
