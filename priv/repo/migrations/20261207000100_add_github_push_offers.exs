defmodule Ryker.Repo.Migrations.AddGitHubPushOffers do
  use Ecto.Migration

  def change do
    create table(:github_push_offers, primary_key: false) do
      add(:id, :uuid, primary_key: true)

      add(:publication_id, references(:episode_publications, type: :uuid, on_delete: :delete_all),
        null: false
      )

      add(:publication_ref, :text, null: false)
      add(:generation, :integer, null: false)
      add(:recovery_generation, :integer, null: false)
      add(:review_fingerprint, :text, null: false)
      add(:candidate_head, :text, null: false)
      add(:candidate_tree, :text, null: false)
      add(:expected_head, :text, null: false)
      add(:target, :text, null: false)
      add(:binding_ref, :text, null: false)
      add(:repository_id, :bigint, null: false)
      add(:number, :bigint, null: false)
      add(:question, :text, null: false)
      add(:status, :text, null: false, default: "pending")
      add(:reaction_page, :integer, null: false, default: 1)
      add(:comment_id, :bigint)
      add(:offered_at, :utc_datetime_usec)
      add(:actor_id, :bigint)
      add(:actor_login, :text)
      add(:decision, :text)
      add(:next_attempt_at, :utc_datetime_usec)
      add(:lease_ref, :uuid)
      add(:lease_expires_at, :utc_datetime_usec)
      timestamps(type: :utc_datetime_usec)
    end

    create(
      unique_index(:github_push_offers, [:publication_id, :generation, :recovery_generation],
        name: :github_push_offers_generation_index
      )
    )

    create(
      index(:github_push_offers, [:binding_ref, :repository_id, :number],
        where: "status = 'open'"
      )
    )

    create(index(:github_push_offers, [:next_attempt_at], where: "next_attempt_at IS NOT NULL"))

    create(
      constraint(:github_push_offers, :github_push_offer_valid,
        check: """
        reaction_page > 0 AND generation > 0 AND recovery_generation > 0 AND repository_id > 0 AND number > 0
        AND status IN ('pending', 'open', 'approved', 'closed', 'done')
        AND ((comment_id IS NULL) = (offered_at IS NULL))
        AND (comment_id IS NULL OR comment_id > 0)
        AND (status NOT IN ('open','approved','done') OR comment_id IS NOT NULL)
        AND ((decision IS NULL AND actor_id IS NULL AND actor_login IS NULL)
          OR (decision IS NOT NULL AND decision IN ('approve','keep_trying')
              AND actor_id IS NOT NULL AND actor_id > 0 AND actor_login IS NOT NULL AND length(actor_login) > 0))
        AND (status NOT IN ('approved','done') OR decision IS NOT DISTINCT FROM 'approve')
        AND (status NOT IN ('pending','open') OR decision IS NULL)
        AND (decision IS DISTINCT FROM 'keep_trying' OR status = 'closed')
        AND ((lease_ref IS NULL) = (lease_expires_at IS NULL))
        """
      )
    )
  end
end
