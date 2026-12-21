defmodule Ryker.Work.ResultCustodyTest do
  use Ryker.DataCase, async: true
  import Ryker.TestHelpers, only: [digest: 1]
  import Ecto.Query
  alias Ryker.Episodes
  alias Ryker.Episodes.{RoutingDigest, RoutingDigests}
  alias Ryker.Fixtures.Episodes, as: EpisodeFixtures
  alias Ryker.Fixtures.WorkSessions
  alias Ryker.Ingress
  alias Ryker.Inspectors
  alias Ryker.Records
  alias Ryker.Slack
  alias Ryker.Waits.EventSubscription
  alias Ryker.Work.{Custody, DeliveryReceipt, Result, Submission, SubmissionBuilder, Turn}
  alias Ryker.Work.{ValidationContext, ValidationIntent, Validator}

  @now ~U[2026-08-28 12:00:00.000000Z]

  test "a Coop candidate is frozen before validation and replaced only by exact digest" do
    work = bound_turn!("candidate-cas")
    second_candidate = ~s({"delivery":"reply","message":"second"})
    second_sha = digest(second_candidate)
    first_sha = work.candidate_sha256

    assert {:ok, staged} =
             Custody.stage_candidate(
               work.episode.id,
               work.turn.turn_ref,
               work.lease_ref,
               nil,
               nil,
               work.candidate,
               work.candidate_sha256,
               work.candidate_attempt
             )

    assert staged.candidate == work.candidate
    assert staged.candidate_sha256 == work.candidate_sha256

    assert {:ok, exact_retry} =
             Custody.stage_candidate(
               work.episode.id,
               work.turn.turn_ref,
               work.lease_ref,
               nil,
               nil,
               work.candidate,
               work.candidate_sha256,
               work.candidate_attempt
             )

    assert exact_retry.id == staged.id

    assert {:error, {:work_candidate_conflict, ^first_sha}} =
             Custody.stage_candidate(
               work.episode.id,
               work.turn.turn_ref,
               work.lease_ref,
               String.duplicate("0", 64),
               work.candidate_attempt,
               second_candidate,
               second_sha,
               2
             )

    assert {:ok, replaced} =
             Custody.stage_candidate(
               work.episode.id,
               work.turn.turn_ref,
               work.lease_ref,
               work.candidate_sha256,
               work.candidate_attempt,
               second_candidate,
               second_sha,
               2
             )

    assert replaced.candidate == second_candidate
    assert replaced.candidate_sha256 == second_sha
    assert replaced.candidate_attempt == 2
    assert replaced.validation_generation == 1

    assert {:ok, prepared_rejection} =
             Custody.prepare_validation(
               work.episode.id,
               work.turn.turn_ref,
               work.lease_ref,
               replaced.candidate_sha256,
               replaced.candidate_attempt,
               {:reject, ["The final result must answer the current request."]},
               nil
             )

    assert prepared_rejection.validation_intent["verdict"] == "reject"
    assert byte_size(prepared_rejection.validation_intent_fingerprint) == 64

    assert {:ok, validation_retry} =
             Custody.advance_validation(
               work.episode.id,
               work.turn.turn_ref,
               work.lease_ref,
               replaced.candidate_sha256,
               replaced.candidate_attempt,
               replaced.validation_generation
             )

    assert validation_retry.validation_generation == 2

    assert {:ok, repeated_bytes_new_attempt} =
             Custody.stage_candidate(
               work.episode.id,
               work.turn.turn_ref,
               work.lease_ref,
               replaced.candidate_sha256,
               replaced.candidate_attempt,
               replaced.candidate,
               replaced.candidate_sha256,
               3
             )

    assert repeated_bytes_new_attempt.candidate == replaced.candidate
    assert repeated_bytes_new_attempt.candidate_attempt == 3
    assert repeated_bytes_new_attempt.validation_generation == 1
    assert repeated_bytes_new_attempt.validation_intent == nil
    assert repeated_bytes_new_attempt.validation_intent_fingerprint == nil

    assert Custody.stage_candidate(
             work.episode.id,
             work.turn.turn_ref,
             work.lease_ref,
             second_sha,
             2,
             second_candidate,
             String.duplicate("f", 64),
             2
           ) == {:error, {:invalid_work_custody, :candidate_sha256}}
  end

  test "a candidate larger than Coop can return is rejected before persistence" do
    work = bound_turn!("candidate-bound")
    oversized = String.duplicate("x", 256 * 1_024 + 1)

    assert Custody.stage_candidate(
             work.episode.id,
             work.turn.turn_ref,
             work.lease_ref,
             nil,
             nil,
             oversized,
             digest(oversized),
             1
           ) == {:error, {:invalid_work_custody, :candidate}}
  end

  test "the validation mutation and accepted result are rebuilt only from one frozen intent" do
    work = bound_turn!("validation-intent")
    stage_candidate!(work)
    first = result!(:reply, %{"message" => "First approved answer."})
    changed = result!(:reply, %{"message" => "Different answer after restart."})

    assert {:ok, prepared} = prepare_accept!(work, first)
    assert prepared.validation_intent["verdict"] == "accept"
    assert prepared.validation_intent_fingerprint != nil

    assert {:ok, exact_retry} = prepare_accept!(work, first)
    assert exact_retry.id == prepared.id

    assert {:error, {:work_validation_intent_conflict, stored_fingerprint}} =
             Custody.prepare_validation(
               work.episode.id,
               work.turn.turn_ref,
               work.lease_ref,
               work.candidate_sha256,
               work.candidate_attempt,
               :accept,
               changed
             )

    assert stored_fingerprint == prepared.validation_intent_fingerprint

    assert {:ok, accepted} = accept_prepared!(work)
    assert accepted.turn.delivery_document == first.delivery_document
    refute accepted.turn.delivery_document == changed.delivery_document
  end

  test "a visible result and delivery advance atomically and exact retries are harmless" do
    work = bound_turn!("visible-result")
    stage_candidate!(work)
    result = result!(:reply, %{"message" => "Investigation complete."})

    assert {:ok, accepted} = accept!(work, result)
    assert accepted.episode.owner_kind == :delivery
    assert accepted.episode.owner_ref == accepted.turn.delivery_ref
    assert accepted.turn.status == :delivery_pending
    assert accepted.turn.validation_receipt == "validation-receipt-1"
    assert accepted.turn.result_ref == "result:#{work.turn.id}"
    assert accepted.turn.delivery_ref == "delivery:#{work.turn.id}"
    assert accepted.turn.delivery_document == result.delivery_document
    assert accepted.turn.lease_ref == nil

    cancel =
      EpisodeFixtures.cancel_episode(%{
        cancel_ref: "cancel-during-delivery:#{work.turn.id}",
        expected_owner: %{kind: :delivery, ref: accepted.turn.delivery_ref}
      })

    cancel = %{cancel | episode_key: work.episode.key}

    assert Episodes.apply(cancel) == {:error, :delivery_must_settle_before_cancel}

    assert {:ok, accepted_retry} = accept!(work, result)
    assert accepted_retry.turn.id == accepted.turn.id
    assert accepted_retry.episode.owner_ref == accepted.episode.owner_ref

    assert {:ok, delivery_claim} =
             Custody.claim_next("worker:delivery", 60)

    assert delivery_claim.turn.id == work.turn.id
    assert delivery_claim.turn.delivery_attempt_count == 1
    receipt = receipt(work, "1787932801.000100")

    wrong_destination = %{receipt | "conversation_ref" => "slack:T-tenant:C-other"}

    assert Custody.confirm_delivery(
             work.episode.id,
             work.episode.key,
             work.turn.turn_ref,
             delivery_claim.lease_ref,
             wrong_destination
           ) == {:error, :work_delivery_destination_mismatch}

    assert {:ok, delivered} =
             Custody.confirm_delivery(
               work.episode.id,
               work.episode.key,
               work.turn.turn_ref,
               delivery_claim.lease_ref,
               receipt
             )

    assert delivered.episode.state == :complete
    assert delivered.episode.owner_kind == nil
    assert delivered.turn.status == :settled
    assert delivered.turn.external_receipt == receipt
    assert delivered.turn.lease_ref == nil

    assert {:ok, delivered_retry} =
             Custody.confirm_delivery(
               work.episode.id,
               work.episode.key,
               work.turn.turn_ref,
               delivery_claim.lease_ref,
               receipt
             )

    assert delivered_retry.turn.id == delivered.turn.id
  end

  test "a destination pause preserves and rearms an accepted unsent delivery" do
    work = bound_turn!("paused-delivery")
    stage_candidate!(work)
    result = result!(:reply, %{"message" => "Preserve this accepted answer."})
    assert {:ok, accepted} = accept!(work, result)
    pause_ref = "slack-incident-room:archived:CINCIDENT"

    assert {:ok, paused} =
             Custody.pause_destination(work.episode.id, work.episode.key, pause_ref)

    assert paused.status == :settled
    assert paused.turn.status == :blocked
    assert paused.turn.delivery_document == accepted.turn.delivery_document
    assert paused.turn.delivery_ref == accepted.turn.delivery_ref
    assert paused.turn.validation_receipt == accepted.turn.validation_receipt
    assert Custody.claim_next("worker:paused-delivery", 60, :delivery) == {:ok, nil}

    assert {:ok, resumed} =
             Custody.resume_destination(work.episode.id, work.episode.key, pause_ref)

    assert resumed.status == :settled
    assert resumed.turn.status == :delivery_pending
    assert resumed.turn.delivery_document == accepted.turn.delivery_document
    assert resumed.turn.delivery_ref == accepted.turn.delivery_ref

    assert {:ok, delivery} = Custody.claim_next("worker:resumed-delivery", 60, :delivery)
    assert delivery.turn.id == work.turn.id
  end

  # A reply accepted for an incident room Slack then deleted could only wait
  # for a channel that never comes back, and the kernel rightly closes no
  # request under an accepted reply: the answer reached nobody and the request
  # stayed open for good. Ryker moves it to where people still read, with its
  # words and delivery reference, once, and never under an attempt in flight.
  test "a reply owed to a deleted destination moves once and never mid-attempt" do
    work = bound_turn!("moved-reply")
    stage_candidate!(work)
    result = result!(:reply, %{"message" => "Preserve this accepted answer."})
    assert {:ok, accepted} = accept!(work, result)
    gone = accepted.turn.delivery_target["conversation_ref"]

    alert = %{
      "conversation_ref" => "slack:TTENANT:CALERTS",
      "thread_ref" => "1787932800.000100",
      "transport" => "slack"
    }

    redirect = fn -> Custody.redirect_delivery(work.episode.id, work.episode.key, gone, alert) end

    # An attempt in flight finishes under its own lease.
    assert {:ok, attempt} = Custody.claim_next("worker:moved-reply", 60, :delivery)
    assert {:ok, %{status: :pending}} = redirect.()
    assert Repo.get!(Turn, accepted.turn.id).delivery_target == accepted.turn.delivery_target

    assert {:ok, _blocked} =
             Custody.block_delivery(
               work.episode.id,
               work.turn.turn_ref,
               attempt.lease_ref,
               "slack_api_error",
               ~s({:slack_api_error, "channel_not_found"})
             )

    assert {:ok, moved} = redirect.()
    assert moved.status == :pending
    assert moved.turn.status == :delivery_pending
    assert moved.turn.delivery_target == alert
    assert moved.turn.delivery_document == accepted.turn.delivery_document
    assert moved.turn.delivery_ref == accepted.turn.delivery_ref

    # Asked again, nothing moves twice.
    assert {:ok, again} = redirect.()
    assert again.status == :pending
    assert again.turn.delivery_retry_generation == moved.turn.delivery_retry_generation

    # Refused for good at its new place, it stays owed there for a person.
    assert {:ok, second} = Custody.claim_next("worker:moved-reply-alert", 60, :delivery)

    assert {:ok, _blocked} =
             Custody.block_delivery(
               work.episode.id,
               work.turn.turn_ref,
               second.lease_ref,
               "slack_api_error",
               ~s({:slack_api_error, "not_in_channel"})
             )

    assert {:ok, refused} = redirect.()
    assert refused.status == :refused
    assert refused.turn.status == :blocked
    assert refused.turn.delivery_target == alert

    # A retry settles it only where it now goes.
    assert {:ok, _rearmed} =
             Custody.retry_delivery(
               work.episode.id,
               work.turn.turn_ref,
               accepted.turn.delivery_ref
             )

    assert {:ok, third} = Custody.claim_next("worker:moved-reply-retry", 60, :delivery)

    assert Custody.confirm_delivery(
             work.episode.id,
             work.episode.key,
             work.turn.turn_ref,
             third.lease_ref,
             receipt(work, "1787932810.000100")
           ) == {:error, :work_delivery_destination_mismatch}

    assert {:ok, at_alert} =
             DeliveryReceipt.new(
               accepted.turn.delivery_ref,
               "slack",
               alert["conversation_ref"],
               alert["thread_ref"],
               "1787932810.000100"
             )

    assert {:ok, delivered} =
             Custody.confirm_delivery(
               work.episode.id,
               work.episode.key,
               work.turn.turn_ref,
               third.lease_ref,
               at_alert
             )

    assert delivered.episode.state == :complete

    # Nothing is owed any more.
    assert {:ok, %{status: :settled}} = redirect.()

    # A move names a complete place other than the one that is gone.
    for target <- [%{alert | "conversation_ref" => gone}, Map.delete(alert, "thread_ref")] do
      assert Custody.redirect_delivery(work.episode.id, work.episode.key, gone, target) ==
               {:error, {:invalid_work_custody, :target}}
    end
  end

  # Slack shares uploaded images a moment after the upload completes, and a
  # retry that found no share yet uploaded them again (2026-10-04 review). The
  # turn keeps what an attempt uploaded, an attempt that uploaded nothing keeps
  # it too, and only a person rearming the reply forgets it, so that a share
  # Slack never showed can be uploaded once more.
  test "the files an attempt uploaded stay with the reply until a person rearms it" do
    work = bound_turn!("uploaded-files")
    stage_candidate!(work)
    result = result!(:reply, %{"message" => "The chart is attached."})
    assert {:ok, accepted} = accept!(work, result)

    defer =
      &Custody.defer(work.episode.id, work.turn.turn_ref, &1, 1, "delivery_failed", "lost", &2)

    assert {:ok, first} = Custody.claim_next("worker:uploaded-files", 60, :delivery)

    for invalid <- [["F101", "F101"], List.duplicate("F101", 6), [""]] do
      assert defer.(first.lease_ref, invalid) == {:error, {:invalid_work_custody, :upload_refs}}
    end

    assert {:ok, %Turn{delivery_upload_refs: ["F101"]}} = defer.(first.lease_ref, ["F101"])

    make_due!(accepted.turn)
    assert {:ok, second} = Custody.claim_next("worker:uploaded-files", 60, :delivery)
    assert second.turn.delivery_upload_refs == ["F101"]
    assert {:ok, %Turn{delivery_upload_refs: ["F101"]}} = defer.(second.lease_ref, [])

    make_due!(accepted.turn)
    assert {:ok, third} = Custody.claim_next("worker:uploaded-files", 60, :delivery)

    assert {:ok, _blocked} =
             Custody.block_delivery(
               work.episode.id,
               work.turn.turn_ref,
               third.lease_ref,
               "delivery_share_pending",
               ~s({:delivery_share_pending, ["F101"]})
             )

    assert Repo.get!(Turn, accepted.turn.id).delivery_upload_refs == ["F101"]

    assert {:ok, %Turn{delivery_upload_refs: []}} =
             Custody.retry_delivery(
               work.episode.id,
               work.turn.turn_ref,
               accepted.turn.delivery_ref
             )
  end

  test "new input cannot erase an accepted reply and continues in the same episode session" do
    work = bound_turn!("queued-after-result")
    stage_candidate!(work)
    result = result!(:reply, %{"message" => "First answer."})
    assert {:ok, accepted} = accept!(work, result)

    assert {:ok, delivery_claim} =
             Custody.claim_next("worker:delivery", 60)

    queued = queued_input(work, "after-result")
    assert {:ok, queued_transition} = Episodes.apply(queued)
    assert queued_transition.episode.owner_kind == :delivery
    assert queued_transition.episode.queued_input_refs != []

    assert {:ok, delivered} =
             Custody.confirm_delivery(
               work.episode.id,
               work.episode.key,
               work.turn.turn_ref,
               delivery_claim.lease_ref,
               receipt(work, "1787932802.000100")
             )

    assert delivered.episode.state == :working
    assert delivered.episode.owner_kind == :turn
    assert delivered.episode.owner_ref == "turn:after:#{work.turn.id}"
    assert delivered.episode.active_input_refs != []

    assert {:ok, continuation} = Custody.claim_next("worker:continuation", 60)
    assert continuation.episode.id == work.episode.id
    assert continuation.turn.id != work.turn.id
    assert continuation.turn.turn_ref == delivered.episode.owner_ref
    assert continuation.session.id == work.session.id
    assert continuation.session.coop_session_id == work.session.coop_session_id
    assert accepted.turn.delivery_ref == "delivery:#{work.turn.id}"
  end

  test "a delivered question enters its durable input wait" do
    work = bound_turn!("question-wait")
    stage_candidate!(work)

    continuation = %{
      "deadline_at" => nil,
      "kind" => "wait",
      "wait_kind" => "input",
      "wait_ref" => "question:#{work.turn.id}"
    }

    result = result!(:reply, %{"message" => "Which rollout should I inspect?"}, nil, continuation)
    assert {:ok, accepted} = accept!(work, result)
    assert accepted.turn.continuation == continuation

    assert {:ok, delivery_claim} =
             Custody.claim_next("worker:question-delivery", 60)

    assert {:ok, delivered} =
             Custody.confirm_delivery(
               work.episode.id,
               work.episode.key,
               work.turn.turn_ref,
               delivery_claim.lease_ref,
               receipt(work, "1787932803.000100")
             )

    assert delivered.episode.state == :waiting_for_input
    assert delivered.episode.owner_kind == :input
    assert delivered.episode.owner_ref == continuation["wait_ref"]
    assert delivered.episode.owner_deadline_at == nil
  end

  test "queued input wins over a requested wait after Slack accepts the reply" do
    work = bound_turn!("queued-question")
    stage_candidate!(work)

    continuation = %{
      "deadline_at" => nil,
      "kind" => "wait",
      "wait_kind" => "input",
      "wait_ref" => "question:#{work.turn.id}"
    }

    result = result!(:reply, %{"message" => "Which rollout should I inspect?"}, nil, continuation)
    assert {:ok, _accepted} = accept!(work, result)
    assert {:ok, _queued} = Episodes.apply(queued_input(work, "answer-before-receipt"))

    assert {:ok, delivery_claim} =
             Custody.claim_next("worker:queued-question-delivery", 60)

    assert {:ok, delivered} =
             Custody.confirm_delivery(
               work.episode.id,
               work.episode.key,
               work.turn.turn_ref,
               delivery_claim.lease_ref,
               receipt(work, "1787932804.000100")
             )

    assert delivered.episode.state == :working
    assert delivered.episode.owner_kind == :turn
    assert delivered.episode.owner_ref == "turn:after:#{work.turn.id}"
    assert delivered.episode.active_input_refs != []
  end

  # A timer had 360 ms left when the answer passed validation. It elapsed
  # before the verdict was frozen, stopping the investigation after one try.
  test "a wait expiring during validation gets one correction on the same candidate" do
    fixture =
      Path.join(__DIR__, "fixtures/autonomous_deployment_timer_reply.json")
      |> File.read!()
      |> Jason.decode!()

    ref = fixture["wait"]["record_ref"]
    candidate = put_in(fixture["candidate"], ["outcome", "record_refs"], [ref])
    work = bound_turn!("timer-during-validation", Jason.encode!(candidate))
    stage_candidate!(work)

    deadline = DateTime.add(Repo.now!(), -1, :second)

    wait = %{
      "kind" => "event_wait",
      "wait_mode" => "timer",
      "continuation" => fixture["wait"]["continuation"]
    }

    wait = put_in(wait, ["continuation", "deadline_at"], DateTime.to_iso8601(deadline))
    clock = start_supervised!({Agent, fn -> DateTime.add(deadline, -360, :millisecond) end})

    validate = fn current ->
      now = Agent.get_and_update(clock, &{&1, nil}) || Repo.now!()
      context = ValidationContext.build(current.episode, current.turn)
      context = Map.put(context, "records", %{ref => wait})

      case Validator.validate(current.turn.candidate, context, now) do
        {:accept, %{result: result}} ->
          prepare_accept!(work, result)

        {:reject, violations} ->
          Custody.prepare_validation(
            work.episode.id,
            work.turn.turn_ref,
            work.lease_ref,
            work.candidate_sha256,
            work.candidate_attempt,
            {:reject, violations},
            nil
          )
      end
    end

    assert {:ok, checked} =
             Custody.prepare_candidate_validation(
               work.episode.id,
               work.turn.turn_ref,
               work.lease_ref,
               work.candidate_sha256,
               work.candidate_attempt,
               validate
             )

    assert %{"verdict" => "reject", "violations" => [correction]} = checked.validation_intent
    assert correction =~ ~s(deadlines passed: "#{ref}".)
    assert [%{"candidate_attempt" => 1, "verdict" => "reject"}] = checked.validation_history
    assert checked.final_preflight_candidate_sha256 == nil
    assert checked.candidate == work.candidate
    assert checked.coop_turn_id == work.turn.coop_turn_id
    assert accept_prepared!(work) == {:error, :work_validation_intent_not_accept}
  end

  test "an event wait is frozen in the delivery intent and expired delivery resumes immediately" do
    work = bound_turn!("event-wait")
    poll_after = ~U[2099-08-28 12:04:00.000000Z]
    deadline = ~U[2099-08-28 12:05:00.000000Z]

    assert {:ok, wait} =
             Records.create(Records.token(work.turn), "wait-for-rollout", "event_wait", %{
               "deadline_at" => DateTime.to_iso8601(deadline),
               "event_matcher" => %{
                 "cursor" => %{"revision" => "abc123"},
                 "match" => %{"revision" => "abc123", "state" => "healthy"},
                 "on_timeout" => "Report that rollout verification timed out.",
                 "poll_after" => DateTime.to_iso8601(poll_after),
                 "source_kind" => "github",
                 "type" => "source_event"
               },
               "kind" => "source_event",
               "verification" => "Verify the rollout is healthy."
             })

    stage_candidate!(work)

    continuation = %{
      "deadline_at" => deadline,
      "kind" => "wait",
      "wait_kind" => "event",
      "wait_ref" => wait.ref
    }

    result =
      result!(:reply, %{"message" => "I will verify this after the rollout."}, nil, continuation)

    assert {:ok, accepted} = accept!(work, result)
    assert accepted.turn.continuation["deadline_at"] == DateTime.to_iso8601(deadline)

    assert {:ok, delivery_claim} =
             Custody.claim_next("worker:event-delivery", 60)

    assert {:ok, delivered} =
             Custody.confirm_delivery(
               work.episode.id,
               work.episode.key,
               work.turn.turn_ref,
               delivery_claim.lease_ref,
               receipt(work, "1787932805.000100")
             )

    assert delivered.episode.state == :waiting_for_event
    assert delivered.episode.owner_kind == :event
    assert delivered.episode.owner_ref == continuation["wait_ref"]
    assert delivered.episode.owner_deadline_at == deadline

    assert %EventSubscription{
             cursor: %{"revision" => "abc123"},
             deadline_at: ^deadline,
             poll_after: ^poll_after,
             source_kind: "github",
             status: :active
           } = Ryker.Repo.get_by!(EventSubscription, record_id: wait.id)
  end

  # A timer fires only while its task waits on it. One set by a run that then stopped came due
  # while the task waited on nothing, stayed open and held up every later answer: a retried task
  # stopped again on 2026-10-08. The turn accepted after its time answers it, as firing would.
  test "accepting a result answers a timer whose time passed while the task was stopped" do
    work = bound_turn!("overdue-timer")

    assert {:ok, timer} =
             Records.create(Records.token(work.turn), "overdue-check", "event_wait", %{
               "deadline_at" => "2099-08-28T12:15:00Z",
               "event_matcher" => %{
                 "type" => "after",
                 "delay" => "10m",
                 "on_timeout" => "Run the overdue health check."
               },
               "kind" => "after",
               "verification" => "Run the overdue health check."
             })

    overdue = %{timer.continuation | "deadline_at" => "2026-08-28T11:00:00Z"}
    Repo.update!(Ecto.Changeset.change(timer, continuation: overdue))

    stage_candidate!(work)
    assert {:ok, _accepted} = accept!(work, result!(:none, nil, "Checked it."))

    assert Repo.get!(Records.Record, timer.id).status == :answered
  end

  # The same timer beside a wait the answer hands its task. A timer the answer named was
  # pending when the answer was checked; if its deadline passes before the answer is accepted,
  # it stays open for the task's next turn instead of being answered unseen.
  test "accepting a waiting result answers the timers it left out, never one it named" do
    work = bound_turn!("overdue-timer-beside-wait")

    timer = fn name, deadline ->
      assert {:ok, record} =
               Records.create(Records.token(work.turn), name, "event_wait", %{
                 "deadline_at" => "2099-08-28T12:15:00Z",
                 "event_matcher" => %{
                   "type" => "after",
                   "delay" => "10m",
                   "on_timeout" => "Run the overdue health check."
                 },
                 "kind" => "after",
                 "verification" => "Run the overdue health check."
               })

      continuation = %{record.continuation | "deadline_at" => deadline}
      Repo.update!(Ecto.Changeset.change(record, continuation: continuation))
    end

    overdue = timer.("overdue-check", "2026-08-28T11:00:00Z")
    named = timer.("later-check", "2026-08-28T12:30:00Z")
    stage_candidate!(work)

    continuation = %{
      "deadline_at" => ~U[2099-08-28 12:05:00.000000Z],
      "kind" => "wait",
      "wait_kind" => "event",
      "wait_ref" => "verification:#{work.turn.id}"
    }

    assert {:ok, prepared} =
             prepare_accept!(work, result!(:none, nil, "Checked it.", continuation))

    # The answer was checked before 12:05, while its own wait and the named timer were
    # pending, and both deadlines passed before it was accepted.
    expired =
      put_in(
        prepared.validation_intent,
        ["result", "continuation", "deadline_at"],
        "2026-08-28T12:05:00Z"
      )

    prepared
    |> Ecto.Changeset.change(
      validation_intent: expired,
      validation_intent_fingerprint: ValidationIntent.fingerprint(expired)
    )
    |> Repo.update!()

    assert {:ok, _accepted} = accept_prepared!(work)
    assert Repo.get!(Records.Record, overdue.id).status == :answered
    assert Repo.get!(Records.Record, named.id).status == :open
  end

  test "an event deadline elapsed during Slack delivery starts an immediate continuation" do
    {opening, opening_entry} =
      monitoring_message!("1787932800.000100", nil, "Please verify this.")

    source = %{
      destination: opening.destination,
      native_input_id: opening.native_input_id,
      payload: Ingress.Input.document(opening),
      revision: opening.revision
    }

    work =
      bound_turn!(
        "elapsed-event-wait",
        ~s({"delivery":"reply","message":"Investigation complete."}),
        source
      )

    stage_candidate!(work)
    deadline = ~U[2099-08-28 12:05:00.000000Z]

    continuation = %{
      "deadline_at" => deadline,
      "kind" => "wait",
      "wait_kind" => "event",
      "wait_ref" => "verification:#{work.turn.id}"
    }

    result = result!(:reply, %{"message" => "I will verify this shortly."}, nil, continuation)
    assert {:ok, accepted} = accept!(work, result)

    expired = %{
      continuation
      | "deadline_at" => DateTime.to_iso8601(~U[2020-08-28 12:05:00.000000Z])
    }

    accepted.turn
    |> Ecto.Changeset.change(continuation: expired)
    |> Ryker.Repo.update!()

    assert {:ok, delivery_claim} =
             Custody.claim_next("worker:elapsed-event-delivery", 60)

    assert {:ok, delivered} =
             Custody.confirm_delivery(
               work.episode.id,
               work.episode.key,
               work.turn.turn_ref,
               delivery_claim.lease_ref,
               receipt(work, "1787932806.000100")
             )

    assert delivered.turn.status == :settled
    assert delivered.turn.external_receipt["message_ref"] == "1787932806.000100"
    assert delivered.episode.state == :working
    assert delivered.episode.owner_kind == :turn
    assert delivered.episode.owner_ref == "turn:after:#{work.turn.id}"
    assert delivered.episode.active_input_refs == []

    assert {:ok, resumed} = Custody.claim_next("worker:elapsed-event-resume", 60, :work)
    assert {:ok, submission} = Inspectors.submission(resumed)

    host_continuation = submission["context"]["continuity"]["host_continuation"]
    assert host_continuation["resume_cause"] == "deadline_elapsed"
    assert host_continuation["requested"] == expired

    # Resuming the scheduled check is still tied to its original Slack thread.
    # A correction arriving after its new briefing must be considered before a write.
    assert {:ok, %{thread_receipt: receipt}} = SubmissionBuilder.prepare(resumed)
    assert receipt["opening"] == opening_entry.id
    assert Ryker.Work.ThreadUpdates.verify(resumed.episode, %{thread_receipt: receipt}) == :ok
    monitoring_message!("1787932801.000100", nil, "Separate request.")
    assert Ryker.Work.ThreadUpdates.verify(resumed.episode, %{thread_receipt: receipt}) == :ok

    monitoring_message!(
      "1787932802.000100",
      opening.source_item_ref,
      "I have the verification covered."
    )

    assert Ryker.Work.ThreadUpdates.verify(resumed.episode, %{thread_receipt: receipt}) ==
             {:error, :work_validation_state_changed}
  end

  test "a silent wait accepted after its frozen deadline settles into immediate verification" do
    # A remote acceptance may finish after its deadline. Retrying that already
    # accepted candidate forever would strand the episode without any delivery.
    work = bound_turn!("silent-expired-wait")
    stage_candidate!(work)

    continuation = %{
      "deadline_at" => ~U[2099-08-28 12:05:00.000000Z],
      "kind" => "wait",
      "wait_kind" => "event",
      "wait_ref" => "verification:#{work.turn.id}"
    }

    result = result!(:none, nil, "No material change to report.", continuation)
    assert {:ok, prepared} = prepare_accept!(work, result)

    # Advance only the frozen schedule across the acceptance boundary, without
    # a real sleep or altering the candidate/remote validation identity.
    expired =
      put_in(
        prepared.validation_intent,
        ["result", "continuation", "deadline_at"],
        "2020-08-28T12:05:00Z"
      )

    prepared
    |> Ecto.Changeset.change(
      validation_intent: expired,
      validation_intent_fingerprint: ValidationIntent.fingerprint(expired)
    )
    |> Ryker.Repo.update!()

    assert {:ok, accepted} = accept_prepared!(work)
    assert accepted.turn.status == :settled
    assert accepted.turn.delivery_ref == nil
    assert accepted.episode.state == :working
    assert accepted.episode.owner_ref == "turn:after:#{work.turn.id}"
    assert accepted.episode.active_input_refs == []
    assert {:ok, resumed} = Custody.claim_next("worker:silent-expired-resume", 60, :work)
    assert {:ok, submission} = Inspectors.submission(resumed)

    assert submission["context"]["continuity"]["host_continuation"]["resume_cause"] ==
             "deadline_elapsed"
  end

  test "the timeline retains the exact silent decision when there is no delivery document" do
    # A completed request had no visible outcome because silent Work creates no outbox document.
    work = bound_turn!("silent-timeline")
    stage_candidate!(work)
    reason = "This is an exact duplicate lifecycle revision."
    assert {:ok, accepted} = accept!(work, result!(:none, nil, reason))
    assert accepted.turn.delivery_document == nil

    assert {:ok, snapshot} = Ryker.ControlPlane.EpisodeProjection.fetch(work.episode.key)
    step = Enum.find(snapshot.trace.steps, &(&1.id == "turn-#{work.turn.id}-accepted"))
    assert %{stage: "Result", summary: summary} = step
    assert summary =~ reason
    assert Enum.any?(step.details, &(&1.label == "Delivery" and &1.value == "none"))
  end

  test "a deliberate no-delivery result advances already queued input without an outbox" do
    work = bound_turn!("silent-with-queue")
    stage_candidate!(work)
    assert {:ok, queued_transition} = Episodes.apply(queued_input(work, "before-result"))
    assert queued_transition.episode.queued_input_refs != []

    result = result!(:none, nil, "This is an exact duplicate lifecycle revision.")
    assert {:ok, accepted} = accept!(work, result)

    assert accepted.turn.status == :settled
    assert accepted.turn.delivery_ref == nil
    assert accepted.turn.delivery_document == nil
    assert accepted.turn.external_receipt == nil
    assert accepted.episode.state == :working
    assert accepted.episode.owner_kind == :turn
    assert accepted.episode.owner_ref == "turn:after:#{work.turn.id}"

    assert {:ok, continuation} = Custody.claim_next("worker:next", 60)
    assert continuation.session.id == work.session.id
    assert continuation.turn.turn_ref == accepted.episode.owner_ref
  end

  # Slack status writes queued more than 100 obsolete revisions of one attached
  # message. After answering it, Work still opened a model turn for every pair.
  test "active work keeps the newest queued Slack edit and other pending messages" do
    work = bound_turn!("queued-slack-edits")
    stage_candidate!(work)

    edited = %{
      queued_input(work, "edited")
      | payload: %{
          "source" => %{"kind" => "slack"},
          "event_kind" => "edit",
          "content" => %{"text" => "Please check the attached screenshot."}
        }
    }

    other = queued_input(work, "independent")
    latest = %{edited | revision: edited.revision + 1}

    for input <- [edited, other, latest] do
      assert {:ok, _} = Episodes.apply(input)
    end

    result = result!(:reply, %{"message" => "I checked the first request."})
    assert {:ok, accepted} = accept!(work, result)

    assert accepted.episode.queued_input_refs ==
             Enum.sort_by([other, latest], &{&1.occurred_at, Episodes.Command.dedupe_key(&1)})
             |> Enum.map(&Episodes.Command.dedupe_key/1)

    events =
      accepted.episode.id
      |> Episodes.Event.Query.by_episode_id()
      |> Episodes.Event.Query.ordered_by_sequence()
      |> Repo.all()

    assert Enum.any?(events, &(&1.dedupe_key == Episodes.Command.dedupe_key(edited)))

    assert List.last(events).payload["consumed_input_refs"] == [
             Episodes.Command.dedupe_key(edited)
           ]
  end

  test "each receipt names its delivery while later turns may update the same message" do
    first = bound_turn!("receipt-owner-one")
    stage_candidate!(first)
    assert {:ok, _accepted} = accept!(first, result!(:reply, %{"message" => "First."}))
    assert {:ok, first_delivery} = Custody.claim_next("worker:first-delivery", 60)
    first_receipt = receipt(first, "1787932807.000100")

    assert {:ok, _settled} =
             Custody.confirm_delivery(
               first.episode.id,
               first.episode.key,
               first.turn.turn_ref,
               first_delivery.lease_ref,
               first_receipt
             )

    second = bound_turn!("receipt-owner-two")
    stage_candidate!(second)
    assert {:ok, _accepted} = accept!(second, result!(:reply, %{"message" => "Second."}))
    assert {:ok, second_delivery} = Custody.claim_next("worker:second-delivery", 60)

    assert Custody.confirm_delivery(
             second.episode.id,
             second.episode.key,
             second.turn.turn_ref,
             second_delivery.lease_ref,
             first_receipt
           ) == {:error, :work_delivery_receipt_mismatch}

    second_receipt = receipt(second, "1787932807.000100")

    assert {:ok, settled} =
             Custody.confirm_delivery(
               second.episode.id,
               second.episode.key,
               second.turn.turn_ref,
               second_delivery.lease_ref,
               second_receipt
             )

    assert settled.turn.external_receipt["message_ref"] == first_receipt["message_ref"]
    refute settled.turn.external_receipt["delivery_ref"] == first_receipt["delivery_ref"]
  end

  # Episodes had no name, so lists and routing candidates showed the first
  # message, which rarely says what the work became. The accepted answer names
  # the episode; an answer that only keeps the name never erases it.
  test "an accepted answer names its episode" do
    work = bound_turn!("titled", final_candidate("Investigate checkout 502s"))
    stage_candidate!(work)

    assert RoutingDigests.titles([work.episode.id]) == %{}
    assert {:ok, _accepted} = accept!(work, result!(:reply, %{"message" => "Done."}))

    assert RoutingDigests.titles([work.episode.id]) ==
             %{work.episode.id => "Investigate checkout 502s"}

    assert Repo.get_by!(RoutingDigest, episode_id: work.episode.id).title_turn_id == work.turn.id
  end

  test "an accepted answer with a null title keeps the episode's name" do
    kept = bound_turn!("titled-kept", final_candidate(nil))
    stage_candidate!(kept)
    named_at = DateTime.add(DateTime.utc_now(), -60, :second)

    Repo.update_all(
      from(digest in RoutingDigest, where: digest.episode_id == ^kept.episode.id),
      set: [
        title: "Existing name",
        title_turn_id: Ecto.UUID.generate(),
        title_updated_at: named_at
      ]
    )

    assert {:ok, _accepted} = accept!(kept, result!(:reply, %{"message" => "Done."}))
    assert RoutingDigests.titles([kept.episode.id]) == %{kept.episode.id => "Existing name"}
  end

  test "a candidate mismatch rolls the episode transition back" do
    work = bound_turn!("atomic-rollback")
    stage_candidate!(work)
    result = result!(:reply, %{"message" => "Must not be admitted."})
    candidate_sha256 = work.candidate_sha256

    prepare_accept!(work, result)

    assert {:error, {:work_candidate_conflict, ^candidate_sha256}} =
             Custody.accept_result(
               work.episode.id,
               work.episode.key,
               work.turn.turn_ref,
               work.lease_ref,
               String.duplicate("0", 64),
               work.candidate_attempt,
               "validation-receipt-1"
             )

    assert episode = Ryker.Inspectors.episode(work.episode.key)
    assert episode.owner_kind == :turn
    assert episode.owner_ref == work.turn.turn_ref

    assert Enum.map(Ryker.Inspectors.episode_events(work.episode.key), & &1.kind) == [
             :input_admitted
           ]
  end

  defp bound_turn!(
         suffix,
         candidate \\ ~s({"delivery":"reply","message":"Investigation complete."}),
         source \\ %{}
       ) do
    command = create_episode!(suffix, source)
    assert {:ok, claim} = Custody.claim_next("worker:#{suffix}", 120)
    assert claim.episode.key == command.episode_key

    submission = submission!(claim)

    assert {:ok, _frozen} =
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

    %{
      candidate: candidate,
      candidate_attempt: 1,
      candidate_sha256: digest(candidate),
      episode: claim.episode,
      lease_ref: claim.lease_ref,
      session: session,
      turn: turn
    }
  end

  defp stage_candidate!(work) do
    assert {:ok, _turn} =
             Custody.stage_candidate(
               work.episode.id,
               work.turn.turn_ref,
               work.lease_ref,
               nil,
               nil,
               work.candidate,
               work.candidate_sha256,
               work.candidate_attempt
             )
  end

  defp accept!(work, result) do
    prepare_accept!(work, result)
    accept_prepared!(work)
  end

  defp prepare_accept!(work, result) do
    Custody.prepare_validation(
      work.episode.id,
      work.turn.turn_ref,
      work.lease_ref,
      work.candidate_sha256,
      work.candidate_attempt,
      :accept,
      result
    )
  end

  defp accept_prepared!(work) do
    Custody.accept_result(
      work.episode.id,
      work.episode.key,
      work.turn.turn_ref,
      work.lease_ref,
      work.candidate_sha256,
      work.candidate_attempt,
      "validation-receipt-1"
    )
  end

  defp create_episode!(suffix, source) do
    id = Ecto.UUID.generate()

    command =
      EpisodeFixtures.admit_input(
        Map.merge(
          %{
            episode_id: id,
            episode_key: "work-result:#{suffix}:#{id}",
            native_input_id: "source:#{suffix}:#{id}",
            occurred_at: @now,
            turn_ref: "turn:#{suffix}:#{id}"
          },
          source
        )
      )

    assert {:ok, _transition} = Episodes.apply(command)

    assert {:ok, _session} =
             WorkSessions.pin_episode(
               command.episode_id,
               "work-read-only",
               String.duplicate("a", 64)
             )

    command
  end

  defp monitoring_message!(timestamp, thread, text) do
    {:ok, input} =
      Slack.Input.new(%{
        actor: %{kind: :user, ref: "UTEST"},
        workspace_ref: "TMONITOR",
        channel_ref: "CVERIFY",
        message_ref: timestamp,
        thread_ref: thread,
        event_ref: "event:#{timestamp}",
        event_kind: :message,
        occurred_at: @now,
        revision: 1,
        content: %{"text" => text}
      })

    {:ok, %{entry: entry}} = Ingress.Inbox.record(input)
    {input, entry}
  end

  defp queued_input(work, suffix) do
    EpisodeFixtures.admit_input(%{
      destination: %{
        conversation_ref: work.episode.destination_conversation_ref,
        thread_ref: work.episode.destination_thread_ref,
        transport: work.episode.destination_transport
      },
      episode_id: work.episode.id,
      episode_key: work.episode.key,
      native_input_id: "source:queued:#{suffix}:#{Ecto.UUID.generate()}",
      occurred_at: DateTime.add(@now, 1, :second),
      payload: %{"text" => "Follow-up"},
      turn_ref: "unused:#{Ecto.UUID.generate()}"
    })
  end

  defp submission!(claim) do
    assert {:ok, submission} =
             Submission.new(
               %{"episode_id" => claim.episode.id, "turn_ref" => claim.turn.turn_ref},
               "Continue from the frozen episode state.",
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

  defp result!(delivery, document, reason \\ nil, continuation \\ %{"kind" => "complete"}) do
    assert {:ok, result} = Result.new(delivery, document, reason, continuation)
    result
  end

  defp make_due!(turn) do
    Repo.update_all(
      from(row in Turn, where: row.id == ^turn.id),
      set: [next_attempt_at: ~U[2020-01-01 00:00:00.000000Z]]
    )
  end

  defp receipt(work, message_ref) do
    assert {:ok, receipt} =
             DeliveryReceipt.new(
               "delivery:#{work.turn.id}",
               work.episode.destination_transport,
               work.episode.destination_conversation_ref,
               work.episode.destination_thread_ref,
               message_ref
             )

    receipt
  end

  defp final_candidate(title) do
    Jason.encode!(%{
      "decision_reason" => nil,
      "delivery" => "reply",
      "message" => "Done.",
      "outcome" => %{"artifact_refs" => [], "record_refs" => [], "state" => "complete"},
      "title" => title
    })
  end
end
