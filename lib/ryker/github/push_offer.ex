defmodule Ryker.GitHub.PushOffer do
  @moduledoc "One maintainer decision about an immutable reviewed commit on an existing PR."
  use Ryker, :schema

  schema "github_push_offers" do
    belongs_to(:publication, Ryker.Publication.Publication)
    field(:publication_ref, :string)
    field(:generation, :integer)
    field(:recovery_generation, :integer)
    field(:review_fingerprint, :string)
    field(:candidate_head, :string)
    field(:candidate_tree, :string)
    field(:expected_head, :string)
    field(:target, Ryker.CanonicalJSON.Type)
    field(:binding_ref, :string)
    field(:repository_id, :integer)
    field(:number, :integer)
    field(:question, :string)

    field(:status, Ecto.Enum,
      values: [:pending, :open, :approved, :closed, :done],
      default: :pending
    )

    field(:reaction_page, :integer, default: 1)
    field(:comment_id, :integer)
    field(:offered_at, :utc_datetime_usec)
    field(:actor_id, :integer)
    field(:actor_login, :string)
    field(:decision, Ecto.Enum, values: [:approve, :keep_trying])
    field(:next_attempt_at, :utc_datetime_usec)
    field(:lease_ref, Ecto.UUID)
    field(:lease_expires_at, :utc_datetime_usec)
    timestamps()
  end

  @type t :: %__MODULE__{}
end
