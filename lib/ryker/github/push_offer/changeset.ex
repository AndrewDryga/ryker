defmodule Ryker.GitHub.PushOffer.Changeset do
  @moduledoc false
  use Ryker, :changeset
  alias Ryker.GitHub.PushOffer

  @identity ~w(publication_id publication_ref generation recovery_generation review_fingerprint candidate_head candidate_tree expected_head target binding_ref repository_id number question)a
  @mutable ~w(status reaction_page comment_id offered_at actor_id actor_login decision next_attempt_at lease_ref lease_expires_at)a

  def insert(attributes) do
    %PushOffer{}
    |> cast(attributes, @identity ++ [:next_attempt_at])
    |> validate_required(@identity)
    |> check_constraint(:status, name: :github_push_offer_valid)
  end

  def update(offer, attributes) do
    offer
    |> cast(attributes, @mutable)
    |> check_constraint(:status, name: :github_push_offer_valid)
  end
end
