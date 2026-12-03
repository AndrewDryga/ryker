defmodule Ryker.Learning.BatchesTest do
  use Ryker.DataCase, async: false
  import Ecto.Query
  import Ryker.TestHelpers, only: [digest: 1]
  alias Ryker.Config
  alias Ryker.Defaults
  alias Ryker.Episodes
  alias Ryker.Episodes.Episode
  alias Ryker.Fixtures.Episodes, as: EpisodeFixtures
  alias Ryker.Fixtures.Learning, as: Fixtures
  alias Ryker.Fixtures.WorkSessions
  alias Ryker.Ingress.Inbox.Entry
  alias Ryker.Learning
  alias Ryker.Learning.{Batch, Batches, InputMembership}
  alias Ryker.Learning.ConversationObservation
  alias Ryker.Learning.LearningRun
  alias Ryker.Learning.Observations
  alias Ryker.Repo
  alias Ryker.Work.{Custody, DeliveryReceipt, Result, Submission, Turn}

  @settings %{
    policy: "recorded-read-only-policy",
    policy_digest: String.duplicate("a", 64),
    quiet_seconds: 0,
    maximum_delay_seconds: 60,
    lease_seconds: 300,
    batch_size: 16
  }

  # Memory › Learning lists what waits to be learned and what each pass did.
  # Until 2026-09-26 it heard of a new batch from a trigger's NOTIFY and a
  # five-second poll; the context now announces a batch it assembles, and a
  # lease renewal, which no page shows, stays quiet.
  test "a batch assembled for learning reaches the learning page, and a renewal does not" do
    inputs!()
    :ok = Learning.subscribe_learning()

    assert {:ok, claim} = Batches.claim("worker-announced", @settings)
    batch_id = claim.batch.id
    assert_received {:learning_updated, ^batch_id}

    assert {:ok, _renewed} = Batches.renew(claim, 300)
    refute_received {:learning_updated, ^batch_id}
  end

  test "one input revision belongs to one batch even after a worker lease expires" do
    entries = inputs!()
    assert {:ok, first} = Batches.claim("worker-a", @settings)
    assert Enum.map(first.inputs, & &1.id) == Enum.map(entries, & &1.id)
    assert Batches.claim("worker-b", @settings) == {:ok, :idle}
    Repo.update_all(Batch, set: [lease_expires_at: DateTime.add(DateTime.utc_now(), -1)])
    assert {:ok, recovered} = Batches.claim("worker-b", @settings)
    assert recovered.batch.id == first.batch.id
    refute recovered.lease_ref == first.lease_ref
    assert Repo.aggregate(InputMembership, :count) == 2
    assert Batches.renew(first, 300) == {:error, :learning_lease_lost}
    assert {:ok, _} = Batches.renew(recovered, 300)
  end

  test "execution modes never share a batch and future arrivals cannot mutate an active batch" do
    [first, second] = inputs!()

    assert {1, _} =
             Repo.update_all(
               from(e in Entry, where: e.id == ^second.id),
               set: [execution_mode: :live]
             )

    assert {:ok, a} = Batches.claim("worker-a", @settings)
    assert [input] = a.inputs
    assert input.id == first.id
    assert {:ok, b} = Batches.claim("worker-b", @settings)
    assert Enum.map(b.inputs, & &1.id) == [second.id]
    refute a.batch.id == b.batch.id
    assert Batches.claim("worker-c", @settings) == {:ok, :idle}
  end

  test "three started executions exhaust a batch across new judgments and pruned receipts" do
    # Contract failures previously bought fresh generations indefinitely. Count
    # the host start before submit, not the number of retained failure bodies.
    _entries = inputs!()

    for attempt <- 1..3 do
      assert {:ok, claim} = Batches.claim("worker", @settings)
      assert {:ok, run} = Learning.prepare(Enum.map(claim.inputs, & &1.id), @settings)
      assert {:ok, started} = Batches.begin_execution(claim, run.id)
      assert started.started_at != nil
      assert {:ok, ^started} = Batches.begin_execution(claim, run.id)
      assert Repo.get!(Batch, claim.batch.id).start_count == attempt

      body =
        "testdata/learning/retained-output-contract-failure.json"
        |> File.read!()
        |> Jason.decode!()
        |> Map.fetch!("public_responses")
        |> hd()
        |> Map.fetch!("text")

      assert Fixtures.accept(run.id, body, %{}) == {:error, :invalid_learning_result}

      assert {:ok, _} =
               Learning.record_stop(
                 run.id,
                 %{
                   "id" => "host-contract-turn:#{run.id}",
                   "session_id" => "host-contract-session:#{run.id}",
                   "state" => "cancelled"
                 },
                 claim
               )

      assert {:ok, _} = Batches.release(claim, :invalid_learning_result, 0)
    end

    Repo.update_all(LearningRun, set: [result: nil, prompt: nil, pruned_at: DateTime.utc_now()])
    assert Batches.claim("worker", @settings) == {:ok, :idle}

    assert [%{status: :deferred, start_count: 3, error_code: "learning_retry_exhausted"}] =
             Repo.all(Batch)

    assert Repo.aggregate(InputMembership, :count) == 2
  end

  @tag :recovery
  test "shrinking a never-started preparation retires its manifest without spending a start" do
    [invalid, survivor] = inputs!()
    assert {:ok, claim} = Batches.claim("unstarted-stale-preparation", @settings)
    assert {:ok, original} = Batches.prepare(claim)
    Repo.update!(Ecto.Changeset.change(invalid, operational_pruned_at: DateTime.utc_now()))

    assert {:ok, replacement} = Batches.prepare(claim)
    assert replacement.id != original.id
    assert replacement.batch_id == original.batch_id
    assert Enum.map(replacement.inputs, & &1["source_input_id"]) == [survivor.id]
    retired = Repo.get!(LearningRun, original.id)
    assert retired.status == :stale
    assert retired.inputs == original.inputs
    assert retired.prompt == original.prompt
    assert is_nil(retired.started_at)
    assert Repo.get!(Batch, claim.batch.id).start_count == 0
    assert {:ok, _} = Batches.begin_execution(claim, replacement.id)
    assert Repo.get!(Batch, claim.batch.id).start_count == 1
  end

  @tag :recovery
  test "retiring an invalid sibling cannot reset the original batch's exhausted start budget" do
    # Structural one-start ceiling over captured input: changing the manifest
    # must not turn a spent lifetime grant into a new free batch or generation.
    [invalid, survivor] = inputs!()
    assert {:ok, claim} = Batches.claim("one-start", @settings)
    Repo.update!(Ecto.Changeset.change(claim.batch, start_limit: 1))
    assert {:ok, run} = Batches.prepare(claim)
    assert {:ok, _} = Batches.begin_execution(claim, run.id)

    body =
      "testdata/learning/retained-output-contract-failure.json"
      |> File.read!()
      |> Jason.decode!()
      |> Map.fetch!("public_responses")
      |> hd()
      |> Map.fetch!("text")

    assert Fixtures.accept(run.id, body, %{}) == {:error, :invalid_learning_result}

    assert {:ok, _} =
             Learning.record_stop(
               run.id,
               %{
                 "id" => "host-contract-turn:#{run.id}",
                 "session_id" => "host-contract-session:#{run.id}",
                 "state" => "cancelled"
               },
               claim
             )

    Repo.update!(Ecto.Changeset.change(invalid, operational_pruned_at: DateTime.utc_now()))
    assert Batches.prepare(claim) == {:error, :learning_retry_exhausted}
    assert Repo.get!(InputMembership, invalid.id).terminal_reason == "source_unavailable"
    assert Repo.get!(InputMembership, survivor.id).terminal_reason == nil
    assert Repo.get!(Batch, claim.batch.id).start_count == 1
    assert Repo.get!(LearningRun, run.id).inputs == run.inputs
    assert Repo.aggregate(LearningRun, :count) == 1
    assert Repo.aggregate(Batch, :count) == 1
  end

  test "quiet coalescing starts when admission finishes, not when an old input arrived" do
    entries = inputs!()
    assert Batches.claim("worker", %{@settings | quiet_seconds: 10}) == {:ok, :idle}
    ids = Enum.map(entries, & &1.id)

    Repo.update_all(from(e in Entry, where: e.id in ^ids),
      set: [inserted_at: DateTime.add(DateTime.utc_now(), -61)]
    )

    # Admission can spend minutes behind a provider queue. Those messages must
    # still coalesce once decided instead of buying one learning call each.
    assert Batches.claim("worker", %{@settings | quiet_seconds: 10}) == {:ok, :idle}

    Repo.update_all(from(e in Entry, where: e.id in ^ids),
      set: [updated_at: DateTime.add(DateTime.utc_now(), -61)]
    )

    assert {:ok, %{inputs: [_, _]}} = Batches.claim("worker", %{@settings | quiet_seconds: 10})
  end

  # Until 2026-09-27 learning waited ten quiet seconds and one minute at most,
  # so in any conversation slower than that every message bought a pass of its
  # own, each paying for the whole learning prompt: 75 of that week's 78 passes
  # read a single message and 64 of 75 kept nothing. One of them learned a
  # Chat "hi, reply with one word please" alone, ten seconds after the reply.
  test "a conversation is learned in one pass once it has been quiet for minutes" do
    settings = production_timing()
    [first, second] = inputs!()

    # Two minutes after the last message, people may still be answering.
    routed!([first, second], 2 * 60)
    assert Batches.claim("worker", settings) == {:ok, :idle}

    # A conversation still going twenty minutes after it began keeps waiting.
    routed!([first], 20 * 60)
    routed!([second], 60)
    assert Batches.claim("worker", settings) == {:ok, :idle}

    routed!([first, second], 5 * 60)
    assert {:ok, claim} = Batches.claim("worker", settings)
    assert Enum.sort(Enum.map(claim.inputs, & &1.id)) == Enum.sort([first.id, second.id])
  end

  test "a conversation that never goes quiet is still learned within half an hour" do
    settings = production_timing()
    [first, second] = inputs!()
    routed!([first], 30 * 60)
    routed!([second], 60)

    assert {:ok, claim} = Batches.claim("worker", settings)
    assert Enum.sort(Enum.map(claim.inputs, & &1.id)) == Enum.sort([first.id, second.id])
  end

  test "an unavailable target defers immediately without buying another identical judgment" do
    _entries = inputs!()
    assert {:ok, claim} = Batches.claim("worker", @settings)
    assert {:ok, run} = Learning.prepare(Enum.map(claim.inputs, & &1.id), @settings)
    assert {:ok, _} = Batches.begin_execution(claim, run.id)
    assert {:ok, batch} = Batches.release(claim, :knowledge_target_unavailable, 0)
    assert batch.status == :deferred
    assert batch.start_count == 1
    assert Batches.claim("worker", @settings) == {:ok, :idle}
  end

  # A rejected create for a topic that lost its sources stopped nine current
  # messages from being learned. Keep the invalid topic out of recall and give
  # the batch one opportunity to learn from the remaining evidence.
  test "a stopped candidate about an unavailable topic gets one corrected judgment" do
    inputs!()
    assert {:ok, claim} = Batches.claim("worker", @settings)
    assert {:ok, run} = Batches.prepare(claim)
    assert {:ok, _} = Batches.begin_execution(claim, run.id)
    record_unavailable_topic_stop!(run)

    assert {:ok, batch} = Batches.release(claim, :knowledge_target_unavailable, 0)
    assert batch.status == :queued
    assert batch.start_count == 1
    assert {:ok, corrected} = Batches.claim("worker", @settings)
    assert corrected.inputs == claim.inputs
    assert {:ok, retry} = Batches.prepare(corrected)
    assert retry.prompt =~ "Leave out the unavailable subject"
    assert {:ok, _} = Batches.begin_execution(corrected, retry.id)

    record_unavailable_topic_stop!(retry)
    assert {:ok, stopped} = Batches.release(corrected, :knowledge_target_unavailable, 0)
    assert stopped.status == :deferred
    assert stopped.error_code == "knowledge_target_unavailable"
    assert stopped.start_count == 2
  end

  # Two VA1 batches ran out of starts during one provider throttle. Each
  # refused attempt remains recorded, and neither batch needs an operator
  # to authorize the next attempt after the provider has had time to recover.
  test "a confirmed rate limit on the last start queues the same inputs after cooldown" do
    _entries = inputs!()
    assert {:ok, initial} = Batches.claim("worker", @settings)
    Repo.update_all(Batch.Query.by_id(initial.batch.id), set: [start_limit: 1])
    assert {:ok, _} = Batches.yield(initial, 0)
    assert {:ok, claim} = Batches.claim("worker", @settings)
    assert {:ok, run} = Learning.prepare(Enum.map(claim.inputs, & &1.id), @settings)
    assert {:ok, _started} = Batches.begin_execution(claim, run.id)
    stopped = Repo.now!()

    receipt = %{
      "kind" => "terminal_turn",
      "state" => "failed",
      "failure" => %{"state" => "failed", "error_code" => "rate_limited"}
    }

    Repo.update_all(from(r in LearningRun, where: r.id == ^run.id),
      set: [
        status: :rejected,
        error_code: "learning_provider_failed",
        remote_stopped_at: stopped,
        stop_receipt: receipt
      ]
    )

    assert {:ok, batch} = Batches.release(claim, :learning_provider_failed, 0)
    assert batch.error_code == "learning_provider_limited"
    assert batch.status == :queued
    assert batch.start_count == 1
    assert batch.start_limit == 2
    assert DateTime.diff(batch.next_attempt_at, stopped, :second) == 600
    assert Batches.claim("same-worker", @settings) == {:ok, :idle}

    past = DateTime.add(Repo.now!(), -601)
    Repo.update_all(Batch.Query.by_id(batch.id), set: [next_attempt_at: past])
    assert {:ok, next} = Batches.claim("worker", @settings)
    assert next.batch.id == batch.id
    assert next.inputs == claim.inputs
    assert {:ok, new_run} = Batches.prepare(next)
    assert new_run.id != run.id
    assert {:ok, _} = Batches.begin_execution(next, new_run.id)

    # Persist the next refusal, then lose the dispatcher before it releases
    # the batch. Recovery owes that run a cooldown and has no new model start.
    stopped_again = Repo.now!()

    Repo.update_all(LearningRun.Query.by_id(new_run.id),
      set: [
        status: :rejected,
        error_code: "learning_provider_failed",
        remote_stopped_at: stopped_again,
        stop_receipt: receipt
      ]
    )

    Repo.update_all(Batch.Query.by_id(batch.id), set: [lease_expires_at: past])
    settings = Map.merge(@settings, %{worker_ref: "restarted-worker", step_delay_seconds: 0})
    assert {:ok, recovered} = Ryker.Learning.Dispatcher.run_once(settings)
    assert recovered.status == :queued
    assert recovered.start_count == 2
    assert recovered.start_limit == 3
    assert DateTime.diff(recovered.next_attempt_at, stopped_again, :second) == 1_200
  end

  # The first post-throttle judgment in VA1 repeated the exact rejected
  # anchors from before the outage. No judgment happened during the throttle.
  test "a provider refusal keeps the last judgment's correction for the next start" do
    inputs!()
    assert {:ok, claim} = Batches.claim("worker", @settings)
    assert {:ok, run} = Batches.prepare(claim)
    assert {:ok, _} = Batches.begin_execution(claim, run.id)

    record_stopped_rejection!(run, "knowledge_anchor_not_sourced", %{
      "kind" => "terminal_turn",
      "state" => "cancelled"
    })

    assert {:ok, _} = Batches.release(claim, :knowledge_anchor_not_sourced, 0)
    assert {:ok, claim} = Batches.claim("worker", @settings)
    assert {:ok, run} = Batches.prepare(claim)
    assert run.prompt =~ "An anchor was not present"
    assert {:ok, _} = Batches.begin_execution(claim, run.id)

    record_stopped_rejection!(run, "learning_provider_failed", %{
      "kind" => "terminal_turn",
      "state" => "failed",
      "failure" => %{"state" => "failed", "error_code" => "rate_limited"}
    })

    assert {:ok, batch} = Batches.release(claim, :learning_provider_failed, 0)
    Repo.update_all(Batch.Query.by_id(batch.id), set: [next_attempt_at: Repo.now!()])
    assert {:ok, claim} = Batches.claim("worker", @settings)
    assert {:ok, run} = Batches.prepare(claim)
    assert run.prompt =~ "An anchor was not present"
  end

  test "a stale topic stays the named cause when it stops the last granted start" do
    # QA, 2026-09-25, batch 96368bd7: the first attempt stopped on a topic whose
    # source history was no longer valid; "Grant one more start" ran it again
    # and it stopped the same way, but that stop spent the granted start, so
    # the batch said "every start was used" and offered yet another start
    # instead of the relearn that fixes it.
    _entries = inputs!()
    assert {:ok, claim} = Batches.claim("worker", @settings)
    assert {:ok, run} = Learning.prepare(Enum.map(claim.inputs, & &1.id), @settings)
    assert {:ok, _} = Batches.begin_execution(claim, run.id)
    Repo.update_all(Batch, set: [start_limit: 1])

    assert {:ok, batch} = Batches.release(claim, :knowledge_target_unavailable, 0)
    assert batch.status == :deferred
    assert batch.error_code == "knowledge_target_unavailable"
  end

  test "fresh arrivals cannot postpone the oldest decided input beyond the maximum delay" do
    # Structural queue timing over captured messages: busy channels may never
    # become quiet, but their oldest unassigned input must still get learned.
    [oldest, latest] = inputs!()
    %{rows: [[now]]} = Repo.query!("SELECT clock_timestamp()")
    settings = %{@settings | quiet_seconds: 10}

    Repo.update_all(from(e in Entry, where: e.id == ^oldest.id),
      set: [inserted_at: DateTime.add(now, -30), updated_at: DateTime.add(now, -30)]
    )

    Repo.update_all(from(e in Entry, where: e.id == ^latest.id),
      set: [inserted_at: now, updated_at: now]
    )

    assert Batches.claim("coalescing", settings) == {:ok, :idle}

    # Move only the oldest decision past the explicit maximum. The newest
    # decision still prevents the quiet-time condition from being true.
    Repo.update_all(from(e in Entry, where: e.id == ^oldest.id),
      set: [inserted_at: DateTime.add(now, -61), updated_at: DateTime.add(now, -61)]
    )

    assert {:ok, claim} = Batches.claim("maximum-delay", settings)
    assert Enum.map(claim.inputs, & &1.id) == [oldest.id, latest.id]
    assert claim.batch.start_count == 0
    assert Repo.aggregate(InputMembership, :count) == 2
  end

  # Andrew, 2026-09-27, on the Timeline of "@Ryker check health of our infra":
  # "learning in this episode started even before work was done?" Routing
  # decided Work at 10:16:06; learning read that one message at 10:16:18,
  # found nothing worth keeping and was finished, while the Work, handed to
  # new runs after a worker outage, asked him a question at 12:08:48. A batch
  # fell due by the clock alone, so a request was learned from as soon as it
  # was routed, before its Work had said anything.
  #
  # Andrew, 2026-10-11, of a conversation waiting for an Emisar approval: "learning should not
  # kick it if conversation is waiting for something like approval or is not fully done!"
  # Learning read the request while it waited, and again from Ryker's question while the person
  # had not answered it. A request is learned from once it is done.
  test "a conversation's messages are learned only once the request they started is done" do
    # Both captured alerts started a request. They were routed two hours ago,
    # far past the quiet time and the maximum delay.
    [firing, resolved] = inputs!()
    Enum.each([firing, resolved], &start_work!/1)
    routed!([firing, resolved], 7_200)

    # The Work is about to start.
    assert Batches.claim("learning", @settings) == {:ok, :idle}

    # The Work pool runs the firing alert's turn.
    work = run_work!(firing)
    assert Batches.claim("learning", @settings) == {:ok, :idle}

    # Its answer, a question, is accepted and waits to be sent.
    accepted = ask_question!(work)
    assert accepted.turn.status == :delivery_pending
    assert Batches.claim("learning", @settings) == {:ok, :idle}

    # Sent: the request waits for the person's answer, and learning waits with it.
    deliver!(accepted)
    rested!(firing, 1)
    assert Batches.claim("learning", @settings) == {:ok, :idle}

    # The person stops the request instead. It is done, and its message is learned from.
    stop!(firing)
    rested!(firing, 1)
    assert {:ok, claim} = Batches.claim("learning", @settings)
    assert Enum.map(claim.inputs, & &1.id) == [firing.id]

    # The resolved alert's Work has still not run.
    assert {:ok, _finished} = Batches.finish(claim, :no_change)
    assert Batches.claim("learning", @settings) == {:ok, :idle}
    refute Repo.exists?(from(m in InputMembership, where: m.input_id == ^resolved.id))
  end

  # Learning is meant to run a little after the request ends. Counted from the
  # message, the quiet time had run out long before a two-hour Work rested.
  test "the quiet time counts from when the request is done" do
    [firing, resolved] = inputs!()
    Enum.each([firing, resolved], &start_work!/1)
    routed!([firing, resolved], 7_200)
    settings = %{@settings | quiet_seconds: 10}

    firing |> run_work!() |> ask_question!() |> deliver!()
    stop!(firing)
    assert Batches.claim("learning", settings) == {:ok, :idle}

    # An idle worker sleeps until then. The time is the database's own
    # aggregate, which comes back without a zone.
    rested_at = Repo.get!(Episode, firing.episode_id).updated_at
    due_at = Batches.next_due_at(DateTime.utc_now(), settings)
    assert DateTime.diff(due_at, rested_at, :microsecond) == 10_000_000

    rested!(firing, 11)
    assert {:ok, claim} = Batches.claim("learning", settings)
    assert Enum.map(claim.inputs, & &1.id) == [firing.id]
  end

  # The maximum delay keeps a conversation that never goes quiet from waiting
  # forever. Work Andrew watched was handed to new runs at 11:34, 11:47 and
  # 12:06 after a worker outage, two hours past that delay, and learning still
  # has to wait for it.
  test "the maximum delay does not force learning during Work" do
    [firing, resolved] = inputs!()
    Enum.each([firing, resolved], &start_work!/1)
    routed!([firing, resolved], 7_200)

    # No worker took the run, and it waits to be tried again.
    work = run_work!(firing)

    assert {:ok, %{status: :pending}} =
             Custody.defer(
               work.episode.id,
               work.turn.turn_ref,
               work.lease_ref,
               600,
               "worker_unavailable",
               "No worker took the run."
             )

    # Neither the maximum delay nor a full batch forces it, and nothing falls
    # due by the clock: the Work coming to rest is what makes it learnable.
    for settings <- [%{@settings | quiet_seconds: 10}, %{@settings | batch_size: 1}] do
      assert Batches.claim("learning", settings) == {:ok, :idle}
      assert Batches.next_due_at(DateTime.utc_now(), settings) == nil
    end

    assert Repo.aggregate(Batch, :count) == 0
  end

  # Only the Work a message started holds it back. Chatter routing answered
  # itself must not wait for somebody else's request, however long it runs.
  test "messages that started no Work are learned as before, beside running Work" do
    [firing, resolved] = inputs!()
    start_work!(firing)
    routed!([firing], 7_200)
    # Routing answered the resolved alert itself, with a reaction.
    answered_by_routing!(resolved)
    routed_at = routed!([resolved], 5)
    settings = %{@settings | quiet_seconds: 10}

    # Its quiet time counts from routing, as it always has.
    assert Batches.claim("learning", settings) == {:ok, :idle}
    due_at = Batches.next_due_at(DateTime.utc_now(), settings)
    assert DateTime.diff(due_at, routed_at, :microsecond) == 10_000_000

    routed!([resolved], 11)
    assert {:ok, claim} = Batches.claim("learning", settings)
    assert Enum.map(claim.inputs, & &1.id) == [resolved.id]
  end

  # A request that waits for an Emisar approval is not done, however long the
  # approval takes. Learning read one such request on 2026-10-11 while its two
  # approval cards were still open.
  test "a conversation waiting for an approval is not learned from until it is done" do
    [firing, resolved] = inputs!()
    Enum.each([firing, resolved], &start_work!/1)
    routed!([firing, resolved], 7_200)

    firing |> run_work!() |> ask_question!("event") |> deliver!(:waiting_for_event)
    rested!(firing, 1)
    assert Batches.claim("learning", @settings) == {:ok, :idle}

    stop!(firing)
    rested!(firing, 1)
    assert {:ok, claim} = Batches.claim("learning", @settings)
    assert Enum.map(claim.inputs, & &1.id) == [firing.id]
  end

  # A request stopped for a person is not done either, though it can wait for
  # days, for example when its Slack channel was archived under it. Until
  # 2026-10-11 learning read it anyway, so that the wait would end; Andrew wants
  # learning to wait until the request is done.
  test "Work stopped for a person is not learned from until the request is done" do
    [firing, resolved] = inputs!()
    Enum.each([firing, resolved], &start_work!/1)
    routed!([firing, resolved], 7_200)
    episode = Repo.get!(Episode, firing.episode_id)

    assert {:ok, %{turn: %{status: :blocked}}} =
             Custody.pause_destination(episode.id, episode.key, "slack-channel-archived")

    rested!(firing, 1)
    assert Batches.claim("learning", @settings) == {:ok, :idle}
  end

  test "a paused conversation cannot hide another conversation's ready inputs" do
    # Structural destination and arrival expansion of captured bodies. The old
    # paused scope sorts first, so exclusion must happen before LIMIT 1.
    [entry | _] = inputs!()
    assert {:ok, paused} = Batches.claim("paused-conversation", @settings)

    assert {:ok, %{status: :deferred}} =
             Batches.finish(paused, :deferred, "knowledge_match_ambiguous")

    %{rows: [[now]]} = Repo.query!("SELECT clock_timestamp()")
    blocked = clone_input!(entry, entry.destination_conversation_ref, DateTime.add(now, -120))

    healthy =
      clone_input!(entry, "#{entry.destination_conversation_ref}-healthy", DateTime.add(now, -60))

    assert {:ok, claim} = Batches.claim("healthy-conversation", @settings)
    assert Enum.map(claim.inputs, & &1.id) == [healthy.id]
    assert claim.batch.conversation_ref == healthy.destination_conversation_ref
    refute claim.batch.id == paused.batch.id
    refute Repo.exists?(from(m in InputMembership, where: m.input_id == ^blocked.id))
    assert Repo.get!(Batch, paused.batch.id).status == :deferred
    assert Batches.claim("no-duplicate-work", @settings) == {:ok, :idle}
  end

  test "expired replay inputs cannot occupy a current learning batch" do
    [expired, current] = inputs!()
    Config.put_override(:retention, %{conversation_memory_seconds: 3600})

    Repo.update_all(
      from(o in ConversationObservation, where: o.source_input_id == ^expired.id),
      set: [updated_at: ~U[2000-01-01 00:00:00.000000Z]]
    )

    assert {:ok, claim} = Batches.claim("current-first", @settings)
    assert Enum.map(claim.inputs, & &1.id) == [current.id]
    assert {:ok, _} = Batches.finish(claim, :no_change)

    assert {:ok, %{inputs: [], batch: %{start_count: 0}}} =
             Batches.claim("expired-receipt", @settings)
  end

  test "a new judgment cannot start while an earlier remote turn might still be running" do
    _entries = inputs!()
    assert {:ok, claim} = Batches.claim("worker", @settings)
    ids = Enum.map(claim.inputs, & &1.id)
    assert {:ok, run} = Learning.prepare(ids, @settings)
    assert {:ok, _} = Batches.begin_execution(claim, run.id)
    assert Fixtures.accept(run.id, "{}", %{}) == {:error, :invalid_learning_result}
    assert {:ok, next} = Learning.prepare(ids, @settings)
    assert Batches.begin_execution(claim, next.id) == {:error, :learning_remote_outstanding}
    assert Repo.get!(Batch, claim.batch.id).start_count == 1

    assert Learning.record_stop(
             run.id,
             %{
               "id" => "host-contract-turn:#{run.id}",
               "session_id" => "host-contract-session:#{run.id}",
               "state" => "running"
             },
             claim
           ) == {:error, :learning_remote_not_stopped}

    assert {:ok, _} =
             Learning.record_stop(
               run.id,
               %{
                 "id" => "host-contract-turn:#{run.id}",
                 "session_id" => "host-contract-session:#{run.id}",
                 "state" => "cancelled"
               },
               claim
             )

    assert {:ok, _} = Batches.begin_execution(claim, next.id)
    assert Repo.get!(Batch, claim.batch.id).start_count == 2
  end

  defp clone_input!(entry, conversation_ref, received_at) do
    id = Ecto.UUID.generate()

    attrs =
      entry |> Map.from_struct() |> Map.take(Entry.__schema__(:fields))

    next =
      Repo.insert!(
        struct!(
          Entry,
          Map.merge(attrs, %{
            id: id,
            dedupe_key: "host-queue:#{id}",
            event_ref: "host-queue:#{id}",
            decision_ref: "host-queue-decision:#{id}",
            native_input_id: id,
            source_item_ref: id,
            destination_conversation_ref: conversation_ref,
            inserted_at: received_at,
            updated_at: received_at
          })
        )
      )

    assert Repo.transaction(fn -> Observations.receive_in_transaction(next) end) == {:ok, :ok}

    next
  end

  defp record_unavailable_topic_stop!(run) do
    record_stopped_rejection!(run, "knowledge_target_unavailable", %{
      "kind" => "terminal_turn",
      "state" => "cancelled"
    })
  end

  defp record_stopped_rejection!(run, code, receipt) do
    run.id
    |> LearningRun.Query.by_id()
    |> Repo.update_all(
      set: [
        status: :rejected,
        error_code: code,
        remote_stopped_at: Repo.now!(),
        stop_receipt: receipt
      ]
    )
  end

  defp inputs! do
    entries = Fixtures.inputs!()
    Fixtures.normalize_queue_timestamps!(entries)
  end

  # The waits the running product learns with.
  defp production_timing do
    Map.merge(
      @settings,
      Map.take(Defaults.fetch!(:learning), [:quiet_seconds, :maximum_delay_seconds])
    )
  end

  # When routing decided the messages, on the database clock learning reads.
  defp routed!(entries, seconds_ago) do
    at = DateTime.add(database_now(), -seconds_ago)
    ids = Enum.map(entries, & &1.id)

    assert {length(ids), nil} ==
             Repo.update_all(from(e in Entry, where: e.id in ^ids),
               set: [inserted_at: at, updated_at: at]
             )

    at
  end

  # When the message's Work came to rest, moved onto the database clock: a
  # rest this host stamped a moment ago can read as a moment in its future.
  defp rested!(entry, seconds_ago) do
    at = DateTime.add(database_now(), -seconds_ago)
    Repo.update_all(from(e in Episode, where: e.id == ^entry.episode_id), set: [updated_at: at])

    Repo.update_all(from(t in Turn, where: t.episode_id == ^entry.episode_id),
      set: [updated_at: at]
    )

    at
  end

  # A person stops the request, as Stop does: the episode ends cancelled.
  defp stop!(entry) do
    episode = Repo.get!(Episode, entry.episode_id)

    assert {:ok, %{episode: %{state: :cancelled}}} =
             Episodes.apply(
               EpisodeFixtures.cancel_episode(%{
                 cancel_ref: "cancel:#{episode.id}",
                 episode_key: episode.key,
                 expected_owner: %{kind: episode.owner_kind, ref: episode.owner_ref},
                 occurred_at: Repo.now!()
               })
             )
  end

  defp database_now do
    %{rows: [[now]]} = Repo.query!("SELECT clock_timestamp()")
    now
  end

  defp answered_by_routing!(entry) do
    assert {1, nil} ==
             Repo.update_all(from(e in Entry, where: e.id == ^entry.id),
               set: [decision_action: :react, episode_id: nil]
             )
  end

  # Admission pins the Work a message starts; the Work pool claims only a
  # pinned request.
  defp start_work!(entry) do
    assert {:ok, _session} =
             WorkSessions.pin_episode(
               entry.episode_id,
               "work-read-only",
               String.duplicate("a", 64)
             )
  end

  defp run_work!(entry) do
    assert {:ok, %{episode: %{id: episode_id}} = work} =
             Custody.claim_next("work:#{entry.id}", 120, :work)

    assert episode_id == entry.episode_id
    work
  end

  # The Work settles its request by asking a person, as it settled Andrew's:
  # the answer is accepted as a reply that then waits for input.
  defp ask_question!(
         %{episode: episode, lease_ref: lease, turn: turn} = work,
         wait_kind \\ "input"
       ) do
    assert {:ok, submission} =
             Submission.new(
               %{"episode_id" => episode.id, "turn_ref" => turn.turn_ref},
               "Continue from the frozen episode state.",
               %{
                 "additionalProperties" => false,
                 "properties" => %{"message" => %{"type" => "string"}},
                 "required" => ["message"],
                 "type" => "object"
               },
               "work-final-live-v3"
             )

    assert {:ok, _frozen} =
             Custody.freeze_submission(episode.id, turn.turn_ref, lease, submission)

    assert {:ok, session} =
             Custody.bind_session(
               episode.id,
               turn.turn_ref,
               lease,
               work.session.generation,
               work.session.create_generation,
               "coop-session:#{episode.id}"
             )

    assert {:ok, _bound} =
             Custody.bind_turn(
               episode.id,
               turn.turn_ref,
               lease,
               session.generation,
               turn.submit_generation,
               "coop-turn:#{episode.id}"
             )

    question = "Which cluster should I check first?"
    candidate = Jason.encode!(%{"delivery" => "reply", "message" => question})
    sha = digest(candidate)

    assert {:ok, _staged} =
             Custody.stage_candidate(
               episode.id,
               turn.turn_ref,
               lease,
               nil,
               nil,
               candidate,
               sha,
               1
             )

    wait = %{
      "deadline_at" => nil,
      "kind" => "wait",
      "wait_kind" => wait_kind,
      "wait_ref" => "question:#{turn.id}"
    }

    assert {:ok, result} = Result.new(:reply, %{"message" => question}, nil, wait)

    assert {:ok, _prepared} =
             Custody.prepare_validation(episode.id, turn.turn_ref, lease, sha, 1, :accept, result)

    assert {:ok, accepted} =
             Custody.accept_result(
               episode.id,
               episode.key,
               turn.turn_ref,
               lease,
               sha,
               1,
               "validation:#{episode.id}"
             )

    accepted
  end

  # The question reaches Slack, and the request waits for the person.
  defp deliver!(%{episode: episode, turn: turn}, waiting \\ :waiting_for_input) do
    assert {:ok, claim} = Custody.claim_next("delivery:#{episode.id}", 60, :delivery)
    target = turn.delivery_target

    assert {:ok, receipt} =
             DeliveryReceipt.new(
               turn.delivery_ref,
               target["transport"],
               target["conversation_ref"],
               target["thread_ref"],
               "1788629000.000100"
             )

    assert {:ok, %{episode: %{state: ^waiting}} = delivered} =
             Custody.confirm_delivery(
               episode.id,
               episode.key,
               turn.turn_ref,
               claim.lease_ref,
               receipt
             )

    delivered
  end
end
