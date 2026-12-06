defmodule Ryker.Fixtures.PushOffer do
  @moduledoc false
  alias Ryker.Fixtures
  alias Ryker.GitHub
  alias Ryker.Repo

  def open!(suffix) do
    %{publication: pub, review: review} = Fixtures.Publication.reviewed!(suffix, gate: "none")
    target = Fixtures.GitHubActions.publication_target(%{"head_commit" => review["parent_head"]})

    attrs = %{
      publication_id: pub.id,
      publication_ref: pub.ref,
      generation: pub.review_generation,
      recovery_generation: pub.recovery_generation,
      review_fingerprint: pub.review_fingerprint,
      candidate_head: review["candidate_head"],
      candidate_tree: review["candidate_tree"],
      expected_head: target["head_commit"],
      target: target,
      binding_ref: target["binding_ref"],
      repository_id: target["repository_id"],
      number: target["number"],
      question: "Should I push the retained change to this PR?",
      next_attempt_at: Repo.now!()
    }

    offer = attrs |> GitHub.PushOffer.Changeset.insert() |> Repo.insert!()
    now = Repo.now!()

    open =
      offer
      |> GitHub.PushOffer.Changeset.update(%{status: :open, offered_at: now, comment_id: 101})
      |> Repo.update!()

    %{offer: open, publication: pub, target: target}
  end
end
