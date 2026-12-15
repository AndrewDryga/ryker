defmodule Ryker.GitHub.PushOfferCustodyTest do
  use Ryker.DataCase, async: false
  alias Ryker.Fixtures
  alias Ryker.GitHub
  alias Ryker.GitHub.{PushOffer, PushOffers}

  defmodule Unanswered do
    def approver(_configured, _offer), do: :none
    def current_head(configured, _offer), do: configured.head
  end

  # Polling only reactions left an old offer open after the PR moved. A
  # second offer on the same PR then made every written answer ambiguous.
  test "an unanswered offer closes when the branch moves and survives a transient lookup failure" do
    %{publication: publication, offer: offer} = Fixtures.PushOffer.open!("unanswered")
    Fixtures.PushOffer.place_review!(publication, offer.target)
    assert PushOffers.action(offer) == :open

    binding = %{
      repository_id: offer.repository_id,
      installation_id: offer.target["installation_id"],
      ryker_actor_id: offer.target["app_actor_id"]
    }

    for {head, expected} <- [
          {:ok, :open},
          {{:error, :timeout}, :open},
          {{:error, :offer_stale}, :closed}
        ] do
      offer |> PushOffer.Changeset.update(%{next_attempt_at: Repo.now!()}) |> Repo.update!()

      options = %{
        api: Unanswered,
        bindings: %{offer.binding_ref => %{binding: binding, head: head}}
      }

      assert GitHub.PushOfferWorker.poll(options) == 0
      saved = Repo.reload!(offer)
      assert saved.status == expected
      assert is_nil(saved.decision)
      assert is_nil(saved.next_attempt_at) == (expected == :closed)
    end
  end

  test "a reply belongs to a delivered question on this PR, including same-second replies" do
    %{offer: offer} = Fixtures.PushOffer.open!("reply-after-offer")

    fetch = fn at, id ->
      PushOffers.fetch_open(offer.binding_ref, offer.repository_id, offer.number, at, id)
    end

    assert {:ok, %{id: id}} = fetch.(offer.offered_at, offer.comment_id + 1)
    assert id == offer.id
    assert fetch.(offer.offered_at, offer.comment_id - 1) == {:error, :offer_unavailable}

    assert fetch.(DateTime.add(offer.offered_at, -1, :second), offer.comment_id + 1) ==
             {:error, :offer_unavailable}

    assert PushOffers.fetch_open(
             offer.binding_ref,
             offer.repository_id,
             offer.number + 1,
             offer.offered_at,
             offer.comment_id + 1
           ) == {:error, :offer_unavailable}

    assert {:ok, request} = PushOffers.request(offer, :question, offer.question)
    assert request.thread_ref == "github:github-main:issue:7"
    assert request.conversation_ref == "github:github-main:repository:17"
    assert request.ref == "github-push-offer:#{offer.id}:question"
  end

  test "a stale poll cannot consume a decision or overwrite its receipt after a restart" do
    %{offer: offer} = Fixtures.PushOffer.open!("lost-offer-claim")
    assert {:ok, claimed} = PushOffers.claim([offer.binding_ref])
    assert PushOffers.claim([offer.binding_ref]) == {:ok, nil}
    assert {:ok, updated} = PushOffers.settle(claimed, {:poll, 2, 0})
    assert updated.reaction_page == 2
    assert {:ok, another} = PushOffers.claim([offer.binding_ref])
    assert another.lease_ref != claimed.lease_ref
    assert PushOffers.settle(claimed, :close) == {:ok, :stale}
    assert {:ok, still_open} = Repo.fetch(PushOffer.Query.by_id(offer.id))
    assert still_open.status == :open
    assert {:ok, closed} = PushOffers.settle(another, :close)
    assert closed.status == :closed
    assert PushOffers.fetch_approved(offer.id) == {:error, :not_found}

    assert PushOffers.decide(offer, :approve, %{id: 7, login: "maintainer"}) ==
             {:error, :offer_unavailable}
  end

  test "a moved branch ends polling and reports why the authorized push stopped" do
    %{publication: pub} = Fixtures.Publication.approved!("stale-after-approval")
    {:ok, claimed} = Ryker.Publication.Custody.claim_next("publication:claim-conflict", 60)

    assert {:ok, _} =
             Ryker.Publication.Custody.defer(
               pub.ref,
               claimed.lease_ref,
               30,
               "publication_branch_changed",
               "PR branch changed"
             )

    offer = %PushOffer{
      publication_id: pub.id,
      generation: pub.review_generation,
      recovery_generation: pub.recovery_generation,
      review_fingerprint: pub.review_fingerprint,
      status: :approved
    }

    assert {:result, text} = PushOffers.action(offer)
    assert text =~ "branch changed after approval"
    refute text =~ "I pushed"
  end

  test "a queued repair is attributed to its frozen source even when the actual turn has another name" do
    %{publication: pub, claim: claim} = Fixtures.Publication.reviewed!("fix-queued", gate: "none")
    pub = %{pub | fix_review_generation: pub.review_generation}
    now = Repo.now!()

    assert Repo.transaction(fn -> Ryker.Publication.FixLoop.admit_in_transaction(pub, now) end) ==
             {:ok, :ok}

    events =
      pub.episode_id
      |> Ryker.Episodes.Event.Query.by_episode_id()
      |> Ryker.Episodes.Event.Query.by_kind(:input_admitted)
      |> Repo.all()

    event =
      Enum.find(
        events,
        &(&1.payload["native_input_id"] ==
            "publication-review:#{pub.id}:g#{pub.review_generation}")
      )

    turn = Repo.fetch!(Ryker.Work.Turn.Query.by_id(claim.turn.id))
    refute String.starts_with?(turn.turn_ref, "turn:publication-fix:")
    assert PushOffers.completed_repair_generation(pub, turn) == :stale

    turn =
      turn
      |> Ecto.Changeset.change(selected_input_refs: [event.dedupe_key], accepted_at: now)
      |> Repo.update!()

    assert PushOffers.completed_repair_generation(pub, turn) == {:ok, pub.recovery_generation}

    summaries =
      pub.id |> Ryker.Work.Turn.Query.publication_fix_summaries(pub.episode_id, now) |> Repo.all()

    assert Enum.any?(summaries, fn {_time, id, message} ->
             id == turn.id and is_binary(message)
           end)
  end

  test "a PR comment links a commit only after the worker returned a receipt for that commit" do
    %{publication: pub} =
      Fixtures.Publication.published!("pr-receipt",
        pull_request_number: 7,
        github_repository: "example/repository"
      )

    offer = %PushOffer{
      id: Ecto.UUID.generate(),
      publication_id: pub.id,
      generation: pub.review_generation,
      recovery_generation: pub.recovery_generation,
      review_fingerprint: pub.review_fingerprint,
      candidate_head: pub.commit_sha,
      number: 7,
      repository_id: 17,
      binding_ref: "github-main",
      inserted_at: pub.inserted_at,
      status: :approved
    }

    approved = offer
    assert {:result, message} = PushOffers.action(approved)
    assert message =~ "/commit/#{offer.candidate_head}"
    assert message =~ "I pushed"
    assert {:ok, req} = PushOffers.request(approved, :result, message)
    assert req.thread_ref == "github:#{offer.binding_ref}:issue:#{offer.number}"
    assert req.ref != "github-push-offer:#{offer.id}:question"

    assert GitHub.Target.parse(req) ==
             {:ok,
              %{
                binding: offer.binding_ref,
                repository_id: offer.repository_id,
                source_item: nil,
                thread: %{kind: "issue", number: 7, review_root_id: nil}
              }}
  end
end
