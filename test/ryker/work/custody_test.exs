defmodule Ryker.Work.CustodyTest do
  use Ryker.DataCase, async: false
  import Ryker.TestHelpers, only: [digest: 1]
  import Ecto.Query
  alias Ryker.CoopFleet.{Bodies, Worker, WorkspaceCheckpointTransfer}
  alias Ryker.CoopFleet.ControlPlane, as: FleetControlPlane
  alias Ryker.Episodes
  alias Ryker.Fixtures.Episodes, as: EpisodeFixtures
  alias Ryker.Fixtures.Publication, as: PublicationFixture
  alias Ryker.Fixtures.WorkerJob
  alias Ryker.Fixtures.WorkSessions
  alias Ryker.Publication.Custody, as: PublicationCustody
  alias Ryker.Publication.Publication
  alias Ryker.QueryWork
  alias Ryker.Repo
  alias Ryker.Settings
  alias Ryker.Work.{Cancellation, Custody, Result, Session, Submission, Turn}
  alias Ryker.Work.Custody.Sessions

  @now ~U[2026-08-28 12:00:00.000000Z]
  @authority_digest String.duplicate("f", 64)
  @policy_digest String.duplicate("b", 64)
  @actor "control-plane:local"

  test "one worker owns one durable logical turn and episode session" do
    command = create_episode!("one-owner")

    assert {:ok, claim} = Custody.claim_next("worker:a", 60)
    assert claim.episode.key == command.episode_key
    assert claim.turn.turn_ref == command.turn_ref
    assert claim.turn.status == :pending
    assert claim.turn.submit_generation == 1
    assert claim.turn.validation_generation == 1
    assert claim.session.episode_id == claim.episode.id
    assert claim.session.policy == "work-read-only"
    assert claim.session.generation == 1
    assert claim.session.create_generation == 1
    assert claim.session.coop_session_id == nil
    assert Custody.claim_next("worker:b", 60) == {:ok, nil}
  end

  # Working copies lists every Coop session and a request's page shows its
  # work. Until 2026-09-26 both heard of a change from a trigger's NOTIFY and a
  # five-second poll; custody now announces each session and turn it writes
  # once the write commits.
  test "a session created, claimed and bound reaches the working copies list and its request" do
    :ok = Custody.subscribe_sessions()
    command = create_episode!("announced")
    episode_id = command.episode_id

    # The sessions topic carries every test's sessions, so this one's own id is
    # read, never taken from the first announcement (the gate once took another
    # test's).
    session_id =
      Repo.one!(
        from(session in Session, where: session.episode_id == ^episode_id, select: session.id)
      )

    assert_received {:work_session_updated, ^session_id}

    :ok = Episodes.subscribe_episode(episode_id)
    assert {:ok, claim} = Custody.claim_next("worker:announced", 60)
    assert_received {:episode_updated, ^episode_id}

    assert {:ok, _bound} =
             Custody.bind_session(
               episode_id,
               claim.turn.turn_ref,
               claim.lease_ref,
               claim.session.generation,
               claim.session.create_generation,
               "remote-announced-session"
             )

    assert_received {:work_session_updated, ^session_id}
    assert_received {:episode_updated, ^episode_id}
  end

  test "an unpinned episode cannot starve later authorized work" do
    unpinned = create_kernel_episode!("unpinned-oldest")

    {1, nil} =
      Repo.update_all(
        from(episode in Ryker.Episodes.Episode,
          where: episode.id == ^unpinned.episode_id
        ),
        set: [updated_at: ~U[2000-01-01 00:00:00.000000Z]]
      )

    pinned = create_episode!("pinned-later")

    assert {:ok, claim} = Custody.claim_next("worker:authorized", 60)
    assert claim.episode.id == pinned.episode_id
    assert claim.session.policy == "work-read-only"
  end

  test "an existing episode keeps its pinned policy when the configured default changes" do
    command = create_kernel_episode!("policy-default-evolves")

    assert {:ok, pinned} =
             WorkSessions.pin_episode(
               command.episode_id,
               "work-read-only",
               String.duplicate("a", 64),
               authority_digest: @authority_digest,
               repository_ref: "infrastructure"
             )

    assert pinned.repository_ref == "infrastructure"
    assert pinned.authority_digest == @authority_digest

    assert {:ok, original} =
             WorkSessions.pin_episode(
               command.episode_id,
               "work-read-only-v2",
               String.duplicate("b", 64),
               authority_digest: String.duplicate("e", 64),
               repository_ref: "backend"
             )

    assert original.policy == "work-read-only"
    assert original.authority_digest == @authority_digest
    assert original.repository_ref == "infrastructure"

    assert {:ok, claim} = Custody.claim_next("worker:new-default", 60)
    assert claim.session.id == original.id
    assert claim.session.policy == "work-read-only"
    assert claim.session.repository_ref == "infrastructure"
  end

  test "settings changes never rewrite a frozen job or its next-generation authority" do
    command = create_kernel_episode!("model-moved")

    assert {:ok, pinned} =
             WorkSessions.pin_episode(command.episode_id, "ryker-chat", @policy_digest,
               authority_digest: @authority_digest
             )

    pinned = WorkerJob.pin!(pinned)
    {:ok, snapshot} = Settings.initialize(@actor)

    assert {:ok, _} =
             Settings.save_work(
               %{conversation_models: ["codex:gpt-5.6-terra/high@default"]},
               snapshot.installation.revision,
               @actor
             )

    assert {:ok, claim} = Custody.claim_next("worker:model-moved", 60)
    assert claim.session.id == pinned.id
    assert claim.session.policy_digest == pinned.policy_digest
    assert claim.session.worker_job_document == pinned.worker_job_document
    assert claim.session.worker_job_digest == pinned.worker_job_digest
    authority = Sessions.session_authority(claim.session)
    assert authority.worker_job_document == pinned.worker_job_document
    assert authority.policy_digest == pinned.policy_digest
  end

  # Found live 2026-10-10: review comments on three drafts from 2026-10-01 put
  # their episodes back to work after their sessions were discarded. A new
  # session copies the episode's frozen Coop job, those jobs were version 1,
  # refused since 2026-10-08, so no claim could ever succeed. With no turn row
  # to wait on, every poll tried them first again: 878 failed claims in ten
  # minutes, for twelve hours, and nobody was told.
  test "work whose frozen job can never run again stops for a person instead of being claimed forever" do
    command = create_kernel_episode!("unrunnable")

    assert {:ok, pinned} =
             WorkSessions.pin_episode(command.episode_id, "ryker-chat", @policy_digest,
               authority_digest: @authority_digest
             )

    pinned = WorkerJob.pin!(pinned)
    refused = Map.put(pinned.worker_job_document, "version", 1)

    pinned
    |> Ecto.Changeset.change(
      cleanup_status: :discarded,
      worker_job_document: refused,
      worker_job_digest: Ryker.CanonicalJSON.worker_digest(refused)
    )
    |> Repo.update!()

    assert Custody.claim_next("worker:unrunnable", 60) == {:ok, nil}

    stopped = Repo.get_by!(Turn, episode_id: command.episode_id, turn_ref: command.turn_ref)
    assert stopped.status == :blocked
    assert stopped.last_error_code == "invalid_coop_worker_job"
    assert stopped.session_id == pinned.id
    assert Custody.claim_next("worker:unrunnable", 60) == {:ok, nil}
  end

  # A source outage spent eight attempts before a worker saw anything. A
  # lost lease before briefing must still be bounded if the host keeps dying.
  test "an unopened turn can recover a lost lease only within its original recovery window" do
    create_episode!("lost-before-submission")
    assert {:ok, first} = Custody.claim_next("worker:first", 300)
    expire_lease!(first.turn.id)

    {result, log} =
      ExUnit.CaptureLog.with_log(fn -> Custody.claim_next("worker:replacement", 300) end)

    assert {:ok, recovered} = result
    assert log =~ "work turn #{first.turn.id} resumed after lease expiry before submission"
    assert recovered.turn.work_attempt_count == 1
    refute recovered.lease_ref == first.lease_ref

    due!(first.turn.id, inserted_at: DateTime.add(Repo.now!(), -7201, :second))
    expire_lease!(first.turn.id)
    assert {:ok, later} = Custody.claim_next("worker:later", 300)
    assert later.turn.work_attempt_count == 2
  end

  # Two saved answers stopped on claim nine without a validation verdict.
  # If the database cannot record a deferral, recover the exact draft.
  test "lease recovery preserves the original candidate without spending another submission" do
    original = staged_candidate!("lost-before-validation").turn

    for _ <- 1..8 do
      expire_lease!(original.id)
      assert {:ok, claim} = Custody.claim_next("worker:recover-validation", 300)
      assert claim.turn.work_attempt_count == 1
      assert claim.turn.coop_turn_id == original.coop_turn_id
      assert claim.turn.candidate_sha256 == original.candidate_sha256
      assert claim.turn.validation_generation == original.validation_generation
      assert is_nil(claim.turn.validation_intent)
    end

    assert Custody.renew(original.episode_id, original.turn_ref, original.lease_ref, 60) ==
             {:error, :work_lease_lost}
  end

  test "a frozen turn context and Coop session survive lease expiry" do
    create_episode!("crash-recovery")
    assert {:ok, first} = Custody.claim_next("worker:a", 30)

    model_context = %{
      "episode_id" => first.episode.id,
      "request" => String.duplicate("Check the current state. ", 2_000),
      "semantic_version" => first.episode.semantic_version,
      "turn_ref" => first.turn.turn_ref
    }

    submission = submission!(model_context)

    assert {:ok, frozen} =
             Custody.freeze_submission(
               first.episode.id,
               first.turn.turn_ref,
               first.lease_ref,
               submission
             )

    assert frozen.submission == submission
    assert byte_size(frozen.submission_fingerprint) == 64

    assert {:ok, session} =
             Custody.bind_session(
               first.episode.id,
               first.turn.turn_ref,
               first.lease_ref,
               first.session.generation,
               first.session.create_generation,
               "remote_episode_1"
             )

    assert session.coop_session_id == "remote_episode_1"

    # Each lease check and reclaim used to read the whole submission twice,
    # once before locking the session and once with the turn locked.
    {renewal, renewal_reads} =
      QueryWork.statements(fn ->
        Custody.renew(first.episode.id, first.turn.turn_ref, first.lease_ref, 90)
      end)

    assert {:ok, renewed} = renewal
    assert renewed.submission == submission

    expire_lease!(first.turn.id)
    {result, claim_reads} = QueryWork.statements(fn -> Custody.claim_next("worker:b", 30) end)
    assert {:ok, recovered} = result
    assert recovered.turn.id == first.turn.id
    assert recovered.turn.work_attempt_count == 2
    assert recovered.turn.submission == submission
    assert recovered.turn.submission_fingerprint == frozen.submission_fingerprint
    assert recovered.session.id == first.session.id
    assert recovered.session.coop_session_id == "remote_episode_1"

    for reads <- [claim_reads, renewal_reads] do
      assert QueryWork.bytes_returned(reads, "episode_work_turns") <
               byte_size(model_context["request"]) + 5_000
    end
  end

  test "a retry cannot replace the frozen context or episode session" do
    create_episode!("immutable-bindings")
    assert {:ok, claim} = Custody.claim_next("worker:a", 60)

    frozen_submission = submission!(%{"request" => "first"})
    different_submission = submission!(%{"request" => "different"})

    assert {:ok, _turn} =
             Custody.freeze_submission(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               frozen_submission
             )

    assert {:error, {:work_submission_conflict, _stored_fingerprint}} =
             Custody.freeze_submission(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               different_submission
             )

    assert {:ok, _session} =
             Custody.bind_session(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               claim.session.generation,
               claim.session.create_generation,
               "remote_episode_1"
             )

    assert {:ok, _session} =
             Custody.bind_session(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               claim.session.generation,
               claim.session.create_generation,
               "remote_episode_1"
             )

    assert Custody.bind_session(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             claim.session.generation,
             claim.session.create_generation,
             "remote_episode_2"
           ) == {:error, {:work_session_conflict, "remote_episode_1"}}
  end

  test "renewal extends only the current fenced lease" do
    create_episode!("lease-renewal")
    assert {:ok, claim} = Custody.claim_next("worker:a", 30)

    assert {:ok, renewed} =
             Custody.renew(claim.episode.id, claim.turn.turn_ref, claim.lease_ref, 90)

    assert DateTime.compare(renewed.lease_expires_at, claim.turn.lease_expires_at) == :gt

    assert Custody.renew(
             claim.episode.id,
             claim.turn.turn_ref,
             "work-lease:stale",
             90
           ) == {:error, :work_lease_lost}

    assert Custody.claim_next("worker:b", 30) == {:ok, nil}
  end

  # A lease that ran out read as a turn that no longer existed, so the worker's dispatcher took
  # the turn for gone, tried to stop it with the same spent lease and logged "dispatcher failed"
  # (2026-10-04 review).
  test "a worker whose lease ran out hears that it lost the lease" do
    create_episode!("lease-expired")
    assert {:ok, claim} = Custody.claim_next("worker:a", 30)

    Repo.update_all(from(turn in Turn, where: turn.id == ^claim.turn.id),
      set: [lease_expires_at: ~U[2000-01-01 00:00:00.000000Z]]
    )

    assert Custody.defer(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             1,
             "test",
             "the lease ran out"
           ) == {:error, :work_lease_lost}
  end

  test "only a confirmed pre-resource failure spends an operation generation" do
    create_episode!("operation-generations")
    assert {:ok, claim} = Custody.claim_next("worker:a", 60)

    assert {:ok, create_retry} =
             Custody.advance_session_create(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               1
             )

    assert create_retry.create_generation == 2

    assert Custody.advance_session_create(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             1
           ) == {:error, {:work_session_create_generation_conflict, 2}}

    submission = submission!(%{"request" => "retry-safe"})

    assert {:ok, frozen} =
             Custody.freeze_submission(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               submission
             )

    assert {:ok, session} =
             Custody.bind_session(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               claim.session.generation,
               create_retry.create_generation,
               "remote_episode_retry"
             )

    assert Custody.advance_session_create(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             create_retry.create_generation
           ) == {:error, :work_session_already_bound}

    assert {:ok, submit_retry} =
             Custody.advance_turn_submit(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               1
             )

    assert submit_retry.submit_generation == 2
    assert submit_retry.submission == frozen.submission

    assert {:ok, bound} =
             Custody.bind_turn(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               session.generation,
               submit_retry.submit_generation,
               "remote_turn_2"
             )

    assert bound.coop_turn_id == "remote_turn_2"

    assert {:ok, exact_retry} =
             Custody.bind_turn(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               session.generation,
               submit_retry.submit_generation,
               "remote_turn_2"
             )

    assert exact_retry.id == bound.id

    assert Custody.bind_turn(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             session.generation,
             submit_retry.submit_generation,
             "different_turn"
           ) == {:error, {:work_turn_conflict, "remote_turn_2"}}

    assert Custody.advance_turn_submit(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             submit_retry.submit_generation
           ) == {:error, :work_turn_already_bound}
  end

  test "two episodes may use the same episode-scoped turn reference" do
    first = create_episode!("shared-ref-a", "turn:shared")
    second = create_episode!("shared-ref-b", "turn:shared")

    assert {:ok, first_claim} =
             Custody.claim_next("worker:a", 60)

    assert {:ok, second_claim} =
             Custody.claim_next("worker:b", 60)

    assert MapSet.new([first_claim.episode.key, second_claim.episode.key]) ==
             MapSet.new([first.episode_key, second.episode_key])

    assert first_claim.turn.turn_ref == "turn:shared"
    assert second_claim.turn.turn_ref == "turn:shared"
    refute first_claim.turn.episode_id == second_claim.turn.episode_id
  end

  test "a worker loses custody as soon as an owner transfer is requested" do
    command = create_episode!("owner-fence")
    assert {:ok, claim} = Custody.claim_next("worker:a", 60)

    assert {:ok, requested} =
             Custody.request_transfer(
               claim.episode.id,
               command.episode_key,
               command.turn_ref,
               "turn:replacement",
               "transfer:#{Ecto.UUID.generate()}"
             )

    assert requested.turn.status == :cancel_pending
    assert requested.episode.owner_ref == command.turn_ref

    assert Custody.freeze_submission(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             submission!(%{"request" => "stale"})
           ) == {:error, :work_lease_lost}

    assert Custody.bind_session(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             claim.session.generation,
             claim.session.create_generation,
             "remote_stale"
           ) == {:error, :work_lease_lost}

    assert {:ok, cancellation_claim} = Custody.claim_next("worker:transfer-cleanup", 60, :work)

    assert {:ok, receipt} =
             Cancellation.absent_receipt(
               "ryker:work:create:#{claim.session.id}:g#{claim.session.create_generation}",
               nil,
               nil,
               nil,
               nil
             )

    assert {:ok, _settled} =
             Custody.settle_cancellation(
               claim.episode.id,
               claim.episode.key,
               claim.turn.turn_ref,
               cancellation_claim.lease_ref,
               receipt
             )

    assert Custody.renew(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             60
           ) == {:error, :work_turn_not_claimable}

    assert {:ok, replacement} = Custody.claim_next("worker:b", 60)
    assert replacement.turn.turn_ref == "turn:replacement"
    assert replacement.session.policy == claim.session.policy
    assert replacement.session.generation == claim.session.generation
    assert replacement.session.id == claim.session.id

    stale_turn = Repo.get!(Turn, claim.turn.id)
    assert stale_turn.status == :superseded
    assert stale_turn.last_error_code == "owner_transferred"
    assert stale_turn.lease_ref == nil
  end

  test "the database refuses a turn bound to another episode's Coop session" do
    create_episode!("session-episode-a")
    assert {:ok, first} = Custody.claim_next("worker:a", 60)

    create_episode!("session-episode-b")
    assert {:ok, second} = Custody.claim_next("worker:b", 60)

    assert {:error, changeset} =
             Ecto.UUID.generate()
             |> Turn.Changeset.insert(
               second.episode.id,
               first.session.id,
               "turn:cross-episode:#{Ecto.UUID.generate()}"
             )
             |> Repo.insert()

    assert "does not exist" in errors_on(changeset).session_id
  end

  test "session and turn generations reject out-of-order remote bindings" do
    create_episode!("binding-order")
    assert {:ok, claim} = Custody.claim_next("worker:binding-order", 60)

    assert Custody.bind_session(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             2,
             1,
             "remote:wrong-session-generation"
           ) == {:error, {:work_session_generation_conflict, 1}}

    assert Custody.bind_session(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             1,
             2,
             "remote:wrong-create-generation"
           ) == {:error, {:work_session_create_generation_conflict, 1}}

    assert Custody.rotate_session(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             1
           ) == {:error, :work_session_not_bound}

    assert Custody.bind_turn(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             1,
             1,
             "remote:turn-before-session"
           ) == {:error, :work_session_not_bound}

    assert Custody.advance_turn_submit(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             1
           ) == {:error, :work_session_not_bound}

    assert {:ok, session} =
             Custody.bind_session(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               1,
               1,
               "remote:binding-order"
             )

    assert Custody.bind_turn(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             2,
             1,
             "remote:wrong-turn-session"
           ) == {:error, {:work_session_generation_conflict, 1}}

    assert Custody.bind_turn(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             session.generation,
             2,
             "remote:wrong-submit-generation"
           ) == {:error, {:work_turn_submit_generation_conflict, 1}}

    assert Custody.bind_turn(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             session.generation,
             1,
             "remote:turn-before-freeze"
           ) == {:error, :work_submission_not_frozen}

    assert Custody.advance_turn_submit(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             1
           ) == {:error, :work_submission_not_frozen}

    assert {:ok, _turn} =
             Custody.freeze_submission(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               submission!(%{"request" => "binding order"})
             )

    # A session that closed after the briefing was frozen, and before Coop had it, could not be
    # replaced: rotation refused the frozen briefing and the request stopped for a person
    # (2026-10-04 review). It is built again for the new session.
    assert {:ok, %{session: replacement, turn: thawed}} =
             Custody.rotate_session(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               session.generation
             )

    assert replacement.generation == session.generation + 1
    assert thawed.session_id == replacement.id
    assert thawed.submission == nil
    assert thawed.submission_fingerprint == nil
  end

  test "candidate validation cannot outrun its bound remote turn" do
    create_episode!("candidate-order")
    assert {:ok, claim} = Custody.claim_next("worker:candidate-order", 60)
    candidate = ~s({"message":"candidate"})
    candidate_sha256 = digest(candidate)

    assert Custody.stage_candidate(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             nil,
             nil,
             candidate,
             candidate_sha256,
             1
           ) == {:error, :work_turn_not_bound}

    assert Custody.prepare_validation(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             candidate_sha256,
             1,
             {:reject, ["not ready"]},
             nil
           ) == {:error, :work_turn_not_bound}

    assert {:ok, _submission} =
             Custody.freeze_submission(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               submission!(%{"request" => "candidate order"})
             )

    assert {:ok, session} =
             Custody.bind_session(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               1,
               1,
               "remote:candidate-order"
             )

    assert {:ok, _turn} =
             Custody.bind_turn(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               session.generation,
               1,
               "remote:turn:candidate-order"
             )

    assert {:ok, staged} =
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

    different = ~s({"message":"different"})
    different_sha256 = digest(different)

    assert Custody.stage_candidate(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             staged.candidate_sha256,
             staged.candidate_attempt,
             different,
             different_sha256,
             1
           ) == {:error, {:work_candidate_attempt_conflict, 1}}

    assert {:error, {:work_candidate_conflict, ^candidate_sha256}} =
             Custody.stage_candidate(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               String.duplicate("0", 64),
               1,
               different,
               different_sha256,
               2
             )

    assert Custody.advance_validation(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             candidate_sha256,
             1,
             1
           ) == {:error, :work_validation_intent_not_frozen}

    assert {:ok, exact_candidate_retry} =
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

    assert exact_candidate_retry.id == staged.id

    assert {:ok, intent} =
             Custody.prepare_validation(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               candidate_sha256,
               1,
               {:reject, ["not ready"]},
               nil
             )

    assert {:ok, exact_intent_retry} =
             Custody.prepare_validation(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               candidate_sha256,
               1,
               {:reject, ["not ready"]},
               nil
             )

    assert exact_intent_retry.validation_intent_fingerprint ==
             intent.validation_intent_fingerprint

    assert [rejected_attempt] = exact_intent_retry.validation_history
    assert rejected_attempt["candidate_attempt"] == 1
    assert rejected_attempt["candidate_sha256"] == candidate_sha256
    assert rejected_attempt["intent_fingerprint"] == intent.validation_intent_fingerprint
    assert rejected_attempt["parse"] == "JSON object"
    assert rejected_attempt["response_bytes"] == byte_size(candidate)
    assert rejected_attempt["verdict"] == "reject"
    assert rejected_attempt["violations"] == ["not ready"]
    assert {:ok, _recorded_at, 0} = DateTime.from_iso8601(rejected_attempt["recorded_at"])

    assert {:error, {:work_validation_intent_conflict, stored_intent}} =
             Custody.prepare_validation(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               candidate_sha256,
               1,
               {:reject, ["different correction"]},
               nil
             )

    assert stored_intent == intent.validation_intent_fingerprint

    assert Custody.advance_validation(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             candidate_sha256,
             1,
             2
           ) == {:error, {:work_validation_generation_conflict, 1}}

    assert {:ok, advanced} =
             Custody.advance_validation(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               candidate_sha256,
               1,
               1
             )

    assert advanced.validation_generation == 2

    assert {:ok, replaced} =
             Custody.stage_candidate(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               candidate_sha256,
               1,
               different,
               different_sha256,
               2
             )

    assert replaced.candidate_attempt == 2
    assert replaced.validation_intent == nil
    assert replaced.validation_history == [rejected_attempt]
  end

  test "outbound mutation fences reject malformed identity before invoking Coop" do
    create_episode!("mutation-fence-contract")
    assert {:ok, claim} = Custody.claim_next("worker:mutation-fence-contract", 60)
    callback = fn -> flunk("invalid mutation request reached Coop") end

    assert Custody.with_mutation_fence(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             %{},
             callback
           ) == {:error, {:invalid_work_mutation_fence, :request}}

    base = %{
      kind: :create_session,
      lease_seconds: 60,
      operation_key: "operation:mutation-fence-contract",
      operation_revision: nil
    }

    assert Custody.with_mutation_fence(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             %{base | kind: :unknown},
             callback
           ) == {:error, {:invalid_work_custody, :remote_operation_kind}}

    assert Custody.with_mutation_fence(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             %{base | operation_revision: 1},
             callback
           ) == {:error, {:invalid_work_custody, :remote_operation_revision}}

    assert Custody.with_mutation_fence(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             %{base | kind: :submit_turn},
             callback
           ) == {:error, {:invalid_work_custody, :remote_operation_revision}}

    assert Custody.with_mutation_fence(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             base,
             :not_a_callback
           ) == {:error, {:invalid_work_custody, :callback}}

    assert Custody.claim_next("worker:invalid-phase", 60, :unknown) ==
             {:error, {:invalid_work_custody, :phase}}
  end

  test "outbound mutation identity is frozen before Coop and cannot be rebound" do
    create_episode!("mutation-fence-identity")
    assert {:ok, claim} = Custody.claim_next("worker:mutation-fence-identity", 60)

    create = %{
      kind: :create_session,
      lease_seconds: 60,
      operation_key: "operation:create:mutation-fence-identity",
      operation_revision: nil
    }

    assert Custody.with_mutation_fence(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             create,
             fn -> :sent end
           ) == :sent

    assert Custody.with_mutation_fence(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             create,
             fn -> :exact_retry end
           ) == :exact_retry

    assert Custody.with_mutation_fence(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             %{create | operation_key: "operation:create:different"},
             fn -> flunk("a conflicting operation reached Coop") end
           ) ==
             {:error,
              {:work_remote_operation_conflict,
               {:create_session, "operation:create:mutation-fence-identity"}}}

    assert Custody.with_mutation_fence(
             claim.episode.id,
             claim.turn.turn_ref,
             "work-lease:stale",
             create,
             fn -> flunk("a stale worker reached Coop") end
           ) == {:error, :work_lease_lost}
  end

  # Found live 2026-09-12 — an operator retry of a failed create blocked instantly on
  # work_remote_operation_in_flight and every further retry repeated it; the documented
  # recovery path had no exit. Releasing a create that never reached Coop is the missing
  # third outcome, not an override: it clears one exact key, under the turn's own lease,
  # and spends nothing.
  test "releasing a create fence needs the exact key it was frozen with" do
    create_episode!("release-create-fence")
    assert {:ok, claim} = Custody.claim_next("worker:release-create-fence", 60)

    create = %{
      kind: :create_session,
      lease_seconds: 60,
      operation_key: "operation:create:release-create-fence",
      operation_revision: nil
    }

    assert Custody.with_mutation_fence(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             create,
             fn -> :sent end
           ) == :sent

    assert Custody.release_session_create(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             "operation:create:another"
           ) ==
             {:error,
              {:work_remote_operation_conflict,
               {:create_session, "operation:create:release-create-fence"}}}

    assert Custody.release_session_create(
             claim.episode.id,
             claim.turn.turn_ref,
             "work-lease:stale",
             create.operation_key
           ) == {:error, :work_lease_lost}

    assert {:ok, released} =
             Custody.release_session_create(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               create.operation_key
             )

    assert released.remote_operation_kind == nil
    assert released.remote_operation_key == nil

    # The key was never used, so it is not spent: the next attempt reuses it and the
    # session stays on the same create generation.
    assert Custody.with_mutation_fence(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             create,
             fn -> :retried end
           ) == :retried

    assert Repo.get!(Ryker.Work.Session, claim.session.id).create_generation ==
             claim.session.create_generation
  end

  test "state tools bind the exact turn after its remote session exists" do
    create_episode!("state-binding-order")
    assert {:ok, claim} = Custody.claim_next("worker:state-binding-order", 60)

    assert {:ok, _session} =
             Custody.bind_session(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               claim.session.generation,
               claim.session.create_generation,
               "remote:state-binding-order"
             )

    assert {:ok, bound_turn} =
             Custody.bind_state_tools(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               "https://state.example.test/mcp",
               String.duplicate("b", 64)
             )

    assert bound_turn.id == claim.turn.id
    assert bound_turn.state_tools_endpoint == "https://state.example.test/mcp"
  end

  test "session rotation is generation-fenced and refuses a bound remote turn" do
    create_episode!("rotation-fence")
    assert {:ok, claim} = Custody.claim_next("worker:rotation-fence", 60)

    assert {:ok, bound_session} =
             Custody.bind_session(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               claim.session.generation,
               claim.session.create_generation,
               "remote:rotation-fence"
             )

    assert Custody.rotate_session(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             2
           ) == {:error, {:work_session_generation_conflict, 1}}

    assert {:ok, %{session: replacement}} =
             Custody.rotate_session(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               bound_session.generation
             )

    assert replacement.generation == 2

    assert {:ok, _submission} =
             Custody.freeze_submission(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               submission!(%{"request" => "rotation fence"})
             )

    assert {:ok, _bound_replacement} =
             Custody.bind_session(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               replacement.generation,
               replacement.create_generation,
               "remote:rotation-replacement"
             )

    assert {:ok, _turn} =
             Custody.bind_turn(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               replacement.generation,
               1,
               "remote:turn:rotation-fence"
             )

    assert Custody.rotate_session(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             replacement.generation
           ) == {:error, :work_turn_already_bound}
  end

  # A replacement generation is the same custody, never a new resolution: it
  # keeps the environment the work started in (and with it the Emisar pin and
  # the mounted repositories) even if the environment changed since.
  test "session rotation preserves the pinned writable workspace task" do
    command = create_kernel_episode!("workspace-task-rotation")

    workspace_task = %{
      "authority_limits" => ["must not deploy"],
      "offer_ref" => "record:task_offer:workspace-task-rotation",
      "prompt" => "Continue the exact writable workspace.",
      "source_refs" => [],
      "success_checks" => ["focused tests pass"],
      "title" => "Preserve workspace authority"
    }

    repository_context = %{
      "context_ref" => "platform",
      "parallel_goal_limit" => 2,
      "primary_repository" => "ryker",
      "read_only_repositories" => ["coop"]
    }

    assert {:ok, {:ok, pinned}} =
             Repo.transaction(fn ->
               Custody.pin_task_episode_in_transaction(
                 command.episode_id,
                 "work-writable",
                 String.duplicate("a", 64),
                 "ryker",
                 workspace_task,
                 environment_ref: "platform",
                 repository_context: repository_context
               )
             end)

    assert pinned.workspace_task == workspace_task
    assert pinned.environment_ref == "platform"
    assert {:ok, claim} = Custody.claim_next("worker:workspace-task-rotation", 60)

    assert {:ok, bound_session} =
             Custody.bind_session(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               claim.session.generation,
               claim.session.create_generation,
               "remote:workspace-task-rotation"
             )

    assert {:ok, %{session: replacement}} =
             Custody.rotate_session(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               bound_session.generation
             )

    assert replacement.generation == 2
    assert replacement.repository_ref == "ryker"
    assert replacement.repository_context == repository_context
    assert replacement.environment_ref == "platform"
    assert replacement.workspace_task == workspace_task
  end

  test "malformed custody commands fail with typed errors before touching durable work" do
    episode_id = Ecto.UUID.generate()
    digest = String.duplicate("a", 64)
    ref = "bounded-ref"

    assert Custody.pin_episode_in_transaction(episode_id, ref, digest) ==
             {:error, :work_transaction_required}

    assert WorkSessions.pin_episode(episode_id, ref, digest) == {:error, :episode_not_found}

    assert WorkSessions.pin_episode(episode_id, ref, digest, repository_ref: <<0>>) ==
             {:error, {:invalid_work_custody, :repository_ref}}

    assert Custody.freeze_submission(episode_id, ref, ref, :invalid) ==
             {:error, {:invalid_work_submission, :fields}}

    assert Custody.bind_state_tools(episode_id, ref, ref, "", digest) ==
             {:error, {:invalid_work_custody, :state_tools_endpoint}}

    assert Custody.bind_state_tools(episode_id, ref, ref, "https://state.test/mcp", "bad") ==
             {:error, {:invalid_work_custody, :state_tools_token_sha256}}

    assert Custody.bind_session(episode_id, ref, ref, 0, 1, "coop-session") ==
             {:error, {:invalid_work_custody, :session_generation}}

    assert Custody.advance_session_create(episode_id, ref, ref, 0) ==
             {:error, {:invalid_work_custody, :create_generation}}

    assert Custody.rotate_session(episode_id, ref, ref, 0) ==
             {:error, {:invalid_work_custody, :session_generation}}

    assert Custody.replace_session_after_placement_loss(episode_id, ref, ref, 0) ==
             {:error, {:invalid_work_custody, :session_generation}}

    assert Custody.bind_turn(episode_id, ref, ref, 1, 0, "coop-turn") ==
             {:error, {:invalid_work_custody, :submit_generation}}

    assert Custody.advance_turn_submit(episode_id, ref, ref, 0) ==
             {:error, {:invalid_work_custody, :submit_generation}}

    assert Custody.stage_candidate(episode_id, ref, ref, digest, nil, "{}", digest, 1) ==
             {:error, {:invalid_work_custody, :expected_candidate_identity}}

    assert Custody.stage_candidate(episode_id, ref, ref, nil, nil, :invalid, digest, 1) ==
             {:error, {:invalid_work_custody, :candidate}}

    assert Custody.stage_candidate(episode_id, ref, ref, nil, nil, "{}", digest, 0) ==
             {:error, {:invalid_work_custody, :candidate_attempt}}

    assert Custody.stage_candidate(episode_id, ref, ref, nil, nil, "{}", digest, 1) ==
             {:error, {:invalid_work_custody, :candidate_sha256}}

    assert Custody.advance_validation(episode_id, ref, ref, digest, 1, 0) ==
             {:error, {:invalid_work_custody, :validation_generation}}

    assert Custody.accept_result(episode_id, ref, ref, ref, digest, 1, ref, :invalid) ==
             {:error, {:invalid_work_custody, :measurement}}

    assert Custody.freeze_cancellation_revision(episode_id, ref, ref, :invalid, 1) ==
             {:error, {:invalid_work_custody, :cancellation_revision_phase}}

    assert Custody.freeze_cancellation_revision(episode_id, ref, ref, :cancel_turn, 0) ==
             {:error, {:invalid_work_custody, :cancellation_revision}}

    assert Custody.settle_cancellation(episode_id, ref, ref, ref, %{}) ==
             {:error, {:invalid_work_cancellation, :receipt}}

    assert Custody.renew(episode_id, ref, ref, 0) ==
             {:error, {:invalid_work_custody, :lease_seconds}}

    assert Custody.defer(episode_id, ref, ref, 0, "error", "detail") ==
             {:error, {:invalid_work_custody, :retry_seconds}}

    assert Custody.block_delivery(episode_id, ref, ref, "", "detail") ==
             {:error, {:invalid_work_custody, :error_code}}

    assert Custody.retry_delivery(episode_id, ref, <<0>>) ==
             {:error, {:invalid_work_custody, :delivery_ref}}

    assert Custody.yield_progress(episode_id, ref, ref, 0) ==
             {:error, {:invalid_work_custody, :retry_seconds}}
  end

  test "durable Work phases cannot be applied out of order" do
    command = create_episode!("phase-order")
    assert {:ok, claim} = Custody.claim_next("worker:phase-order", 60)
    digest = digest("{}")

    assert {:error, reason} =
             Custody.bind_turn(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               claim.session.generation,
               claim.turn.submit_generation,
               "remote-turn"
             )

    assert reason in [:work_submission_not_frozen, :work_session_not_bound]

    assert Custody.stage_candidate(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             nil,
             nil,
             "{}",
             digest,
             1
           ) == {:error, :work_turn_not_bound}

    assert Custody.prepare_validation(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             digest,
             1,
             {:reject, ["candidate is incomplete"]},
             nil
           ) == {:error, :work_turn_not_bound}

    assert Custody.advance_validation(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             digest,
             1,
             1
           ) == {:error, {:work_candidate_conflict, nil}}

    assert {:error, reason} =
             Custody.accept_result(
               claim.episode.id,
               command.episode_key,
               claim.turn.turn_ref,
               claim.lease_ref,
               digest,
               1,
               "validation-receipt"
             )

    assert reason in [:work_validation_intent_not_frozen, :work_candidate_not_staged]

    receipt = %{
      "conversation_ref" => claim.episode.destination_conversation_ref,
      "delivery_ref" => "delivery:phase-order",
      "message_ref" => "message:phase-order",
      "thread_ref" => claim.episode.destination_thread_ref,
      "transport" => claim.episode.destination_transport
    }

    assert Custody.confirm_delivery(
             claim.episode.id,
             command.episode_key,
             claim.turn.turn_ref,
             claim.lease_ref,
             receipt
           ) == {:error, :work_delivery_receipt_mismatch}

    assert {:ok, cancellation_receipt} =
             Cancellation.absent_receipt("create-key", nil, nil, nil, nil)

    assert Custody.settle_cancellation(
             claim.episode.id,
             command.episode_key,
             claim.turn.turn_ref,
             claim.lease_ref,
             cancellation_receipt
           ) == {:error, :work_cancellation_not_pending}

    assert Custody.block_delivery(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             "delivery_failed",
             "not in delivery custody"
           ) == {:error, :work_delivery_not_pending}

    assert Custody.retry_delivery(
             claim.episode.id,
             claim.turn.turn_ref,
             "delivery:phase-order"
           ) == {:error, :work_delivery_ref_mismatch}
  end

  test "frozen Coop and state-tool identities reconcile exact retries and reject rebinding" do
    create_episode!("frozen-identities")
    assert {:ok, claim} = Custody.claim_next("worker:frozen-identities", 60)
    submission = submission!(%{"input" => "first"})
    other_submission = submission!(%{"input" => "different"})
    state_digest = String.duplicate("b", 64)

    assert {:ok, frozen} =
             Custody.freeze_submission(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               submission
             )

    assert {:ok, exact_freeze_retry} =
             Custody.freeze_submission(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               submission
             )

    assert exact_freeze_retry.submission_fingerprint == frozen.submission_fingerprint

    assert {:error, {:work_submission_conflict, stored_fingerprint}} =
             Custody.freeze_submission(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               other_submission
             )

    assert stored_fingerprint == frozen.submission_fingerprint

    assert {:ok, state_turn} =
             Custody.bind_state_tools(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               "https://state.example.test/mcp",
               state_digest
             )

    assert {:ok, exact_state_retry} =
             Custody.bind_state_tools(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               "https://state.example.test/mcp",
               state_digest
             )

    assert exact_state_retry.id == state_turn.id

    assert Custody.bind_state_tools(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             "https://other.example.test/mcp",
             state_digest
           ) == {:error, :work_state_tools_binding_conflict}

    assert Custody.bind_session(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             claim.session.generation + 1,
             claim.session.create_generation,
             "remote-session"
           ) == {:error, {:work_session_generation_conflict, claim.session.generation}}

    assert Custody.bind_session(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             claim.session.generation,
             claim.session.create_generation + 1,
             "remote-session"
           ) ==
             {:error, {:work_session_create_generation_conflict, claim.session.create_generation}}

    assert {:ok, bound_session} =
             Custody.bind_session(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               claim.session.generation,
               claim.session.create_generation,
               "remote-session"
             )

    assert {:ok, exact_session_retry} =
             Custody.bind_session(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               claim.session.generation,
               claim.session.create_generation,
               "remote-session"
             )

    assert exact_session_retry.id == bound_session.id

    assert Custody.bind_session(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             claim.session.generation,
             claim.session.create_generation,
             "other-remote-session"
           ) == {:error, {:work_session_conflict, "remote-session"}}

    assert Custody.advance_session_create(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             claim.session.create_generation
           ) == {:error, :work_session_already_bound}

    assert Custody.bind_turn(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             claim.session.generation + 1,
             claim.turn.submit_generation,
             "remote-turn"
           ) == {:error, {:work_session_generation_conflict, claim.session.generation}}

    assert Custody.bind_turn(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             claim.session.generation,
             claim.turn.submit_generation + 1,
             "remote-turn"
           ) == {:error, {:work_turn_submit_generation_conflict, claim.turn.submit_generation}}

    assert {:ok, bound_turn} =
             Custody.bind_turn(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               claim.session.generation,
               claim.turn.submit_generation,
               "remote-turn"
             )

    assert {:ok, exact_turn_retry} =
             Custody.bind_turn(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               claim.session.generation,
               claim.turn.submit_generation,
               "remote-turn"
             )

    assert exact_turn_retry.id == bound_turn.id

    assert Custody.bind_turn(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             claim.session.generation,
             claim.turn.submit_generation,
             "other-remote-turn"
           ) == {:error, {:work_turn_conflict, "remote-turn"}}

    assert Custody.advance_turn_submit(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             claim.turn.submit_generation
           ) == {:error, :work_turn_already_bound}

    assert Custody.bind_state_tools(
             claim.episode.id,
             claim.turn.turn_ref,
             claim.lease_ref,
             "https://late.example.test/mcp",
             state_digest
           ) == {:error, :work_state_tools_binding_conflict}
  end

  # The Work and delivery lanes sleep until this moment (`PollingWorker.idle_delay/2`):
  # an answer too late or missing leaves a due turn waiting out the safety-net interval.
  # The 2026-09-27 crash was in this family, a due-time aggregate that came back without
  # a zone and crashed every Work and delivery lane on each poll while a row was due.
  # Nothing ran this query against rows before.
  test "each Work phase sleeps until its earliest retry, lapsing lease or review lease" do
    since = Repo.now!()
    at = &DateTime.add(since, &1, :second)
    assert Custody.next_due_at(since, :work) == nil

    # A retry's backoff. Deferring released the lease, so only the retry counts.
    create_episode!("due-retry")
    assert {:ok, retry} = Custody.claim_next("worker:due-retry", 60, :work)

    assert {:ok, %Turn{lease_ref: nil}} =
             Custody.defer(
               retry.episode.id,
               retry.turn.turn_ref,
               retry.lease_ref,
               1,
               "coop_unavailable",
               "Coop did not answer."
             )

    due!(retry.turn.id, next_attempt_at: at.(50))
    assert Custody.next_due_at(since, :work) == at.(50)

    # A claim nobody renews is taken again when its lease runs out.
    create_episode!("due-lease")
    assert {:ok, leased} = Custody.claim_next("worker:due-lease", 60, :work)
    due!(leased.turn.id, lease_expires_at: at.(40))
    assert Custody.next_due_at(since, :work) == at.(40)

    # Stopping a turn is Work too.
    stopping = create_episode!("due-stop")
    assert {:ok, stop} = Custody.claim_next("worker:due-stop", 60, :work)

    assert {:ok, %{turn: %Turn{status: :cancel_pending}}} =
             Custody.request_transfer(
               stop.episode.id,
               stopping.episode_key,
               stopping.turn_ref,
               "turn:due-stop:replacement",
               "transfer:#{Ecto.UUID.generate()}"
             )

    due!(stop.turn.id, next_attempt_at: at.(30))
    assert Custody.next_due_at(since, :work) == at.(30)

    # An accepted answer waits on a clock of its own, delivery's.
    delivery = delivery_pending!("due-delivery")
    assert {:ok, delivering} = Custody.claim_next("worker:due-delivery", 60, :delivery)
    assert delivering.turn.id == delivery.turn.id
    due!(delivering.turn.id, lease_expires_at: at.(60))
    assert Custody.next_due_at(since, :delivery) == at.(60)
    assert Custody.next_due_at(since, :work) == at.(30)

    # A review holds Work on its session until its lease runs out.
    %{publication: publication} = PublicationFixture.review_requested!("due-review")
    assert {:ok, %{publication: review}} = PublicationCustody.claim_next("publication:due", 60)
    assert review.id == publication.id

    {1, nil} =
      Repo.update_all(from(value in Publication, where: value.id == ^publication.id),
        set: [lease_expires_at: at.(20)]
      )

    assert Custody.next_due_at(since, :work) == at.(20)
    assert Custody.next_due_at(since, :delivery) == at.(60)

    # A moment already reached wakes nothing more: the lane takes it this poll.
    assert Custody.next_due_at(at.(40), :work) == at.(50)
  end

  test "a blocked turn is only portable when the fleet could restore it somewhere" do
    # The wiring, not the rule: the recovery surfaces ask Custody, and Custody
    # has to find this turn's own session and the operator's selected workspace
    # before the fleet can answer. Reading either one wrong offers a resume for
    # work that would restart from the repository instead.
    {:ok, %{installation: %{revision: revision}}} = Settings.initialize(@actor)
    {:ok, _snapshot} = Settings.save_work(%{workspace_ref: "workspace-main"}, revision, @actor)

    command = create_kernel_episode!("portable")

    assert {:ok, session} =
             WorkSessions.pin_episode(command.episode_id, "work-read-only", @policy_digest,
               authority_digest: @authority_digest,
               repository_ref: "ryker"
             )

    assert {:ok, claim} = Custody.claim_next("worker:portable", 60)
    blocked = %{claim.turn | status: :blocked}
    storage_root = storage_root!()

    # No worker yet, and no checkpoint: nothing to offer.
    assert Custody.portable_workspace(blocked, storage_root: storage_root) == nil

    enroll!("worker-portable")
    assert Custody.portable_workspace(blocked, storage_root: storage_root) == nil

    checkpoint!(session, Path.join(storage_root, "worker-bodies"))

    assert Custody.portable_workspace(blocked, storage_root: storage_root) == %{
             byte_size: 4_096,
             checkpoint_ref: "checkpoint:custody",
             repository_ref: "ryker"
           }

    # A turn with no session of its own has nowhere to resume from, and a turn
    # that is still running is not being resumed at all.
    assert Custody.portable_workspace(%Turn{status: :blocked}, storage_root: storage_root) == nil
    assert Custody.portable_workspace(claim.turn, storage_root: storage_root) == nil
  end

  defp enroll!(id) do
    Repo.insert!(%Worker{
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
      certificate_sha256: digest(id),
      clock_at: DateTime.utc_now(),
      id: id,
      last_seen_at: DateTime.utc_now(),
      state: :eligible,
      protocol_version: "2",
      sandbox_digest: String.duplicate("a", 64),
      workspace_ref: "workspace-main"
    })
  end

  defp storage_root! do
    root =
      Path.join(System.tmp_dir!(), "ryker-custody-state-#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf!(root) end)
    root
  end

  # A checkpoint as Ryker keeps one: its bundle an encrypted file stored under
  # the command that brought it.
  defp checkpoint!(session, body_root) do
    session = WorkerJob.pin!(session)

    assert {:ok, placement} =
             FleetControlPlane.place_session(
               session.id,
               %{
                 capability_names: ["controller-tools"],
                 repository_ref: session.repository_ref,
                 workspace_ref: "workspace-main"
               },
               60
             )

    assert {:ok, command} =
             FleetControlPlane.enqueue_command(
               placement.id,
               "checkpoint_workspace",
               %{
                 "coop_session_id" => "remote:#{session.id}",
                 "expected_revision" => 2,
                 "repository_ref" => session.repository_ref,
                 "session_ref" => session.id
               },
               "checkpoint:#{session.id}"
             )

    command =
      Repo.update!(
        Ecto.Changeset.change(command,
          completed_at: DateTime.utc_now(),
          operation_key: command.idempotency_key,
          result: %{"status" => 200, "body" => %{"state" => "stored"}},
          result_fingerprint: String.duplicate("d", 64),
          status: :succeeded
        )
      )

    bundle = :binary.copy(<<3>>, 4_096)
    sha256 = digest(bundle)
    reference = %{"sha256" => sha256, "byte_size" => byte_size(bundle)}
    key = Ryker.Secret.new(:binary.copy(<<9>>, 32))
    assert Bodies.put(body_root, command.id, :response, reference, [bundle], key) == :ok

    Repo.insert!(%WorkspaceCheckpointTransfer{
      body_command_id: command.id,
      bundle_byte_size: byte_size(bundle),
      bundle_sha256: sha256,
      checkpoint_ref: "checkpoint:custody",
      command_id: command.id,
      descriptor: %{"version" => 2, "checkpoint_ref" => "checkpoint:custody"},
      encryption_key_sha256: digest(Ryker.Secret.reveal(key)),
      id: Ecto.UUID.generate(),
      placement_generation: command.placement_generation,
      repository_ref: session.repository_ref,
      session_ref: session.id,
      worker_id: command.worker_id
    })
  end

  defp create_episode!(suffix, turn_ref \\ nil) do
    command = create_kernel_episode!(suffix, turn_ref)

    assert {:ok, _session} =
             WorkSessions.pin_episode(
               command.episode_id,
               "work-read-only",
               String.duplicate("a", 64)
             )

    command
  end

  defp create_kernel_episode!(suffix, turn_ref \\ nil) do
    command =
      EpisodeFixtures.admit_input(%{
        episode_id: Ecto.UUID.generate(),
        episode_key: "work:#{suffix}:#{Ecto.UUID.generate()}",
        native_input_id: "source:#{suffix}:#{Ecto.UUID.generate()}",
        occurred_at: @now,
        turn_ref: turn_ref || "turn:#{suffix}:#{Ecto.UUID.generate()}"
      })

    assert {:ok, _transition} = Episodes.apply(command)
    command
  end

  defp submission!(context) do
    assert {:ok, submission} =
             Submission.new(
               context,
               "Continue the episode from its frozen state.",
               %{
                 "additionalProperties" => false,
                 "properties" => %{"message" => %{"type" => "string"}},
                 "required" => ["message"],
                 "type" => "object"
               },
               "work-final-live-v3"
             )

    submission
  end

  defp due!(turn_id, fields),
    do: {1, nil} = Repo.update_all(from(turn in Turn, where: turn.id == ^turn_id), set: fields)

  defp staged_candidate!(suffix) do
    create_episode!(suffix)
    assert {:ok, claim} = Custody.claim_next("worker:#{suffix}", 60, :work)

    assert {:ok, _turn} =
             Custody.freeze_submission(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               submission!(%{"episode_id" => claim.episode.id})
             )

    assert {:ok, session} =
             Custody.bind_session(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               claim.session.generation,
               claim.session.create_generation,
               "coop-session:#{suffix}"
             )

    assert {:ok, turn} =
             Custody.bind_turn(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               session.generation,
               claim.turn.submit_generation,
               "coop-turn:#{suffix}"
             )

    candidate = ~s({"delivery":"reply","message":"Ready."})
    candidate_sha256 = digest(candidate)

    assert {:ok, staged} =
             Custody.stage_candidate(
               claim.episode.id,
               turn.turn_ref,
               claim.lease_ref,
               nil,
               nil,
               candidate,
               candidate_sha256,
               1
             )

    %{claim | turn: staged}
  end

  # A turn whose answer was accepted, waiting for its delivery.
  defp delivery_pending!(suffix) do
    claim = staged_candidate!(suffix)
    turn = claim.turn
    assert {:ok, result} = Result.new(:reply, %{"message" => "Ready."})

    assert {:ok, _turn} =
             Custody.prepare_validation(
               turn.episode_id,
               turn.turn_ref,
               turn.lease_ref,
               turn.candidate_sha256,
               1,
               :accept,
               result
             )

    assert {:ok, accepted} =
             Custody.accept_result(
               turn.episode_id,
               claim.episode.key,
               turn.turn_ref,
               turn.lease_ref,
               turn.candidate_sha256,
               1,
               "validation:#{suffix}"
             )

    accepted
  end

  defp expire_lease!(turn_id) do
    {1, nil} =
      Repo.update_all(
        from(turn in Turn, where: turn.id == ^turn_id),
        set: [lease_expires_at: ~U[2000-01-01 00:00:00.000000Z]]
      )
  end
end
