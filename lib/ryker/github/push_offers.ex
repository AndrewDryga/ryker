defmodule Ryker.GitHub.PushOffers do
  @moduledoc "Durable decisions and PR comment delivery for a retained fix whose local checks blocked publication."
  alias Ryker.Delivery
  alias Ryker.GitHub
  alias Ryker.GitHub.PushOffer
  alias Ryker.InspectionRedactor
  alias Ryker.Publication
  alias Ryker.Repo
  alias Ryker.Work

  @identity ~w(publication_id generation recovery_generation)a

  @doc "Called with publication custody locked, after automatic repair has stopped."
  def record_in_transaction(%Publication.Publication{status: :blocked} = publication, now) do
    with %Work.Session{publication_target: %{} = target} <-
           Repo.peek(Work.Session.Query.by_id(publication.session_id)),
         true <- Publication.Custody.push_offer_eligible?(publication, target) do
      review = publication.review_document

      attributes = %{
        publication_id: publication.id,
        publication_ref: publication.ref,
        generation: publication.review_generation,
        recovery_generation: publication.recovery_generation,
        review_fingerprint: publication.review_fingerprint,
        candidate_head: review["candidate_head"],
        candidate_tree: review["candidate_tree"],
        expected_head: target["head_commit"],
        target: target,
        binding_ref: target["binding_ref"],
        repository_id: target["repository_id"],
        number: target["number"],
        question: question(publication, now),
        next_attempt_at: now
      }

      attributes
      |> PushOffer.Changeset.insert()
      |> Repo.insert!(on_conflict: :nothing, conflict_target: @identity)
    end

    publication
  end

  def record_in_transaction(publication, _now), do: publication

  defp question(publication, now) do
    review = publication.review_document
    command = List.wrap(get_in(review, ["gate_output", "command"])) |> Enum.join(" ")

    error =
      Publication.GateOutput.ending(publication.review_gate_output, 1_200) || review["gate_error"]

    attempts =
      publication.id
      |> Work.Turn.Query.publication_fix_summaries(
        publication.episode_id,
        now
      )
      |> Repo.all()
      |> Enum.map(&elem(&1, 2))
      |> Enum.filter(&(is_binary(&1) and &1 != ""))

    secrets = InspectionRedactor.current_secrets()
    PushOffer.Message.question(publication, command, error, Enum.reverse(attempts), secrets)
  end

  @doc "Only one delivered offer on this PR can receive a subsequent issue comment."
  def fetch_open(binding, repository_id, number, %DateTime{} = created_at, comment_id)
      when is_integer(comment_id) and comment_id > 0 do
    with [%PushOffer{status: :open} = offer] <-
           Repo.all(PushOffer.Query.open_for_pull(binding, repository_id, number)),
         true <- offer.comment_id < comment_id,
         true <- DateTime.to_unix(offer.offered_at) <= DateTime.to_unix(created_at),
         {:ok, _publication} <- current_blocked(offer) do
      {:ok, offer}
    else
      _unavailable -> {:error, :offer_unavailable}
    end
  end

  def fetch_open(_binding, _repository, _number, _created_at, _comment),
    do: {:error, :offer_unavailable}

  @doc "Recognize a finished repair even when its input was queued or it resumed from a wait."
  def completed_repair_generation(publication, turn) do
    manual = Repo.peek(PushOffer.Query.requested_repair(publication))

    round =
      cond do
        manual ->
          {"push-offer:#{manual.id}", publication.recovery_generation + 1}

        publication.fix_review_generation == publication.review_generation ->
          {"#{publication.id}:g#{publication.review_generation}", publication.recovery_generation}

        true ->
          nil
      end

    with {source, generation} <- round,
         true <- Repo.exists?(Work.Turn.Query.returned_publication_repair(turn, source)) do
      {:ok, generation}
    else
      _unrelated -> :stale
    end
  end

  def fetch_approved(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> uuid |> PushOffer.Query.by_id() |> PushOffer.Query.approved() |> Repo.fetch()
      :error -> {:error, :not_found}
    end
  end

  @doc "Apply a freshly authorized human's decision once to the exact reviewed generation."
  def decide(%PushOffer{} = offered, decision, %{id: id, login: login} = actor)
      when decision in [:approve, :keep_trying] and is_integer(id) and id > 0 do
    with true <- GitHub.login?(login),
         {:ok, :ok} <- Repo.transaction(fn -> apply_decision(offered, decision, actor) end),
         do: :ok,
         else: (
           false -> {:error, :offer_unavailable}
           {:error, reason} -> {:error, reason}
         )
  end

  defp apply_decision(offered, decision, actor) do
    with :ok <- Publication.Completion.lock_task_in_transaction(offered.publication_ref),
         {:ok, publication} <-
           Repo.fetch(
             Publication.Publication.Query.by_id(offered.publication_id)
             |> Publication.Publication.Query.lock_for_update()
           ),
         {:ok, offer} <-
           Repo.fetch(PushOffer.Query.by_id(offered.id) |> PushOffer.Query.lock_for_update()) do
      decide_locked(offer, publication, decision, actor)
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp decide_locked(%{decision: decision, actor_id: id}, _pub, decision, %{id: id}), do: :ok

  defp decide_locked(%{status: :open} = offer, publication, decision, actor) do
    unless current?(offer, publication) and
             Publication.Custody.push_offer_eligible?(publication, offer.target),
           do: Repo.rollback(:offer_unavailable)

    now = Repo.now!()
    status = if decision == :approve, do: :approved, else: :closed

    changed =
      update!(offer, %{
        decision: decision,
        actor_id: actor.id,
        actor_login: actor.login,
        status: status,
        lease_ref: nil,
        lease_expires_at: nil,
        next_attempt_at: if(status == :approved, do: now)
      })

    case Publication.Custody.apply_push_decision_in_transaction(
           publication,
           changed,
           decision,
           actor,
           now
         ) do
      :ok -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp decide_locked(_offer, _publication, _decision, _actor),
    do: Repo.rollback(:offer_unavailable)

  defp current_blocked(offer) do
    with {:ok, publication} <-
           Repo.fetch(Publication.Publication.Query.by_id(offer.publication_id)),
         true <- publication.status == :blocked and current?(offer, publication),
         do: {:ok, publication},
         else: (_stale -> {:error, :offer_unavailable})
  end

  defp current?(offer, publication) do
    publication.review_generation == offer.generation and
      publication.recovery_generation == offer.recovery_generation and
      publication.review_fingerprint == offer.review_fingerprint
  end

  @doc "Claim one comment delivery, reaction poll or publication receipt."
  def claim(bindings) do
    Repo.transaction(fn ->
      now = Repo.now!()

      case Repo.peek(PushOffer.Query.due(bindings, now)) do
        nil ->
          nil

        offer ->
          update!(offer, %{
            lease_ref: Repo.generate_id(),
            lease_expires_at: DateTime.add(now, 90, :second)
          })
      end
    end)
  end

  @doc "Return the action that remains true of the frozen candidate and current publication."
  def action(%{status: status} = offer) when status in [:pending, :open] do
    case current_blocked(offer) do
      {:ok, publication} ->
        if Publication.Custody.push_offer_eligible?(publication, offer.target),
          do: status,
          else: :close

      {:error, _} ->
        :close
    end
  end

  def action(%{status: :approved} = offer) do
    with {:ok, p} <- Repo.fetch(Publication.Publication.Query.by_id(offer.publication_id)),
         true <- current?(offer, p) do
      publication_result(p, offer)
    else
      _stale -> :close
    end
  end

  defp publication_result(
         %{publication_receipt: %{"commit_sha" => sha, "pull_request_url" => url} = receipt},
         %{candidate_head: sha}
       ) do
    case receipt["target_observation"] do
      nil ->
        {:result,
         "I pushed the approved change. [View commit #{String.slice(sha, 0, 9)}](#{commit_url(url, sha)})."}

      %{} ->
        {:result,
         "GitHub accepted [the commit](#{commit_url(url, sha)}), but I could not verify it as this PR's current head."}
    end
  end

  defp publication_result(%{status: :publish_pending, last_error_code: code}, _offer) do
    if Publication.Custody.publication_conflict?(code),
      do: {:result, conflict_reason(code)},
      else: :wait
  end

  defp publication_result(_stopped, _offer),
    do: {:result, "I could not finish the approved push."}

  defp conflict_reason("publication_push_outcome_unverified") do
    "I sent the push, but GitHub did not confirm the outcome. Please check the PR's commit history before retrying."
  end

  defp conflict_reason("publication_authorization_revoked"),
    do: "I stopped before pushing because the publication permission changed."

  defp conflict_reason("publication_refused"),
    do: "The worker refused the approved push. The retained change needs a new review."

  defp conflict_reason(_changed) do
    "The PR or its branch changed after approval. I stopped before pushing to the changed branch."
  end

  defp commit_url(pull_url, sha),
    do: String.replace(pull_url, ~r{/pull/[0-9]+$}, "/commit/" <> sha)

  def request(offer, kind, message) do
    Delivery.Request.new(%{
      transport: "github",
      conversation_ref: "github:#{offer.binding_ref}:repository:#{offer.repository_id}",
      # PRs have both a review API and an issue-comment API. Reactions attach to the latter.
      thread_ref: "github:#{offer.binding_ref}:issue:#{offer.number}",
      kind: :message,
      ref: "github-push-offer:#{offer.id}:#{kind}",
      source_item_ref: nil,
      document: %{"message" => message},
      frozen_at: offer.inserted_at
    })
  end

  @doc "Settle only the still-owned attempt; a reply may have consumed it while GitHub answered."
  def settle(claimed, result) do
    Repo.transaction(fn ->
      case Repo.fetch(PushOffer.Query.by_id(claimed.id) |> PushOffer.Query.lock_for_update()) do
        {:ok, %{lease_ref: lease} = current}
        when lease == claimed.lease_ref and is_binary(lease) ->
          now = Repo.now!()

          attrs = settle_attributes(result, now)
          update!(current, Map.merge(attrs, %{lease_ref: nil, lease_expires_at: nil}))

        _lost ->
          :stale
      end
    end)
  end

  defp settle_attributes({:posted, id, at}, now),
    do: %{status: :open, comment_id: id, offered_at: at, next_attempt_at: now}

  defp settle_attributes({:poll, page, seconds}, now),
    do: %{reaction_page: page, next_attempt_at: DateTime.add(now, seconds, :second)}

  defp settle_attributes({:later, seconds}, now),
    do: %{next_attempt_at: DateTime.add(now, seconds, :second)}

  defp settle_attributes(:done, _now), do: %{status: :done, next_attempt_at: nil}
  defp settle_attributes(:close, _now), do: %{status: :closed, next_attempt_at: nil}

  defp update!(offer, attrs), do: offer |> PushOffer.Changeset.update(attrs) |> Repo.update!()
end
