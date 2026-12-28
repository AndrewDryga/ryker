defmodule Ryker.Admission.CommitTest do
  use Ryker.DataCase, async: true
  import Ecto.Query
  alias Ryker.Admission
  alias Ryker.Admission.Decision
  alias Ryker.ControlPlane.EpisodeProjection
  alias Ryker.Episodes
  alias Ryker.Episodes.Command
  alias Ryker.Fixtures.WorkSessions
  alias Ryker.Ingress.{Inbox, Input, WorkProfile}
  alias Ryker.Records
  alias Ryker.Repo
  alias Ryker.Slack.Input, as: SlackInput
  alias Ryker.Waits.EventSubscriptions
  alias Ryker.Work.{Cancellation, Custody, OperationKeys, Session, Submission}

  # A suite-owned workspace keeps conversation locks out of other async fixtures.

  @moduletag isolation: "REPEATABLE READ"

  @now ~U[2026-08-27 12:00:00.000000Z]

  for {timing, offset, state, record_status} <- [
        {:before, -1, :waiting_for_event, :open},
        {:after, 1, :working, :answered}
      ] do
    @silent_wait_timing timing
    @silent_wait_offset offset
    @silent_wait_state state
    @silent_wait_record_status record_status

    test "a human input #{@silent_wait_timing} a silent accepted wait respects its actual start" do
      # Two paid cross-channel observations continued the right episode but
      # could not wake its silent wait: wait_marks omitted result_accepted.
      # The before case prevents consuming an older input after adding that mark.
      original = create_episode!(thread_ref: "1787830000.009901")
      policy_digest = String.duplicate("a", 64)

      assert {:ok, session} =
               WorkSessions.pin_episode(original.id, "work-read-only", policy_digest)

      assert {:ok, claim} = Custody.claim_next("silent-wait", 60, :work)
      now = Repo.now!()
      deadline = DateTime.add(now, 600)
      deadline_at = DateTime.to_iso8601(deadline)
      token = Records.token(claim.turn)

      assert {:ok, wait} =
               Records.create(token, "silent-timer", "event_wait", %{
                 "deadline_at" => deadline_at,
                 "event_matcher" => %{
                   "delay" => "5m",
                   "on_timeout" =>
                     "Recheck production pgsql-prod-01 connectivity and replication; report any verified change or continued inability to read health.",
                   "type" => "after"
                 },
                 "kind" => "after",
                 "verification" =>
                   "Retry monitoring and service health for production pgsql-prod-01 to establish whether primary connections and replication have recovered."
               })

      assert {:ok, waiting} =
               Episodes.apply(%Command.AcceptResult{
                 decision_reason:
                   "Health and deployment reads yielded no usable observations; retry after five minutes before reporting a verified outcome.",
                 delivery: :none,
                 episode_key: original.key,
                 expected_turn_ref: original.owner_ref,
                 next_wait: %{deadline_at: deadline, kind: :event, ref: wait.ref},
                 occurred_at: now,
                 result_ref: "silent-wait-result"
               })

      assert waiting.episode.state == :waiting_for_event
      input_occurred_at = DateTime.add(now, @silent_wait_offset)

      entry =
        record_input!(
          event_ref: "Ev-silent-wait-#{@silent_wait_timing}",
          message_ref: "1787830000.009902",
          occurred_at: input_occurred_at,
          thread_ref: original.destination_thread_ref
        )

      context = context!(entry)
      candidate = candidate!(context, original.id)
      decision = decision!(:continue_episode, candidate.ref, :same_work)
      assert {:ok, result} = Admission.commit(context, decision, "silent-wait-follow-up")
      assert result.episode.state == @silent_wait_state
      assert result.episode.id == original.id
      assert Repo.get!(Ryker.Records.Record, wait.id).status == @silent_wait_record_status
      assert Repo.get_by!(Session, episode_id: original.id).id == session.id

      expected_events =
        if @silent_wait_timing == :after,
          do: [:input_admitted, :wait_resumed],
          else: [:input_admitted]

      assert Enum.map(result.transitions, & &1.event.kind) == expected_events
    end
  end

  test "a source notification stays queued while the episode is waiting for a human fact" do
    # Terraform updates must not consume the project-ID question before the
    # operator answers it. The source event still belongs to this investigation.
    message = "testdata/slack/hcp-terraform-planning.json" |> File.read!() |> Jason.decode!()
    original = create_episode!(thread_ref: "1787830000.000001")

    assert {:ok, _} =
             WorkSessions.pin_episode(original.id, "work-read-only", String.duplicate("a", 64))

    assert {:ok, claim} = Custody.claim_next("project-question", 60, :work)

    assert {:ok, question} =
             Records.create(Records.token(claim.turn), "project", "input_request", %{
               "choices" => [],
               "question" => "Which GCP project should I check?"
             })

    %{rows: [[now]]} = Repo.query!("SELECT clock_timestamp()")

    assert {:ok, _} =
             Episodes.apply(%Command.StartWait{
               episode_key: original.key,
               expected_turn_ref: original.owner_ref,
               kind: :input,
               wait_ref: question.ref,
               occurred_at: now
             })

    entry =
      record_input!(
        actor: %{kind: :bot, ref: message["bot_id"]},
        content: message,
        event_ref: "TFC-while-awaiting-project",
        thread_ref: original.destination_thread_ref,
        message_ref: "1787832000.004000",
        occurred_at: DateTime.add(now, 1)
      )

    context = context!(entry)
    candidate = candidate!(context, original.id)

    assert {:ok, result} =
             Admission.commit(
               context,
               decision!(:continue_episode, candidate.ref, :same_work),
               "queued-tfc-project-question"
             )

    assert result.episode.state == :waiting_for_input
    assert result.episode.owner_ref == question.ref
    assert Repo.get!(Ryker.Records.Record, question.id).status == :open
    assert result.entry.episode_id == original.id
    assert result.episode.queued_input_refs != []
    assert Repo.aggregate(Ryker.Records.Response, :count) == 0
  end

  # A watch may ride beside a question, and since 2026-10-08 beside approvals
  # and timers as well (`Ryker.Work.Validator`). Its notification joined the
  # task only as queued input and the watch stayed open, and an open wait
  # keeps its task from finishing: the next turn had to name it again and
  # wait for a notification that had already come.
  test "a watch beside a question is answered by its own notification, and the question still holds the task" do
    message = "testdata/slack/hcp-terraform-planning.json" |> File.read!() |> Jason.decode!()
    original = create_episode!(thread_ref: "1787830000.000001")

    assert {:ok, _} =
             WorkSessions.pin_episode(original.id, "work-read-only", String.duplicate("a", 64))

    assert {:ok, claim} = Custody.claim_next("watch-beside-question", 60, :work)
    run = message["attachments"] |> hd() |> Map.take(["title", "title_link"])

    assert {:ok, watch} =
             Records.create(Records.token(claim.turn), "tfc-watch", "event_wait", %{
               "kind" => "source_event",
               "deadline_at" => nil,
               "event_matcher" => %{
                 "type" => "source_event",
                 "source_kind" => "slack",
                 "match" => %{"bot_id" => message["bot_id"], "attachments" => [run]},
                 "poll_after" => nil,
                 "on_timeout" => nil
               },
               "verification" => "Verify this exact run and report a material outcome."
             })

    assert {:ok, question} =
             Records.create(Records.token(claim.turn), "project", "input_request", %{
               "choices" => [],
               "question" => "Which GCP project should I check?"
             })

    %{rows: [[now]]} = Repo.query!("SELECT clock_timestamp()")

    assert {:ok, _} =
             Episodes.apply(%Command.StartWait{
               episode_key: original.key,
               expected_turn_ref: original.owner_ref,
               kind: :input,
               wait_ref: question.ref,
               occurred_at: now
             })

    other_run =
      update_in(message, ["attachments", Access.at(0), "title_link"], &(&1 <> "-other"))

    for {content, occurred_at, suffix} <- [
          {other_run, DateTime.add(now, 1), "other-run"},
          {message, DateTime.add(watch.inserted_at, -1, :second), "before-watch"},
          {message, DateTime.add(now, 2), "this-run"}
        ] do
      entry =
        record_input!(
          actor: %{kind: :bot, ref: message["bot_id"]},
          content: content,
          event_ref: "TFC-#{suffix}",
          thread_ref: original.destination_thread_ref,
          message_ref: "1787832000.00#{byte_size(suffix)}",
          occurred_at: occurred_at
        )

      context = context!(entry)
      candidate = candidate!(context, original.id)
      decision = decision!(:continue_episode, candidate.ref, :same_work)
      assert {:ok, result} = Admission.commit(context, decision, "tfc-#{suffix}")
      assert result.episode.state == :waiting_for_input
      assert result.episode.owner_ref == question.ref

      assert Repo.get!(Ryker.Records.Record, watch.id).status ==
               if(suffix == "this-run", do: :answered, else: :open)
    end

    assert Repo.get!(Ryker.Records.Record, question.id).status == :open
  end

  # Two watches with nothing else open had no valid answer ("exactly one durable event wait"),
  # and naming one abandoned the other. The first now owns the wait and the other rides beside
  # it (`Ryker.Work.Validator`), so an event for either has to wake the task, and the watch it
  # waited on stays open for its next turn.
  test "a task watching two runs wakes for either, and the watch it waited on stays open" do
    message = "testdata/slack/hcp-terraform-planning.json" |> File.read!() |> Jason.decode!()
    original = create_episode!(thread_ref: "1787830000.000001")

    assert {:ok, _} =
             WorkSessions.pin_episode(original.id, "work-read-only", String.duplicate("a", 64))

    assert {:ok, claim} = Custody.claim_next("two-run-watches", 60, :work)
    run = message["attachments"] |> hd() |> Map.take(["title", "title_link"])
    other = %{run | "title_link" => run["title_link"] <> "-other"}

    watch = fn name, attachment ->
      assert {:ok, record} =
               Records.create(Records.token(claim.turn), name, "event_wait", %{
                 "kind" => "source_event",
                 "deadline_at" => nil,
                 "event_matcher" => %{
                   "type" => "source_event",
                   "source_kind" => "slack",
                   "match" => %{"bot_id" => message["bot_id"], "attachments" => [attachment]},
                   "poll_after" => nil,
                   "on_timeout" => nil
                 },
                 "verification" => "Verify this exact run and report a material outcome."
               })

      record
    end

    owner = watch.("other-run-watch", other)
    rider = watch.("this-run-watch", run)
    %{rows: [[now]]} = Repo.query!("SELECT clock_timestamp()")

    assert {:ok, _} =
             Episodes.apply(%Command.StartWait{
               episode_key: original.key,
               expected_turn_ref: original.owner_ref,
               kind: :event,
               wait_ref: owner.ref,
               occurred_at: now
             })

    entry =
      record_input!(
        actor: %{kind: :bot, ref: message["bot_id"]},
        content: message,
        event_ref: "TFC-this-run",
        thread_ref: original.destination_thread_ref,
        message_ref: "1787832000.004000",
        occurred_at: DateTime.add(now, 1)
      )

    context = context!(entry)
    candidate = candidate!(context, original.id)
    decision = decision!(:continue_episode, candidate.ref, :same_work)
    assert {:ok, result} = Admission.commit(context, decision, "tfc-this-run")

    assert result.episode.state == :working
    assert Repo.get!(Ryker.Records.Record, rider.id).status == :answered
    assert Repo.get!(Ryker.Records.Record, owner.id).status == :open
  end

  # V7, Andrew 2026-10-12: "yes". While a task waited on an Emisar approval, a person's message
  # in its thread waited with it until the approval was decided or expired, up to a day: "Please
  # cancel both pending requests" sat unanswered for 3.5 hours in a manual test. The message
  # wakes the task now. The approval stays open, since only Emisar answers it, so its result
  # still resumes the task, and closing the wait would have cancelled the run in Emisar.
  test "a person's message wakes a task waiting on an Emisar approval, which stays open" do
    original = create_episode!(thread_ref: "1787830000.000001")

    assert {:ok, _} =
             WorkSessions.pin_episode(original.id, "work-read-only", String.duplicate("a", 64))

    assert {:ok, claim} = Custody.claim_next("approval-waiting", 60, :work)
    payload = %{"action_id" => "debugging.disk_free", "request_id" => "apr-person-wakes"}

    approval =
      Repo.insert!(%Ryker.Records.Record{
        id: Ecto.UUID.generate(),
        episode_id: original.id,
        turn_id: claim.turn.id,
        kind: "emisar_approval",
        operation_id: "approval-person-wakes",
        payload: payload,
        payload_fingerprint: Ryker.CanonicalJSON.digest(payload),
        ref: "record:emisar-approval:#{Ecto.UUID.generate()}",
        status: :open
      })

    %{rows: [[now]]} = Repo.query!("SELECT clock_timestamp()")

    assert {:ok, %{episode: %{state: :waiting_for_event}}} =
             Episodes.apply(%Command.StartWait{
               episode_key: original.key,
               expected_turn_ref: original.owner_ref,
               kind: :event,
               wait_ref: approval.ref,
               occurred_at: now
             })

    entry =
      record_input!(
        content: %{"text" => "Never mind, I don't need the disk check any more."},
        thread_ref: original.destination_thread_ref,
        message_ref: "1787832000.005000",
        occurred_at: DateTime.add(now, 1)
      )

    context = context!(entry)
    candidate = candidate!(context, original.id)
    decision = decision!(:continue_episode, candidate.ref, :same_work)
    assert {:ok, result} = Admission.commit(context, decision, "person-wakes-approval")

    assert result.episode.state == :working
    assert result.episode.queued_input_refs == []
    assert Repo.get!(Ryker.Records.Record, approval.id).status == :open
  end

  for next_actor <- [:app, :bot, :user] do
    @next_actor next_actor
    test "an admitted #{@next_actor} input resumes the same event-only episode" do
      # Derived from the real planning notification; only the future notification
      # identity is varied offline. No synthetic source event is admitted live.
      # Real TFC bot (not app) Applying/Applied messages created two extra
      # episodes because the original wait was offered as history-only.
      message = "testdata/slack/hcp-terraform-planning.json" |> File.read!() |> Jason.decode!()

      actor = %{
        kind: if(@next_actor == :user, do: :bot, else: @next_actor),
        ref: message["bot_id"]
      }

      original = create_episode!(thread_ref: "1787830000.000001", actor: actor, content: message)

      assert {:ok, session} =
               WorkSessions.pin_episode(original.id, "work-read-only", String.duplicate("a", 64))

      assert {:ok, claim} = Custody.claim_next("tfc-watch", 60, :work)
      run = message["attachments"] |> hd() |> Map.take(["title", "title_link"])

      assert {:ok, wait} =
               Records.create(
                 Records.token(claim.turn),
                 "tfc-watch",
                 "event_wait",
                 %{
                   "kind" => "source_event",
                   "deadline_at" => nil,
                   "event_matcher" => %{
                     "type" => "source_event",
                     "source_kind" => "slack",
                     "match" => %{"bot_id" => message["bot_id"], "attachments" => [run]},
                     "poll_after" => nil,
                     "on_timeout" => nil
                   },
                   "verification" => "Verify this exact run and report a material outcome."
                 }
               )

      %{rows: [[now]]} = Repo.query!("SELECT clock_timestamp()")

      assert {:ok, _waiting} =
               Episodes.apply(%Command.StartWait{
                 episode_key: original.key,
                 expected_turn_ref: original.owner_ref,
                 kind: :event,
                 wait_ref: wait.ref,
                 occurred_at: now
               })

      assert EventSubscriptions.reconcile() == {:ok, 1}

      entry =
        record_input!(
          actor: if(@next_actor != :user, do: actor, else: %{kind: :user, ref: "U123"}),
          content:
            if(@next_actor != :user,
              do: message,
              else: %{"text" => "What is happening with this deployment?"}
            ),
          event_ref: "TFC-next-notification",
          thread_ref: if(@next_actor == :user, do: original.destination_thread_ref, else: nil),
          message_ref: "1787832000.004000",
          occurred_at: DateTime.add(now, 1)
        )

      context = context!(entry)
      candidate = candidate!(context, original.id)
      assert candidate.same_thread == (@next_actor == :user)
      assert :same_work in candidate.allowed_relations
      decision = decision!(:continue_episode, candidate.ref, :same_work)
      assert {:ok, result} = Admission.commit(context, decision, "tfc-continue-event-only")
      assert result.episode.id == original.id
      assert result.episode.state == :working
      assert result.episode.destination_thread_ref == original.destination_thread_ref
      assert Repo.get!(Ryker.Records.Record, wait.id).status == :answered

      assert Repo.get_by!(Ryker.Waits.EventSubscription, record_id: wait.id).resolution_kind ==
               :input

      assert Repo.get_by!(Session, episode_id: original.id).id == session.id
      assert {:ok, duplicate} = Admission.commit(context, decision, "tfc-continue-event-only")
      assert duplicate.status == :duplicate
    end
  end

  for {kind, status} <- [edit: :superseded, message: :answered] do
    @kind kind
    @status status
    test "a question resumed by a #{@kind} is #{@status}" do
      # QA re-test, 2026-09-26: after a person edited the message Ryker had
      # asked about, the question card said "answered" though nobody had
      # answered it. Any input that resumed the wait marked it answered; an
      # edit starts the work again, so the question it made obsolete is
      # replaced instead.
      original =
        create_episode!(
          thread_ref: "1787830000.000001",
          actor: %{kind: :user, ref: "U123"},
          content: %{"text" => "What is 3+3? Just the number."}
        )

      assert {:ok, _session} =
               WorkSessions.pin_episode(original.id, "work-read-only", String.duplicate("a", 64))

      assert {:ok, claim} = Custody.claim_next("question-edit", 60, :work)

      assert {:ok, question} =
               Records.create(Records.token(claim.turn), "question", "input_request", %{
                 "choices" => ["Six", "Something else"],
                 "question" => "Did you mean 3+3?"
               })

      %{rows: [[now]]} = Repo.query!("SELECT clock_timestamp()")

      assert {:ok, _waiting} =
               Episodes.apply(%Command.StartWait{
                 episode_key: original.key,
                 expected_turn_ref: original.owner_ref,
                 kind: :input,
                 wait_ref: question.ref,
                 occurred_at: now
               })

      # As Slack delivers them: an edit keeps the original message's ref and
      # is numbered by its own timestamp; a reply is a new message.
      {message_ref, revision} =
        if @kind == :edit,
          do: {"1787830000.000001", 7_151_320_020_000_004 * 4 + 1},
          else: {"1787830005.000100", 7_151_320_020_000_400 * 4}

      entry =
        record_input!(
          content: %{"text" => "What is 5+5? Just the number."},
          event_kind: @kind,
          event_ref: "Ev-question-#{@kind}",
          message_ref: message_ref,
          occurred_at: DateTime.add(now, 1),
          revision: revision,
          thread_ref: original.destination_thread_ref
        )

      context = context!(entry)
      candidate = candidate!(context, original.id)
      decision = decision!(:continue_episode, candidate.ref, :same_work)
      assert {:ok, result} = Admission.commit(context, decision, "question-#{@kind}")
      assert result.episode.state == :working
      assert Repo.get!(Ryker.Records.Record, question.id).status == @status

      # The timeline says what ended the wait; an edit read "What Ryker was
      # waiting for arrived".
      {:ok, %{trace: trace}} = EpisodeProjection.fetch(original.key)
      resumed = Enum.find(trace.steps, &(&1.stage == "Wait" and &1.tone == :good))

      assert {resumed.title, resumed.summary} ==
               (if(@kind == :edit) do
                  {"Picked up again after an edit",
                   "The message was edited while Ryker waited, so the question it asked was replaced and the work started again from the new wording."}
                else
                  {"Picked up again after waiting",
                   "What Ryker was waiting for arrived, so the work continues."}
                end)
    end
  end

  test "ignoring keeps an original source excerpt without letting admission write topic memory" do
    # Tenant's real keep-service decision must remain recallable even when the bot
    # has nothing useful to add. Previously ignore retained no conversation memory.
    for mode <- [:live, :shadow] do
      input =
        input!(
          event_ref: "observe-#{mode}",
          message_ref: "1787832000.000#{if mode == :live, do: "101", else: "102"}",
          actor: %{kind: :user, ref: "U0TENANTUS3"},
          content: %{
            "text" =>
              "`draft-ai-suggestions`\nplanning to look into it at some point, let’s keep it"
          }
        )

      {:ok, %{entry: entry}} = Inbox.record(input, execution_mode: mode)
      document = decision!(:ignore, nil, :unrelated) |> Decision.document()

      for field <- ["observation", "knowledge"] do
        assert Decision.parse(Map.put(document, field, %{})) ==
                 {:error, {:invalid_decision, :fields}}
      end

      assert {:ok, decision} = Decision.parse(document)

      assert {:ok, %{episode: nil, transitions: []}} =
               Admission.commit(context!(entry), decision, "observed:#{mode}")

      assert {:ok, %{rows: [[saved]]}} =
               Repo.query(
                 "SELECT note FROM conversation_observations WHERE source_input_id = $1::uuid",
                 [Ecto.UUID.dump!(entry.id)]
               )

      assert Jason.decode!(saved) == %{"summary" => input.content["text"], "topics" => []}
    end

    assert Repo.aggregate(Ryker.Episodes.Episode, :count) == 0
    assert Repo.aggregate(Ryker.Delivery.RoutingResponse, :count) == 0
    assert Repo.aggregate(Ryker.Work.Turn, :count) == 0
    assert Repo.aggregate(Ryker.Knowledge.ConversationKnowledge, :count) == 0
  end

  # Thirteen reviews from one deployment batch competed with the same
  # four slots used to answer a person or investigate an active incident.
  test "the next free worker serves incidents and people before routine reviews, with bounded aging" do
    start = fn channel, actor, policy, extra ->
      input = input!(channel_ref: channel, actor: actor, event_ref: "Ev-#{channel}")

      assert {:ok, %{entry: entry}} =
               Inbox.record(input, slack_audience: :ambient, slack_bot_user_ref: "UBOT")

      context = context!(entry)
      decision = decision!(:start_episode, nil, :unrelated) |> struct!(extra)
      assert {:ok, result} = Admission.commit(context, decision, "start:#{channel}")

      pin =
        if decision.verification do
          %{
            "kind" => decision.verification,
            "opening" => result.episode.owner_ref,
            "policy" => policy,
            "policy_digest" => String.duplicate("a", 64)
          }
        end

      assert {:ok, _} =
               WorkSessions.pin_episode(
                 result.episode.id,
                 if(pin, do: "verify", else: policy),
                 String.duplicate("b", 64),
                 verification: pin
               )

      result
    end

    bot = %{kind: :bot, ref: "B123"}
    # An uncertain verifier has already requested the full investigator.
    # It should not go back to the tail of the routine-check queue.
    escalated = start.("C099", bot, "work-read-only", verification: "deployment_readiness")
    assert {:ok, claim} = Custody.claim_next("worker:verify", 60, :work)

    assert {:ok, _} =
             Custody.request_rerun(
               claim.episode.id,
               claim.episode.key,
               claim.turn.turn_ref,
               claim.turn.id,
               claim.lease_ref
             )

    assert {:ok, stop} = Custody.claim_next("worker:stop", 60, :work)

    assert {:ok, receipt} =
             Cancellation.absent_receipt(OperationKeys.create(stop.session), nil, nil, nil, nil)

    assert {:ok, _} =
             Custody.settle_cancellation(
               stop.episode.id,
               stop.episode.key,
               stop.turn.turn_ref,
               stop.lease_ref,
               receipt
             )

    aged = start.("C100", bot, "work-read-only", verification: "deployment_readiness")

    Repo.update_all(from(e in Episodes.Episode, where: e.id == ^aged.episode.id),
      set: [updated_at: DateTime.add(Repo.now!(), -3600)]
    )

    routine = start.("C101", bot, "work-read-only", verification: "deployment_readiness")
    investigation = start.("C102", bot, "work-read-only", [])
    deployment = start.("C103", bot, "work-read-only", verification: "github_rollout")
    deep = start.("C104", bot, "work-read-only", work_class: :deep)
    person = start.("C105", %{kind: :user, ref: "U123"}, "work-read-only", [])
    incident = start.("C106", bot, "ryker-incident", [])

    for expected <- [aged, incident, person, escalated, deep, deployment, investigation, routine] do
      assert {:ok, claim} = Custody.claim_next("worker:priority", 60, :work)
      assert claim.episode.id == expected.episode.id
    end
  end

  test "starts one episode under the current Slack message and reconciles a lost response" do
    entry = record_input!(content: %{"text" => "Please investigate this unfamiliar app card"})
    context = context!(entry)
    decision = decision!(:start_episode, nil, :unrelated)

    assert {:ok, first} = Admission.commit(context, decision, "decision-start-1")
    assert first.status == :applied
    assert first.entry.status == :decided
    assert first.entry.decision_action == :start_episode
    assert first.entry.episode_id == first.episode.id
    assert first.episode.destination_thread_ref == entry.destination_thread_ref
    assert first.episode.destination_conversation_ref == "slack:TADMISSIONCOMMIT:C456"
    assert length(first.transitions) == 1

    assert [event] = Ryker.Inspectors.episode_events(first.episode.key)
    assert event.payload["payload"]["content"]["text"] =~ "unfamiliar app card"

    assert {:ok, duplicate} = Admission.commit(context, decision, "decision-start-1")
    assert duplicate.status == :duplicate
    assert duplicate.entry.id == first.entry.id
    assert duplicate.episode.id == first.episode.id
    assert Ryker.Inspectors.episode_events(first.episode.key) == [event]

    paraphrased = %{decision | reason: "Same decision, explained differently after reconnecting."}
    assert {:ok, duplicate} = Admission.commit(context, paraphrased, "decision-start-1")
    assert duplicate.status == :duplicate
    assert duplicate.entry.decision_document["reason"] == decision.reason

    assert {:error, {:decision_conflict, details}} =
             Admission.commit(context, decision, "decision-from-another-turn")

    assert details[:stored_decision_ref] == "decision-start-1"
    assert details[:submitted_decision_ref] == "decision-from-another-turn"
  end

  test "shadow work is isolated from live episodes and remains observe-only" do
    live = create_episode!(thread_ref: "1787830000.000001")
    input = input!(event_ref: "Ev-shadow-admission", message_ref: "1787832000.000100")

    assert {:ok, %{entry: entry}} = Inbox.record(input, execution_mode: :shadow)

    context = context!(entry)
    assert context.candidates == []

    assert {:ok, result} =
             Admission.commit(
               context,
               decision!(:start_episode, nil, :unrelated),
               "decision-shadow-isolated"
             )

    assert result.episode.id != live.id
    assert result.episode.execution_mode == :shadow
    assert result.episode.linked_episode_id == nil
    assert result.episode.destination_conversation_ref == live.destination_conversation_ref

    assert unchanged_live = Ryker.Inspectors.episode(live.key)
    assert unchanged_live.execution_mode == :live
    assert unchanged_live.queued_input_refs == []
  end

  test "a claimed input can only be decided by its current executor lease" do
    entry = record_input!(event_ref: "Ev-owned-admission")

    assert {:ok, %{lease_ref: lease_ref}} =
             Inbox.claim_next("executor:owner", @now, 300)

    assert context_result(entry) == {:error, {:admission_rejected, :lease_lost}}
    assert {:ok, context} = context_result(entry, lease_ref)
    decision = decision!(:reply, nil, :unrelated)

    assert Admission.commit(context, decision, "decision-wrong-lease",
             lease_ref: "ingress-lease:wrong"
           ) == {:error, {:admission_rejected, :lease_lost}}

    assert {:ok, result} =
             Admission.commit(context, decision, "decision-right-lease", lease_ref: lease_ref)

    assert result.entry.status == :decided
    assert result.entry.lease_ref == nil
  end

  test "a frozen context returns the durable blocker when custody changes before commit" do
    entry = record_input!(event_ref: "Ev-blocked-before-commit")

    assert {:ok, %{lease_ref: lease_ref}} =
             Inbox.claim_next("executor:block-before-commit", @now, 300)

    assert {:ok, context} = context_result(entry, lease_ref)

    assert {:ok, blocked} =
             Inbox.block(
               Inbox.ref(entry),
               lease_ref,
               "operation_uncertain",
               "Coop could not prove whether the admission mutation was accepted."
             )

    assert blocked.status == :blocked
    decision = decision!(:reply, nil, :unrelated)

    assert Admission.commit(context, decision, "decision-after-block", lease_ref: lease_ref) ==
             {:error,
              {:input_blocked, "operation_uncertain",
               "Coop could not prove whether the admission mutation was accepted."}}
  end

  # Finished work is offered only when it is about what the message is about
  # (`Ryker.Admission.Ranking`), so the old work and the message share their
  # subject here.
  test "starts a new episode with old work as history without borrowing its thread" do
    old =
      create_episode!(
        thread_ref: "1787830000.000001",
        complete: true,
        content: %{"text" => "Checkout returns 502 on the cart page"}
      )

    entry =
      record_input!(
        message_ref: "1787832000.000100",
        content: %{"text" => "Checkout returns 502 on the cart page again"}
      )

    context = context!(entry)
    candidate = candidate!(context, old.id)
    decision = decision!(:start_episode, candidate.ref, :history_only)

    assert {:ok, result} = Admission.commit(context, decision, "decision-history-1")

    assert result.episode.id != old.id
    assert result.episode.linked_episode_id == old.id
    assert result.episode.destination_thread_ref == entry.destination_thread_ref

    assert unchanged_old = Ryker.Inspectors.episode(old.key)
    assert unchanged_old.destination_thread_ref == "1787830000.000001"
  end

  test "a direct reply uses the current message thread and preserves its action" do
    entry = record_input!(event_ref: "Ev-direct-reply")
    context = context!(entry)
    decision = decision!(:reply, nil, :unrelated)

    assert {:ok, result} = Admission.commit(context, decision, "decision-reply-1")
    assert result.entry.decision_action == :reply
    assert result.episode.destination_thread_ref == entry.destination_thread_ref
  end

  test "an app event can continue active work in its bound thread and queue the input" do
    active =
      create_episode!(thread_ref: "1787830000.000001", actor: %{kind: :app, ref: "A123"})

    entry = record_input!(actor: %{kind: :app, ref: "A123"}, message_ref: "1787832000.000100")
    context = context!(entry)
    candidate = candidate!(context, active.id)
    decision = decision!(:continue_episode, candidate.ref, :same_work)

    assert {:ok, result} = Admission.commit(context, decision, "decision-continue-1")

    assert result.episode.id == active.id
    assert result.episode.destination_thread_ref == "1787830000.000001"
    assert result.episode.owner_ref == active.owner_ref
    assert length(result.episode.queued_input_refs) == 1

    assert Enum.map(Ryker.Inspectors.episode_events(active.key), & &1.kind) == [
             :input_admitted,
             :input_admitted
           ]
  end

  test "an existing episode keeps its pinned policy when a later classification selects another class" do
    active = create_episode!(thread_ref: "1787830000.007001")
    original_digest = String.duplicate("a", 64)

    assert {:ok, original_session} =
             WorkSessions.pin_episode(active.id, "conversation-terra-medium", original_digest,
               repository_ref: "service"
             )

    entry =
      record_input!(
        event_ref: "Ev-existing-work-class",
        message_ref: "1787830000.007002",
        thread_ref: active.destination_thread_ref
      )

    context = context!(entry)
    candidate = candidate!(context, active.id)
    decision = decision!(:continue_episode, candidate.ref, :same_work, "deep")

    assert {:ok, result} =
             Admission.commit(context, decision, "decision-existing-work-class",
               work_policy: %{
                 digest: String.duplicate("d", 64),
                 name: "deep-sol-xhigh",
                 repository_ref: "service"
               }
             )

    assert result.episode.id == active.id

    assert %Session{
             id: session_id,
             policy: "conversation-terra-medium",
             policy_digest: ^original_digest,
             repository_ref: "service"
           } = Repo.one!(from(session in Session, where: session.episode_id == ^active.id))

    assert session_id == original_session.id
  end

  test "a same-work correction rearms a remotely settled blocked turn" do
    active = create_episode!(thread_ref: "1787830000.006001")
    policy = %{digest: String.duplicate("a", 64), name: "work-read-only"}

    assert {:ok, _session} =
             WorkSessions.pin_episode(active.id, policy.name, policy.digest)

    assert {:ok, claim} = Custody.claim_next("worker:block-before-correction", 60)

    assert {:ok, submission} =
             Submission.new(
               %{"request" => "The original request"},
               "Handle the original request.",
               %{"type" => "object"},
               "work-final-live-v3"
             )

    assert {:ok, _turn} =
             Custody.freeze_submission(
               active.id,
               active.owner_ref,
               claim.lease_ref,
               submission
             )

    assert {:ok, session} =
             Custody.bind_session(
               active.id,
               active.owner_ref,
               claim.lease_ref,
               claim.session.generation,
               claim.session.create_generation,
               "coop-session:blocked-correction"
             )

    assert {:ok, turn} =
             Custody.bind_turn(
               active.id,
               active.owner_ref,
               claim.lease_ref,
               session.generation,
               claim.turn.submit_generation,
               "coop-turn:blocked-correction"
             )

    assert {:ok, _requested} =
             Custody.request_block(
               active.id,
               active.key,
               active.owner_ref,
               claim.lease_ref,
               "The executor needs a human correction."
             )

    assert {:ok, stop_claim} = Custody.claim_next("worker:stop-before-correction", 60)

    assert {:ok, receipt} =
             Cancellation.terminal_receipt(
               session.coop_session_id,
               turn.coop_turn_id,
               "cancelled",
               OperationKeys.cancel(turn.id, 1),
               "closed",
               "ryker:work:cancel-close:#{turn.id}:g1"
             )

    assert {:ok, blocked} =
             Custody.settle_cancellation(
               active.id,
               active.key,
               active.owner_ref,
               stop_claim.lease_ref,
               receipt
             )

    assert blocked.turn.status == :blocked

    entry =
      record_input!(
        event_ref: "Ev-correct-blocked-work",
        message_ref: "1787830000.006002",
        thread_ref: active.destination_thread_ref
      )

    context = context!(entry)
    candidate = candidate!(context, active.id)
    continue = decision!(:continue_episode, candidate.ref, :same_work)

    assert {:ok, result} =
             Admission.commit(context, continue, "decision-resume-blocked", work_policy: policy)

    assert result.episode.owner_ref =~ "turn:resume-blocked:#{turn.id}:v"
    assert result.episode.queued_input_refs == []
    assert length(result.episode.active_input_refs) == 2

    assert {:ok, replacement} = Custody.claim_next("worker:corrected-work", 60)
    assert replacement.turn.turn_ref == result.episode.owner_ref
    assert replacement.session.generation == session.generation + 1
  end

  test "an admitted trigger resumes a waiting episode in the same transaction" do
    waiting =
      create_episode!(
        thread_ref: "1787830000.000001",
        wait: :event,
        actor: %{kind: :app, ref: "A123"}
      )

    entry = record_input!(actor: %{kind: :app, ref: "A123"})
    context = context!(entry)
    candidate = candidate!(context, waiting.id)
    decision = decision!(:continue_episode, candidate.ref, :same_work)

    assert {:ok, result} = Admission.commit(context, decision, "decision-resume-1")

    assert result.episode.state == :working
    assert result.episode.owner_kind == :turn
    assert result.episode.owner_ref == "ingress-turn:#{entry.id}"
    assert length(result.episode.active_input_refs) == 1
    assert Enum.map(result.transitions, & &1.event.kind) == [:input_admitted, :wait_resumed]
  end

  test "an input that occurred before a wait cannot satisfy that later wait" do
    waiting =
      create_episode!(
        thread_ref: "1787830000.000001",
        wait: :event,
        actor: %{kind: :app, ref: "A123"}
      )

    entry =
      record_input!(
        actor: %{kind: :app, ref: "A123"},
        event_ref: "Ev-delayed-before-wait",
        occurred_at: DateTime.add(@now, -120, :second)
      )

    context = context!(entry)
    candidate = candidate!(context, waiting.id)
    decision = decision!(:continue_episode, candidate.ref, :same_work)

    assert {:ok, result} = Admission.commit(context, decision, "decision-delayed-input")

    assert result.episode.state == :waiting_for_event
    assert result.episode.owner_ref == waiting.owner_ref
    assert length(result.episode.queued_input_refs) == 1
    assert Enum.map(result.transitions, & &1.event.kind) == [:input_admitted]
  end

  test "a wait started after context construction is resumed from locked current state" do
    active =
      create_episode!(thread_ref: "1787830000.000001", actor: %{kind: :app, ref: "A123"})

    entry = record_input!(actor: %{kind: :app, ref: "A123"}, event_ref: "Ev-wait-race")
    context = context!(entry)
    candidate = candidate!(context, active.id)
    assert candidate.episode.state == :working

    assert {:ok, _waiting} =
             Episodes.apply(%Command.StartWait{
               deadline_at: DateTime.add(@now, 3_600, :second),
               episode_key: active.key,
               expected_turn_ref: active.owner_ref,
               kind: :event,
               occurred_at: DateTime.add(@now, -1, :second),
               wait_ref: "wait-after-context"
             })

    decision = decision!(:continue_episode, candidate.ref, :same_work)
    assert {:ok, result} = Admission.commit(context, decision, "decision-wait-race")

    assert result.episode.state == :working
    assert result.episode.owner_ref == "ingress-turn:#{entry.id}"
    assert Enum.map(result.transitions, & &1.event.kind) == [:input_admitted, :wait_resumed]
  end

  test "ignore and react decisions remain durable without inventing an episode" do
    for action <- [:ignore, :react] do
      entry = record_input!(event_ref: "Ev-#{action}")
      context = context!(entry)
      decision = decision!(action, nil, :unrelated)

      assert {:ok, result} = Admission.commit(context, decision, "decision-#{action}")
      assert result.status == :applied
      assert result.episode == nil
      assert result.transitions == []
      assert result.entry.decision_action == action
      assert result.entry.episode_id == nil

      if action == :react do
        assert result.entry.decision_document["reactions"] == ["eyes"]
      else
        assert result.entry.decision_document["reactions"] == nil
      end
    end
  end

  # Manual test, 2026-10-09: "What is 12 times 12?" was edited to "13 times 13" while routing
  # still read the first version. The first's quick reply committed six seconds after the edit
  # was recorded and posted "144", then the edit posted "169": an answer to words the person had
  # already taken back. A message no episode owns is set aside like one an episode owns when a
  # later revision of it was recorded first, so only the newer words are answered.
  test "a quick reply to a message edited before the reply committed is never sent" do
    original =
      record_input!(event_ref: "Ev-quick-original", content: %{"text" => "What is 12 times 12?"})

    context = context!(original)

    edit =
      record_input!(
        event_ref: "Ev-quick-edit",
        event_kind: :edit,
        revision: 2,
        content: %{"text" => "What is 13 times 13?"}
      )

    answer = fn number ->
      {:ok, decision} =
        Decision.parse(%{
          "action" => "quick_reply",
          "episode_ref" => nil,
          "messages" => [number],
          "reactions" => nil,
          "relation" => "unrelated",
          "repository" => nil,
          "repository_source" => nil,
          "reason" => "A short arithmetic answer.",
          "work_class" => nil
        })

      decision
    end

    assert {:ok, stale} = Admission.commit(context, answer.("144"), "decision-quick-original")
    assert stale.status == :superseded
    assert stale.episode == nil
    assert stale.entry.status == :superseded
    assert stale.entry.episode_id == nil
    assert stale.entry.last_error_code == "stale_input_revision"

    responses = fn input_id ->
      Repo.aggregate(
        from(response in Ryker.Delivery.RoutingResponse, where: response.input_id == ^input_id),
        :count
      )
    end

    assert responses.(original.id) == 0

    assert {:ok, current} =
             Admission.commit(context!(edit), answer.("169"), "decision-quick-edit")

    assert current.status == :applied
    assert responses.(edit.id) == 1
  end

  test "a quick reply is sent as routing wrote it and starts no work" do
    # Andrew, 2026-09-26: routing may answer a simple message itself, without
    # starting the work model; "hi" gets "hi" back. It still decides every
    # time whether a message starts or continues work. The same day he wrote
    # "Now both reply and add a reaction" and routing, able to send one
    # message or one emoji but not both, started a 1 min 22 s work run.
    entry = record_input!(event_ref: "Ev-quick-reply", content: %{"text" => "hi"})
    context = context!(entry)

    assert {:ok, decision} =
             Decision.parse(%{
               "action" => "quick_reply",
               "episode_ref" => nil,
               "messages" => ["Hi again!", "What can I help with?"],
               "reactions" => ["thumbsup", "wave"],
               "relation" => "unrelated",
               "repository" => nil,
               "repository_source" => nil,
               "reason" => "A greeting needs only a greeting back.",
               "work_class" => nil
             })

    assert {:ok, result} = Admission.commit(context, decision, "decision-quick-reply")
    assert result.status == :applied
    assert result.episode == nil
    assert result.entry.decision_action == :quick_reply
    assert result.entry.episode_id == nil
    assert Repo.aggregate(Ryker.Work.Turn, :count) == 0

    # The words go first, in order, then the emoji on the person's message:
    # one frozen delivery each, with its own reference.
    responses =
      Repo.all(
        from(response in Ryker.Delivery.RoutingResponse,
          where: response.input_id == ^entry.id,
          order_by: response.position
        )
      )

    assert Enum.map(responses, &{&1.position, &1.kind, &1.document}) == [
             {1, :message, %{"message" => "Hi again!"}},
             {2, :message, %{"message" => "What can I help with?"}},
             {3, :reaction, %{"emoji_name" => "thumbsup"}},
             {4, :reaction, %{"emoji_name" => "wave"}}
           ]

    assert Enum.all?(responses, &(&1.status == :pending))
    assert responses |> Enum.map(& &1.delivery_ref) |> Enum.uniq() |> length() == 4
  end

  # Routing may now put up to three emoji on the person's message, with or
  # without words. Each has to be one the source can take: an emoji the
  # platform refuses would be frozen into delivery and blocked there, after
  # routing had already settled the message and started nothing else.
  test "every emoji routing adds is one the source can take" do
    entry = record_input!(event_ref: "Ev-emoji-offered")
    context = context!(entry)

    named = %{
      context
      | input: %{
          context.input
          | source_capabilities: %{"react" => %{"emoji_names" => ~w(+1 eyes)}}
        }
    }

    react = fn reactions ->
      assert {:ok, decision} =
               Decision.parse(%{
                 "action" => "react",
                 "episode_ref" => nil,
                 "messages" => nil,
                 "reactions" => reactions,
                 "relation" => "unrelated",
                 "repository" => nil,
                 "repository_source" => nil,
                 "reason" => "Acknowledge without words.",
                 "work_class" => nil
               })

      decision
    end

    assert {:ok, _selection} = Admission.validate(named, react.(["+1", "eyes"]))

    assert Admission.validate(named, react.(["+1", "thumbsup"])) ==
             {:error,
              {:admission_rejected, :reaction_not_allowed,
               allowed: ~w(+1 eyes), submitted: ["thumbsup"]}}

    # A Slack event, not a message, takes no reaction: a quick answer to it
    # is words alone.
    event = record_input!(event_ref: "Ev-emoji-event", event_kind: :event)
    assert Input.reaction_names(context!(event).input) == nil

    assert {:ok, quick} =
             Decision.parse(%{
               "action" => "quick_reply",
               "episode_ref" => nil,
               "messages" => ["Noted."],
               "reactions" => ["eyes"],
               "relation" => "unrelated",
               "repository" => nil,
               "repository_source" => nil,
               "reason" => "A short answer is enough.",
               "work_class" => nil
             })

    assert Admission.commit(context!(event), quick, "decision-emoji-event") ==
             {:error, {:admission_rejected, :reactions_not_available}}

    assert Repo.aggregate(Ryker.Delivery.RoutingResponse, :count) == 0
  end

  # A quick reply is sent exactly as routing wrote it, without review, so the
  # host offers it only for a person writing in Slack or Chat. An alert bot's
  # message must be investigated or left alone, never chatted back at.
  test "a quick reply to an app's message is refused before anything is sent" do
    entry =
      record_input!(
        event_ref: "Ev-quick-reply-app",
        actor: %{kind: :bot, ref: "B123"},
        content: %{"text" => "CRITICAL: checkout readiness failing"}
      )

    context = context!(entry)
    refute :quick_reply in Ryker.Ingress.Input.allowed_actions(context.input)

    assert {:ok, decision} =
             Decision.parse(%{
               "action" => "quick_reply",
               "episode_ref" => nil,
               "messages" => ["Thanks for the heads-up!"],
               "reactions" => nil,
               "relation" => "unrelated",
               "repository" => nil,
               "repository_source" => nil,
               "reason" => "An alert that needs no work.",
               "work_class" => nil
             })

    assert Admission.commit(context, decision, "decision-quick-reply-app") ==
             {:error, {:admission_rejected, :action_not_allowed, submitted: :quick_reply}}

    assert Repo.aggregate(Ryker.Delivery.RoutingResponse, :count) == 0
  end

  test "a decision-store failure rolls back the episode transition" do
    first_entry = record_input!(event_ref: "Ev-first")
    first_context = context!(first_entry)
    ignore = decision!(:ignore, nil, :unrelated)
    assert {:ok, _result} = Admission.commit(first_context, ignore, "decision-collision")

    second_entry = record_input!(event_ref: "Ev-second", message_ref: "1787832001.000100")
    second_context = context!(second_entry)
    start = decision!(:start_episode, nil, :unrelated)

    assert {:error, {:persistence_failed, :admission_decision, _errors}} =
             Admission.commit(second_context, start, "decision-collision")

    assert {:ok, still_pending} = Inbox.fetch(Inbox.ref(second_entry))
    assert still_pending.status == :pending
    assert Ryker.Inspectors.episode("ingress-input:#{second_entry.id}") == nil
  end

  test "the natural input slot rejects a different decision after acceptance" do
    entry = record_input!(event_ref: "Ev-decision-conflict")
    context = context!(entry)
    ignore = decision!(:ignore, nil, :unrelated)
    react = decision!(:react, nil, :unrelated)

    assert {:ok, _result} = Admission.commit(context, ignore, "decision-original")

    assert {:error,
            {:decision_conflict,
             input_ref: input_ref,
             stored_decision_ref: "decision-original",
             submitted_decision_ref: "decision-replacement",
             stored_fingerprint: stored,
             submitted_fingerprint: submitted}} =
             Admission.commit(context, react, "decision-replacement")

    assert input_ref == Inbox.ref(entry)
    refute stored == submitted

    assert {:ok, decided} = Inbox.fetch(Inbox.ref(entry))
    assert decided.decision_action == :ignore
    assert decided.decision_ref == "decision-original"
  end

  test "a frozen empty context cannot split one thread after another input starts work" do
    first = record_input!(event_ref: "Ev-thread-first")

    second =
      record_input!(
        event_ref: "Ev-thread-second",
        message_ref: "1787832001.000100",
        occurred_at: DateTime.add(@now, 1, :second),
        thread_ref: first.destination_thread_ref
      )

    first_context = context!(first)
    second_context = context!(second)
    assert first_context.candidates == []
    assert second_context.candidates == []

    start = decision!(:start_episode, nil, :unrelated)
    assert {:ok, started} = Admission.commit(first_context, start, "decision-thread-first")

    assert {:error, {:admission_rejected, :context_stale, _, _}} =
             Admission.commit(
               second_context,
               start,
               "decision-thread-second-stale"
             )

    assert {:ok, pending} = Inbox.fetch(Inbox.ref(second))
    assert pending.status == :pending

    fresh_context = context!(second)
    candidate = candidate!(fresh_context, started.episode.id)
    continue = decision!(:continue_episode, candidate.ref, :same_work)

    assert {:ok, continued} =
             Admission.commit(
               fresh_context,
               continue,
               "decision-thread-second-fresh"
             )

    assert continued.episode.id == started.episode.id
    assert Ryker.Inspectors.episode("ingress-input:#{second.id}") == nil
  end

  test "new work in another thread is reconsidered with the new candidate visible" do
    first =
      record_input!(
        event_ref: "Ev-independent-first",
        message_ref: "1787832000.000101"
      )

    second =
      record_input!(
        event_ref: "Ev-independent-second",
        message_ref: "1787832000.000102"
      )

    first_context = context!(first)
    second_context = context!(second)
    start = decision!(:start_episode, nil, :unrelated)

    assert {:ok, first_result} =
             Admission.commit(first_context, start, "decision-independent-first")

    assert {:error, {:admission_rejected, :context_stale, _, _}} =
             Admission.commit(second_context, start, "decision-independent-second-stale")

    assert {:ok, pending} = Inbox.fetch(Inbox.ref(second))
    assert pending.status == :pending

    fresh_context = context!(second)
    assert Enum.any?(fresh_context.candidates, &(&1.episode.id == first_result.episode.id))

    assert {:ok, second_result} =
             Admission.commit(fresh_context, start, "decision-independent-second-fresh")

    refute first_result.episode.id == second_result.episode.id
    assert first_result.episode.destination_thread_ref == first.destination_thread_ref
    assert second_result.episode.destination_thread_ref == second.destination_thread_ref
  end

  test "new work is reconsidered when completed history becomes active during classification" do
    old =
      create_episode!(
        thread_ref: "1787830000.000099",
        complete: true,
        content: %{"text" => "Checkout returns 502 on the cart page"}
      )

    Repo.update_all(
      from(episode in Ryker.Episodes.Episode, where: episode.id == ^old.id),
      set: [updated_at: DateTime.add(@now, -2 * 60 * 60)]
    )

    entry =
      record_input!(
        event_ref: "Ev-frozen-before-history-reopens",
        content: %{"text" => "Checkout returns 502 on the cart page again"}
      )

    context = context!(entry)
    candidate = candidate!(context, old.id)
    assert candidate.allowed_relations == [:history_only]

    reopening_input =
      input!(
        event_ref: "Ev-reopen-history",
        message_ref: "1787832001.000099",
        occurred_at: DateTime.add(@now, 1, :second),
        thread_ref: old.destination_thread_ref
      )

    assert {:ok, reopened} =
             Episodes.apply(%Command.AdmitInput{
               actor_ref: Input.actor_ref(reopening_input),
               destination: %{
                 conversation_ref: old.destination_conversation_ref,
                 thread_ref: old.destination_thread_ref,
                 transport: old.destination_transport
               },
               episode_id: old.id,
               episode_key: old.key,
               linked_episode_id: old.linked_episode_id,
               native_input_id: reopening_input.native_input_id,
               occurred_at: reopening_input.occurred_at,
               payload: Input.document(reopening_input),
               revision: reopening_input.revision,
               turn_ref: "turn-reopen-history"
             })

    assert reopened.episode.state == :working

    start = decision!(:start_episode, candidate.ref, :history_only)

    assert {:error, {:admission_rejected, :context_stale, _, _}} =
             Admission.commit(context, start, "decision-frozen-before-history-reopened")

    assert {:ok, pending} = Inbox.fetch(Inbox.ref(entry))
    assert pending.status == :pending
    assert Ryker.Inspectors.episode("ingress-input:#{entry.id}") == nil
  end

  test "bounded exact-thread context can start linked work while unrelated active work stays unchanged" do
    old = create_episode!(thread_ref: "1787830000.000777", complete: true)

    for index <- 1..8 do
      create_episode!(
        thread_ref: "1787831000.#{String.pad_leading(Integer.to_string(index), 6, "0")}"
      )
    end

    entry =
      record_input!(
        event_ref: "Ev-exact-thread-capacity",
        message_ref: "1787832000.000777",
        thread_ref: old.destination_thread_ref
      )

    context = context!(entry)
    assert length(context.candidates) == 8
    candidate = candidate!(context, old.id)
    start = decision!(:start_episode, candidate.ref, :history_only)

    assert {:ok, result} =
             Admission.commit(context, start, "decision-exact-thread-capacity")

    assert result.episode.linked_episode_id == old.id
    assert result.episode.destination_thread_ref == old.destination_thread_ref
  end

  test "a newer revision admitted during classification supersedes stale new-work routing" do
    active = create_episode!(thread_ref: "1787830000.000001")
    entry = record_input!(event_ref: "Ev-revision-race")
    context = context!(entry)
    candidate = candidate!(context, active.id)

    assert {:ok, _newer} =
             Episodes.apply(%Command.AdmitInput{
               actor_ref: "slack:app:A-newer-revision",
               destination: %{
                 conversation_ref: active.destination_conversation_ref,
                 thread_ref: active.destination_thread_ref,
                 transport: active.destination_transport
               },
               episode_id: active.id,
               episode_key: active.key,
               linked_episode_id: active.linked_episode_id,
               native_input_id: entry.native_input_id,
               occurred_at: DateTime.add(@now, 1, :second),
               payload: %{"text" => "Revision 2 won while revision 1 was being classified."},
               revision: 2,
               turn_ref: "turn-newer-revision-race"
             })

    stale_start = decision!(:start_episode, candidate.ref, :history_only)

    assert {:ok, result} =
             Admission.commit(context, stale_start, "decision-stale-revision-race")

    assert result.status == :superseded
    assert result.entry.status == :superseded
    assert result.episode.id == active.id
    assert result.entry.last_error_code == "stale_input_revision"
    assert Ryker.Inspectors.episode("ingress-input:#{entry.id}") == nil

    assert {:ok, duplicate} =
             Admission.commit(context, stale_start, "decision-stale-revision-race")

    assert duplicate.status == :superseded
    assert duplicate.entry.status == :superseded
    assert duplicate.transitions == []

    assert %{rows: [["superseded", detail]]} =
             Repo.query!(
               "SELECT kind, detail FROM input_custody_transitions WHERE input_id = $1 AND kind = 'superseded'",
               [Ecto.UUID.dump!(entry.id)]
             )

    assert detail =~ "native_input_id: \"#{entry.native_input_id}\""
    assert detail =~ "submitted: 1"
    assert detail =~ "latest: 2"
  end

  test "a source owner created during classification prevents routing the revision elsewhere" do
    # A Slack edit and another lifecycle update can race while the model is
    # choosing among active episodes. The stable source item must stay with the
    # episode that admitted its first revision.
    owner =
      create_episode!(thread_ref: "1787830000.005551", actor: %{kind: :app, ref: "A123"})

    other =
      create_episode!(thread_ref: "1787830000.005552", actor: %{kind: :app, ref: "A123"})

    entry =
      record_input!(
        actor: %{kind: :app, ref: "A123"},
        event_ref: "Ev-source-owner-race-revision-two",
        message_ref: "1787830000.005553",
        revision: 2
      )

    context = context!(entry)
    other_candidate = candidate!(context, other.id)

    assert {:ok, _first_revision} =
             Episodes.apply(%Command.AdmitInput{
               actor_ref: "slack:app:A-source-owner-race",
               destination: %{
                 conversation_ref: owner.destination_conversation_ref,
                 thread_ref: owner.destination_thread_ref,
                 transport: owner.destination_transport
               },
               episode_id: owner.id,
               episode_key: owner.key,
               linked_episode_id: owner.linked_episode_id,
               native_input_id: entry.native_input_id,
               occurred_at: DateTime.add(@now, -1, :second),
               payload: %{"text" => "The first revision established the source-item owner."},
               revision: 1,
               turn_ref: "turn-source-owner-race"
             })

    wrong_owner = decision!(:continue_episode, other_candidate.ref, :same_work)

    assert {:error, {:admission_rejected, :context_stale, _, _}} =
             Admission.commit(context, wrong_owner, "decision-source-owner-race")

    assert {:ok, pending} = Inbox.fetch(Inbox.ref(entry))
    assert pending.status == :pending
    assert unchanged_other = Ryker.Inspectors.episode(other.key)
    refute Map.has_key?(unchanged_other.input_revisions, entry.native_input_id)
  end

  test "a stale source revision cannot apply a reaction chosen before the newer edit" do
    active = create_episode!(thread_ref: "1787830000.000001")
    entry = record_input!(event_ref: "Ev-stale-reaction")
    context = context!(entry)

    assert {:ok, _newer} =
             Episodes.apply(%Command.AdmitInput{
               actor_ref: "slack:app:A-newer-reaction",
               destination: %{
                 conversation_ref: active.destination_conversation_ref,
                 thread_ref: active.destination_thread_ref,
                 transport: active.destination_transport
               },
               episode_id: active.id,
               episode_key: active.key,
               linked_episode_id: active.linked_episode_id,
               native_input_id: entry.native_input_id,
               occurred_at: DateTime.add(@now, 1, :second),
               payload: %{"text" => "The source item was edited before the reaction committed."},
               revision: 2,
               turn_ref: "turn-newer-reaction"
             })

    react = decision!(:react, nil, :unrelated)

    assert {:ok, result} =
             Admission.commit(context, react, "decision-stale-reaction")

    assert result.status == :superseded
    assert result.entry.status == :superseded
    assert result.entry.decision_action == :react
    assert result.episode.id == active.id
    assert result.transitions == []
  end

  test "a historical source owner outranks bounded thread history for a stale revision" do
    thread_ref = "1787830000.008888"

    entry =
      record_input!(
        event_ref: "Ev-stale-omitted-owner",
        message_ref: thread_ref,
        thread_ref: thread_ref
      )

    owner =
      create_episode!(
        thread_ref: thread_ref,
        native_input_id: entry.native_input_id,
        revision: 2,
        complete: true,
        updated_at: DateTime.add(@now, -3_600, :second)
      )

    for index <- 1..20 do
      create_episode!(
        thread_ref: thread_ref,
        message_ref: "1787830001.#{String.pad_leading(Integer.to_string(index), 6, "0")}",
        source_thread_ref: thread_ref,
        complete: true,
        updated_at: DateTime.add(@now, -index, :second)
      )
    end

    context = context!(entry)
    assert Enum.any?(context.candidates, &(&1.episode.id == owner.id))
    selected = Enum.find(context.candidates, &(&1.episode.id != owner.id))
    continue = decision!(:continue_episode, selected.ref, :same_work)

    assert {:ok, result} =
             Admission.commit(context, continue, "decision-stale-omitted-owner")

    assert result.status == :superseded
    assert result.entry.status == :superseded
    assert result.episode.id == owner.id
    assert result.transitions == []

    assert unchanged_selected = Ryker.Inspectors.episode(selected.episode.key)
    refute Map.has_key?(unchanged_selected.input_revisions, entry.native_input_id)
  end

  test "a newer revision stays with its existing source-item owner" do
    entry =
      record_input!(
        actor: %{kind: :app, ref: "A123"},
        event_ref: "Ev-owned-revision-two",
        message_ref: "1787830000.007777",
        revision: 2
      )

    owner =
      create_episode!(
        thread_ref: "1787820000.000001",
        native_input_id: entry.native_input_id,
        revision: 1,
        complete: true,
        updated_at: DateTime.add(@now, -40, :day)
      )

    other =
      create_episode!(thread_ref: "1787830000.000002", actor: %{kind: :app, ref: "A123"})

    context = context!(entry)
    owner_candidate = candidate!(context, owner.id)
    other_candidate = candidate!(context, other.id)

    assert owner_candidate.allowed_relations == [:same_work, :history_only]

    wrong_owner = decision!(:continue_episode, other_candidate.ref, :same_work)
    owner_ref = owner_candidate.ref

    assert {:error, {:admission_rejected, :source_item_owner, owner_ref: ^owner_ref}} =
             Admission.validate(context, wrong_owner)

    correct_owner = decision!(:continue_episode, owner_candidate.ref, :same_work)

    assert {:ok, result} =
             Admission.commit(context, correct_owner, "decision-owned-revision-two")

    assert result.status == :applied
    assert result.episode.id == owner.id
    assert result.episode.input_revisions[entry.native_input_id] == 2

    assert unchanged_other = Ryker.Inspectors.episode(other.key)
    refute Map.has_key?(unchanged_other.input_revisions, entry.native_input_id)
  end

  test "ignoring a cosmetic revision does not move its source item from the owning episode" do
    message_ref = "1787830000.005555"

    ignored_entry =
      record_input!(
        event_ref: "Ev-owned-revision-ignored",
        message_ref: message_ref,
        revision: 2
      )

    owner =
      create_episode!(
        thread_ref: "1787820000.005555",
        native_input_id: ignored_entry.native_input_id,
        revision: 1
      )

    assert {:ok, ignored} =
             Admission.commit(
               context!(ignored_entry),
               decision!(:ignore, nil, :unrelated),
               "decision-ignore-cosmetic-revision"
             )

    assert ignored.entry.status == :decided
    assert ignored.entry.decision_action == :ignore
    assert unchanged_owner = Ryker.Inspectors.episode(owner.key)
    assert unchanged_owner.input_revisions[ignored_entry.native_input_id] == 1

    routed_entry =
      record_input!(
        event_ref: "Ev-owned-revision-routed",
        message_ref: message_ref,
        revision: 3
      )

    context = context!(routed_entry)
    owner_candidate = candidate!(context, owner.id)

    assert {:ok, routed} =
             Admission.commit(
               context,
               decision!(:continue_episode, owner_candidate.ref, :same_work),
               "decision-route-later-revision"
             )

    assert routed.episode.id == owner.id
    assert routed.episode.input_revisions[routed_entry.native_input_id] == 3
  end

  test "a newer revision starts linked work after its former owner was cancelled" do
    entry =
      record_input!(
        event_ref: "Ev-owned-revision-after-cancel",
        message_ref: "1787830000.006666",
        revision: 2
      )

    owner =
      create_episode!(
        thread_ref: "1787820000.006666",
        native_input_id: entry.native_input_id,
        revision: 1
      )

    assert {:ok, cancelled} =
             Episodes.apply(%Command.CancelEpisode{
               cancel_ref: "cancel-owned-revision",
               episode_key: owner.key,
               expected_owner: %{kind: owner.owner_kind, ref: owner.owner_ref},
               occurred_at: DateTime.add(@now, -1, :second),
               reason: "The operator stopped the earlier work."
             })

    assert cancelled.episode.state == :cancelled
    context = context!(entry)
    owner_candidate = candidate!(context, owner.id)
    assert owner_candidate.allowed_relations == [:history_only]
    start = decision!(:start_episode, owner_candidate.ref, :history_only)

    assert {:ok, result} =
             Admission.commit(context, start, "decision-owned-revision-after-cancel")

    assert result.status == :applied
    assert result.episode.id != owner.id
    assert result.episode.linked_episode_id == owner.id
    assert result.episode.input_revisions[entry.native_input_id] == 2
  end

  test "a selected routing decision survives newer input on the same work" do
    active =
      create_episode!(thread_ref: "1787830000.000001", actor: %{kind: :app, ref: "A123"})

    entry =
      record_input!(
        actor: %{kind: :app, ref: "A123"},
        event_ref: "Ev-frozen-before-newer-input"
      )

    context = context!(entry)
    candidate = candidate!(context, active.id)
    continue = decision!(:continue_episode, candidate.ref, :same_work)

    intervening =
      input!(
        content: %{"text" => "A newer lifecycle update arrived while routing."},
        event_ref: "Ev-intervening-update",
        message_ref: "1787832001.000200",
        occurred_at: DateTime.add(@now, 1, :second),
        thread_ref: active.destination_thread_ref
      )

    assert {:ok, _transition} =
             Episodes.apply(%Command.AdmitInput{
               actor_ref: Input.actor_ref(intervening),
               destination: %{
                 conversation_ref: active.destination_conversation_ref,
                 thread_ref: active.destination_thread_ref,
                 transport: active.destination_transport
               },
               episode_id: active.id,
               episode_key: active.key,
               linked_episode_id: active.linked_episode_id,
               native_input_id: intervening.native_input_id,
               occurred_at: intervening.occurred_at,
               payload: Input.document(intervening),
               revision: intervening.revision,
               turn_ref: "turn-intervening-update"
             })

    assert {:ok, result} =
             Admission.commit(context, continue, "decision-before-newer-input")

    assert result.episode.id == active.id
    assert length(result.episode.queued_input_refs) == 2
  end

  test "a selected routing decision can reopen work completed while admission was running" do
    active = create_episode!(thread_ref: "1787832000.000100")

    entry =
      record_input!(
        event_ref: "Ev-frozen-before-completion",
        message_ref: "1787832001.000100",
        thread_ref: active.destination_thread_ref
      )

    context = context!(entry)
    candidate = candidate!(context, active.id)
    assert candidate.allowed_relations == [:same_work, :history_only]

    assert {:ok, _completed} =
             Episodes.apply(%Command.AcceptResult{
               decision_reason: "The earlier work completed while this input was being routed.",
               delivery: :none,
               delivery_ref: nil,
               episode_key: active.key,
               expected_turn_ref: active.owner_ref,
               next_turn_ref: nil,
               occurred_at: DateTime.add(@now, -1, :second),
               result_ref: "result-completed-during-admission"
             })

    continue = decision!(:continue_episode, candidate.ref, :same_work)

    assert {:ok, result} =
             Admission.commit(context, continue, "decision-before-completion")

    assert result.episode.id == active.id
    assert result.episode.state == :working
  end

  test "a new repository-backed episode freezes the selector the model chose" do
    branch = %{"kind" => "branch", "name" => "feature/payments"}
    entry = repository_input!("select-branch")
    context = context!(entry)

    assert {:ok, %{episode: episode}} =
             Admission.commit(
               context,
               source_decision!(:start_episode, branch),
               "decision:select-branch",
               work_policy: repository_work_policy()
             )

    assert %Session{} = session = Repo.get_by!(Session, episode_id: episode.id)
    assert session.repository_source == branch
    assert session.repository_ref == "ryker"
  end

  test "a repository-backed episode with no chosen source starts from the configured default" do
    entry = repository_input!("select-default")
    context = context!(entry)

    assert {:ok, %{episode: episode}} =
             Admission.commit(
               context,
               source_decision!(:start_episode, nil),
               "decision:select-default",
               work_policy: repository_work_policy()
             )

    assert Repo.get_by!(Session, episode_id: episode.id).repository_source == %{
             "kind" => "default"
           }
  end

  # The environment a conversation selects decides what its work may use and
  # which Emisar account. Admission pins the profile the input was frozen
  # with, placed in the repository the decision chose, so the session records
  # the environment and mounts that repository as its working copy with the
  # environment's other repositories read-only. Before, the session always
  # mounted the environment's first repository writable, whatever the event
  # was about.
  test "a new episode admitted in an environment mounts the repository it chose as its working copy" do
    entry = environment_input!("environment-pin")
    context = context!(entry)
    assert {:ok, profile} = WorkProfile.restore(entry.work_profile)
    assert {:ok, work_policy} = WorkProfile.policy_for(profile, :conversational, "coop")

    assert {:ok, %{episode: episode}} =
             Admission.commit(
               context,
               source_decision!(:start_episode, nil, "coop"),
               "decision:environment-pin",
               work_policy: work_policy
             )

    session = Repo.get_by!(Session, episode_id: episode.id)
    assert session.environment_ref == "platform"
    assert session.repository_ref == "coop"
    assert session.policy == "coop-conversation"

    assert session.repository_context == %{
             "context_ref" => "platform",
             "parallel_goal_limit" => 2,
             "primary_repository" => "coop",
             "read_only_repositories" => ["ryker"]
           }
  end

  # The repositories offered are route authority: a new episode on a route
  # with several must name one of them, and no other route may name any, so
  # the model can neither skip the choice nor point work at a repository the
  # environment does not hold.
  test "a new episode on a shared route names one offered repository, and no other route may" do
    shared = context!(environment_input!("repository-choice"))

    assert Admission.validate(shared, source_decision!(:start_episode, nil)) ==
             {:error, {:admission_rejected, :repository_required, allowed: ["ryker", "coop"]}}

    assert Admission.validate(shared, source_decision!(:start_episode, nil, "elsewhere")) ==
             {:error,
              {:admission_rejected, :repository_not_allowed,
               allowed: ["ryker", "coop"], submitted: "elsewhere"}}

    assert {:ok, _selection} =
             Admission.validate(shared, source_decision!(:start_episode, nil, "coop"))

    single = context!(repository_input!("repository-single"))

    assert Admission.validate(single, source_decision!(:start_episode, nil, "ryker")) ==
             {:error, {:admission_rejected, :repository_not_available}}

    assert {:ok, _selection} = Admission.validate(single, source_decision!(:start_episode, nil))
    assert Repo.aggregate(from(session in Session), :count) == 0
  end

  # The selector is route authority, not model authority: a conversational route
  # that never selected a repository cannot be pointed at one.
  test "a route without a repository refuses any selector before the episode exists" do
    entry = record_input!(event_ref: "Ev-select-unbacked", message_ref: "1787832000.009100")
    context = context!(entry)
    branch = %{"kind" => "branch", "name" => "feature/payments"}

    assert Admission.validate(context, source_decision!(:start_episode, branch)) ==
             {:error, {:admission_rejected, :repository_source_not_available}}

    assert Repo.aggregate(from(session in Session), :count) == 0
  end

  defp environment_input!(suffix) do
    input =
      input!(
        event_ref: "Ev-#{suffix}",
        message_ref: "1787832000.00#{:erlang.phash2(suffix, 8000) + 1000}"
      )

    repositories = ["ryker", "coop"]

    # Each repository's three class policies share one execution authority.
    work_profile = %{
      environment_ref: "platform",
      parallel_goal_limit: 2,
      policies:
        Map.new(repositories, fn repository ->
          {repository,
           Map.new(~w(conversational standard deep)a, fn work_class ->
             {work_class,
              %{
                authority_digest: String.duplicate("e", 64),
                policy: "#{repository}-#{work_class}",
                policy_digest: String.duplicate("b", 64)
              }}
           end)
           |> put_in([:conversational, :policy], "#{repository}-conversation")}
        end),
      repositories: repositories
    }

    assert {:ok, %{entry: entry}} = Inbox.record(input, work_profile: work_profile)
    entry
  end

  defp repository_input!(suffix) do
    input =
      input!(
        event_ref: "Ev-#{suffix}",
        message_ref: "1787832000.00#{:erlang.phash2(suffix, 8000) + 1000}"
      )

    work_profile = %{
      policy: "work-contributor",
      policy_digest: String.duplicate("b", 64),
      repository_ref: "ryker"
    }

    assert {:ok, %{entry: entry}} = Inbox.record(input, work_profile: work_profile)
    entry
  end

  defp repository_work_policy do
    %{
      digest: String.duplicate("b", 64),
      name: "work-contributor",
      repository_ref: "ryker"
    }
  end

  defp source_decision!(action, repository_source, repository \\ nil) do
    assert {:ok, decision} =
             Decision.parse(%{
               "action" => Atom.to_string(action),
               "episode_ref" => nil,
               "messages" => nil,
               "reactions" => nil,
               "relation" => "unrelated",
               "reason" => "Recorded model admission decision for this test.",
               "repository" => repository,
               "repository_source" => repository_source,
               "work_class" => "standard"
             })

    decision
  end

  defp context!(entry) do
    assert {:ok, context} = context_result(entry)

    context
  end

  defp context_result(entry, lease_ref \\ nil) do
    Admission.context(Inbox.ref(entry),
      now: @now,
      continuation_window: 30 * 60,
      history_window: 30 * 24 * 60 * 60,
      candidate_limit: 8,
      lease_ref: lease_ref
    )
  end

  defp candidate!(context, episode_id) do
    Enum.find(context.candidates, &(&1.episode.id == episode_id)) ||
      flunk("episode #{episode_id} was not offered as a candidate")
  end

  defp decision!(action, episode_ref, relation, selected_work_class \\ :default) do
    reactions = if action == :react, do: ["eyes"], else: nil

    selected_work_class =
      if selected_work_class == :default, do: work_class(action), else: selected_work_class

    assert {:ok, decision} =
             Decision.parse(%{
               "action" => Atom.to_string(action),
               "episode_ref" => episode_ref,
               "messages" => nil,
               "reactions" => reactions,
               "relation" => Atom.to_string(relation),
               "repository" => nil,
               "repository_source" => nil,
               "reason" => "Recorded model admission decision for this test.",
               "work_class" => selected_work_class
             })

    decision
  end

  defp work_class(action) when action in [:react, :ignore], do: nil
  defp work_class(:reply), do: "conversational"
  defp work_class(_action), do: "standard"

  defp record_input!(overrides) do
    attributes =
      Keyword.merge(
        [
          actor: %{kind: :user, ref: "U123"},
          channel_ref: "C456",
          content: %{"text" => "Current Slack input"},
          event_kind: :message,
          event_ref: "Ev-#{Ecto.UUID.generate()}",
          message_ref: "1787832000.000100",
          occurred_at: @now,
          revision: 1,
          thread_ref: nil,
          workspace_ref: "TADMISSIONCOMMIT"
        ],
        overrides
      )

    assert {:ok, input} = SlackInput.new(attributes)
    assert {:ok, %{entry: entry}} = Inbox.record(input)
    entry
  end

  defp create_episode!(options) do
    episode_id = Ecto.UUID.generate()
    episode_key = "existing:#{episode_id}"
    thread_ref = Keyword.fetch!(options, :thread_ref)

    source_input =
      input!(
        actor: Keyword.get(options, :actor, %{kind: :app, ref: "A-old"}),
        content: Keyword.get(options, :content, %{"text" => "Earlier Slack work"}),
        event_ref: "Ev-#{Ecto.UUID.generate()}",
        message_ref: Keyword.get(options, :message_ref, thread_ref),
        thread_ref: Keyword.get(options, :source_thread_ref)
      )

    admit = %Command.AdmitInput{
      actor_ref: Input.actor_ref(source_input),
      destination: source_input.destination,
      episode_id: episode_id,
      episode_key: episode_key,
      linked_episode_id: nil,
      native_input_id: Keyword.get(options, :native_input_id, source_input.native_input_id),
      occurred_at: DateTime.add(@now, -60, :second),
      payload: Input.document(source_input),
      revision: Keyword.get(options, :revision, 1),
      turn_ref: "turn-existing-#{episode_id}"
    }

    assert {:ok, _transition} = Episodes.apply(admit)

    case Keyword.get(options, :wait) do
      nil ->
        :ok

      kind ->
        assert {:ok, _transition} =
                 Episodes.apply(%Command.StartWait{
                   deadline_at: if(kind == :event, do: DateTime.add(@now, 3_600), else: nil),
                   episode_key: episode_key,
                   expected_turn_ref: admit.turn_ref,
                   kind: kind,
                   occurred_at: DateTime.add(@now, -30, :second),
                   wait_ref: "wait-#{episode_id}"
                 })
    end

    if Keyword.get(options, :complete, false) do
      assert {:ok, _transition} =
               Episodes.apply(%Command.AcceptResult{
                 decision_reason: "No visible reply was needed.",
                 delivery: :none,
                 delivery_ref: nil,
                 episode_key: episode_key,
                 expected_turn_ref: admit.turn_ref,
                 next_turn_ref: nil,
                 occurred_at: DateTime.add(@now, -30, :second),
                 result_ref: "result-#{episode_id}"
               })
    end

    case Keyword.fetch(options, :updated_at) do
      {:ok, updated_at} ->
        Repo.update_all(
          from(episode in Ryker.Episodes.Episode, where: episode.id == ^episode_id),
          set: [updated_at: updated_at]
        )

      :error ->
        :ok
    end

    assert episode = Ryker.Inspectors.episode(episode_key)
    episode
  end

  defp input!(overrides) do
    attributes =
      Keyword.merge(
        [
          actor: %{kind: :app, ref: "A123"},
          channel_ref: "C456",
          content: %{"text" => "A generic Slack message"},
          event_kind: :message,
          event_ref: "Ev123",
          message_ref: "1787832000.000100",
          occurred_at: @now,
          revision: 1,
          thread_ref: nil,
          workspace_ref: "TADMISSIONCOMMIT"
        ],
        overrides
      )

    assert {:ok, input} = SlackInput.new(attributes)
    input
  end
end
