defmodule Ryker.Publication.CheckOverride do
  @moduledoc "Binds a local-check exception to the exact retained review and PR."
  alias Ryker.CoopFleet
  alias Ryker.Episodes
  alias Ryker.GitHub
  alias Ryker.Publication.{Executor, Publication, Review}
  alias Ryker.Repo
  alias Ryker.Work

  @prefix "github:push-offer:"

  def approval_ref(offer), do: @prefix <> offer.id

  def ci_only(%Publication{review_document: %{"gate" => "none"}} = publication) do
    with {:ok, %Work.Session{publication_target: target}} <-
           Repo.fetch(Work.Session.Query.by_id(publication.session_id)),
         true <- current_review?(publication, target),
         do: target,
         else: (_unproven -> nil)
  end

  def ci_only(%Publication{}), do: nil

  # The review command identifies the worker which actually kept the commit.
  # Another worker advertising the capability cannot push that working copy.
  def eligible?(
        %Publication{last_error_code: nil, status: :blocked, approval_ref: nil} = publication,
        target
      ) do
    publication.fix_review_generation != publication.review_generation and
      current_review?(publication, target)
  end

  def eligible?(_publication, _target), do: false

  def matches?(%Publication{review_document: review} = publication, offer) when is_map(review) do
    expected = %{
      publication_id: publication.id,
      publication_ref: publication.ref,
      generation: publication.review_generation,
      recovery_generation: publication.recovery_generation,
      review_fingerprint: publication.review_fingerprint,
      candidate_head: review["candidate_head"],
      candidate_tree: review["candidate_tree"],
      expected_head: review["parent_head"],
      binding_ref: offer.target["binding_ref"],
      repository_id: offer.target["repository_id"],
      number: offer.target["number"]
    }

    Map.take(offer, Map.keys(expected)) == expected and GitHub.id?(offer.comment_id)
  end

  def matches?(_publication, _offer), do: false

  @doc "The check exception for this exact push, including the approver when a person decided."
  def approved(%Publication{approval_ref: @prefix <> id} = publication) do
    with {:ok, ^id} <- Ecto.UUID.cast(id),
         {:ok, offer} <- GitHub.PushOffers.fetch_approved(id),
         true <- publication.approved_by_actor_ref == "github-user:#{offer.actor_id}",
         true <- GitHub.id?(offer.actor_id) and GitHub.login?(offer.actor_login),
         true <- matches?(publication, offer) and current_review?(publication, offer.target) do
      {:ok, offer}
    else
      _invalid -> {:error, :publication_check_override_unavailable}
    end
  end

  def approved(%Publication{approval_ref: "host:publication:draft:" <> id, id: id} = publication) do
    case ci_only(publication) do
      %{} = target -> {:ok, %{target: target}}
      nil -> {:ok, nil}
    end
  end

  def approved(%Publication{}), do: {:ok, nil}

  defp current_review?(
         publication,
         %{"kind" => "existing_pull_request", "head_commit" => head} = target
       ) do
    with true <- Review.checks_only?(publication.review_document),
         true <- publication.review_fingerprint == Review.fingerprint(publication.review_document),
         true <- publication.review_document["parent_head"] == head,
         {:ok, ^target} <- Work.PublicationTarget.parse(target),
         {:ok, %Work.Session{publication_target: ^target, worker_job_document: job}} <-
           Repo.fetch(Work.Session.Query.by_id(publication.session_id)),
         default = get_in(job || %{}, ["source", "binding", "default_ref"]),
         true <- is_binary(default) and target["head_ref"] != default,
         {:ok, %Episodes.Episode{state: state}} <-
           Repo.fetch(Episodes.Episode.Query.by_id(publication.episode_id)),
         true <- state != :cancelled,
         {:ok,
          %CoopFleet.Command{kind: "run_review", session_id: session_id, worker_id: worker_id}} <-
           Repo.fetch(
             CoopFleet.Command.Query.by_idempotency_key(Executor.review_key(publication))
           ),
         true <- session_id == publication.session_id,
         worker <- Repo.peek(CoopFleet.Worker.Query.by_id(worker_id)) do
      CoopFleet.Worker.advertises?(worker, "existing-pr-check-override", "1")
    else
      _invalid -> false
    end
  end

  defp current_review?(_publication, _target), do: false
end
