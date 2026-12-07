defmodule Ryker.Fixtures.Publication do
  @moduledoc false
  import Ryker.TestHelpers, only: [digest: 1]
  alias Ryker.Episodes
  alias Ryker.Fixtures.Episodes, as: EpisodeFixtures
  alias Ryker.Fixtures.WorkerJob
  alias Ryker.Fixtures.WorkSessions
  alias Ryker.Publication.Custody, as: PublicationCustody
  alias Ryker.Records
  alias Ryker.Work.{Custody, DeliveryReceipt, Result, Submission}

  # A deterministic model answer is an input. Run its real acceptance and
  # delivery custody after the publication outcome, without calling a model.
  def answer_publication!(candidate) do
    {:ok, claim} = Custody.claim_next("publication-report", 60, :work)
    :ok = Ryker.Knowledge.KnowledgeSnapshot.expose(claim, [])
    {:ok, submission} = Ryker.Inspectors.submission(claim)

    {:ok, frozen} =
      Custody.freeze_submission(
        claim.episode.id,
        claim.turn.turn_ref,
        claim.lease_ref,
        submission
      )

    {:ok, turn} =
      Custody.bind_turn(
        claim.episode.id,
        claim.turn.turn_ref,
        claim.lease_ref,
        claim.session.generation,
        frozen.submit_generation,
        "coop-report:#{claim.turn.id}"
      )

    :ok = Ryker.Knowledge.KnowledgeSnapshot.expose_submission(%{claim | turn: turn})
    sha = digest(candidate)

    {:ok, _staged} =
      Custody.stage_candidate(
        claim.episode.id,
        turn.turn_ref,
        claim.lease_ref,
        nil,
        nil,
        candidate,
        sha,
        1
      )

    {:ok, result} = Result.new(:reply, Jason.decode!(candidate))

    {:ok, _intent} =
      Custody.prepare_validation(
        claim.episode.id,
        turn.turn_ref,
        claim.lease_ref,
        sha,
        1,
        :accept,
        result
      )

    {:ok, accepted} =
      Custody.accept_result(
        claim.episode.id,
        claim.episode.key,
        turn.turn_ref,
        claim.lease_ref,
        sha,
        1,
        "validation:#{turn.id}"
      )

    accepted
  end

  @now ~U[2026-08-28 12:00:00.000000Z]

  @doc """
  A publication whose review has been requested and nothing further.

  The state a publication sits in while a review it cannot finish keeps failing,
  which is what production had for two days in September 2026.
  """
  def review_requested!(suffix, options \\ []) do
    repository = Keyword.get(options, :repository, "ryker")
    thread_ref = Keyword.get(options, :thread_ref, "thread:#{suffix}")
    # Sandbox transactions hold conversation advisory locks until the test exits.
    # Shared fixture destinations stalled four unrelated suites for 15 seconds;
    # only transport-integration tests should opt into an explicitly shared scope.
    fixture_workspace =
      "TPUBLICATION" <> (suffix |> digest() |> String.slice(0, 12) |> String.upcase())

    conversation_ref = Keyword.get(options, :conversation_ref, "slack:#{fixture_workspace}:C456")

    claim =
      claim_episode!(
        suffix,
        repository,
        thread_ref,
        conversation_ref,
        Keyword.get(options, :workspace_task, false),
        Keyword.get(options, :environment_ref)
      )

    {:ok, _goal} =
      Records.create(Records.token(claim.turn), "goal-#{suffix}", "goal", %{
        "authority" => "repository_write",
        "completion_contract" => "The implementation is committed and reviewed.",
        "id" => "engineering-#{suffix}",
        "kind" => "engineering",
        "requested_outcome" => "Implement #{suffix}",
        "required" => true,
        "stage" => "implementation",
        "writable_repository" => repository
      })

    {:ok, offer} =
      Records.create(Records.token(claim.turn), "publication-#{suffix}", "publication_offer", %{
        "body" => "Implements #{suffix} with focused regression coverage.",
        "title" => "Implement #{suffix}"
      })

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

    {:ok, _turn} =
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

    {:ok, result} = Result.new(:reply, final)

    {:ok, _intent} =
      Custody.prepare_validation(
        claim.episode.id,
        claim.turn.turn_ref,
        claim.lease_ref,
        candidate_sha256,
        1,
        :accept,
        result
      )

    {:ok, accepted} =
      Custody.accept_result(
        claim.episode.id,
        claim.episode.key,
        claim.turn.turn_ref,
        claim.lease_ref,
        candidate_sha256,
        1,
        "validation:#{claim.turn.id}"
      )

    {:ok, delivery} = Custody.claim_next("delivery:#{suffix}", 60, :delivery)

    {:ok, offer_receipt} =
      DeliveryReceipt.new(
        accepted.turn.delivery_ref,
        "slack",
        claim.episode.destination_conversation_ref,
        claim.episode.destination_thread_ref,
        "message:offer:#{suffix}"
      )

    {:ok, _settled} =
      Custody.confirm_delivery(
        claim.episode.id,
        claim.episode.key,
        claim.turn.turn_ref,
        delivery.lease_ref,
        offer_receipt
      )

    {:ok, %{publication: publication}} =
      PublicationCustody.request_review(%{
        actor_ref: "slack:user:U-operator",
        occurred_at: DateTime.add(@now, 1, :second),
        record_ref: offer.ref,
        request_ref: "interaction:review:#{offer.id}",
        target: %{
          conversation_ref: claim.episode.destination_conversation_ref,
          message_ref: offer_receipt["message_ref"],
          thread_ref: claim.episode.destination_thread_ref,
          transport: "slack"
        }
      })

    %{
      claim: claim,
      episode: claim.episode,
      options: options,
      publication: publication,
      repository: repository,
      suffix: suffix
    }
  end

  @doc """
  The trusted review Coop returned for #test's automatic-readiness QA task
  (`op_465712a7…`, harvested 2026-09-10): the gate failed on a clean rebase and
  `gate_failed` is its only reason, the same refusal the 2026-09-28 cards
  misreported. That producer omitted an empty `policy_findings`; Coop sends one now.
  """
  def harvested_refusal do
    "test/ryker/coop_fleet/fixtures/completed_review_after_timeout.json"
    |> File.read!()
    |> Jason.decode!()
    |> Map.fetch!("review")
    |> Map.delete("patch")
    |> Map.put("policy_findings", [])
  end

  @doc """
  A publication whose review is stored and delivered, and nothing further: `reviewed` for a
  passing gate, `blocked` for one that did not run.
  """
  def reviewed!(suffix, options \\ []) do
    %{claim: claim, publication: publication, repository: repository} =
      review_requested!(suffix, options)

    {:ok, review_claim} = PublicationCustody.claim_next("publication:review:#{suffix}", 60)

    {:ok, frozen} =
      PublicationCustody.freeze_review_revision(publication.ref, review_claim.lease_ref, 7)

    review = review_document(claim, options)

    {:ok, _reviewed} =
      PublicationCustody.store_review(
        publication.ref,
        review_claim.lease_ref,
        frozen.review_generation,
        review,
        nil
      )

    {:ok, review_delivery_claim} =
      PublicationCustody.claim_next("publication:review-delivery:#{suffix}", 60)

    {:ok, review_delivery} =
      PublicationCustody.delivery_request(review_delivery_claim.publication)

    {:ok, review_receipt} =
      DeliveryReceipt.new(
        review_delivery.ref,
        "slack",
        claim.episode.destination_conversation_ref,
        claim.episode.destination_thread_ref,
        "message:reviewed:#{suffix}"
      )

    {:ok, reviewed} =
      PublicationCustody.confirm_delivery(
        publication.ref,
        review_delivery_claim.lease_ref,
        review_receipt
      )

    %{claim: claim, publication: reviewed, repository: repository, review: review}
  end

  def approved!(suffix, options \\ []) do
    %{claim: claim, publication: reviewed, repository: repository, review: review} =
      reviewed!(suffix, options)

    {:ok, %{publication: approved}} =
      PublicationCustody.approve(%{
        actor_ref: "slack:user:U-operator",
        approval_ref: "interaction:publish:#{suffix}",
        occurred_at: DateTime.add(@now, 2, :second),
        publication_ref: reviewed.ref,
        target: %{
          conversation_ref: claim.episode.destination_conversation_ref,
          message_ref: reviewed.review_delivery_receipt["message_ref"],
          thread_ref: claim.episode.destination_thread_ref,
          transport: "slack"
        }
      })

    %{claim: claim, publication: approved, repository: repository, review: review}
  end

  def published!(suffix, options \\ []) do
    %{claim: claim, publication: publication, repository: repository, review: review} =
      approved!(suffix, options)

    github_repository = Keyword.get(options, :github_repository, "acme/ryker")
    pull_request_number = Keyword.get(options, :pull_request_number, 91)

    {:ok, publish_claim} = PublicationCustody.claim_next("publication:publish:#{suffix}", 60)

    receipt = %{
      "branch_ref" => "refs/heads/ryker/#{publication.id}",
      "candidate_tree" => review["candidate_tree"],
      "commit_sha" => review["candidate_head"],
      "pull_request_number" => pull_request_number,
      "pull_request_url" => "https://github.com/#{github_repository}/pull/#{pull_request_number}",
      "repository" => repository
    }

    {:ok, _published_ready} =
      PublicationCustody.store_publication(publication.ref, publish_claim.lease_ref, receipt)

    {:ok, result_claim} =
      PublicationCustody.claim_next("publication:result-delivery:#{suffix}", 60)

    {:ok, result_delivery} = PublicationCustody.delivery_request(result_claim.publication)

    {:ok, result_receipt} =
      DeliveryReceipt.new(
        result_delivery.ref,
        "slack",
        claim.episode.destination_conversation_ref,
        claim.episode.destination_thread_ref,
        "message:published:#{suffix}"
      )

    {:ok, published} =
      PublicationCustody.confirm_delivery(publication.ref, result_claim.lease_ref, result_receipt)

    %{episode: claim.episode, publication: published, receipt: receipt}
  end

  defp claim_episode!(
         suffix,
         repository,
         thread_ref,
         conversation_ref,
         workspace_task?,
         environment_ref
       ) do
    id = Ecto.UUID.generate()

    {:ok, _transition} =
      Episodes.apply(
        EpisodeFixtures.admit_input(%{
          destination: %{
            conversation_ref: conversation_ref,
            thread_ref: thread_ref,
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

    {:ok, session} =
      WorkSessions.pin_episode(id, "work-contributor", String.duplicate("a", 64),
        repository_ref: repository,
        environment_ref: environment_ref
      )

    # With `workspace_task: true`, the session works in a workspace task as a confirmed code
    # task's does (`Ryker.Records.TaskOffers`); the fake Coop of most callers binds none.
    if workspace_task? do
      session
      |> Ecto.Changeset.change(workspace_task: %{"offer_ref" => "task-card:#{suffix}"})
      |> Ryker.Repo.update!()
    end

    {:ok, claim} = Custody.claim_next("worker:#{suffix}", 60)
    :ok = Ryker.Knowledge.KnowledgeSnapshot.expose(claim, [])
    bind_remote!(claim)
  end

  defp bind_remote!(claim) do
    WorkerJob.pin!(claim.session)

    {:ok, submission} =
      Submission.new(
        %{"input" => claim.episode.key},
        "Implement the frozen request.",
        %{"type" => "object"},
        "work-final-live-v3"
      )

    {:ok, frozen} =
      Custody.freeze_submission(
        claim.episode.id,
        claim.turn.turn_ref,
        claim.lease_ref,
        submission
      )

    {:ok, session} =
      Custody.bind_session(
        claim.episode.id,
        claim.turn.turn_ref,
        claim.lease_ref,
        claim.session.generation,
        claim.session.create_generation,
        "coop-session:#{claim.episode.id}"
      )

    {:ok, turn} =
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

  # A gate that could not start is the hosted-runner incident's own shape: the
  # review is never publishable, yet the snapshot stays exactly identified, so
  # custody carries it to a published draft only through an operator approval.
  defp review_document(claim, options) do
    gate = Keyword.get(options, :gate, "passed")
    gate_error = Keyword.get(options, :gate_error)

    incomplete =
      case gate do
        "passed" ->
          %{}

        # AndrewDryga/test's review for PR #2 (op_2e42e57d…, 2026-09-30): a repository with no
        # checks has no gate error and one reason.
        "none" ->
          %{"not_publishable_reasons" => ["gate_not_configured"], "publishable" => false}

        "startup_error" ->
          %{
            "gate_error" => gate_error,
            "not_publishable_reasons" => ["gate_startup_error"],
            "publishable" => false
          }

        _unrun ->
          %{
            "gate_error" => gate_error,
            "not_publishable_reasons" => ["The trusted gate could not start."],
            "publishable" => false
          }
      end

    Map.merge(
      %{
        "candidate_head" => String.duplicate("6", 40),
        "candidate_tree" => String.duplicate("7", 40),
        "creation_base" => String.duplicate("1", 40),
        "gate" => gate,
        "not_publishable_reasons" => [],
        "operation_id" => "operation:review:#{claim.turn.id}",
        "parent_head" => String.duplicate("5", 40),
        "parent_tree" => String.duplicate("4", 40),
        "candidate_retained" => true,
        "patch_truncated" => false,
        "job_digest" => claim.session.worker_job_digest,
        "policy_findings" => [],
        "publishable" => true,
        "pull_request" => nil,
        "rebase" => "clean",
        "session_id" => claim.session.coop_session_id,
        "session_revision" => 7,
        "source_head" => String.duplicate("2", 40),
        "source_tree" => String.duplicate("3", 40)
      },
      incomplete
    )
  end
end
