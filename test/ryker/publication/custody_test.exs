defmodule Ryker.Publication.CustodyTest do
  use Ryker.DataCase, async: true
  import Ryker.TestHelpers, only: [digest: 1]
  import Ecto.Query
  alias Ryker.CoopFleet.ControlPlane, as: FleetControlPlane
  alias Ryker.CoopFleet.{Worker, WorkspaceCheckpointTransfer}
  alias Ryker.Episodes
  alias Ryker.Fixtures.Episodes, as: EpisodeFixtures
  alias Ryker.Fixtures.Publication, as: PublicationFixture
  alias Ryker.Fixtures.TaskOffer
  alias Ryker.Fixtures.WorkerJob
  alias Ryker.Fixtures.WorkSessions
  alias Ryker.GitHub
  alias Ryker.Observability
  alias Ryker.Operator.Publication, as: PublicationOperator
  alias Ryker.Publication.Custody, as: PublicationCustody
  alias Ryker.Publication.{Followup, Followups, Publication, Review}
  alias Ryker.Publication.Request, as: PublicationRequest
  alias Ryker.Records
  alias Ryker.Repo
  alias Ryker.Slack.Renderer
  alias Ryker.Work.{Cancellation, Custody, DeliveryReceipt, Final, Result, Session}
  alias Ryker.Work.{Submission, Turn}

  @now ~U[2026-08-28 12:00:00.000000Z]

  # A code change Ryker offered shows on its request's Timeline and, while it
  # is stuck, on Failures. Until 2026-09-26 those pages heard of it from a
  # trigger's NOTIFY and a five-second poll; custody now announces each step.
  test "a requested and claimed review reaches its request and the publication list" do
    %{claim: claim, offer: offer, offer_receipt: receipt} = delivered_offer!("announced")
    episode_id = claim.episode.id
    :ok = PublicationCustody.subscribe_publications()
    :ok = Episodes.subscribe_episode(episode_id)

    assert {:ok, %{publication: %{id: id}}} =
             PublicationCustody.request_review(review_request(offer, receipt))

    assert_received {:publication_updated, ^id}
    assert_received {:episode_updated, ^episode_id}

    assert {:ok, _review} = PublicationCustody.claim_next("publication:announced", 60)
    assert_received {:publication_updated, ^id}
  end

  test "follow-up work waits for its active readiness review without spending an attempt" do
    # Automatically starting checks must not race the next Slack reply against
    # Coop's single active operation and burn the task's retry budget.
    %{claim: claim, offer: offer, offer_receipt: receipt} = delivered_offer!("review-first")

    assert {:ok, %{publication: publication}} =
             PublicationCustody.request_review(review_request(offer, receipt))

    assert {:ok, review} = PublicationCustody.claim_next("publication:review-first", 60)
    followup = admit_followup!(claim)

    assert Custody.claim_next("work:followup", 60, :work) == {:ok, nil}
    refute Repo.exists?(from(t in Ryker.Work.Turn, where: t.turn_ref == ^followup.turn_ref))

    # A concurrent Work claimant can materialize its pending turn before the
    # post-lock review check. That intentional wait must not fail readiness.
    pending =
      Repo.insert!(
        Turn.Changeset.insert(
          Ecto.UUID.generate(),
          claim.episode.id,
          claim.session.id,
          followup.turn_ref
        )
      )

    old = DateTime.add(DateTime.utc_now(), -3_600, :second)
    Repo.update_all(from(t in Turn, where: t.id == ^pending.id), set: [inserted_at: old])
    assert {:ok, snapshot} = Observability.snapshot(900)
    assert Enum.find(snapshot.queues, &(&1.name == :work)).claimable == 0
    refute :work in snapshot.stalled_queues

    assert {:ok, _released} =
             PublicationCustody.defer(
               publication.ref,
               review.lease_ref,
               1,
               "review_retry",
               "Retry"
             )

    assert {:ok, work} = Custody.claim_next("work:followup", 60, :work)
    assert work.session.id == claim.session.id
    assert work.turn.turn_ref == followup.turn_ref
    assert work.turn.work_attempt_count == 1
  end

  test "readiness waits for admitted follow-up work and does not starve another session" do
    %{claim: claim, offer: offer, offer_receipt: receipt} = delivered_offer!("work-first")

    assert {:ok, %{publication: waiting}} =
             PublicationCustody.request_review(review_request(offer, receipt))

    %{offer: other_offer, offer_receipt: other_receipt} =
      delivered_offer!("independent-review")

    assert {:ok, %{publication: independent}} =
             PublicationCustody.request_review(review_request(other_offer, other_receipt))

    admit_followup!(claim)
    assert {:ok, review} = PublicationCustody.claim_next("publication:independent", 60)
    assert review.publication.id == independent.id
    assert Repo.get!(Publication, waiting.id).attempt_count == 0
    old = DateTime.add(DateTime.utc_now(), -3_600, :second)
    Repo.update_all(from(p in Publication, where: p.id == ^waiting.id), set: [updated_at: old])
    assert {:ok, snapshot} = Observability.snapshot(900)
    assert Enum.find(snapshot.queues, &(&1.name == :publication)).claimable == 0
    refute :publication in snapshot.stalled_queues
    assert {:ok, work} = Custody.claim_next("work:first", 60, :work)
    assert work.session.id == claim.session.id
    assert PublicationCustody.claim_next("publication:waiting", 60) == {:ok, nil}
    assert Repo.get!(Publication, waiting.id).attempt_count == 0
  end

  test "checks wait for recovery after a blocked follow-up closes their workspace" do
    # Block requires closed-session proof, not just a stopped turn. A status-only
    # exception would send RunReview into a closed Coop workspace.
    %{claim: claim, offer: offer, offer_receipt: receipt} = delivered_offer!("blocked-followup")

    assert {:ok, %{publication: publication}} =
             PublicationCustody.request_review(review_request(offer, receipt))

    admit_followup!(claim)
    assert {:ok, work} = Custody.claim_next("work:blocked-followup", 60, :work)

    assert {:ok, _} =
             Custody.request_block(
               work.episode.id,
               work.episode.key,
               work.turn.turn_ref,
               work.lease_ref,
               "The follow-up cannot continue."
             )

    assert {:ok, cancellation} = Custody.claim_next("work:stop-followup", 60, :work)

    assert {:ok, stopped} =
             Cancellation.absent_receipt(
               "ryker:work:create:#{work.session.id}:g#{work.session.create_generation}",
               nil,
               work.session.coop_session_id,
               "closed",
               "ryker:work:cancel-close:#{work.turn.id}:g1"
             )

    assert {:ok, settled} =
             Custody.settle_cancellation(
               work.episode.id,
               work.episode.key,
               work.turn.turn_ref,
               cancellation.lease_ref,
               stopped
             )

    assert settled.turn.status == :blocked
    assert settled.episode.state == :working

    assert PublicationCustody.claim_next("review:after-block", 60) == {:ok, nil}
    assert Repo.get!(Publication, publication.id).attempt_count == 0
  end

  test "a delivered inert offer becomes one reviewed and operator-approved publication" do
    %{claim: claim, offer: offer, offer_receipt: offer_receipt} = delivered_offer!("lifecycle")

    request = review_request(offer, offer_receipt)

    assert {:ok, %{publication: publication, status: :requested}} =
             PublicationCustody.request_review(request)

    assert publication.repository == "ryker"
    assert publication.session_id == claim.session.id

    assert {:ok, %{status: :duplicate, publication: duplicate}} =
             PublicationCustody.request_review(request)

    assert duplicate.id == publication.id

    assert {:ok, review_claim} = PublicationCustody.claim_next("publication:review", 60)
    assert review_claim.publication.id == publication.id
    assert review_claim.publication.attempt_count == 1

    assert {:ok, frozen} =
             PublicationCustody.freeze_review_revision(
               publication.ref,
               review_claim.lease_ref,
               7
             )

    review = review_document(claim)

    assert {:ok, reviewed} =
             PublicationCustody.store_review(
               publication.ref,
               review_claim.lease_ref,
               frozen.review_generation,
               review,
               nil
             )

    assert reviewed.status == :review_ready
    assert reviewed.review_patch == nil
    assert reviewed.review_document["candidate_retained"]

    assert {:ok, review_delivery_claim} =
             PublicationCustody.claim_next("publication:review-delivery", 60)

    assert review_delivery_claim.publication.id == publication.id

    assert {:ok, review_delivery} =
             PublicationCustody.delivery_request(review_delivery_claim.publication)

    assert review_delivery.frozen_at == publication.inserted_at
    assert review_delivery.ref == "publication-review:#{publication.id}:g1"

    assert review_delivery.document["records"] |> hd() |> Map.fetch!("kind") ==
             "publication_review"

    assert {:ok, review_receipt} =
             DeliveryReceipt.new(
               review_delivery.ref,
               "slack",
               claim.episode.destination_conversation_ref,
               claim.episode.destination_thread_ref,
               "message:reviewed"
             )

    assert {:ok, ready} =
             PublicationCustody.confirm_delivery(
               publication.ref,
               review_delivery_claim.lease_ref,
               review_receipt
             )

    assert ready.status == :reviewed

    approval = %{
      actor_ref: "slack:user:U-operator",
      approval_ref: "interaction:publish",
      occurred_at: DateTime.add(@now, 2, :second),
      publication_ref: publication.ref,
      target: %{
        conversation_ref: claim.episode.destination_conversation_ref,
        message_ref: "message:reviewed",
        thread_ref: claim.episode.destination_thread_ref,
        transport: "slack"
      }
    }

    crossed_approval = put_in(approval, [:target, :message_ref], "message:someone-else")

    assert PublicationCustody.approve(crossed_approval) ==
             {:error, :publication_review_delivery_mismatch}

    assert {:ok, %{status: :approved, publication: approved}} =
             PublicationCustody.approve(approval)

    assert approved.status == :publish_pending

    assert {:ok, %{status: :duplicate}} = PublicationCustody.approve(approval)

    assert {:ok, publish_claim} = PublicationCustody.claim_next("publication:publish", 60)
    assert publish_claim.publication.id == publication.id

    publication_receipt = %{
      "branch_ref" => "refs/heads/ryker/#{publication.id}",
      "candidate_tree" => review["candidate_tree"],
      "commit_sha" => String.duplicate("6", 40),
      "pull_request_number" => 91,
      "pull_request_url" => "https://github.com/acme/ryker/pull/91",
      "repository" => "ryker"
    }

    assert {:ok, published_ready} =
             PublicationCustody.store_publication(
               publication.ref,
               publish_claim.lease_ref,
               publication_receipt
             )

    assert published_ready.status == :published_ready

    assert {:ok, published_delivery_claim} =
             PublicationCustody.claim_next("publication:result-delivery", 60)

    assert published_delivery_claim.publication.id == publication.id

    assert {:ok, published_delivery} =
             PublicationCustody.delivery_request(published_delivery_claim.publication)

    assert published_delivery.frozen_at == publication.inserted_at
    assert published_delivery.document["message"] =~ "pull/91"
    assert published_delivery.document["message"] =~ publication_receipt["commit_sha"]

    assert {:ok, published_receipt} =
             DeliveryReceipt.new(
               published_delivery.ref,
               "slack",
               claim.episode.destination_conversation_ref,
               claim.episode.destination_thread_ref,
               "message:published"
             )

    assert {:ok, published} =
             PublicationCustody.confirm_delivery(
               publication.ref,
               published_delivery_claim.lease_ref,
               published_receipt
             )

    assert published.status == :published
    assert published.publication_receipt == publication_receipt
  end

  test "a publication offer delivered to a joined input's origin thread can be reviewed from that thread" do
    # Found live 2026-09-11: routing delivered a correction card to the joined
    # root's thread and the Save press was refused as "no longer current"; a
    # human sees the same.
    %{claim: claim, offer: offer, offer_receipt: receipt} =
      delivered_offer!("routed", delivery_thread_ref: "thread:routed-origin")

    assert claim.episode.destination_thread_ref == "thread:routed"
    assert receipt["thread_ref"] == "thread:routed-origin"

    assert {:ok, %{publication: publication, status: :requested}} =
             PublicationCustody.request_review(review_request(offer, receipt))

    assert publication.offer_message_ref == receipt["message_ref"]
  end

  test "a review requested from a joined input's origin thread posts its review card there" do
    # Found live 2026-09-11: routing delivered a correction card to the joined
    # root's thread and the Save press was refused as "no longer current"; a
    # human sees the same.
    %{claim: claim, offer: offer, offer_receipt: receipt} =
      delivered_offer!("routed-card", delivery_thread_ref: "thread:routed-card-origin")

    assert claim.episode.destination_thread_ref == "thread:routed-card"

    assert {:ok, %{publication: publication}} =
             PublicationCustody.request_review(review_request(offer, receipt))

    assert publication.destination_thread_ref == "thread:routed-card-origin"

    assert {:ok, review_claim} = PublicationCustody.claim_next("publication:routed-card", 60)

    assert {:ok, frozen} =
             PublicationCustody.freeze_review_revision(
               publication.ref,
               review_claim.lease_ref,
               7
             )

    review =
      claim
      |> review_document()

    assert {:ok, _reviewed} =
             PublicationCustody.store_review(
               publication.ref,
               review_claim.lease_ref,
               frozen.review_generation,
               review,
               nil
             )

    assert {:ok, delivery_claim} =
             PublicationCustody.claim_next("publication:routed-card-delivery", 60)

    assert {:ok, review_delivery} =
             PublicationCustody.delivery_request(delivery_claim.publication)

    assert review_delivery.thread_ref == "thread:routed-card-origin"

    assert {:ok, review_receipt} =
             DeliveryReceipt.new(
               review_delivery.ref,
               "slack",
               claim.episode.destination_conversation_ref,
               "thread:routed-card-origin",
               "message:routed-reviewed"
             )

    assert {:ok, ready} =
             PublicationCustody.confirm_delivery(
               publication.ref,
               delivery_claim.lease_ref,
               review_receipt
             )

    assert ready.status == :reviewed

    # Approval is verified where the review card went, so the operator who
    # pressed Request review reads and approves in one thread.
    approval = %{
      actor_ref: "slack:user:U-operator",
      approval_ref: "interaction:routed-publish",
      occurred_at: DateTime.add(@now, 2, :second),
      publication_ref: publication.ref,
      target: %{
        conversation_ref: claim.episode.destination_conversation_ref,
        message_ref: "message:routed-reviewed",
        thread_ref: "thread:routed-card-origin",
        transport: "slack"
      }
    }

    assert {:ok, %{status: :approved}} = PublicationCustody.approve(approval)
  end

  test "a publication offer is not reviewable from a thread its card was never delivered to" do
    %{claim: claim, offer: offer, offer_receipt: receipt} =
      delivered_offer!("routed-elsewhere", delivery_thread_ref: "thread:routed-elsewhere-origin")

    elsewhere =
      put_in(
        review_request(offer, receipt),
        [:target, :thread_ref],
        claim.episode.destination_thread_ref
      )

    assert PublicationCustody.request_review(elsewhere) ==
             {:error, :publication_offer_delivery_mismatch}

    assert Repo.aggregate(Publication, :count, :id) == 0
  end

  test "crossed delivery controls and unpublishable review fail closed" do
    %{claim: claim, offer: offer, offer_receipt: offer_receipt} = delivered_offer!("closed")

    assert {:ok, %{publication: publication}} =
             PublicationCustody.request_review(review_request(offer, offer_receipt))

    assert {:ok, review_claim} = PublicationCustody.claim_next("publication:closed", 60)

    assert {:ok, frozen} =
             PublicationCustody.freeze_review_revision(
               publication.ref,
               review_claim.lease_ref,
               3
             )

    review =
      claim
      |> review_document()
      |> Map.merge(%{
        "gate" => "failed",
        "not_publishable_reasons" => ["gate_failed"],
        "candidate_retained" => true,
        "publishable" => false,
        "session_revision" => 3
      })

    assert {:ok, _ready} =
             PublicationCustody.store_review(
               publication.ref,
               review_claim.lease_ref,
               frozen.review_generation,
               review,
               nil
             )

    assert {:ok, delivery_claim} =
             PublicationCustody.claim_next("publication:closed-delivery", 60)

    assert delivery_claim.publication.id == publication.id
    assert {:ok, request} = PublicationCustody.delivery_request(delivery_claim.publication)

    assert {:ok, receipt} =
             DeliveryReceipt.new(
               request.ref,
               "slack",
               claim.episode.destination_conversation_ref,
               claim.episode.destination_thread_ref,
               "message:not-publishable"
             )

    assert {:ok, blocked} =
             PublicationCustody.confirm_delivery(
               publication.ref,
               delivery_claim.lease_ref,
               receipt
             )

    assert blocked.status == :blocked

    crossed = %{
      actor_ref: "slack:user:U-operator",
      approval_ref: "interaction:crossed",
      occurred_at: DateTime.add(@now, 3, :second),
      publication_ref: publication.ref,
      target: %{
        conversation_ref: claim.episode.destination_conversation_ref,
        message_ref: "message:someone-else",
        thread_ref: claim.episode.destination_thread_ref,
        transport: "slack"
      }
    }

    # A failed gate is not a shareable snapshot either, so the verdict answers
    # before the crossed control ever matters. The crossed-target fence itself
    # is proved on a candidate that IS shareable, below.
    assert PublicationCustody.approve(crossed) == {:error, :publication_not_publishable}
  end

  # 2026-09-28, #test: Coop refused the committed change with the gate failed on
  # a clean rebase and no policy findings, and the card posted into the task's
  # thread read "Gate: `failed` · Rebase: `clean`", "Candidate tree: `99baf303…`"
  # and "Blocked by: gate_failed". Two raw enums, an internal hash and a raw
  # code, and not a word on what the person could do about any of it.
  test "a refused review's card says why and what to do next in plain words" do
    %{claim: claim, offer: offer, offer_receipt: offer_receipt} = delivered_offer!("refused-card")

    assert {:ok, %{publication: publication}} =
             PublicationCustody.request_review(review_request(offer, offer_receipt))

    assert {:ok, review_claim} = PublicationCustody.claim_next("publication:refused-card", 60)

    assert {:ok, frozen} =
             PublicationCustody.freeze_review_revision(publication.ref, review_claim.lease_ref, 7)

    refusal =
      Map.take(
        PublicationFixture.harvested_refusal(),
        ~w(candidate_head candidate_tree gate not_publishable_reasons policy_findings publishable rebase)
      )

    review = claim |> review_document() |> Map.merge(refusal)

    assert {:ok, _ready} =
             PublicationCustody.store_review(
               publication.ref,
               review_claim.lease_ref,
               frozen.review_generation,
               review,
               nil
             )

    assert {:ok, delivery_claim} =
             PublicationCustody.claim_next("publication:refused-card:delivery", 60)

    assert {:ok, request} = PublicationCustody.delivery_request(delivery_claim.publication)
    assert {:ok, rendered} = Renderer.render(request.document)
    card = Jason.encode!(rendered)

    refute card =~ "gate_failed"
    refute card =~ review["candidate_tree"]
    refute card =~ "Gate: `"
    refute card =~ "Rebase: `"
    refute card =~ "trusted review details"

    assert rendered["text"] ==
             "The local change is not published: the repository's checks failed on the committed change."

    assert card =~ "The repository's checks failed on the committed change."
    assert card =~ "Reply in this thread to ask me to fix it"
    assert card =~ "*Review latest state* on the task card"
    assert card =~ "*Discard candidate*"
    refute card =~ "ryker_publish_draft"
  end

  test "review mutations reconcile exact generations, revisions, leases, job authority, and retained candidates" do
    %{claim: claim, offer: offer, offer_receipt: receipt} = delivered_offer!("review-fences")
    request = review_request(offer, receipt)

    assert {:ok, %{publication: publication}} = PublicationCustody.request_review(request)

    assert PublicationCustody.request_review(%{request | request_ref: "other-request"}) ==
             {:error, :publication_offer_already_requested}

    assert {:ok, review_claim} = PublicationCustody.claim_next("publication:fences", 60)
    assert {:ok, renewed} = PublicationCustody.renew(publication.ref, review_claim.lease_ref, 120)
    assert renewed.lease_ref == review_claim.lease_ref

    assert {:ok, deferred} =
             PublicationCustody.defer(
               publication.ref,
               review_claim.lease_ref,
               1,
               "coop_unavailable",
               "The review session is temporarily unavailable."
             )

    refute deferred.lease_ref

    Repo.update_all(
      from(saved in Publication, where: saved.id == ^publication.id),
      set: [next_attempt_at: @now]
    )

    assert {:ok, review_claim} = PublicationCustody.claim_next("publication:fences:retry", 60)

    assert {:ok, frozen} =
             PublicationCustody.freeze_review_revision(
               publication.ref,
               review_claim.lease_ref,
               7
             )

    assert {:ok, same} =
             PublicationCustody.freeze_review_revision(
               publication.ref,
               review_claim.lease_ref,
               7
             )

    assert same.id == frozen.id

    assert PublicationCustody.freeze_review_revision(
             publication.ref,
             review_claim.lease_ref,
             8
           ) == {:error, :publication_review_revision_conflict}

    assert PublicationCustody.advance_review_generation(
             publication.ref,
             review_claim.lease_ref,
             frozen.review_generation + 1
           ) == {:error, :publication_review_generation_stale}

    assert {:ok, advanced} =
             PublicationCustody.advance_review_generation(
               publication.ref,
               review_claim.lease_ref,
               frozen.review_generation
             )

    assert advanced.review_generation == 2
    assert advanced.review_expected_revision == nil

    assert {:ok, refrozen} =
             PublicationCustody.freeze_review_revision(
               publication.ref,
               review_claim.lease_ref,
               7
             )

    review = review_document(claim)

    assert PublicationCustody.store_review(
             publication.ref,
             review_claim.lease_ref,
             refrozen.review_generation + 1,
             review,
             nil
           ) == {:error, :publication_review_generation_stale}

    assert PublicationCustody.store_review(
             publication.ref,
             review_claim.lease_ref,
             refrozen.review_generation,
             %{review | "job_digest" => String.duplicate("b", 64)},
             nil
           ) == {:error, :publication_review_job_mismatch}

    assert PublicationCustody.store_review(
             publication.ref,
             review_claim.lease_ref,
             refrozen.review_generation,
             %{review | "candidate_retained" => false},
             nil
           ) == {:error, {:invalid_publication_review, :publishable}}

    assert {:ok, ready} =
             PublicationCustody.store_review(
               publication.ref,
               review_claim.lease_ref,
               refrozen.review_generation,
               review,
               nil
             )

    assert ready.status == :review_ready
  end

  test "operator retry is fenced to the exact deferred publication generation" do
    %{offer: offer, offer_receipt: receipt} = delivered_offer!("recover-retry")

    assert {:ok, %{publication: publication}} =
             PublicationCustody.request_review(review_request(offer, receipt))

    assert {:ok, active} = PublicationCustody.claim_next("publication:recover-active", 60)

    assert PublicationCustody.recover(publication.ref, :retry, 1) ==
             {:error, :publication_recovery_lease_active}

    assert {:ok, deferred} =
             PublicationCustody.defer(
               publication.ref,
               active.lease_ref,
               300,
               "coop_unavailable",
               "Coop did not answer."
             )

    assert {:ok, %{previous: previous, publication: recovered}} =
             PublicationCustody.recover(publication.ref, :retry, 1)

    assert previous == %{
             "last_error_code" => "coop_unavailable",
             "recovery_generation" => 1,
             "status" => "review_pending"
           }

    assert recovered.status == :review_pending
    assert recovered.recovery_generation == 2
    assert recovered.last_error_code == nil
    assert recovered.last_error_detail == nil
    assert %DateTime{} = recovered.next_attempt_at
    assert DateTime.compare(recovered.next_attempt_at, deferred.next_attempt_at) == :lt

    assert PublicationCustody.recover(publication.ref, :retry, 1) ==
             {:error, :publication_recovery_generation_stale}
  end

  # Andrew, 2026-09-28: "I clicked review latest state and now all actions are gone and I can't
  # do anything with the task?" Custody refused every recovery while the review held its lease,
  # so for the minutes Coop checked, a person could not even drop the change. A review changes
  # nothing outside Ryker, so a person's discard ends it; the review's every later write is
  # fenced by the lease it lost, while retry and update still wait for it.
  test "a person can discard a change while its review runs, and the review cannot write after" do
    %{offer: offer, offer_receipt: receipt} = delivered_offer!("discard-running-review")

    assert {:ok, %{publication: publication}} =
             PublicationCustody.request_review(review_request(offer, receipt))

    assert {:ok, running} = PublicationCustody.claim_next("publication:discard-running", 60)

    assert PublicationCustody.recover(publication.ref, :retry, 1) ==
             {:error, :publication_recovery_lease_active}

    assert {:ok, %{previous: %{"status" => "review_pending"}, publication: discarded}} =
             PublicationCustody.recover(publication.ref, :discard, 1)

    assert discarded.status == :discarded
    assert discarded.recovery_generation == 2
    assert discarded.lease_ref == nil
    assert discarded.next_attempt_at == nil

    assert PublicationCustody.renew(publication.ref, running.lease_ref, 60) ==
             {:error, :publication_lease_lost}

    assert PublicationCustody.freeze_review_revision(publication.ref, running.lease_ref, 7) ==
             {:error, :publication_lease_lost}

    assert Repo.get!(Publication, publication.id).status == :discarded
  end

  # A review phase can fail permanently: reconciliation reads its operation on the placement that
  # owns it, and once that placement is replaced no retry can ever clear the error. Before this,
  # review_pending had no update or discard clause, so the publication deferred once a minute
  # forever. Update must queue a fresh review generation, and only for a phase that actually failed.
  test "operator update queues a fresh review for a review phase no retry can clear" do
    %{offer: offer, offer_receipt: receipt} =
      delivered_offer!("recover-stuck-review")

    assert {:ok, %{publication: publication}} =
             PublicationCustody.request_review(review_request(offer, receipt))

    assert PublicationCustody.recover(publication.ref, :update, 1) ==
             {:error, :publication_recovery_not_allowed}

    assert {:ok, active} = PublicationCustody.claim_next("publication:recover-stuck", 60)

    assert {:ok, _deferred} =
             PublicationCustody.defer(
               publication.ref,
               active.lease_ref,
               300,
               "coop_session_replacement_required",
               ~s({:coop_session_replacement_required, "session", 1})
             )

    assert {:ok, %{previous: previous, publication: updated}} =
             PublicationCustody.recover(publication.ref, :update, 1)

    assert previous == %{
             "last_error_code" => "coop_session_replacement_required",
             "recovery_generation" => 1,
             "status" => "review_pending"
           }

    assert updated.status == :review_pending
    assert updated.review_generation == publication.review_generation + 1
    assert updated.recovery_generation == 2
    assert updated.review_expected_revision == nil
    assert updated.last_error_code == nil
    assert updated.last_error_detail == nil
    assert updated.lease_ref == nil
    assert %DateTime{} = updated.next_attempt_at

    assert PublicationCustody.recover(publication.ref, :update, 1) ==
             {:error, :publication_recovery_generation_stale}
  end

  test "operator update safely replaces only an unapproved review outcome" do
    reviewed = reviewed_publication!("recover-update", true)

    assert {:ok, %{publication: updated}} =
             PublicationCustody.recover(reviewed.ref, :update, 1)

    assert updated.status == :review_pending
    assert updated.review_generation == reviewed.review_generation + 1
    assert updated.recovery_generation == 2
    assert updated.review_expected_revision == nil
    assert updated.review_document == nil
    assert updated.review_patch == nil
    assert updated.review_delivery_receipt == nil
  end

  test "a first-publish race persists exact PR identity before recovery" do
    reviewed = reviewed_publication!("recover-first-publish-race", true)

    assert {:ok, %{publication: approved, status: :approved}} =
             PublicationCustody.approve(%{
               actor_ref: "slack:user:U-operator",
               approval_ref: "interaction:first-publish-race",
               occurred_at: @now,
               publication_ref: reviewed.ref,
               target: %{
                 conversation_ref: reviewed.destination_conversation_ref,
                 message_ref: reviewed.review_delivery_receipt["message_ref"],
                 thread_ref: reviewed.destination_thread_ref,
                 transport: reviewed.destination_transport
               }
             })

    assert approved.status == :publish_pending
    assert {:ok, claim} = PublicationCustody.claim_next("publication:first-race", 60)
    observed = String.duplicate("8", 40)
    candidate = String.duplicate("9", 40)

    receipt = %{
      "branch_ref" => "refs/heads/ryker/first-race",
      "candidate_commit_sha" => candidate,
      "github_repository" => "acme/ryker",
      "observed_head_sha" => observed,
      "pull_request_number" => 42,
      "pull_request_url" => "https://github.com/acme/ryker/pull/42",
      "repository" => "ryker"
    }

    assert {:ok, conflicted} =
             PublicationCustody.store_conflict(
               approved.ref,
               claim.lease_ref,
               :publication_branch_already_exists,
               receipt
             )

    assert conflicted.expected_remote_head_sha == observed
    assert conflicted.commit_sha == candidate
    assert conflicted.pull_request_number == 42
    assert conflicted.last_error_code == "publication_branch_already_exists"

    Repo.update_all(
      from(saved in Publication, where: saved.id == ^approved.id),
      set: [lease_expires_at: @now, next_attempt_at: @now]
    )

    assert PublicationCustody.claim_next("publication:must-not-retry", 60) == {:ok, nil}

    assert PublicationCustody.recover(approved.ref, :retry, 1) ==
             {:error, :publication_recovery_not_allowed}

    assert {:ok, %{publication: updated}} =
             PublicationCustody.recover(approved.ref, :update, 1)

    assert updated.status == :review_pending
    assert updated.expected_remote_head_sha == observed
    assert updated.pull_request_number == 42
    assert updated.review_document == nil
    assert updated.approval_ref == nil
  end

  for code <-
        ~w(publication_pull_request_mismatch publication_authorization_revoked publication_branch_has_closed_pull_request publication_refused) do
    @terminal_code code
    test "#{code} stops retries and remains discardable without update identity" do
      reviewed = reviewed_publication!("discard-unreconciled-first-publish", true)

      assert {:ok, %{publication: approved, status: :approved}} =
               PublicationCustody.approve(%{
                 actor_ref: "slack:user:U-operator",
                 approval_ref: "interaction:discard-unreconciled",
                 occurred_at: @now,
                 publication_ref: reviewed.ref,
                 target: %{
                   conversation_ref: reviewed.destination_conversation_ref,
                   message_ref: reviewed.review_delivery_receipt["message_ref"],
                   thread_ref: reviewed.destination_thread_ref,
                   transport: reviewed.destination_transport
                 }
               })

      assert {:ok, claim} = PublicationCustody.claim_next("publication:discard-unreconciled", 60)

      assert {:ok, conflicted} =
               PublicationCustody.defer(
                 approved.ref,
                 claim.lease_ref,
                 60,
                 @terminal_code,
                 "The worker refused publication."
               )

      assert is_nil(conflicted.expected_remote_head_sha)

      Repo.update_all(
        from(saved in Publication, where: saved.id == ^approved.id),
        set: [next_attempt_at: @now]
      )

      assert PublicationCustody.claim_next("publication:must-not-retry", 60) == {:ok, nil}

      assert PublicationCustody.recover(approved.ref, :retry, 1) ==
               {:error, :publication_recovery_not_allowed}

      assert {:ok, %{publication: discarded}} =
               PublicationCustody.recover(conflicted.ref, :discard, 1)

      assert discarded.status == :discarded
      assert discarded.recovery_generation == 2
      assert is_nil(discarded.expected_remote_head_sha)
    end
  end

  # 2026-09-30: both waiting publications came back publication_authorization_revoked, because
  # the grant still demanded the review's lapsed placement. Neither had a pull request head to
  # update, so Discard was the only way out of a change Andrew had approved. A refused grant ends
  # that publish attempt; reviewing again starts a new one under new keys.
  #
  # Coop answers a branch with someone else's closed pull request, and a refusal code this
  # Ryker does not know, the same way: final, publish to a new branch. The next recovery
  # generation names a new branch (`Ryker.Publication.Request`).
  for code <-
        ~w(publication_authorization_revoked publication_branch_has_closed_pull_request publication_refused) do
    @new_branch_code code
    test "#{code} can be reviewed again onto a new branch without a pull request head" do
      %{publication: approved} =
        PublicationFixture.approved!("refused-update-#{@new_branch_code}")

      assert {:ok, claim} = PublicationCustody.claim_next("publication:refused-grant", 60)
      assert claim.publication.id == approved.id

      assert {:ok, refused} =
               PublicationCustody.defer(
                 approved.ref,
                 claim.lease_ref,
                 60,
                 @new_branch_code,
                 "The worker refused publication."
               )

      assert is_nil(refused.expected_remote_head_sha)

      assert {:ok, %{publication: updated}} =
               PublicationCustody.recover(refused.ref, :update, refused.recovery_generation)

      assert updated.status == :review_pending
      assert updated.review_generation == refused.review_generation + 1
      assert updated.recovery_generation == refused.recovery_generation + 1
      assert updated.approval_ref == nil
      assert updated.review_document == nil
      assert updated.last_error_code == nil
    end
  end

  test "operator discard preserves an unapproved review outcome as evidence" do
    blocked = reviewed_publication!("recover-discard", false)

    assert {:ok, %{publication: discarded}} =
             PublicationCustody.recover(blocked.ref, :discard, 1)

    assert discarded.status == :discarded
    assert discarded.recovery_generation == 2
    assert discarded.review_document == blocked.review_document
    assert discarded.review_delivery_receipt == blocked.review_delivery_receipt

    assert PublicationCustody.recover(discarded.ref, :retry, 2) ==
             {:error, :publication_recovery_not_allowed}
  end

  test "operator recovery audit is atomic, idempotent, and request-fingerprinted" do
    publication = reviewed_publication!("recover-audit", false)
    publication_ref = publication.ref

    options = [
      actor_ref: "control-plane:operator",
      action_ref: "operator-action:publication-discard"
    ]

    assert {:ok,
            %{
              actor_ref: "control-plane:operator",
              outcome: %{
                "publication_ref" => ^publication_ref,
                "recovery_generation" => 2,
                "status" => "discarded"
              },
              status: :recorded
            }} = PublicationOperator.recover(publication.ref, :discard, 1, options)

    assert {:ok, %{status: :duplicate}} =
             PublicationOperator.recover(publication.ref, :discard, 1, options)

    assert PublicationOperator.recover(publication.ref, :update, 1, options) ==
             {:error, :operator_action_conflict}
  end

  test "publication custody public boundaries fail closed before queue mutation" do
    assert PublicationCustody.request_review(%{}) ==
             {:error, {:invalid_publication_review, :fields}}

    assert PublicationCustody.request_review(actor_ref: "a", actor_ref: "b") ==
             {:error, {:invalid_publication_review, :fields}}

    assert PublicationCustody.approve(%{}) ==
             {:error, {:invalid_publication_approval, :fields}}

    valid_review = %{
      actor_ref: "actor",
      occurred_at: @now,
      record_ref: "record",
      request_ref: "request",
      target: %{
        conversation_ref: "conversation",
        message_ref: "message",
        thread_ref: nil,
        transport: "slack"
      }
    }

    assert PublicationCustody.request_review(%{valid_review | occurred_at: "now"}) ==
             {:error, {:invalid_publication, :occurred_at}}

    assert PublicationCustody.request_review(%{valid_review | target: :invalid}) ==
             {:error, {:invalid_publication_target, :fields}}

    assert PublicationCustody.request_review(put_in(valid_review, [:target, :thread_ref], "")) ==
             {:error, {:invalid_publication, :thread_ref}}

    assert PublicationCustody.request_review(valid_review) ==
             {:error, :publication_offer_not_found}

    assert PublicationCustody.approve(%{
             actor_ref: "actor",
             approval_ref: "approval",
             occurred_at: @now,
             publication_ref: "publication:missing",
             target: valid_review.target
           }) == {:error, :publication_not_found}

    assert PublicationCustody.claim_next("", 0) ==
             {:error, {:invalid_publication, :worker_ref}}

    assert PublicationCustody.freeze_review_revision("publication", "lease", 0) ==
             {:error, {:invalid_publication, :review_expected_revision}}

    assert PublicationCustody.advance_review_generation("publication", "lease", 0) ==
             {:error, {:invalid_publication, :review_generation}}

    assert PublicationCustody.store_review("publication", "lease", 0, %{}, nil) ==
             {:error, {:invalid_publication, :review_generation}}

    assert PublicationCustody.renew("publication", "lease", 0) ==
             {:error, {:invalid_publication, :lease_seconds}}

    assert PublicationCustody.defer("publication", "lease", 0, "", "") ==
             {:error, {:invalid_publication, :retry_seconds}}

    assert PublicationCustody.store_publication("publication:missing", "lease", %{}) ==
             {:error, :publication_not_found}

    assert PublicationCustody.confirm_delivery("publication:missing", "lease", %{}) ==
             {:error, {:invalid_work_delivery_receipt, :fields}}

    assert PublicationCustody.delivery_request(%{}) ==
             {:error, :publication_delivery_not_pending}

    assert PublicationCustody.recover("publication", :unknown, 1) ==
             {:error, {:invalid_publication, :recovery_action}}

    assert PublicationCustody.recover("publication", :retry, 0) ==
             {:error, {:invalid_publication, :recovery_generation}}

    assert PublicationOperator.recover("publication", :retry, 1, []) ==
             {:error, {:invalid_publication_recovery, :options}}

    assert PublicationOperator.recover(:publication, :retry, 1,
             actor_ref: "operator",
             action_ref: "operator-action:retry"
           ) == {:error, {:invalid_publication_recovery, :publication_ref}}
  end

  # Every confirmed coding task used to stop here and ask a person to press
  # "Create draft PR" on a candidate the host had already reviewed under the
  # authority that person granted when they confirmed the task. The click bought
  # nothing: it could not change the candidate, the repository or the scope.
  test "a reviewed candidate under a confirmed task's own grant becomes a draft with no click" do
    %{claim: claim, publication: publication} =
      task_reviewed_publication!("auto-draft", confirmed_repository: "ryker")

    assert publication.status == :publish_pending,
           "an authorized reviewed candidate must not wait for a publication click"

    assert publication.approval_ref == "host:publication:draft:#{publication.id}"
    assert publication.approved_by_actor_ref == "slack:user:U-confirmer"
    assert publication.approved_at

    # The grant is the person's, carried from the task they confirmed. Nothing
    # here is a merge, deployment or cross-repository permission.
    assert publication.repository == "ryker"

    assert {:ok, publish_claim} = PublicationCustody.claim_next("publication:auto-draft", 60)
    assert publish_claim.publication.id == publication.id

    # A replayed operator approval reconciles to the same publication instead of
    # opening a second pull request for the same work.
    assert {:ok, %{status: :duplicate, publication: same}} =
             PublicationCustody.approve(%{
               actor_ref: "slack:user:U-confirmer",
               approval_ref: publication.approval_ref,
               occurred_at: publication.approved_at,
               publication_ref: publication.ref,
               target: %{
                 conversation_ref: claim.episode.destination_conversation_ref,
                 message_ref: publication.review_delivery_receipt["message_ref"],
                 thread_ref: claim.episode.destination_thread_ref,
                 transport: "slack"
               }
             })

    assert same.id == publication.id

    assert [_one] =
             Repo.all(from(p in Publication, where: p.episode_id == ^claim.episode.id))
  end

  test "a revoked or differently scoped task grant leaves publication to a person" do
    %{publication: revoked} =
      task_reviewed_publication!("revoked-grant",
        confirmed_repository: "ryker",
        task_status: :superseded
      )

    assert revoked.status == :reviewed
    assert revoked.approval_ref == nil

    %{publication: crossed} =
      task_reviewed_publication!("crossed-grant", confirmed_repository: "other-service")

    assert crossed.status == :reviewed,
           "a task confirmed for another repository grants nothing here"

    assert crossed.approval_ref == nil

    %{publication: unconfirmed} = task_reviewed_publication!("no-task", confirmed_repository: nil)
    assert unconfirmed.status == :reviewed
    assert unconfirmed.approval_ref == nil
  end

  test "an operator's discard is the last word on publishing that candidate" do
    %{claim: claim, publication: blocked} =
      task_reviewed_publication!("no-pr",
        confirmed_repository: nil,
        gate: "startup_error"
      )

    # Checks could not run and no task granted a draft, so the safe snapshot
    # is offered to a person.
    assert blocked.status == :blocked
    assert blocked.approval_ref == nil
    assert blocked.review_document["candidate_retained"]

    assert {:ok, %{publication: discarded}} =
             PublicationCustody.recover(blocked.ref, :discard, blocked.recovery_generation)

    assert discarded.status == :discarded

    approval = %{
      actor_ref: "slack:user:U-confirmer",
      approval_ref: "interaction:publish:no-pr",
      occurred_at: DateTime.add(@now, 3, :second),
      publication_ref: blocked.ref,
      target: %{
        conversation_ref: claim.episode.destination_conversation_ref,
        message_ref: blocked.review_delivery_receipt["message_ref"],
        thread_ref: claim.episode.destination_thread_ref,
        transport: "slack"
      }
    }

    assert PublicationCustody.approve(approval) == {:error, :publication_not_reviewed}
    assert Repo.get!(Publication, blocked.id).status == :discarded
  end

  # Andrew, 2026-10-01, after clicking Update draft PR on PR #2 for one README
  # line in a repository with no checks: "Nobody should be clicking to update
  # draft pr manually". Confirming the task granted its draft; a change whose
  # checks could not run goes to that draft too, marked unverified on the PR
  # and the card. A draft merges and deploys nothing.
  test "a change whose checks could not run reaches the task's draft PR with no click" do
    %{publication: publication} =
      task_reviewed_publication!("checks-unavailable-granted",
        confirmed_repository: "ryker",
        gate: "startup_error"
      )

    assert publication.status == :publish_pending,
           "an unverified change under the task's own grant must not wait for a click"

    assert publication.approval_ref == "host:publication:draft:#{publication.id}"
    assert publication.approved_by_actor_ref == "slack:user:U-confirmer"
    refute Review.publishable?(publication.review_document)
    assert Review.draft_shareable?(publication.review_document)
    assert PublicationCustody.publication_authority(publication) == {:ok, nil}
  end

  # A load-test metrics change had a saved commit and passing focused tests,
  # but full checks exhausted the worker and the requester had to keep retrying.
  test "a committed task with only local verification blocked goes to review by itself" do
    %{claim: claim} = task_episode!("local-checks-exhausted")
    %{claim: work, turn: turn} = blocked_candidate!(claim, "local-checks-exhausted")
    publish_blocked_draft!(work, turn)

    assert Repo.get!(Episodes.Episode, work.episode.id).state == :working
  end

  # A single blocked check was reported three times. Publishing the draft
  # resumed the delivered blocker and passing CI queued another report.
  test "a draft and its passing checks update the task card without repeating a delivered blocker" do
    suffix = "carded-local-check"
    %{episode: episode, card: card, publication: publication} = card_with_passing_checks!(suffix)
    assert Repo.reload!(episode).queued_input_refs == []
    assert Custody.claim_next(suffix, 60, :work) == {:ok, nil}
    assert {:ok, projection} = Ryker.Slack.TaskCardProjection.build(card)
    task = projection.document["task_card"]
    assert task["status"] == "blocked"
    assert task["publication"]["pull_request_url"] == publication.pull_request_url
    assert Enum.find(task["stages"], &(&1["stage"] == "ci"))["state"] == "completed"
  end

  # The only card carrying a published draft and three passing checks lost
  # every stage when Ryker could no longer attest to the original task text.
  test "same-thread publication receipts survive an unavailable source without exposing its text" do
    %{card: card, publication: publication, session: session} =
      card_with_passing_checks!("withheld-task")

    session
    |> Repo.reload!()
    |> Ecto.Changeset.change(source_exposure_count: nil, knowledge_exposure_count: nil)
    |> Repo.update!()

    assert {:ok, projection} = Ryker.Slack.TaskCardProjection.build(card)
    task = projection.document["task_card"]
    assert task["repository"] == publication.github_repository
    assert task["repository_url"] == "https://github.com/acme/ryker"
    assert task["status"] == "blocked"
    stages = Map.new(task["stages"], &{&1["stage"], &1})
    assert stages["implementation"]["state"] == "completed"
    assert stages["self_review"]["state"] == "failed"
    assert stages["draft_pr"]["url"] == publication.pull_request_url
    assert stages["ci"]["state"] == "completed"
    assert stages["ci"]["detail"] == "3/3"
    assert task["title"] == "Engineering task"
    assert task["request"] == nil
    assert task["publication"] == nil
    assert task["controls"] -- ~w(stop close timeline) == []
    assert Enum.all?(task["stages"], &(&1["subtasks"] == [] and is_nil(&1["reason"])))
    assert {:ok, rendered} = Renderer.render(projection.document)
    slack = Jason.encode!(rendered)
    assert slack =~ publication.pull_request_url
    assert slack =~ "3/3"
    refute slack =~ "withheld-task"
    refute slack =~ "exhausted the worker"
    refute slack =~ "Run the full check"

    for other <- [
          %{card | channel_ref: "COTHER"},
          %{card | thread_ref: "different"},
          %{card | episode_id: Ecto.UUID.generate()},
          %{card | message_ref: nil}
        ] do
      assert {:ok, hidden} = Ryker.Slack.TaskCardProjection.build(other)
      neutral = hidden.document["task_card"]
      assert neutral["repository_url"] == nil
      assert Enum.all?(neutral["stages"], &(&1["state"] == "unknown"))
    end
  end

  defp insert_card!(task, episode, availability) do
    ["slack", workspace, channel] = String.split(episode.destination_conversation_ref, ":")

    Repo.insert!(%Ryker.Slack.TaskCard{
      record_id: task.id,
      episode_id: episode.id,
      ref: "task-card:#{task.id}",
      workspace_ref: workspace,
      channel_ref: channel,
      thread_ref:
        if(availability == :other_thread,
          do: "different",
          else: episode.destination_thread_ref
        ),
      message_ref: if(availability != :pending, do: "1787832001.000200"),
      last_error_code: if(availability == :blocked, do: "slack_api_error"),
      status: if(availability == :blocked, do: :blocked, else: :active)
    })
  end

  defp card_with_passing_checks!(suffix) do
    %{claim: claim, task: task} = task_episode!(suffix)
    %{claim: work, turn: turn} = blocked_candidate!(claim, suffix)
    episode = Repo.reload!(work.episode)
    card = insert_card!(task, episode, :delivered)
    publication = publish_blocked_draft!(work, turn)
    assert Repo.reload!(episode).owner_ref == episode.owner_ref
    assert {:ok, poll} = Followups.claim_poll(suffix, 60)

    status = %{
      "base_ref" => "main",
      "checks_failed" => 0,
      "checks_passed" => 3,
      "checks_state" => "passing",
      "checks_total" => 3,
      "checks_url" => "#{publication.pull_request_url}/checks",
      "draft" => true,
      "head_ref" => String.replace_prefix(publication.branch_ref, "refs/heads/", ""),
      "head_sha" => publication.commit_sha,
      "merge_sha" => nil,
      "merged" => false,
      "merged_at" => nil,
      "number" => publication.pull_request_number,
      "state" => "open",
      "url" => publication.pull_request_url
    }

    assert {:ok, _} = Followups.store_poll(publication.ref, poll.lease_ref, status)
    assert {:ok, delivery} = Followups.claim_delivery(suffix, 60)

    assert {:ok, %{event: %{wakeup_state: :none}, receipt: receipt}} =
             Ryker.Publication.FollowupExecutor.run_delivery(delivery,
               adapters: %{"slack" => :unused},
               api: Ryker.Publication.GitHubStatus,
               client: nil
             )

    assert receipt["message_ref"] == card.message_ref
    %{episode: episode, card: card, publication: publication, session: claim.session}
  end

  defp publish_blocked_draft!(work, turn) do
    assert Episodes.Episode.verification_blocked?(Repo.get!(Episodes.Episode, work.episode.id))
    refute Repo.exists?(Publication.Query.by_episode_id(work.episode.id))

    assert {:ok, %{publication: publication} = review_claim} =
             PublicationCustody.claim_next("publication:recover-checks", 60)

    assert publication.review_request_ref == "task-readiness:#{turn.id}"
    assert publication.status == :review_pending
    assert publication.body =~ "Local verification is incomplete."
    assert publication.body =~ String.duplicate("a", 40)
    refute publication.body =~ "exhausted the worker"

    assert PublicationCustody.claim_next("publication:recover-again", 60) == {:ok, nil}
    assert Repo.aggregate(Publication.Query.by_episode_id(work.episode.id), :count) == 1

    review =
      review_document(work)
      |> Map.merge(%{
        "source_head" => String.duplicate("a", 40),
        "gate" => "startup_error",
        "not_publishable_reasons" => ["gate_startup_error"],
        "publishable" => false
      })

    assert {:ok, _frozen} =
             PublicationCustody.freeze_review_revision(publication.ref, review_claim.lease_ref, 7)

    assert {:ok, %Publication{status: :review_ready}} =
             PublicationCustody.store_review(
               publication.ref,
               review_claim.lease_ref,
               1,
               review,
               nil
             )

    assert {:ok, review_result} = PublicationCustody.claim_next("publication:review-result", 60)

    assert {:ok, %Publication{status: :publish_pending} = approved} =
             PublicationCustody.settle_task_phase(publication.ref, review_result.lease_ref)

    assert PublicationCustody.publication_authority(approved) == {:ok, nil}

    assert {:ok, publish} = PublicationCustody.claim_next("publication:create-draft", 60)

    receipt = %{
      "branch_ref" => "refs/heads/ryker/#{publication.id}",
      "candidate_tree" => review["candidate_tree"],
      "commit_sha" => review["candidate_head"],
      "pull_request_number" => 91,
      "pull_request_url" => "https://github.com/acme/ryker/pull/91",
      "repository" => "ryker"
    }

    assert {:ok, _published} =
             PublicationCustody.store_publication(publication.ref, publish.lease_ref, receipt)

    assert {:ok, result_claim} = PublicationCustody.claim_next("publication:draft-result", 60)

    assert {:ok, %Publication{status: :published} = published} =
             PublicationCustody.settle_task_phase(publication.ref, result_claim.lease_ref)

    assert Repo.exists?(Followup.Query.by_publication_id(publication.id))
    published
  end

  test "a saved update parked at local verification on an existing PR still goes to review" do
    # Ryker can save the implementation before discovering the lack of a local
    # check. That must not leave the task waiting on the staging step forever.
    suffix = "existing-pr-local-check-blocked"
    %{claim: claim} = task_episode!(suffix)
    target = Ryker.Fixtures.GitHubActions.publication_target()
    session = claim.session |> Ecto.Changeset.change(publication_target: target) |> Repo.update!()
    %{turn: turn} = blocked_candidate!(%{claim | session: session}, suffix)

    assert {:ok, %{publication: publication, session: %{publication_target: ^target}}} =
             PublicationCustody.claim_next("publication:ci-only-blocked", 60)

    assert publication.review_request_ref == "task-readiness:#{turn.id}"
    assert publication.status == :review_pending
  end

  # A configured gate used to skip the review that could actually run it.
  # The selected PR then got neither the verified fix nor a check decision.
  test "a saved fix for an existing PR queues independent review with a configured check" do
    suffix = "configured-target-check"
    %{claim: claim} = task_episode!(suffix)
    target = Ryker.Fixtures.GitHubActions.publication_target()

    job =
      put_in(claim.session.worker_job_document, ["check", "argv"], ["./run", "gate", "review"])

    {:ok, digest} = Ryker.CoopFleet.JobSpec.digest(job)

    session =
      claim.session
      |> Ecto.Changeset.change(
        publication_target: target,
        worker_job_document: job,
        worker_job_digest: digest
      )
      |> Repo.update!()

    %{turn: turn} = blocked_candidate!(%{claim | session: session}, suffix, checkpoint: "2")

    assert {:ok, %{publication: review, session: %{publication_target: ^target}}} =
             PublicationCustody.claim_next("publication:configured-check", 60)

    assert review.review_request_ref == "task-readiness:#{turn.id}"
    assert review.status == :review_pending
    assert is_nil(review.approval_ref)
    assert PublicationRequest.new(review) == {:error, :publication_not_approved}
  end

  # A repair can save a new commit and then hit the same local blocker.
  # Its prior refusal held the new version forever, even with rounds left.
  test "a repair parked on local checks sends only a changed candidate back for review" do
    for {scenario, checkpoint} <- [unchanged: "2", exhausted: "d", changed: "a"] do
      suffix = "repair-check-#{scenario}"
      %{claim: claim} = task_episode!(suffix)
      %{claim: first} = corrected_candidate!(claim, suffix, "one", checkpoint: "2")
      publication = Repo.get_by!(Publication, episode_id: claim.episode.id)

      if scenario == :exhausted do
        publication |> Publication.Changeset.update(%{fix_rounds: 3}) |> Repo.update!()
      end

      refused =
        review_task_publication!(publication, first, suffix, "one",
          gate: "failed",
          reasons: ["gate_failed"]
        )

      assert refused.status == :blocked

      expected_round = if scenario != :exhausted, do: refused.review_generation
      assert refused.fix_review_generation == expected_round

      %{turn: turn} = blocked_candidate!(first, suffix, checkpoint: checkpoint, resume: true)
      result = PublicationCustody.claim_next("publication:#{suffix}", 60)

      if scenario != :changed do
        assert result == {:ok, nil}
        refute Repo.get_by(Records.Record, turn_id: turn.id, kind: "publication_offer")
      else
        assert {:ok, %{publication: next}} = result
        assert next.id == refused.id
        assert next.review_request_ref == "task-readiness:#{turn.id}"
        assert next.status == :review_pending
        assert next.review_generation == refused.review_generation + 1
        assert next.fix_rounds == 1
        assert is_nil(next.approval_ref)
      end
    end
  end

  # A maintainer who asked to keep trying lost the new fix if its own local
  # check also failed. The closed offer belongs to the old version only.
  test "a maintainer-requested repair can return a new saved commit for review" do
    suffix = "requested-check-repair"
    %{claim: claim} = task_episode!(suffix)
    %{claim: first} = corrected_candidate!(claim, suffix, "one")
    publication = Repo.get_by!(Publication, episode_id: claim.episode.id)

    ready =
      review_task_publication!(publication, first, suffix, "one",
        gate: "startup_error",
        reasons: ["gate_startup_error"],
        settle: false
      )

    target =
      Ryker.Fixtures.GitHubActions.publication_target(%{
        "head_commit" => ready.review_document["parent_head"]
      })

    Ryker.Fixtures.PushOffer.place_review!(ready, target)
    assert {:ok, delivery} = PublicationCustody.claim_next("publication:review-failed", 60)
    assert {:ok, blocked} = PublicationCustody.settle_task_phase(ready.ref, delivery.lease_ref)
    assert blocked.status == :blocked
    assert is_nil(blocked.fix_review_generation)
    corrected_candidate!(first, suffix, "report", resume: true, publication: false)

    offer =
      Repo.get_by!(Ryker.GitHub.PushOffer, publication_id: blocked.id)
      |> Ryker.GitHub.PushOffer.Changeset.update(%{
        status: :open,
        offered_at: Repo.now!(),
        comment_id: 101
      })
      |> Repo.update!()

    actor = %{id: 70, login: "reviewer"}
    assert Ryker.GitHub.PushOffers.decide(offer, :keep_trying, actor) == :ok
    %{turn: turn} = blocked_candidate!(first, suffix, checkpoint: "9", resume: true)

    assert Ryker.GitHub.PushOffers.completed_repair_generation(blocked, turn) ==
             {:ok, blocked.recovery_generation + 1}

    assert {:ok, %{publication: next}} =
             PublicationCustody.claim_next("publication:requested", 60)

    assert next.id == blocked.id
    assert next.review_request_ref == "task-readiness:#{turn.id}"
    assert next.status == :review_pending
    assert is_nil(next.approval_ref)
    assert Repo.reload!(offer).status == :closed
  end

  # A review reply said the tests were removed, but 185 deleted lines stayed
  # in a saved commit when a dependency exception expired on the old base.
  test "a blocked local check on a saved correction still updates the task's open PR" do
    suffix = "blocked-pr-correction"
    %{claim: claim} = task_episode!(suffix)
    %{claim: first} = corrected_candidate!(claim, suffix, "one", checkpoint: "2")
    published = publish_task_publication!(first, suffix, "one")

    body =
      "Remove the added demo alert tests and module-output assertions as requested in review."

    %{claim: work, turn: turn} =
      blocked_candidate!(first, suffix,
        checkpoint: "a",
        source: %{
          "selected_commit" => published.commit_sha,
          "admitted_tree" => published.review_document["candidate_tree"]
        },
        check: %{"authority" => "repository_write", "writable_repository" => "ryker"},
        detail: "The required full tooling gate remains failed.",
        candidate: %{
          "message" =>
            "Removed the added demo alert tests requested in [#91](https://github.com/acme/ryker/pull/91), " <>
              "keeping the alert fix unchanged. Infrastructure and existing demo checks passed; " <>
              "the tooling gate stopped on an unchanged dependency exception that expired December 13.",
          "pull_request_body" => body
        }
      )

    assert {:ok, %{publication: pending, lease_ref: lease}} =
             PublicationCustody.claim_next("publication:review-correction", 60)

    assert pending.id == published.id
    assert pending.status == :review_pending
    assert pending.review_generation == published.review_generation + 1
    assert pending.review_request_ref == "task-readiness:#{turn.id}"
    assert pending.body =~ body
    assert is_nil(pending.approval_ref)
    assert {:ok, _frozen} = PublicationCustody.freeze_review_revision(pending.ref, lease, 7)

    review =
      Map.merge(review_document(work), %{
        "source_head" => String.duplicate("a", 40),
        "source_tree" => String.duplicate("c", 40),
        "candidate_head" => String.duplicate("9", 40),
        "candidate_tree" => String.duplicate("8", 40)
      })

    assert {:ok, _ready} =
             PublicationCustody.store_review(
               pending.ref,
               lease,
               pending.review_generation,
               review,
               nil
             )

    assert {:ok, result} = PublicationCustody.claim_next("publication:correction-reviewed", 60)

    assert {:ok, %Publication{status: :publish_pending} = approved} =
             PublicationCustody.settle_task_phase(pending.ref, result.lease_ref)

    assert {:ok, request} = PublicationRequest.new(approved)
    assert request.existing_pull_request["number"] == published.pull_request_number
    assert request.existing_pull_request["ref"] == published.branch_ref
    assert request.existing_pull_request["head_commit"] == published.commit_sha
    assert request.review["candidate_head"] == review["candidate_head"]

    repositories = %{"ryker" => %{base_branch: "main", branch_prefix: "ryker"}}
    assert {:ok, push} = PublicationRequest.worker_body(request, repositories)
    assert push["expected_head"] == published.commit_sha
    assert push["candidate_head"] == review["candidate_head"]
  end

  # A fresh rebase request on a two-week-old PR was refused on its first
  # check. Three repairs spent on an older candidate left it no retry.
  test "a new rebase request gets its own bounded repairs on the same PR" do
    suffix = "fresh-review-repairs"
    %{claim: claim} = task_episode!(suffix)
    %{claim: first} = corrected_candidate!(claim, suffix, "one", checkpoint: "2")

    published =
      publish_task_publication!(first, suffix, "one")
      |> Publication.Changeset.update(%{fix_rounds: 3, recheck_rounds: 3})
      |> Repo.update!()

    admit_rebase_request!(published)
    %{claim: work} = corrected_candidate!(first, suffix, "rebase", checkpoint: "a", resume: true)
    next = Repo.reload!(published)
    assert next.review_generation == published.review_generation + 1
    assert next.branch_ref == published.branch_ref
    assert next.pull_request_number == published.pull_request_number
    assert {next.fix_rounds, next.recheck_rounds} == {0, 0}

    blocked =
      review_task_publication!(next, work, suffix, "rebase",
        gate: "failed",
        reasons: ["gate_failed"]
      )

    assert blocked.fix_review_generation == next.review_generation
    assert blocked.fix_rounds == 1
    corrected_candidate!(work, suffix, "repair", checkpoint: "b", resume: true)
    repair = Repo.reload!(blocked)
    assert repair.review_generation == blocked.review_generation + 1
    assert repair.fix_rounds == 1
  end

  test "a request that leaves the PR unchanged cannot renew repairs for a later turn" do
    suffix = "unchanged-review-repairs"
    %{claim: claim} = task_episode!(suffix)
    %{claim: first} = corrected_candidate!(claim, suffix, "one", checkpoint: "2")

    published =
      publish_task_publication!(first, suffix, "one")
      |> Publication.Changeset.update(%{fix_rounds: 3, recheck_rounds: 3})
      |> Repo.update!()

    admit_rebase_request!(published)

    %{claim: answer} =
      corrected_candidate!(first, suffix, "answer", checkpoint: "2", resume: true)

    assert Repo.reload!(published).review_generation == published.review_generation

    corrected_candidate!(answer, suffix, "other", checkpoint: "b")
    next = Repo.reload!(published)
    assert next.review_generation == published.review_generation + 1
    assert {next.fix_rounds, next.recheck_rounds} == {3, 3}
  end

  # A late inline request could wake the task, then strand the saved fix
  # at the first local check because automatic polling had already ended.
  for scenario <- [:current, :unrelated, :moved] do
    test "a parked correction needs selected feedback on the published head (#{scenario})" do
      assert_parked_correction(unquote(scenario))
    end
  end

  defp assert_parked_correction(scenario) do
    suffix = "expired-inline-#{scenario}"
    %{claim: claim} = task_episode!(suffix)
    %{claim: first} = corrected_candidate!(claim, suffix, "one", checkpoint: "2")
    published = publish_task_publication!(first, suffix, "one")
    parked = ~U[9999-01-01 00:00:00.000000Z]

    Repo.update_all(from(f in Followup, where: f.publication_id == ^published.id),
      set: [pr_state: :expired, next_poll_at: parked]
    )

    head = if scenario == :moved, do: String.duplicate("d", 40), else: published.commit_sha
    admit_inline_feedback!(published, head)

    if scenario == :unrelated do
      corrected_candidate!(first, suffix, "reply", resume: true, publication: false)
    end

    %{turn: turn} =
      blocked_candidate!(first, suffix, checkpoint: "9", resume: scenario != :unrelated)

    result = PublicationCustody.claim_next("publication:#{suffix}", 60)

    if scenario == :current do
      assert {:ok, %{publication: next}} = result
      assert next.id == published.id
      assert next.review_request_ref == "task-readiness:#{turn.id}"
      assert next.status == :review_pending
      assert next.commit_sha == published.commit_sha
      assert next.pull_request_number == published.pull_request_number
      assert is_nil(next.approval_ref)
    else
      assert result == {:ok, nil}
      refute Repo.get_by(Records.Record, turn_id: turn.id, kind: "publication_offer")
    end

    assert %{pr_state: :expired, next_poll_at: ^parked} =
             Repo.get_by!(Followup, publication_id: published.id)
  end

  defp admit_inline_feedback!(published, head) do
    admit_feedback!(
      published,
      "pull_request_review_comment",
      "Remove those tests, they are dead weight, this PR should be single line change",
      %{
        "pull_request" => %{
          "number" => published.pull_request_number,
          "state" => "open",
          "head" => %{"sha" => head}
        }
      }
    )
  end

  defp admit_rebase_request!(published) do
    admit_feedback!(
      published,
      "issue_comment",
      "Ryker, rebase this PR onto main and verify the result",
      %{"issue" => %{"number" => published.pull_request_number, "pull_request" => %{}}}
    )
  end

  defp admit_feedback!(published, event_name, body, subject) do
    {:ok, binding} =
      GitHub.Binding.new(
        name: "github-main",
        installation_id: 41,
        repository_full_name: published.github_repository,
        repository_id: 99,
        ryker_actor_id: 99
      )

    payload =
      Map.merge(subject, %{
        "action" => "created",
        "comment" => %{
          "body" => body,
          "id" => 7_002,
          "created_at" => DateTime.to_iso8601(Repo.now!())
        },
        "installation" => %{"id" => 41},
        "repository" => %{"full_name" => published.github_repository, "id" => 99},
        "sender" => %{"id" => 8, "type" => "User", "login" => "reviewer"}
      })

    event = %{
      delivery_ref: "inline-#{published.id}",
      event_name: event_name,
      event_ref: "github-body:" <> Ryker.CanonicalJSON.digest(payload),
      payload: payload
    }

    assert {:ok, input} = GitHub.Input.normalize(event, binding)
    assert {:ok, %{event: feedback}} = Followups.observe_github_feedback(input)
    assert {:ok, claim} = Followups.claim_delivery("inline-feedback", 60)
    assert claim.event.id == feedback.id

    assert {:ok, %{wakeup_state: :admitted}} =
             Followups.admit_wakeup(feedback.ref, claim.lease_ref)
  end

  test "a blocked check requires a changed commit, a current open PR and a live session" do
    for {state, checkpoint} <- [
          unchanged: "1",
          closed: "2",
          merged: "2",
          stale: "2",
          closed_session: "2"
        ] do
      suffix = "blocked-pr-#{state}"
      %{claim: claim} = task_episode!(suffix)
      %{claim: first} = corrected_candidate!(claim, suffix, "one", checkpoint: "1")
      published = publish_task_publication!(first, suffix, "one")

      %{turn: turn} = blocked_candidate!(first, suffix, checkpoint: checkpoint)

      if state in [:closed, :merged, :stale] do
        {1, _rows} =
          Repo.update_all(from(f in Followup, where: f.publication_id == ^published.id),
            set: [pr_state: state]
          )
      end

      if state == :stale do
        published
        |> Publication.Changeset.update(%{expected_remote_head_sha: String.duplicate("d", 40)})
        |> Repo.update!()
      end

      if state == :closed_session do
        {1, _rows} =
          Repo.update_all(from(s in Session, where: s.id == ^turn.session_id),
            set: [closed_at: @now]
          )
      end

      assert PublicationCustody.claim_next("publication:#{suffix}", 60) == {:ok, nil}
      refute Repo.get_by(Records.Record, turn_id: turn.id, kind: "publication_offer")
      assert Repo.get!(Publication, published.id).review_generation == published.review_generation
    end
  end

  test "a draft needs a saved implementation with only local checks remaining" do
    for {suffix, options} <- [
          {"unfinished-implementation", [implemented: false]},
          {"blocked-code-repair", [goal_kind: "engineering"]},
          {"check-in-another-repository",
           [check: %{"authority" => "repository_write", "writable_repository" => "coop"}]},
          {"incomplete-independent-check", [independent_check: true]},
          {"missing-checkpoint", [checkpoint: nil]},
          {"base-checkpoint", [checkpoint: "b"]}
        ] do
      %{claim: claim} = task_episode!(suffix)
      %{claim: work} = blocked_candidate!(claim, suffix, options)

      assert PublicationCustody.claim_next("publication:#{suffix}", 60) == {:ok, nil}
      refute Repo.exists?(Publication.Query.by_episode_id(work.episode.id))
    end
  end

  test "a review of a different commit or the original source tree cannot publish the draft" do
    source = %{
      "admitted_tree" => String.duplicate("3", 40),
      "selected_commit" => String.duplicate("b", 40)
    }

    for {suffix, options, reviewed_head} <- [
          {"wrong-head", [], "2"},
          {"unchanged-source-tree", [source: source], "a"}
        ] do
      %{claim: claim} = task_episode!(suffix)
      %{claim: work} = blocked_candidate!(claim, suffix, options)

      assert {:ok, %{publication: publication, lease_ref: lease}} =
               PublicationCustody.claim_next("publication:#{suffix}", 60)

      assert {:ok, _frozen} = PublicationCustody.freeze_review_revision(publication.ref, lease, 7)
      review = Map.put(review_document(work), "source_head", String.duplicate(reviewed_head, 40))

      assert {:ok, ready} =
               PublicationCustody.store_review(publication.ref, lease, 1, review, nil)

      assert ready.review_document == review
      assert ready.last_error_code == "publication_source_changed"

      assert {:ok, result} = PublicationCustody.claim_next("publication:#{suffix}:result", 60)

      assert {:ok, blocked} =
               PublicationCustody.settle_task_phase(publication.ref, result.lease_ref)

      assert blocked.status == :blocked
      refute PublicationCustody.approvable?(blocked)
      assert Repo.get!(Episodes.Episode, work.episode.id).state == :working
      corrected_candidate!(claim, suffix, "publication-result", resume: true, publication: false)
    end
  end

  test "closing a verification wait revokes the saved commit's pending draft grant" do
    %{claim: claim} = task_episode!("closed-verification")
    %{claim: work} = blocked_candidate!(claim, "closed-verification")

    assert {:ok, %{publication: publication, lease_ref: lease}} =
             PublicationCustody.claim_next("publication:close-verification", 60)

    assert {:ok, _frozen} = PublicationCustody.freeze_review_revision(publication.ref, lease, 7)
    review = Map.put(review_document(work), "source_head", String.duplicate("a", 40))
    assert {:ok, _ready} = PublicationCustody.store_review(publication.ref, lease, 1, review, nil)

    assert {:ok, result} = PublicationCustody.claim_next("publication:before-close", 60)

    assert {:ok, approved} =
             PublicationCustody.settle_task_phase(publication.ref, result.lease_ref)

    assert PublicationCustody.publication_authority(approved) == {:ok, nil}

    episode = Repo.get!(Episodes.Episode, work.episode.id)

    assert {:ok, _} =
             Episodes.apply(%Episodes.Command.CancelEpisode{
               cancel_ref: "cancel:blocked-check",
               episode_key: episode.key,
               expected_owner: %{kind: :event, ref: episode.owner_ref},
               occurred_at: DateTime.utc_now(),
               reason: "The requester closed this task."
             })

    assert PublicationCustody.publication_authority(approved) ==
             {:error, :publication_not_authorized}
  end

  test "task progress preserves a changed or unverified target after a real push receipt" do
    for state <- ~w(changed_after_push unverified_after_push) do
      target = Ryker.Fixtures.GitHubActions.publication_target()

      %{claim: claim, publication: publication} =
        task_reviewed_publication!(state,
          confirmed_repository: "ryker",
          publication_target: target
        )

      {:ok, publishing} = PublicationCustody.claim_next("push-warning:" <> state, 60)

      observation = %{
        "state" => state,
        "head_ref" => "human/fix",
        "base_ref" => "release",
        "head_repository_id" => 17,
        "base_repository_id" => 17,
        "head_commit" => publication.review_document["candidate_head"],
        "pull_request_state" => "open"
      }

      receipt = %{
        "repository" => "ryker",
        "branch_ref" => target["head_ref"],
        "candidate_tree" => publication.review_document["candidate_tree"],
        "commit_sha" => publication.review_document["candidate_head"],
        "pull_request_number" => 7,
        "pull_request_url" => "https://github.com/example/repository/pull/7",
        "target_observation" => observation
      }

      assert {:ok, _published} =
               PublicationCustody.store_publication(
                 publication.ref,
                 publishing.lease_ref,
                 receipt
               )

      task = Repo.get_by!(Records.Record, episode_id: claim.episode.id, kind: "task_offer")
      progress = Records.TaskProgress.read(task)
      assert progress["status"] == "publication_needs_attention"
      assert progress["terminal"]
      assert progress["target_observation"] == observation
      assert progress["commit"] == receipt["commit_sha"]
      assert Ryker.GitHubActions.IssueMessages.status(progress) =~ "could not be verified"
      # Finish the delivery phase so the next fixture owns the next claim.
      {:ok, result} = PublicationCustody.claim_next("warning-result:" <> state, 60)
      {:ok, request} = PublicationCustody.delivery_request(result.publication)

      {:ok, delivered} =
        DeliveryReceipt.new(
          request.ref,
          request.transport,
          request.conversation_ref,
          request.thread_ref,
          "message:" <> state
        )

      {:ok, _settled} =
        PublicationCustody.confirm_delivery(publication.ref, result.lease_ref, delivered)
    end
  end

  test "discarded publication progress ends when its task has finished" do
    %{claim: claim, publication: publication} =
      task_reviewed_publication!("discarded-progress",
        confirmed_repository: "ryker",
        gate: "failed"
      )

    task = Repo.get_by!(Records.Record, episode_id: claim.episode.id, kind: "task_offer")

    assert {:ok, _discarded} =
             PublicationCustody.recover(
               publication.ref,
               :discard,
               publication.recovery_generation
             )

    assert Records.TaskProgress.read(task) == %{
             "status" => "finished_without_result",
             "terminal" => true
           }

    admit_followup!(claim, "recover-after-discard")
    assert Records.TaskProgress.read(task) == %{"status" => "building"}
  end

  test "an authorized existing PR uses CI automatically when it has no local check" do
    target = Ryker.Fixtures.GitHubActions.publication_target()

    %{publication: publication} =
      task_reviewed_publication!("existing-no-gate",
        confirmed_repository: "ryker",
        gate: "none",
        publication_target: target,
        worker_check_override: true
      )

    assert publication.status == :publish_pending
    assert publication.approved_by_actor_ref == "slack:user:U-confirmer"
    assert {:ok, %{target: ^target}} = PublicationCustody.publication_authority(publication)
    assert {:ok, request} = Ryker.Publication.Request.new(publication)

    assert {:ok, %{"check_override" => true, "expected_head" => head}} =
             Ryker.Publication.Request.worker_body(
               request,
               %{"ryker" => %{base_branch: "main", branch_prefix: "ryker"}},
               target
             )

    assert head == target["head_commit"]

    assert {:ok, publish} = PublicationCustody.claim_next("ci-only:publish", 60)

    receipt = %{
      "repository" => "ryker",
      "branch_ref" => target["head_ref"],
      "candidate_tree" => publication.review_document["candidate_tree"],
      "commit_sha" => publication.review_document["candidate_head"],
      "pull_request_number" => target["number"],
      "pull_request_url" => "https://github.com/example/repository/pull/7"
    }

    assert {:ok, _} =
             PublicationCustody.store_publication(publication.ref, publish.lease_ref, receipt)

    assert {:ok, result} = PublicationCustody.claim_next("ci-only:result", 60)
    assert {:ok, request} = PublicationCustody.delivery_request(result.publication)

    assert {:ok, delivery} =
             DeliveryReceipt.new(
               request.ref,
               request.transport,
               request.conversation_ref,
               request.thread_ref,
               "message:ci-only-result"
             )

    assert {:ok, %{status: :published}} =
             PublicationCustody.confirm_delivery(publication.ref, result.lease_ref, delivery)

    assert Repo.exists?(Followup.Query.by_publication_id(publication.id))
  end

  test "selected fixes with a configured check that cannot start wait for a decision" do
    %{publication: publication} =
      task_reviewed_publication!("existing-unverified",
        confirmed_repository: "ryker",
        gate: "startup_error",
        publication_target: Ryker.Fixtures.GitHubActions.publication_target()
      )

    assert publication.status == :blocked
    assert publication.approval_ref == nil
    refute PublicationCustody.approvable?(publication)
    assert PublicationCustody.claim_next("no-unverified-existing-push", 60) == {:ok, nil}
  end

  test "without a task's grant, a change whose checks could not run is offered to a person" do
    %{claim: claim, publication: blocked} =
      task_reviewed_publication!("checks-unavailable",
        confirmed_repository: nil,
        gate: "startup_error"
      )

    assert blocked.status == :blocked
    assert blocked.approval_ref == nil

    # "Checkpointing is preservation, not evidence that a gate passed": the
    # exact snapshot survives so a person can read it, and the missing check
    # stays missing.
    assert blocked.review_document["candidate_retained"]
    refute Review.publishable?(blocked.review_document)
    assert Review.draft_shareable?(blocked.review_document)

    approval = %{
      actor_ref: "slack:user:U-confirmer",
      approval_ref: "interaction:publish:checks-unavailable",
      occurred_at: DateTime.add(@now, 3, :second),
      publication_ref: blocked.ref,
      target: %{
        conversation_ref: claim.episode.destination_conversation_ref,
        message_ref: blocked.review_delivery_receipt["message_ref"],
        thread_ref: claim.episode.destination_thread_ref,
        transport: "slack"
      }
    }

    assert PublicationCustody.approve(put_in(approval, [:target, :message_ref], "message:other")) ==
             {:error, :publication_review_delivery_mismatch}

    assert {:ok, %{status: :approved, publication: approved}} =
             PublicationCustody.approve(approval)

    assert approved.status == :publish_pending
  end

  test "a failed gate or a policy finding can never be shared as a draft" do
    for {suffix, overrides} <- [
          {"gate-failed", %{gate: "failed"}},
          {"policy-finding", %{gate: "passed", policy_findings: ["A secret was written."]}}
        ] do
      %{claim: claim, publication: blocked} =
        task_reviewed_publication!(
          suffix,
          Keyword.merge([confirmed_repository: "ryker"], Map.to_list(overrides))
        )

      assert blocked.status == :blocked
      assert blocked.review_patch == nil, "an unshareable candidate retains no snapshot"

      assert PublicationCustody.approve(%{
               actor_ref: "slack:user:U-confirmer",
               approval_ref: "interaction:publish:#{suffix}",
               occurred_at: DateTime.add(@now, 3, :second),
               publication_ref: blocked.ref,
               target: %{
                 conversation_ref: claim.episode.destination_conversation_ref,
                 message_ref: blocked.review_delivery_receipt["message_ref"],
                 thread_ref: claim.episode.destination_thread_ref,
                 transport: "slack"
               }
             }) == {:error, :publication_not_publishable}
    end
  end

  # A real PR follow-up received a canned completion at its original head;
  # no new commit had reached GitHub. Local completion must keep its exact
  # candidate without posting a success or replacing it with host prose.
  test "task completion waits for publication without replacing the model answer" do
    %{claim: claim} = task_episode!("publication-truth")
    %{claim: work, sha256: sha256} = staged_candidate!(claim, "publication-truth", "one", [])

    assert {:ok, accepted} =
             Custody.accept_result(
               work.episode.id,
               work.episode.key,
               work.turn.turn_ref,
               work.lease_ref,
               sha256,
               1,
               "validation:#{work.turn.id}"
             )

    assert accepted.turn.status == :settled
    assert accepted.turn.delivery_ref == nil
    assert accepted.turn.delivery_document == nil
    assert accepted.turn.candidate_sha256 == sha256
    assert accepted.turn.candidate =~ "correction is committed"
    assert Custody.claim_next("premature-completion", 60, :delivery) == {:ok, nil}
    assert Repo.get_by!(Publication, episode_id: work.episode.id).status == :review_pending

    published = publish_task_publication!(work, "publication-truth", "one", report: false)
    assert published.status == :published
    assert published.review_delivery_receipt == nil
    assert published.published_delivery_receipt == nil
    assert published.publication_receipt["commit_sha"] == String.duplicate("6", 40)
    assert {:ok, final_turn} = Custody.claim_next("actual-publication-reply", 60, :work)
    assert final_turn.episode.id == work.episode.id
    assert final_turn.turn.turn_ref =~ "publication-result:"
    assert Custody.claim_next("no-canned-published-reply", 60, :delivery) == {:ok, nil}

    before = Repo.get!(Episodes.Episode, work.episode.id).next_sequence

    assert Repo.transaction(fn ->
             Ryker.Publication.Completion.resume_in_transaction(published, Repo.now!())
           end) == {:ok, :ok}

    assert Repo.get!(Episodes.Episode, work.episode.id).next_sequence == before
    assert {:ok, repeated} = reaccept!(%{claim: work, sha256: sha256})
    assert repeated.turn.candidate == accepted.turn.candidate
    assert repeated.turn.delivery_document == nil
  end

  # A single Slack task produced a card, a start announcement and a PR announcement.
  # Only an active card already posted in the reply's own thread can carry routine status.
  for availability <- [:delivered, :blocked, :other_thread, :pending] do
    @availability availability
    test "publication reports identify whether a #{@availability} card can carry routine updates" do
      name = "card-report-#{@availability}"
      %{claim: claim, task: task} = task_episode!(name)
      %{claim: work} = corrected_candidate!(claim, name, "one")
      episode = work.episode
      insert_card!(task, episode, @availability)

      publish_task_publication!(work, name, "one", report: false)
      assert {:ok, report} = Custody.claim_next(name, 60, :work)

      [event] =
        episode.id
        |> Episodes.Event.Query.by_episode_id()
        |> Episodes.Event.Query.admitted_inputs(report.episode.active_input_refs)
        |> Episodes.Event.Query.select_payloads()
        |> Repo.all()

      assert get_in(event, ["payload", "content", "task_card_delivered"]) ==
               (@availability == :delivered)
    end
  end

  defmodule BrowserPublisher do
    @behaviour Ryker.Delivery.Platform
    @behaviour Ryker.Delivery.MessagePublisher
    @behaviour Ryker.Delivery.ReactionPublisher
    def transport, do: "control_plane"

    def publish_message(request, owner) do
      send(owner, {:browser_delivery, request})
      Ryker.ControlPlane.Publisher.publish_message(request, nil)
    end

    def publish_reaction(request, owner), do: publish_message(request, owner)
  end

  test "publication replies preserve original browser evidence and download ownership" do
    conversation = Ecto.UUID.generate()
    ref = "control-plane:lab:" <> conversation

    %{claim: claim} =
      task_episode!("browser-handoff",
        destination: %{
          transport: "control_plane",
          conversation_ref: ref,
          thread_ref: ref
        }
      )

    data = File.read!(Application.app_dir(:ryker, "priv/static/brand/avatar.png"))

    metadata = %{
      "id" => "artifact:menu",
      "name" => "menu.png",
      "data" => data,
      "bytes" => byte_size(data),
      "sha256" => digest(data),
      "media_type" => "image/png"
    }

    report = %{
      "title" => "Menu",
      "observed_at" => "2026-11-17T10:00:00Z",
      "revision" => %{
        "commit" => String.duplicate("a", 40),
        "tree" => String.duplicate("b", 40),
        "dirty" => false
      },
      "cases" => [
        %{
          "name" => "Open menu",
          "status" => "passed",
          "steps" => ["Open menu"],
          "expected" => "Menu visible",
          "observed" => "Menu visible",
          "viewport" => %{"width" => 390, "height" => 844},
          "screenshot" => "menu.png",
          "screenshot_sha256" => digest(data)
        }
      ]
    }

    before_stage = fn work ->
      {:ok, _files} =
        Ryker.Artifacts.Outputs.put_many(work.turn.id, [
          metadata,
          %{
            metadata
            | "id" => "artifact:unselected",
              "name" => "unselected.png",
              "data" => data <> "unselected",
              "bytes" => byte_size(data) + 10,
              "sha256" => digest(data <> "unselected")
          }
        ])

      binding = Map.put(work, :state_token, Records.token(work.turn))
      assert {:ok, _report} = Ryker.BrowserTests.record(report, binding)
    end

    %{claim: work, turn: source} =
      corrected_candidate!(claim, "browser-handoff", "one",
        artifacts: [metadata["id"]],
        before_stage: before_stage
      )

    assert source.delivery_document == nil
    publish_task_publication!(work, "browser-handoff", "one", report: false)

    %{claim: final_work, sha256: sha} =
      staged_candidate!(work, "browser-handoff", "report", resume: true, publication: false)

    {:ok, accepted} =
      Custody.accept_result(
        final_work.episode.id,
        final_work.episode.key,
        final_work.turn.turn_ref,
        final_work.lease_ref,
        sha,
        1,
        "validation:browser-final"
      )

    final = accepted.turn
    assert final.delivery_document["outcome"]["artifact_refs"] == []

    {:ok, adapters} =
      Ryker.Delivery.Adapters.new(%{
        "control_plane" => %{
          binding: self(),
          message_publisher: BrowserPublisher,
          reaction_publisher: BrowserPublisher
        }
      })

    assert {:ok, {:delivered, :message, _}} =
             Ryker.Delivery.Dispatcher.run_once(
               adapters: adapters,
               kind: :message,
               lease_seconds: 60,
               worker_ref: "browser-result"
             )

    assert_receive {:browser_delivery, request}
    assert request.document["message"] =~ "1 passed"
    assert [image] = request.artifacts
    assert image["data"] == data
    assert Ryker.Artifacts.Shares.selected_refs(Repo.get!(Turn, source.id)) == [metadata["id"]]

    rows = Repo.all(Ryker.ControlPlane.Conversation.Query.replies(ref, :all, 20))

    messages =
      Ryker.ControlPlane.ConversationTranscript.messages(
        Enum.map(rows, &{&1.occurred_at, :reply, &1}),
        conversation
      )

    reply = Enum.find(messages, &(&1.turn_id == final.id))
    assert reply.text =~ "1 passed"
    assert [%{path: path, ref: "artifact:menu"}] = reply.attachments
    assert path =~ source.id
    assert reply.generated_files == []

    assert {:ok, %{data: ^data}} =
             Ryker.ControlPlane.ConversationProjection.artifact(
               conversation,
               source.id,
               metadata["id"]
             )

    assert Ryker.ControlPlane.ConversationProjection.artifact(
             conversation,
             source.id,
             "artifact:unselected"
           ) == :not_found

    assert Ryker.ControlPlane.ConversationProjection.artifact(
             Ecto.UUID.generate(),
             source.id,
             metadata["id"]
           ) == :not_found

    mixed = %{final | selected_input_refs: final.selected_input_refs ++ ["input:unrelated"]}
    assert Ryker.Publication.Completion.report_sources([mixed]) == %{}

    # A later task input cannot replace the frozen evidence relation.
    admit_followup!(work, "newer-work")
    assert Ryker.Artifacts.Shares.projections([final.id])[final.id].turn_id == source.id
    Repo.update_all(Turn.Query.by_id(final.id), set: [operational_pruned_at: Repo.now!()])

    assert Ryker.ControlPlane.ConversationProjection.artifact(
             conversation,
             source.id,
             metadata["id"]
           ) == :not_found

    Repo.update_all(Turn.Query.by_id(final.id), set: [operational_pruned_at: nil])
    Repo.update_all(Turn.Query.by_id(source.id), set: [operational_pruned_at: Repo.now!()])

    assert Ryker.ControlPlane.ConversationProjection.artifact(
             conversation,
             source.id,
             metadata["id"]
           ) == :not_found

    assert Ryker.Artifacts.Shares.projections([final.id])[final.id].refs == []
  end

  test "a publication refusal explains the concrete policy blocker in its text" do
    %{review_request: request} =
      task_reviewed_publication!("concrete-blocker",
        confirmed_repository: "ryker",
        policy_findings: [".github/workflows/check.yml — Runs on project runners."]
      )

    assert request.document["message"] =~ "not published"
    assert request.document["message"] =~ ".github/workflows/check.yml"
    assert request.document["message"] =~ "runs on project runners"
  end

  # The task claimed its changes were prepared while the PR still had its old
  # head. A stopped publisher must return evidence to Work, not send success or
  # silently keep the original request waiting forever.
  test "a publication conflict returns the failure to Work without a completion reply" do
    %{claim: claim} = task_episode!("publication-conflict-result")
    %{claim: work} = corrected_candidate!(claim, "publication-conflict-result", "one")
    assert {:ok, publishing} = PublicationCustody.claim_next("conflict-result", 60)
    code = "publication_branch_changed"
    detail = "The published branch no longer has the expected head."

    assert {:ok, failed} =
             PublicationCustody.defer(
               publishing.publication.ref,
               publishing.lease_ref,
               30,
               code,
               detail
             )

    assert failed.publication_receipt == nil
    assert PublicationCustody.claim_next("no-conflicting-push", 60) == {:ok, nil}
    assert Custody.claim_next("no-false-success", 60, :delivery) == {:ok, nil}
    assert {:ok, outcome} = Custody.claim_next("explain-conflict", 60, :work)
    assert outcome.episode.id == work.episode.id
    assert outcome.turn.turn_ref =~ "publication-result:"

    [event] =
      work.episode.id
      |> Episodes.Event.Query.by_episode_id()
      |> Episodes.Event.Query.admitted_inputs(outcome.episode.active_input_refs)
      |> Episodes.Event.Query.select_payloads()
      |> Repo.all()

    # A deferred repair reported the commit and a check that had just started.
    # The event can be older than the receipt Work finds when it runs.
    request = get_in(event, ["payload", "content", "request"])
    assert request =~ "Read get_work_state for the current outcome"
    assert request =~ "a blocker that still needs action"
    assert request =~ "finish silently if the only news is a push or checks starting"
    assert request =~ "what changed and why it matters"

    state = Ryker.Publication.ModelState.snapshot(work.episode.id, "ryker")
    assert state["latest_failure"] == %{"code" => code, "detail" => detail}
    assert state["published_revision"] == nil
  end

  # The first unavailable push counted the successful review and its delivery
  # as two failures. Work started a progress report 18 seconds before the
  # retry succeeded, then started another report for the same change.
  test "a task reports a retryable push failure only after three attempts to publish" do
    suffix = "publish-retries"
    %{claim: claim} = task_episode!(suffix)
    %{claim: work} = corrected_candidate!(claim, suffix, "one")
    publication = Repo.get_by!(Publication, episode_id: work.episode.id)
    review_task_publication!(publication, work, suffix, "one")

    for attempt <- 1..3 do
      assert {:ok, publishing} = PublicationCustody.claim_next("push:#{attempt}", 60)
      assert publishing.publication.status == :publish_pending

      assert {:ok, deferred} =
               PublicationCustody.defer(
                 publication.ref,
                 publishing.lease_ref,
                 60,
                 "coop_unavailable",
                 "Coop did not answer."
               )

      # The next poll checks for a missed report even while the push backs off.
      assert PublicationCustody.claim_next("poll:#{attempt}", 60) == {:ok, nil}

      if attempt < 3 do
        assert Custody.claim_next("no-report:#{attempt}", 60, :work) == {:ok, nil}
        Repo.update_all(Publication.Query.by_ref(publication.ref), set: [next_attempt_at: @now])
      end

      assert deferred.attempt_count == attempt
    end

    assert {:ok, report} = Custody.claim_next("report-push-failure", 60, :work)
    assert report.episode.id == work.episode.id
    assert report.turn.turn_ref =~ "publication-result:"
    assert report.episode.queued_input_refs == []
  end

  # A lost review needs a new Coop key for each retry. Losing three reviews
  # must still surface the failure even though each key was only used once.
  test "replacing a failed review key keeps the current review's retry count" do
    suffix = "spent-review"
    %{claim: claim} = task_episode!(suffix)
    %{claim: work} = corrected_candidate!(claim, suffix, "one")

    for attempt <- 1..3 do
      assert {:ok, review} = PublicationCustody.claim_next("review:#{attempt}", 60)
      publication = review.publication

      assert {:ok, _advanced} =
               PublicationCustody.advance_review_generation(
                 publication.ref,
                 review.lease_ref,
                 publication.review_generation
               )

      assert {:ok, deferred} =
               PublicationCustody.defer(
                 publication.ref,
                 review.lease_ref,
                 60,
                 "publication_review_generation_spent",
                 "The worker restarted."
               )

      assert deferred.attempt_count == attempt
      Repo.update_all(Publication.Query.by_ref(publication.ref), set: [next_attempt_at: @now])
    end

    assert {:ok, report} = Custody.claim_next("report-review-failure", 60, :work)
    assert report.episode.id == work.episode.id
    assert report.turn.turn_ref =~ "publication-result:"
  end

  test "an uncertain existing PR push cannot be retried or retargeted as if nothing happened" do
    %{publication: publication} = PublicationFixture.approved!("uncertain-push")
    {:ok, publishing} = PublicationCustody.claim_next("publication:uncertain-push", 60)

    {:ok, failed} =
      PublicationCustody.defer(
        publication.ref,
        publishing.lease_ref,
        30,
        "publication_push_outcome_unverified",
        "The push may have completed."
      )

    assert PublicationCustody.claim_next("no-repeat-push", 60) == {:ok, nil}

    for action <- [:retry, :update] do
      assert PublicationCustody.recover(failed.ref, action, failed.recovery_generation) ==
               {:error, :publication_requires_reconciliation}
    end
  end

  test "a policy finding displays change-controlled filenames as literals" do
    for {suffix, path} <- [
          {"link", ".github/workflows/[inspect](mailto:attacker@example.com).yml"},
          {"delimiter", ".github/workflows/`[inspect](mailto:attacker@example.com).yml"}
        ] do
      %{review_request: request} =
        task_reviewed_publication!("literal-path-#{suffix}",
          confirmed_repository: "ryker",
          policy_findings: ["#{path} — Runs on project runners."]
        )

      message = request.document["message"]
      if suffix == "link", do: assert(message =~ "`#{path}`"), else: refute(message =~ path)
    end
  end

  # A correction reached nothing. Readiness refused a second publication for an
  # episode that already had one, so the corrected candidate never ran its
  # checks and never reached the pull request the host had already opened: the
  # operator's only routes back were "Review latest state" or retyping the whole
  # task. The task's own publication and its PR are what the correction belongs
  # to, so re-arm them for a fresh review instead of minting a second draft.
  test "a corrected candidate re-arms the task's own publication and keeps its pull request" do
    %{claim: claim} = task_episode!("rearm")
    %{claim: first} = corrected_candidate!(claim, "rearm", "one")
    published = publish_task_publication!(first, "rearm", "one")

    assert published.status == :published
    assert published.pull_request_number == 91

    correction = corrected_candidate!(first, "rearm", "two", title: "Updated task description")
    turn = correction.turn

    assert [rearmed] =
             Repo.all(from(p in Publication, where: p.episode_id == ^claim.episode.id))

    assert rearmed.id == published.id
    assert rearmed.status == :review_pending
    assert rearmed.attempt_count == 0

    # A published correction reused an existing receiver, but its PR still
    # instructed the person to configure the removed webhook. Later status
    # work mistook that stale description for an unpublished change.
    assert rearmed.body == "Corrected rearm on the two pass."
    assert rearmed.title == "Updated task description"
    refute rearmed.body == published.body

    assert rearmed.review_generation == published.review_generation + 1,
           "a corrected candidate asks Coop a new question, not the frozen one"

    assert rearmed.recovery_generation == published.recovery_generation + 1
    assert rearmed.review_request_ref == "task-readiness:#{turn.id}"
    assert rearmed.review_requested_at == turn.accepted_at
    assert rearmed.review_requested_by_actor_ref == "slack:user:U-confirmer"
    assert rearmed.session_id == correction.claim.session.id
    assert is_nil(rearmed.lease_ref)
    assert %DateTime{} = rearmed.next_attempt_at

    # The pull request Ryker owns is retained, so the corrected candidate
    # updates it instead of opening a second one.
    assert rearmed.pull_request_number == published.pull_request_number
    assert rearmed.pull_request_url == published.pull_request_url
    assert rearmed.branch_ref == published.branch_ref
    assert rearmed.commit_sha == published.commit_sha
    assert rearmed.github_repository == published.github_repository
    assert is_nil(rearmed.expected_remote_head_sha)

    # The superseded generation's approval and publication receipt cannot carry
    # a new candidate; the PR itself and the review history stay.
    assert is_nil(rearmed.approval_ref)
    assert is_nil(rearmed.approved_by_actor_ref)
    assert is_nil(rearmed.publication_receipt)
    assert is_nil(rearmed.published_at)
    assert is_nil(rearmed.published_delivery_receipt)
    assert is_nil(rearmed.review_document)
    assert is_nil(rearmed.review_patch)
    assert is_nil(rearmed.review_delivery_receipt)

    # Accepting the same result twice arms one review, not two.
    assert {:ok, _duplicate} = reaccept!(correction)
    assert Repo.get!(Publication, rearmed.id).review_generation == rearmed.review_generation

    assert Repo.aggregate(
             from(p in Publication, where: p.episode_id == ^claim.episode.id),
             :count
           ) == 1
  end

  # After a draft merged or closed, the next generation reused its number, Coop
  # refused it (`publication_existing_pull_request_changed`) and Discard was
  # the only way out (2026-10-04 review).
  for ending <- [:merged, :closed] do
    test "a corrected candidate after the draft #{ending} opens a new draft" do
      suffix = "after-#{unquote(ending)}"
      %{claim: claim} = task_episode!(suffix)
      %{claim: first} = corrected_candidate!(claim, suffix, "one")
      published = publish_task_publication!(first, suffix, "one")

      published
      |> Ecto.Changeset.change(expected_remote_head_sha: String.duplicate("d", 40))
      |> Repo.update!()

      {1, _rows} =
        Repo.update_all(from(f in Followup, where: f.publication_id == ^published.id),
          set: [pr_state: unquote(ending), next_poll_at: ~U[9999-01-01 00:00:00.000000Z]]
        )

      %{claim: second} = corrected_candidate!(first, suffix, "two")
      rearmed = Repo.get!(Publication, published.id)
      assert rearmed.status == :review_pending
      assert is_nil(rearmed.pull_request_number)
      assert is_nil(rearmed.branch_ref)
      assert is_nil(rearmed.expected_remote_head_sha)

      authorized = review_task_publication!(rearmed, second, suffix, "two")
      assert authorized.status == :publish_pending
      assert {:ok, request} = PublicationRequest.new(authorized)
      assert is_nil(request.existing_pull_request)

      repositories = %{"ryker" => %{base_branch: "main", branch_prefix: "ryker"}}
      assert {:ok, body} = PublicationRequest.worker_body(request, repositories)
      assert body["pull_request_number"] == 0
      assert body["expected_head"] == ""

      # GitHub keeps the branch name on the ended pull request, so the new
      # draft's branch is not the one the first generation would have used.
      assert {:ok, first_body} =
               PublicationRequest.worker_body(%{request | recovery_generation: 1}, repositories)

      refute body["branch"] == first_body["branch"]
    end
  end

  test "a corrected candidate while the draft is still open updates that draft" do
    %{claim: claim} = task_episode!("still-open")
    %{claim: first} = corrected_candidate!(claim, "still-open", "one")
    published = publish_task_publication!(first, "still-open", "one")

    %{claim: second} = corrected_candidate!(first, "still-open", "two")
    rearmed = Repo.get!(Publication, published.id)
    authorized = review_task_publication!(rearmed, second, "still-open", "two")

    assert {:ok, request} = PublicationRequest.new(authorized)
    assert request.existing_pull_request["number"] == published.pull_request_number
    assert request.existing_pull_request["ref"] == published.branch_ref
  end

  # Manual test, 2026-10-01, AndrewDryga/test#4: answering a question on the
  # draft re-armed its review with nothing changed, and Ryker force-pushed a new
  # commit of the same tree to the pull request. A turn that leaves the
  # workspace as the published generation's turn left it publishes nothing; a
  # turn that changes it still updates the draft.
  test "a later turn that changed nothing leaves the published draft alone" do
    %{claim: claim} = task_episode!("unchanged")
    %{claim: first} = corrected_candidate!(claim, "unchanged", "one", checkpoint: "1")
    published = publish_task_publication!(first, "unchanged", "one")

    %{claim: answer} = corrected_candidate!(first, "unchanged", "answer", checkpoint: "1")

    assert %Publication{status: :published} = untouched = Repo.get!(Publication, published.id)
    assert untouched.review_generation == published.review_generation
    assert untouched.publication_receipt == published.publication_receipt

    %{turn: changed} = corrected_candidate!(answer, "unchanged", "change", checkpoint: "2")

    assert %Publication{status: :review_pending} =
             rearmed = Repo.get!(Publication, published.id)

    assert rearmed.review_request_ref == "task-readiness:#{changed.id}"
  end

  # Audit F09, 2026-10-12: custody left an unchanged published draft alone,
  # but Work still offered every such turn as ready to publish, and the offer
  # nobody would consume put "ready" back on the task's card. A changed or
  # unsaved workspace is still offered.
  test "a turn that changed nothing since the published draft has nothing to offer" do
    for {suffix, checkpoint, unchanged?} <- [
          {"offer-same", "1", true},
          {"offer-changed", "2", false},
          {"offer-unsaved", nil, false}
        ] do
      %{claim: claim} = task_episode!(suffix)
      %{claim: first} = corrected_candidate!(claim, suffix, "one", checkpoint: "1")
      publish_task_publication!(first, suffix, "one")

      %{turn: turn} = staged_candidate!(first, suffix, "answer", checkpoint: checkpoint)
      assert PublicationCustody.unchanged_since_requested?(turn) == unchanged?, suffix
    end
  end

  # Two review generations of one publication are two facts, not one. The
  # delivery ref named only the publication, and a repeat delivery ref
  # reconciles onto the message that already carries it, so a fresh review
  # landed silently on the superseded card and told the operator nothing.
  test "each review generation delivers its own card" do
    reviewed = reviewed_publication!("review-card-generations", true)

    assert {:ok, %{publication: updated}} =
             PublicationCustody.recover(reviewed.ref, :update, 1)

    assert updated.review_generation == reviewed.review_generation + 1

    assert {:ok, claim} =
             PublicationCustody.claim_next("publication:review-card-generations:2", 60)

    assert {:ok, frozen} =
             PublicationCustody.freeze_review_revision(reviewed.ref, claim.lease_ref, 7)

    review =
      %{
        episode: %{id: reviewed.episode_id},
        session: Repo.get!(Session, reviewed.session_id)
      }
      |> review_document()
      |> Map.merge(%{
        "candidate_retained" => true
      })

    assert {:ok, ready} =
             PublicationCustody.store_review(
               reviewed.ref,
               claim.lease_ref,
               frozen.review_generation,
               review,
               nil
             )

    assert ready.status == :review_ready

    assert {:ok, delivery_claim} =
             PublicationCustody.claim_next("publication:review-card-generations:delivery", 60)

    assert {:ok, request} = PublicationCustody.delivery_request(delivery_claim.publication)
    assert request.ref == "publication-review:#{reviewed.id}:g2"

    assert {:ok, receipt} =
             DeliveryReceipt.new(
               request.ref,
               request.transport,
               request.conversation_ref,
               request.thread_ref,
               "message:review-card-generations:2"
             )

    assert {:ok, delivered} =
             PublicationCustody.confirm_delivery(reviewed.ref, delivery_claim.lease_ref, receipt)

    assert delivered.review_delivery_receipt["message_ref"] ==
             "message:review-card-generations:2"

    refute delivered.review_delivery_receipt["message_ref"] ==
             reviewed.review_delivery_receipt["message_ref"]
  end

  # A head that moved outside this publication is not the correction's to fix:
  # nothing the agent commits can reconcile a branch somebody else pushed. That
  # is why "Review latest state" is retained — it is the operator's explicit
  # decision to review against the moved head.
  test "a corrected candidate never re-arms a publication whose head moved outside it" do
    %{claim: claim} = task_episode!("moved-head")
    %{claim: first} = corrected_candidate!(claim, "moved-head", "one")
    published = publish_task_publication!(first, "moved-head", "one")
    observed = String.duplicate("d", 40)

    # Exactly what the follow-up poller records when the PR head is no longer
    # the commit this publication pushed.
    stale =
      published
      |> Publication.Changeset.update(%{expected_remote_head_sha: observed})
      |> Repo.update!()

    Repo.update_all(
      from(followup in Followup, where: followup.publication_id == ^published.id),
      set: [pr_state: :stale]
    )

    correction = corrected_candidate!(first, "moved-head", "two")

    assert [untouched] =
             Repo.all(from(p in Publication, where: p.episode_id == ^claim.episode.id))

    assert untouched.id == published.id
    assert untouched.status == :published
    assert untouched.expected_remote_head_sha == observed
    assert untouched.review_generation == stale.review_generation
    assert untouched.review_request_ref == stale.review_request_ref

    assert {:ok, outcome} = Custody.claim_next("explain-moved-head", 60, :work)
    assert outcome.turn.turn_ref =~ correction.turn.id
    assert outcome.turn.turn_ref =~ "not_published"
    assert Custody.claim_next("no-moved-head-success", 60, :delivery) == {:ok, nil}

    # The retained operator control is still the route through a moved head.
    assert {:ok, %{publication: recovered}} =
             PublicationCustody.recover(untouched.ref, :update, untouched.recovery_generation)

    assert recovered.status == :review_pending
    assert recovered.pull_request_number == published.pull_request_number
  end

  test "a corrected candidate never resurrects a discarded publication" do
    %{claim: claim} = task_episode!("discarded")
    %{claim: first} = corrected_candidate!(claim, "discarded", "one")
    publication = Repo.get_by!(Publication, episode_id: claim.episode.id)
    blocked = review_task_publication!(publication, first, "discarded", "one", gate: "failed")
    assert blocked.status == :blocked

    assert {:ok, %{publication: discarded}} =
             PublicationCustody.recover(blocked.ref, :discard, blocked.recovery_generation)

    assert discarded.status == :discarded

    corrected_candidate!(first, "discarded", "two")

    assert [still_discarded] =
             Repo.all(from(p in Publication, where: p.episode_id == ^claim.episode.id))

    assert still_discarded.id == blocked.id
    assert still_discarded.status == :discarded
    assert still_discarded.review_generation == discarded.review_generation
    assert still_discarded.recovery_generation == discarded.recovery_generation
  end

  # Returning a moved-head failure compared the reporting workspace against
  # the older published candidate, then suppressed the report and rejected it
  # again. One blocked correction could spend unbounded turns without a reply.
  test "an unchanged blocked-candidate report has nothing new to publish" do
    %{claim: claim} = task_episode!("blocked-report")
    %{claim: first} = corrected_candidate!(claim, "blocked-report", "one", checkpoint: "1")
    published = publish_task_publication!(first, "blocked-report", "one")

    published
    |> Publication.Changeset.update(%{expected_remote_head_sha: String.duplicate("d", 40)})
    |> Repo.update!()

    corrected_candidate!(first, "blocked-report", "two", checkpoint: "2")

    %{claim: report, turn: turn, sha256: sha} =
      staged_candidate!(first, "blocked-report", "report",
        resume: true,
        checkpoint: "2",
        publication: false
      )

    assert PublicationCustody.unchanged_since_requested?(turn),
           "the outcome report must compare with the rejected candidate it reports"

    assert {:ok, accepted} =
             Custody.accept_result(
               report.episode.id,
               report.episode.key,
               turn.turn_ref,
               report.lease_ref,
               sha,
               1,
               "validation:#{turn.id}"
             )

    assert accepted.turn.status == :delivery_pending
    assert accepted.turn.delivery_document["message"] == "The report correction is committed."
    assert Repo.get!(Publication, published.id).review_generation == published.review_generation
  end

  # Ryker ends a publication whose worker session closed, because that review
  # can never run. Nobody decided against publishing the task, so the task's
  # next completed turn, in a new session, must still get its checks; a
  # discard that nothing can re-arm would leave every later candidate unreviewed.
  test "a corrected candidate re-arms a publication Ryker ended for a closed session" do
    %{claim: claim} = task_episode!("session-closed")
    %{claim: first} = corrected_candidate!(claim, "session-closed", "one")
    publication = Repo.get_by!(Publication, episode_id: claim.episode.id)
    assert publication.status == :review_pending

    assert {:ok, review_claim} = PublicationCustody.claim_next("publication:session-closed", 60)
    assert review_claim.publication.id == publication.id

    assert {:ok, ended} =
             PublicationCustody.discard_unreviewable(
               publication.ref,
               review_claim.lease_ref,
               :review_session_closed
             )

    assert ended.status == :discarded
    assert ended.discarded_reason == :review_session_closed
    assert ended.recovery_generation == publication.recovery_generation + 1

    correction = corrected_candidate!(first, "session-closed", "two")

    assert [rearmed] =
             Repo.all(from(p in Publication, where: p.episode_id == ^claim.episode.id))

    assert rearmed.id == publication.id
    assert rearmed.status == :review_pending
    assert rearmed.discarded_reason == nil
    assert rearmed.review_generation == ended.review_generation + 1
    assert rearmed.recovery_generation == ended.recovery_generation + 1
    assert rearmed.session_id == correction.claim.session.id
  end

  # The pull request lives in the publication's own repository, which is not
  # always the session's: an operator-requested publication takes it from the
  # episode's repository-write goal. Re-arming across that boundary would hand
  # one repository's exact PR number to another repository's App binding.
  test "a corrected candidate never re-arms a publication bound to another repository" do
    %{claim: claim} = task_episode!("crossed-repository")
    %{claim: first} = corrected_candidate!(claim, "crossed-repository", "one")
    published = publish_task_publication!(first, "crossed-repository", "one")

    crossed =
      published
      |> Publication.Changeset.update(%{repository: "other-service"})
      |> Repo.update!()

    corrected_candidate!(first, "crossed-repository", "two")

    assert [untouched] =
             Repo.all(from(p in Publication, where: p.episode_id == ^claim.episode.id))

    assert untouched.id == crossed.id
    assert untouched.status == :published
    assert untouched.review_generation == crossed.review_generation
  end

  # A correction can be accepted while the publication is already opening its
  # draft. Re-arming there would race the publisher against a candidate it is
  # mid-push, so a running phase keeps the publication it holds.
  test "a corrected candidate never disturbs a publication phase that is still running" do
    %{claim: claim} = task_episode!("in-flight")
    %{claim: first} = corrected_candidate!(claim, "in-flight", "one")

    publication = Repo.get_by!(Publication, episode_id: claim.episode.id)
    authorized = review_task_publication!(publication, first, "in-flight", "one")
    assert authorized.status == :publish_pending

    correction = corrected_candidate!(first, "in-flight", "two")
    assert correction.turn.delivery_document == nil

    assert [held] = Repo.all(from(p in Publication, where: p.episode_id == ^claim.episode.id))
    assert held.id == authorized.id
    assert held.status == :publish_pending
    assert held.review_generation == authorized.review_generation
    assert held.approval_ref == authorized.approval_ref

    assert {:ok, publishing} = PublicationCustody.claim_next("publish:in-flight", 60)

    receipt = %{
      "branch_ref" => "refs/heads/ryker/#{held.id}",
      "candidate_tree" => held.review_document["candidate_tree"],
      "commit_sha" => String.duplicate("6", 40),
      "pull_request_number" => 91,
      "pull_request_url" => "https://github.com/acme/ryker/pull/91",
      "repository" => "ryker"
    }

    assert {:ok, _stored} =
             PublicationCustody.store_publication(held.ref, publishing.lease_ref, receipt)

    assert {:ok, finishing} = PublicationCustody.claim_next("finish:in-flight", 60)
    assert {:ok, rearmed} = PublicationCustody.settle_task_phase(held.ref, finishing.lease_ref)

    assert rearmed.status == :review_pending,
           "the newer accepted correction must not be abandoned after the older push finishes"

    assert rearmed.review_request_ref == "task-readiness:#{correction.turn.id}"
    assert rearmed.pull_request_number == 91
    assert rearmed.review_generation == held.review_generation + 1
    assert Custody.claim_next("no-premature-final", 60, :work) == {:ok, nil}
  end

  test "overlapping corrections keep replies to distinct review threads" do
    %{claim: claim} = task_episode!("two-thread")
    %{claim: first} = corrected_candidate!(claim, "two-thread", "one", checkpoint: "1")

    target = %{
      "transport" => "github",
      "conversation_ref" => "github:task-e2e:pull:91",
      "thread_ref" => "github:task-e2e:pull:91:review-thread:9000"
    }

    Repo.get!(Turn, first.turn.id)
    |> Ecto.Changeset.change(delivery_target: target)
    |> Repo.update!()

    publication = Repo.get_by!(Publication, episode_id: claim.episode.id)
    authorized = review_task_publication!(publication, first, "two-thread", "one")
    assert authorized.status == :publish_pending

    correction = corrected_candidate!(first, "two-thread", "two", checkpoint: "2")
    assert correction.turn.delivery_document == nil

    Repo.get!(Turn, correction.turn.id)
    |> Ecto.Changeset.change(
      delivery_target: %{target | "thread_ref" => "github:task-e2e:pull:91:review-thread:9001"}
    )
    |> Repo.update!()

    assert [held] = Repo.all(from(p in Publication, where: p.episode_id == ^claim.episode.id))
    assert held.id == authorized.id
    assert held.status == :publish_pending
    assert held.review_generation == authorized.review_generation
    assert held.approval_ref == authorized.approval_ref

    assert {:ok, publishing} = PublicationCustody.claim_next("publish:two-thread", 60)

    receipt = %{
      "branch_ref" => "refs/heads/ryker/#{held.id}",
      "candidate_tree" => held.review_document["candidate_tree"],
      "commit_sha" => String.duplicate("6", 40),
      "pull_request_number" => 91,
      "pull_request_url" => "https://github.com/acme/ryker/pull/91",
      "repository" => "ryker"
    }

    assert {:ok, _stored} =
             PublicationCustody.store_publication(held.ref, publishing.lease_ref, receipt)

    assert {:ok, finishing} = PublicationCustody.claim_next("finish:two-thread", 60)
    assert {:ok, rearmed} = PublicationCustody.settle_task_phase(held.ref, finishing.lease_ref)

    assert rearmed.status == :review_pending,
           "the newer accepted correction must not be abandoned after the older push finishes"

    assert rearmed.review_request_ref == "task-readiness:#{correction.turn.id}"
    assert rearmed.pull_request_number == 91
    assert rearmed.review_generation == held.review_generation + 1

    assert {:ok, %{turn: outcome_turn} = outcome} =
             Custody.claim_next("reply-first-thread", 60, :work)

    assert outcome_turn.turn_ref =~ first.turn.id
    assert Ryker.Work.Custody.Delivery.reply_target(outcome.episode, outcome_turn) == target

    %{turn: reporting} =
      staged_candidate!(first, "two-thread", "report",
        resume: true,
        claim: outcome,
        checkpoint: "2",
        publication: false
      )

    assert PublicationCustody.unchanged_since_requested?(reporting),
           "reporting an earlier push must not republish the newer accepted workspace"
  end

  for outcome <- [:published, :closed] do
    @publication_outcome outcome
    test "every review thread gets the #{outcome} outcome when three corrections overlap" do
      %{claim: claim} = task_episode!("three-thread")
      %{claim: first} = corrected_candidate!(claim, "three-thread", "one", checkpoint: "1")

      target = %{
        "transport" => "github",
        "conversation_ref" => "github:task-e2e:pull:91",
        "thread_ref" => "github:task-e2e:pull:91:review-thread:9000"
      }

      Repo.get!(Turn, first.turn.id)
      |> Ecto.Changeset.change(delivery_target: target)
      |> Repo.update!()

      publication = Repo.get_by!(Publication, episode_id: claim.episode.id)
      authorized = review_task_publication!(publication, first, "three-thread", "one")
      assert authorized.status == :publish_pending

      # Two later completions arrived during a push. Only the latest candidate
      # was rearmed, which silently discarded the middle review thread's reply.
      middle = corrected_candidate!(first, "three-thread", "middle", checkpoint: "2")

      middle_target = %{target | "thread_ref" => "github:task-e2e:pull:91:review-thread:9002"}

      Repo.get!(Turn, middle.turn.id)
      |> Ecto.Changeset.change(delivery_target: middle_target)
      |> Repo.update!()

      correction = corrected_candidate!(first, "three-thread", "two", checkpoint: "3")
      assert correction.turn.delivery_document == nil

      Repo.get!(Turn, correction.turn.id)
      |> Ecto.Changeset.change(
        delivery_target: %{target | "thread_ref" => "github:task-e2e:pull:91:review-thread:9001"}
      )
      |> Repo.update!()

      assert [held] = Repo.all(from(p in Publication, where: p.episode_id == ^claim.episode.id))
      assert held.id == authorized.id
      assert held.status == :publish_pending
      assert held.review_generation == authorized.review_generation
      assert held.approval_ref == authorized.approval_ref

      assert {:ok, publishing} = PublicationCustody.claim_next("publish:three-thread", 60)

      receipt = %{
        "branch_ref" => "refs/heads/ryker/#{held.id}",
        "candidate_tree" => held.review_document["candidate_tree"],
        "commit_sha" => String.duplicate("6", 40),
        "pull_request_number" => 91,
        "pull_request_url" => "https://github.com/acme/ryker/pull/91",
        "repository" => "ryker"
      }

      assert {:ok, _stored} =
               PublicationCustody.store_publication(held.ref, publishing.lease_ref, receipt)

      assert {:ok, finishing} = PublicationCustody.claim_next("finish:three-thread", 60)
      assert {:ok, rearmed} = PublicationCustody.settle_task_phase(held.ref, finishing.lease_ref)

      assert rearmed.status == :review_pending,
             "the newer accepted correction must not be abandoned after the older push finishes"

      assert rearmed.review_request_ref == "task-readiness:#{correction.turn.id}"
      assert rearmed.pull_request_number == 91
      assert rearmed.review_generation == held.review_generation + 1

      assert {:ok, %{turn: outcome_turn} = outcome} =
               Custody.claim_next("reply-first-thread", 60, :work)

      assert outcome_turn.turn_ref =~ first.turn.id
      assert Ryker.Work.Custody.Delivery.reply_target(outcome.episode, outcome_turn) == target

      corrected_candidate!(first, "three-thread", "first-report",
        resume: true,
        claim: outcome,
        checkpoint: "3",
        publication: false
      )

      case @publication_outcome do
        :published ->
          publish_task_publication!(correction.claim, "three-thread", "latest")

        :closed ->
          assert {:ok, reviewing} = PublicationCustody.claim_next("closed:latest", 60)

          assert {:ok, _} =
                   PublicationCustody.discard_unreviewable(
                     rearmed.ref,
                     reviewing.lease_ref,
                     :review_session_closed
                   )

          event =
            Repo.one(
              from(e in Ryker.Episodes.Event,
                where: e.episode_id == ^claim.episode.id and e.kind == :input_admitted,
                order_by: [desc: e.sequence],
                limit: 1
              )
            )

          assert get_in(event.payload, ["payload", "content", "discarded_reason"]) ==
                   "review_session_closed"

          corrected_candidate!(correction.claim, "three-thread", "latest-report",
            resume: true,
            checkpoint: "3",
            publication: false
          )
      end

      # This is the normal durable dispatcher path, including after a restart.
      assert PublicationCustody.claim_next("reply-middle-thread", 60) == {:ok, nil}

      assert {:ok, %{turn: middle_reply} = pending} =
               Custody.claim_next("middle-outcome", 60, :work)

      assert Ryker.Work.Custody.Delivery.reply_target(pending.episode, middle_reply) ==
               middle_target

      %{turn: reporting} =
        corrected_candidate!(correction.claim, "three-thread", "middle-report",
          resume: true,
          claim: pending,
          checkpoint: "3",
          publication: false
        )

      assert PublicationCustody.unchanged_since_requested?(reporting)
    end
  end

  test "queued review threads receive conflict outcomes from an older publish" do
    # An older push failing must not strand replies to corrections accepted
    # while it ran; all three destinations need the saved failure evidence.
    suffix = "queued-conflict"
    %{claim: claim} = task_episode!(suffix)
    %{claim: first} = corrected_candidate!(claim, suffix, "first", checkpoint: "1")
    publication = Repo.get_by!(Publication, episode_id: claim.episode.id)
    review_task_publication!(publication, first, suffix, "first")
    assert {:ok, publishing} = PublicationCustody.claim_next("fail:#{suffix}", 60)
    middle = corrected_candidate!(first, suffix, "middle", checkpoint: "2")
    latest = corrected_candidate!(first, suffix, "latest", checkpoint: "3")

    for {turn, thread} <- [{first.turn, "9000"}, {middle.turn, "9001"}, {latest.turn, "9002"}] do
      turn
      |> Ecto.Changeset.change(
        delivery_target: %{
          "transport" => "github",
          "conversation_ref" => "github:task-e2e:pull:91",
          "thread_ref" => "github:task-e2e:pull:91:review-thread:#{thread}"
        }
      )
      |> Repo.update!()
    end

    assert {:ok, _} =
             PublicationCustody.defer(
               publication.ref,
               publishing.lease_ref,
               60,
               "publication_branch_changed",
               "The remote branch advanced."
             )

    for thread <- ["9000", "9001", "9002"] do
      assert PublicationCustody.claim_next("resume:#{suffix}:#{thread}", 60) == {:ok, nil}

      assert {:ok, %{turn: outcome_turn} = outcome} =
               Custody.claim_next("reply:#{thread}", 60, :work)

      target = Ryker.Work.Custody.Delivery.reply_target(outcome.episode, outcome_turn)
      assert target["thread_ref"] == "github:task-e2e:pull:91:review-thread:#{thread}"
      baseline = Ryker.Publication.Completion.report_source(outcome_turn)
      assert baseline.id == latest.turn.id

      corrected_candidate!(latest.claim, suffix, "report-#{thread}",
        resume: true,
        claim: outcome,
        checkpoint: "3",
        publication: false
      )
    end

    assert PublicationCustody.claim_next("drained:#{suffix}", 60) == {:ok, nil}
    assert Custody.claim_next("no-duplicate:#{suffix}", 60, :work) == {:ok, nil}
  end

  # An accepted correction already replaces the failed review's workspace.
  # Starting the older fix first wasted a repair round on superseded evidence.
  test "a newer accepted candidate supersedes an old refusal before a repair starts" do
    %{claim: claim} = task_episode!("superseded-refusal")
    %{claim: first} = corrected_candidate!(claim, "superseded-refusal", "one")
    publication = Repo.get_by!(Publication, episode_id: claim.episode.id)

    ready =
      review_task_publication!(publication, first, "superseded-refusal", "one",
        gate: "failed",
        reasons: ["gate_failed"],
        settle: false
      )

    correction = corrected_candidate!(first, "superseded-refusal", "two")
    assert {:ok, finishing} = PublicationCustody.claim_next("settle-old-refusal", 60)
    assert {:ok, latest} = PublicationCustody.settle_task_phase(ready.ref, finishing.lease_ref)
    assert latest.fix_rounds == 0, "superseded evidence must not start a repair"
    assert latest.review_request_ref == "task-readiness:#{correction.turn.id}"
    assert latest.status == :review_pending
    assert Custody.claim_next("no-stale-repair", 60, :work) == {:ok, nil}
  end

  # Internal review settlement no longer delivers a card. An unposted task
  # card must not prevent the reviewed candidate from reaching its PR.
  test "an unposted task card cannot hold up an internal publication phase" do
    %{claim: claim, task: task} = task_episode!("unposted-phase")
    %{claim: first} = corrected_candidate!(claim, "unposted-phase", "one")
    publication = Repo.get_by!(Publication, episode_id: claim.episode.id)
    review_task_publication!(publication, first, "unposted-phase", "one", settle: false)

    Ryker.Slack.TaskCard.Changeset.insert(%{
      id: Ecto.UUID.generate(),
      ref: "card:unposted-phase",
      record_id: task.id,
      episode_id: claim.episode.id,
      workspace_ref: "T123",
      channel_ref: "C456",
      attempt_count: 0
    })
    |> Repo.insert!()

    assert {:ok, %{publication: phase}} =
             PublicationCustody.claim_next("internal-without-card", 60)

    assert phase.id == publication.id
    assert phase.status == :review_ready
  end

  # One confirmed engineering task on its own episode: the task record settles
  # on the first turn, and the session carries the workspace task that makes
  # every later completed turn a candidate for this task's own publication.
  defp task_episode!(suffix, options \\ []) do
    %{claim: claim, task: task} =
      delivered_offer!(
        suffix,
        Keyword.merge([repository: "ryker", task_repository: "ryker"], options)
      )

    confirm_task!(task, claim, suffix, confirmed_repository: "ryker")

    session =
      Repo.get!(Session, claim.session.id)
      |> Session.Changeset.bind_workspace_task(%{
        "offer_ref" => task.ref,
        "prompt" => "Implement #{suffix} and run the focused checks.",
        "title" => "Implement #{suffix}"
      })
      |> Repo.update!()

    %{claim: %{claim | session: session}, task: task}
  end

  # One accepted completed turn carrying the host's own `host:publication:ready`
  # offer, exactly as `Work.Executor` writes it after a checkpointed workspace.
  defp corrected_candidate!(claim, suffix, label, options \\ []) do
    %{claim: work, sha256: candidate_sha256} = staged_candidate!(claim, suffix, label, options)

    assert {:ok, accepted} =
             Custody.accept_result(
               work.episode.id,
               work.episode.key,
               work.turn.turn_ref,
               work.lease_ref,
               candidate_sha256,
               1,
               "validation:#{work.turn.id}"
             )

    if accepted.turn.delivery_ref do
      assert {:ok, delivery} =
               Custody.claim_next("delivery:#{suffix}:#{label}", 60, :delivery)

      target = Ryker.Work.Custody.Delivery.reply_target(delivery.episode, delivery.turn)

      assert {:ok, receipt} =
               DeliveryReceipt.new(
                 accepted.turn.delivery_ref,
                 target["transport"],
                 target["conversation_ref"],
                 target["thread_ref"],
                 "message:#{suffix}:#{label}:reply"
               )

      assert {:ok, _settled} =
               Custody.confirm_delivery(
                 work.episode.id,
                 work.episode.key,
                 work.turn.turn_ref,
                 delivery.lease_ref,
                 receipt
               )
    else
      assert accepted.turn.status == :settled
    end

    %{claim: work, sha256: candidate_sha256, turn: accepted.turn}
  end

  defp blocked_candidate!(claim, suffix, options \\ []) do
    stage = Keyword.get(options, :stage, "self_review")

    corrected_candidate!(claim, suffix, "blocked",
      publication: false,
      resume: options[:resume],
      checkpoint: Keyword.get(options, :checkpoint, "a"),
      source: options[:source],
      result: fn work, final ->
        token = Records.token(work.turn)

        if Keyword.get(options, :implemented, true) do
          assert {:ok, _completed} =
                   Records.create(token, "implementation-complete", "goal_state", %{
                     "detail" => "The implementation is committed.",
                     "goal_id" => "engineering-#{suffix}",
                     "state" => "completed"
                   })
        end

        check = %{
          "authority" => "read_only",
          "completion_contract" => "The full check ran on the committed version.",
          "id" => "checks",
          "kind" => Keyword.get(options, :goal_kind, "check"),
          "requested_outcome" => "Run the full check",
          "required" => true,
          "stage" => stage
        }

        assert {:ok, _goal} =
                 Records.create(
                   token,
                   "goal-checks",
                   "goal",
                   Map.merge(check, options[:check] || %{})
                 )

        if options[:independent_check] do
          assert {:ok, _independent} =
                   Records.create(token, "goal-independent-check", "goal", %{
                     "authority" => "read_only",
                     "completion_contract" => "Lint ran on the committed version.",
                     "id" => "lint",
                     "kind" => "check",
                     "requested_outcome" => "Run lint separately",
                     "required" => true,
                     "stage" => "self_review"
                   })
        end

        assert {:ok, blocker} =
                 Records.create(token, "block-checks", "goal_state", %{
                   "detail" =>
                     options[:detail] || "The full check exhausted the worker's memory.",
                   "goal_id" => "checks",
                   "state" => "blocked"
                 })

        final =
          final
          |> put_in(["outcome", "state"], "blocked")
          |> put_in(["outcome", "record_refs"], [blocker.ref])
          |> Map.put(
            "message",
            "Focused tests passed. The full check exhausted the worker's memory."
          )
          |> Map.merge(options[:candidate] || %{})

        continuation = %{
          "kind" => "wait",
          "wait_kind" => "event",
          "wait_ref" => blocker.ref,
          "deadline_at" => nil
        }

        {final, continuation}
      end
    )
  end

  # A corrected task turn up to its acceptance, as Work holds it when it
  # decides whether the turn has anything to offer: staged, validated and, with
  # `checkpoint:`, its workspace saved.
  defp staged_candidate!(claim, suffix, label, options) do
    unless options[:resume], do: admit_followup!(claim, label)

    assert {:ok, work} =
             if(options[:claim],
               do: {:ok, options[:claim]},
               else: Custody.claim_next("work:#{suffix}:#{label}", 60, :work)
             )

    :ok = Ryker.Knowledge.KnowledgeSnapshot.expose(work, [])
    work = bind_remote!(work, options[:source])

    if Keyword.get(options, :publication, true) do
      assert {:ok, _offer} =
               Records.create(
                 Records.token(work.turn),
                 "host:publication:ready",
                 "publication_offer",
                 %{
                   "body" => "Corrected #{suffix} on the #{label} pass.",
                   "title" => Keyword.get(options, :title, "Implement #{suffix}")
                 }
               )
    end

    if callback = options[:before_stage], do: callback.(work)

    final = %{
      "decision_reason" => nil,
      "delivery" => "reply",
      "message" => "The #{label} correction is committed.",
      "outcome" => %{
        "artifact_refs" => Keyword.get(options, :artifacts, []),
        "record_refs" => [],
        "state" => "complete"
      }
    }

    {final, continuation} =
      case options[:result] do
        change when is_function(change, 2) -> change.(work, final)
        nil -> {final, %{"kind" => "complete"}}
      end

    candidate = Jason.encode!(final)
    candidate_sha256 = digest(candidate)

    assert {:ok, _staged} =
             Custody.stage_candidate(
               work.episode.id,
               work.turn.turn_ref,
               work.lease_ref,
               nil,
               nil,
               candidate,
               candidate_sha256,
               1
             )

    assert {:ok, answer} = Final.parse(final)
    assert {:ok, result} = Result.new(:reply, Final.delivery_document(answer), nil, continuation)

    assert {:ok, _intent} =
             Custody.prepare_validation(
               work.episode.id,
               work.turn.turn_ref,
               work.lease_ref,
               candidate_sha256,
               1,
               :accept,
               result
             )

    if revision = options[:checkpoint], do: checkpoint!(work, candidate_sha256, revision)

    %{claim: work, sha256: candidate_sha256, turn: Repo.get!(Turn, work.turn.id)}
  end

  # The workspace checkpoint Work stores for a completed task turn before it is
  # accepted, as the fleet keeps it: a succeeded checkpoint command under the
  # turn's own key, and the candidate it describes.
  defp checkpoint!(work, candidate_sha256, revision) do
    worker_id = "worker:#{work.session.id}"

    Repo.insert!(
      %Worker{
        capabilities: [%{"name" => "controller-tools", "version" => "1"}],
        capacity: %{
          "session_slots_free" => 2,
          "session_slots_total" => 4,
          "state" => "eligible",
          "turn_slots_free" => 2,
          "turn_slots_total" => 4,
          "workspace_slots_free" => 2,
          "workspace_slots_total" => 4
        },
        certificate_sha256: digest(worker_id),
        clock_at: DateTime.utc_now(),
        id: worker_id,
        last_seen_at: DateTime.utc_now(),
        state: :eligible,
        protocol_version: "2",
        sandbox_digest: String.duplicate("a", 64),
        workspace_ref: "workspace-main"
      },
      on_conflict: :nothing
    )

    assert {:ok, placement} =
             FleetControlPlane.place_session(
               work.session.id,
               %{
                 capability_names: ["controller-tools"],
                 repository_ref: work.session.repository_ref,
                 workspace_ref: "workspace-main"
               },
               60
             )

    key = "ryker:work:checkpoint:#{work.turn.id}:a1:#{candidate_sha256}"

    assert {:ok, command} =
             FleetControlPlane.enqueue_command(
               placement.id,
               "checkpoint_workspace",
               %{
                 "coop_session_id" => "remote:#{work.session.id}",
                 "expected_revision" => 2,
                 "repository_ref" => work.session.repository_ref,
                 "session_ref" => work.session.id
               },
               key
             )

    command =
      Repo.update!(
        Ecto.Changeset.change(command,
          completed_at: DateTime.utc_now(),
          operation_key: key,
          result: %{"status" => 200, "body" => %{"state" => "stored"}},
          result_fingerprint: String.duplicate("d", 64),
          status: :succeeded
        )
      )

    committed = String.duplicate(revision, 40)

    Repo.insert!(%WorkspaceCheckpointTransfer{
      body_command_id: command.id,
      bundle_byte_size: 4_096,
      bundle_sha256: String.duplicate("e", 64),
      checkpoint_ref: "checkpoint:#{work.turn.id}",
      command_id: command.id,
      descriptor: %{
        "base_revision" => String.duplicate("b", 40),
        "candidate_tree_sha256" => digest(committed),
        "checkpoint_ref" => "checkpoint:#{work.turn.id}",
        "committed_revision" => committed,
        "repository_ref" => work.session.repository_ref,
        "session_ref" => work.session.id,
        "version" => 2
      },
      encryption_key_sha256: String.duplicate("f", 64),
      id: Ecto.UUID.generate(),
      placement_generation: command.placement_generation,
      repository_ref: work.session.repository_ref,
      session_ref: work.session.id,
      worker_id: command.worker_id
    })
  end

  defp reaccept!(%{claim: work, sha256: sha256}) do
    Custody.accept_result(
      work.episode.id,
      work.episode.key,
      work.turn.turn_ref,
      work.lease_ref,
      sha256,
      1,
      "validation:#{work.turn.id}"
    )
  end

  defp publish_task_publication!(claim, suffix, label, options \\ []) do
    publication = Repo.get_by!(Publication, episode_id: claim.episode.id)
    authorized = review_task_publication!(publication, claim, suffix, label)

    assert {:ok, publish_claim} =
             PublicationCustody.claim_next("publication:#{suffix}:#{label}:publish", 60)

    receipt = %{
      "branch_ref" => "refs/heads/ryker/#{publication.id}",
      "candidate_tree" => authorized.review_document["candidate_tree"],
      "commit_sha" => String.duplicate("6", 40),
      "pull_request_number" => 91,
      "pull_request_url" => "https://github.com/acme/ryker/pull/91",
      "repository" => "ryker"
    }

    assert {:ok, %Publication{status: :published_ready}} =
             PublicationCustody.store_publication(
               publication.ref,
               publish_claim.lease_ref,
               receipt
             )

    assert {:ok, result_claim} =
             PublicationCustody.claim_next("publication:#{suffix}:#{label}:result", 60)

    assert {:ok, published} =
             PublicationCustody.settle_task_phase(publication.ref, result_claim.lease_ref)

    if Keyword.get(options, :report, true) do
      corrected_candidate!(claim, suffix, "publication-report", resume: true, publication: false)
    end

    published
  end

  defp review_task_publication!(publication, claim, suffix, label, options \\ []) do
    assert {:ok, review_claim} =
             PublicationCustody.claim_next("publication:#{suffix}:#{label}:review", 60)

    assert review_claim.publication.id == publication.id

    assert {:ok, frozen} =
             PublicationCustody.freeze_review_revision(publication.ref, review_claim.lease_ref, 7)

    gate = Keyword.get(options, :gate, "passed")
    publishable? = gate == "passed"

    review =
      claim
      |> review_document()
      |> Map.merge(%{
        "gate" => gate,
        "not_publishable_reasons" =>
          Keyword.get(
            options,
            :reasons,
            if(publishable?, do: [], else: ["The checks did not pass."])
          ),
        "candidate_retained" => true,
        "publishable" => publishable?
      })

    assert {:ok, ready} =
             PublicationCustody.store_review(
               publication.ref,
               review_claim.lease_ref,
               frozen.review_generation,
               review,
               nil
             )

    if Keyword.get(options, :settle, true) do
      assert {:ok, delivery_claim} =
               PublicationCustody.claim_next("publication:#{suffix}:#{label}:delivery", 60)

      assert {:ok, authorized} =
               PublicationCustody.settle_task_phase(publication.ref, delivery_claim.lease_ref)

      authorized
    else
      ready
    end
  end

  defp task_reviewed_publication!(suffix, options) do
    repository = if options[:worker_check_override], do: options[:confirmed_repository]

    %{claim: claim, offer: offer, offer_receipt: receipt, task: task} =
      delivered_offer!(suffix,
        repository: repository,
        task_repository: Keyword.fetch!(options, :confirmed_repository)
      )

    target = Keyword.get(options, :publication_target)

    if target do
      claim.session |> Ecto.Changeset.change(publication_target: target) |> Repo.update!()
    end

    confirm_task!(task, claim, suffix, options)

    assert {:ok, %{publication: publication}} =
             PublicationCustody.request_review(review_request(offer, receipt))

    assert {:ok, review_claim} = PublicationCustody.claim_next("publication:#{suffix}", 60)

    assert {:ok, frozen} =
             PublicationCustody.freeze_review_revision(publication.ref, review_claim.lease_ref, 7)

    gate = Keyword.get(options, :gate, "passed")
    findings = Keyword.get(options, :policy_findings, [])

    review =
      claim
      |> review_document()
      |> Map.merge(%{
        "gate" => gate,
        "not_publishable_reasons" =>
          if(gate == "passed" and findings == [], do: [], else: ["The checks did not pass."]),
        "candidate_retained" => findings == [],
        "policy_findings" => findings,
        "publishable" => gate == "passed" and findings == []
      })

    review =
      if options[:worker_check_override] do
        Ryker.Fixtures.PushOffer.place_review!(frozen, target)

        Map.merge(review, %{
          "parent_head" => target["head_commit"],
          "not_publishable_reasons" => ["gate_not_configured"]
        })
      else
        review
      end

    assert {:ok, _ready} =
             PublicationCustody.store_review(
               publication.ref,
               review_claim.lease_ref,
               frozen.review_generation,
               review,
               nil
             )

    assert {:ok, delivery_claim} =
             PublicationCustody.claim_next("publication:#{suffix}:delivery", 60)

    assert {:ok, request} = PublicationCustody.delivery_request(delivery_claim.publication)

    assert {:ok, delivery_receipt} =
             DeliveryReceipt.new(
               request.ref,
               request.transport,
               request.conversation_ref,
               request.thread_ref,
               "message:#{suffix}:review"
             )

    assert {:ok, publication} =
             PublicationCustody.confirm_delivery(
               publication.ref,
               delivery_claim.lease_ref,
               delivery_receipt
             )

    %{claim: claim, publication: publication, review_request: request}
  end

  # The publication's own episode is the task episode; its grant lives on the
  # task_offer record a person confirmed in the conversation that proposed it.
  # The real parent/child confirmation path is exercised end to end in
  # `Ryker.Slack.TaskEndToEndTest`.
  defp confirm_task!(nil, _claim, _suffix, _options), do: :ok

  defp confirm_task!(task, claim, suffix, options) do
    confirmation =
      case Keyword.get(options, :task_status, :confirmed) do
        :confirmed ->
          [
            confirmation_ref: "interaction:confirm:#{suffix}",
            confirmed_at: @now,
            confirmed_by_actor_ref: "slack:user:U-confirmer",
            confirmed_episode_id: claim.episode.id,
            status: :confirmed
          ]

        revoked ->
          [status: revoked]
      end

    {1, _rows} =
      Repo.update_all(
        from(record in Ryker.Records.Record, where: record.id == ^task.id),
        set: confirmation
      )

    :ok
  end

  defp admit_followup!(claim, label \\ "one") do
    command =
      EpisodeFixtures.admit_input(%{
        destination: %{
          conversation_ref: claim.episode.destination_conversation_ref,
          thread_ref: claim.episode.destination_thread_ref,
          transport: claim.episode.destination_transport
        },
        episode_id: claim.episode.id,
        episode_key: claim.episode.key,
        native_input_id: "followup:#{label}:#{claim.episode.id}",
        occurred_at: DateTime.utc_now(),
        payload: %{"text" => "Please include the follow-up correction."},
        turn_ref: "turn:followup:#{label}:#{claim.episode.id}"
      })

    assert {:ok, _transition} = Episodes.apply(command)
    command
  end

  defp reviewed_publication!(suffix, publishable?) do
    %{claim: claim, offer: offer, offer_receipt: receipt} = delivered_offer!(suffix)

    assert {:ok, %{publication: publication}} =
             PublicationCustody.request_review(review_request(offer, receipt))

    assert {:ok, review_claim} = PublicationCustody.claim_next("publication:#{suffix}", 60)

    assert {:ok, frozen} =
             PublicationCustody.freeze_review_revision(
               publication.ref,
               review_claim.lease_ref,
               7
             )

    review =
      claim
      |> review_document()
      |> Map.merge(%{
        "gate" => if(publishable?, do: "passed", else: "failed"),
        "not_publishable_reasons" => if(publishable?, do: [], else: ["gate_failed"]),
        "candidate_retained" => true,
        "publishable" => publishable?
      })

    assert {:ok, _ready} =
             PublicationCustody.store_review(
               publication.ref,
               review_claim.lease_ref,
               frozen.review_generation,
               review,
               nil
             )

    assert {:ok, delivery_claim} =
             PublicationCustody.claim_next("publication:#{suffix}:delivery", 60)

    assert {:ok, request} = PublicationCustody.delivery_request(delivery_claim.publication)

    assert {:ok, delivery_receipt} =
             DeliveryReceipt.new(
               request.ref,
               request.transport,
               request.conversation_ref,
               request.thread_ref,
               "message:#{suffix}:review"
             )

    assert {:ok, publication} =
             PublicationCustody.confirm_delivery(
               publication.ref,
               delivery_claim.lease_ref,
               delivery_receipt
             )

    publication
  end

  defp delivered_offer!(suffix, options \\ []) do
    claim =
      claim_episode!(
        suffix,
        Keyword.get(options, :repository),
        Keyword.get(options, :destination)
      )

    delivery_thread_ref =
      Keyword.get(options, :delivery_thread_ref, claim.episode.destination_thread_ref)

    task = task_offer!(claim, suffix, Keyword.get(options, :task_repository))

    assert {:ok, _goal} =
             Records.create(Records.token(claim.turn), "goal-#{suffix}", "goal", %{
               "authority" => "repository_write",
               "completion_contract" => "The implementation is committed and reviewed.",
               "id" => "engineering-#{suffix}",
               "kind" => "engineering",
               "requested_outcome" => "Implement #{suffix}",
               "required" => true,
               "stage" => "implementation",
               "writable_repository" => "ryker"
             })

    assert {:ok, offer} =
             Records.create(
               Records.token(claim.turn),
               "publication-#{suffix}",
               "publication_offer",
               %{
                 "body" => "Implements #{suffix} with focused regression coverage.",
                 "title" => "Implement #{suffix}"
               }
             )

    final = %{
      "decision_reason" => nil,
      "delivery" => "reply",
      "message" => "The committed change is ready for review.",
      "outcome" => %{
        "artifact_refs" => [],
        "record_refs" => [offer.ref],
        "state" => "complete"
      }
    }

    candidate = Jason.encode!(final)
    candidate_sha256 = digest(candidate)

    assert {:ok, _turn} =
             Custody.stage_candidate(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               nil,
               nil,
               candidate,
               candidate_sha256,
               1
             )

    assert {:ok, result} = Result.new(:reply, final)

    assert {:ok, _intent} =
             Custody.prepare_validation(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               candidate_sha256,
               1,
               :accept,
               result
             )

    assert {:ok, accepted} =
             Custody.accept_result(
               claim.episode.id,
               claim.episode.key,
               claim.turn.turn_ref,
               claim.lease_ref,
               candidate_sha256,
               1,
               "validation:#{claim.turn.id}"
             )

    assert {:ok, delivery} = Custody.claim_next("delivery:#{suffix}", 60, :delivery)

    # Where this turn's reply goes, exactly as `Custody.Delivery.reply_target/2` freezes
    # it at acceptance: the answering input's own origin, which routing can join
    # into this episode from a thread other than its bound home.
    Repo.get_by!(Turn, episode_id: claim.episode.id, turn_ref: claim.turn.turn_ref)
    |> Ecto.Changeset.change(
      delivery_target: %{
        "conversation_ref" => claim.episode.destination_conversation_ref,
        "thread_ref" => delivery_thread_ref,
        "transport" => claim.episode.destination_transport
      }
    )
    |> Repo.update!()

    assert {:ok, offer_receipt} =
             DeliveryReceipt.new(
               accepted.turn.delivery_ref,
               claim.episode.destination_transport,
               claim.episode.destination_conversation_ref,
               delivery_thread_ref,
               "message:offer:#{suffix}"
             )

    assert {:ok, _settled} =
             Custody.confirm_delivery(
               claim.episode.id,
               claim.episode.key,
               claim.turn.turn_ref,
               delivery.lease_ref,
               offer_receipt
             )

    %{claim: claim, offer: offer, offer_receipt: offer_receipt, task: task}
  end

  defp task_offer!(_claim, _suffix, nil), do: nil

  defp task_offer!(claim, suffix, repository) do
    assert {:ok, task} =
             Records.create(
               Records.token(claim.turn),
               "task-#{suffix}",
               "task_offer",
               TaskOffer.payload(%{
                 "kind" => "engineering",
                 "prompt" => "Implement #{suffix} and run the focused checks.",
                 "repository" => repository,
                 "title" => "Implement #{suffix}"
               })
             )

    task
  end

  defp claim_episode!(suffix, repository, destination) do
    id = Ecto.UUID.generate()

    assert {:ok, _transition} =
             Episodes.apply(
               EpisodeFixtures.admit_input(%{
                 destination:
                   destination ||
                     %{
                       conversation_ref:
                         "slack:T#{suffix |> digest() |> String.slice(0, 12) |> String.upcase()}:C456",
                       thread_ref: "thread:#{suffix}",
                       transport: "slack"
                     },
                 episode_id: id,
                 episode_key: "publication:#{suffix}:#{id}",
                 native_input_id: "source:#{suffix}:#{id}",
                 occurred_at: @now,
                 payload: %{"text" => "Implement #{suffix}."},
                 turn_ref: "turn:#{suffix}:#{id}"
               })
             )

    assert {:ok, _session} =
             WorkSessions.pin_episode(id, "work-contributor", String.duplicate("a", 64),
               repository_ref: repository
             )

    assert {:ok, claim} = Custody.claim_next("worker:#{suffix}", 60)
    :ok = Ryker.Knowledge.KnowledgeSnapshot.expose(claim, [])
    bind_remote!(claim)
  end

  defp bind_remote!(claim, source \\ nil) do
    WorkerJob.pin!(claim.session)

    context = %{"input" => claim.episode.key}
    context = if source, do: Map.put(context, "workspace", %{"source" => source}), else: context

    assert {:ok, submission} =
             Submission.new(
               context,
               "Implement the frozen request.",
               %{"type" => "object"},
               "work-final-live-v3"
             )

    assert {:ok, frozen} =
             Custody.freeze_submission(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               submission,
               selected_input_refs: claim.episode.active_input_refs
             )

    assert {:ok, session} =
             Custody.bind_session(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               claim.session.generation,
               claim.session.create_generation,
               "coop-session:#{claim.episode.id}"
             )

    assert {:ok, turn} =
             Custody.bind_turn(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               session.generation,
               frozen.submit_generation,
               "coop-turn:#{claim.turn.id}"
             )

    %{claim | session: session, turn: turn}
  end

  defp review_request(offer, receipt) do
    %{
      actor_ref: "slack:user:U-operator",
      occurred_at: DateTime.add(@now, 1, :second),
      record_ref: offer.ref,
      request_ref: "interaction:review:#{offer.id}",
      target: %{
        conversation_ref: receipt["conversation_ref"],
        message_ref: receipt["message_ref"],
        thread_ref: receipt["thread_ref"],
        transport: receipt["transport"]
      }
    }
  end

  defp review_document(claim) do
    %{
      "candidate_head" => String.duplicate("6", 40),
      "candidate_tree" => String.duplicate("7", 40),
      "creation_base" => String.duplicate("1", 40),
      "gate" => "passed",
      "not_publishable_reasons" => [],
      "operation_id" => "op-review-#{claim.episode.id}",
      "parent_head" => String.duplicate("4", 40),
      "parent_tree" => String.duplicate("5", 40),
      "candidate_retained" => true,
      "patch_truncated" => false,
      "job_digest" => claim.session.worker_job_digest,
      "policy_findings" => [],
      "publishable" => true,
      "rebase" => "clean",
      "session_id" => claim.session.coop_session_id,
      "session_revision" => 7,
      "source_head" => String.duplicate("2", 40),
      "source_tree" => String.duplicate("3", 40)
    }
  end
end
