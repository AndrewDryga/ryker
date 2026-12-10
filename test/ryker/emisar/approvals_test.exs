defmodule Ryker.Emisar.ApprovalsTest do
  use Ryker.DataCase, async: false
  alias Ryker.ControlPlane.{FailureExplanation, FailureProjection, Pages, Projection}
  alias Ryker.{Credentials, IntegrationSetup}
  alias Ryker.Delivery.ChatCard
  alias Ryker.Emisar.{Approval, ApprovalDispatcher, Approvals, Connections, RunState}
  alias Ryker.Episodes
  alias Ryker.Episodes.Command
  alias Ryker.Episodes.Episode
  alias Ryker.Fixtures.Episodes, as: EpisodeFixtures
  alias Ryker.Fixtures.WorkSessions
  alias Ryker.Inspectors
  alias Ryker.Operator.Emisar, as: EmisarOperator
  alias Ryker.Records
  alias Ryker.Records.Record
  alias Ryker.Settings
  alias Ryker.Slack
  alias Ryker.Waits.{EventSubscription, EventSubscriptions, EventWaits}
  alias Ryker.Work.Custody

  @actor "control-plane:local"
  @policy_digest String.duplicate("a", 64)
  @connection_ref "production"
  @environment_ref "production"
  @completion_fixture Path.expand("fixtures/approval_finished_before_result.json", __DIR__)

  setup do
    configure_emisar!()
    :ok
  end

  defmodule UnusedAPI do
    @behaviour Ryker.Emisar.API

    @impl true
    def wait_for_run(_client, _run_id, _wait_seconds), do: {:error, :not_expected}

    @impl true
    def cancel_run(_client, _run_id, _reason), do: {:error, :not_expected}
  end

  defmodule UnusedPresenter do
    def publish(_approval, _state, _presentation), do: {:error, :not_expected}
    def permanent?(_reason), do: false
  end

  defmodule ObservedAPI do
    @behaviour Ryker.Emisar.API

    @impl true
    def wait_for_run({test_pid, state}, run_id, _wait_seconds) do
      send(test_pid, {:wait_for_run, run_id})
      {:ok, state}
    end

    @impl true
    def cancel_run({test_pid, state}, run_id, reason) do
      send(test_pid, {:cancel_run, run_id, reason})
      {:ok, state}
    end
  end

  # Emisar as it answers a replacement key (`Ryker.TestSupport.EmisarMCP`).
  defmodule SameAccountRequester do
    alias Ryker.TestSupport.EmisarMCP

    def request(client, :post, "/mcp", body, _headers) do
      {:ok, token} = client.token_provider.()
      EmisarMCP.answer(body, token)
    end
  end

  defmodule ObservedResultRequester do
    def request(_client, :post, "/mcp", %{"method" => "tools/call", "id" => id}, _headers) do
      run = Ryker.Config.get_env(:observed_approval_run)
      result = %{"ok" => true, "run" => run}

      {:ok,
       %{
         status: 200,
         body: %{
           "id" => id,
           "jsonrpc" => "2.0",
           "result" => %{
             "isError" => false,
             "structuredContent" => result,
             "content" => [%{"type" => "text", "text" => Jason.encode!(result)}]
           }
         }
       }}
    end

    def request(client, method, path, body, headers),
      do: Ryker.TestSupport.EmisarMCP.request(client, method, path, body, headers)
  end

  for timing <- [:before_monitor, :after_monitor] do
    @timing timing
    test "an already read approval result does not create another turn #{@timing}" do
      # 2026-11-09: this diagnostic result was already read and reported, but
      # its queued notification ran the model again for 51 seconds and $0.56.
      %{claim: claim, record: record, run: run, state: state} = diagnostic_claim!()
      if @timing == :after_monitor, do: settle!("observed-diagnostic", record, state)

      monitor_claim =
        if @timing == :before_monitor do
          assert {:ok, monitor_claim} =
                   Approvals.claim_next(@connection_ref, "in-flight-monitor", 60)

          monitor_claim
        end

      read_diagnostic!(claim, run)
      digest = stage_diagnostic_answer!(claim)
      assert {:ok, accepted} = accept_diagnostic_answer(claim, digest)
      assert accepted.episode.queued_input_refs == []
      assert accepted.episode.owner_kind == :delivery
      assert Approvals.claim_next(@connection_ref, "late-monitor", 60) == {:ok, nil}
      approval = Inspectors.emisar_approval(@connection_ref, record.payload["request_id"])
      assert approval.remote_status == "success"
      assert approval.review == run["review"]
      assert approval.status == if(@timing == :before_monitor, do: :closed, else: :resumed)

      if monitor_claim do
        assert Approvals.observe(
                 @connection_ref,
                 record.payload["request_id"],
                 monitor_claim.lease_ref,
                 state,
                 5
               ) ==
                 {:error, :emisar_approval_lease_lost}

        assert Inspectors.episode(claim.episode.key).queued_input_refs == []
      end

      [receipt] = Ryker.StateTools.CallLog.list_for_episode(claim.episode.id)
      refute Map.has_key?(receipt.emisar_run, "stdout")
      assert receipt.emisar_run["review"] == run["review"]
    end
  end

  for {label, changed} <- [
        {"unfinished", %{"status" => "running"}},
        {"paged", %{"next" => "opaque-next-page"}},
        {"truncated", %{"truncated_stdout" => true}},
        {"another operation", %{"operation_id" => "op-another"}},
        {"another pack", %{"pack_ref" => "airflow@other/sha256:other"}},
        {"another runner", %{"runner_ref" => "another-runner"}},
        {"untrusted URL", %{"run_url" => "https://another.example/runs/observed"}},
        {"unreadable review", %{"review" => %{}}}
      ] do
    @label label
    @changed changed
    test "a #{@label} diagnostic receipt keeps its terminal notification queued" do
      %{claim: claim, record: record, run: run, state: state} = diagnostic_claim!()
      episode = settle!("observed-diagnostic", record, state)
      read_diagnostic!(claim, Map.merge(run, @changed))
      digest = stage_diagnostic_answer!(claim)
      assert {:ok, accepted} = accept_diagnostic_answer(claim, digest)
      assert accepted.episode.queued_input_refs == episode.queued_input_refs
      assert length(accepted.episode.queued_input_refs) == 1
    end
  end

  test "a result read after the frozen answer cannot acknowledge its notification" do
    %{claim: claim, record: record, run: run, state: state} = diagnostic_claim!()
    episode = settle!("observed-diagnostic", record, state)
    digest = stage_diagnostic_answer!(claim)
    read_diagnostic!(claim, run)
    assert {:ok, accepted} = accept_diagnostic_answer(claim, digest)
    assert accepted.episode.queued_input_refs == episode.queued_input_refs
  end

  test "a rejected answer leaves the observed approval available to its monitor" do
    %{claim: claim, record: record, run: run} = diagnostic_claim!()
    read_diagnostic!(claim, run)
    digest = stage_diagnostic_answer!(claim)

    assert accept_diagnostic_answer(claim, String.duplicate("f", 64)) ==
             {:error, {:work_candidate_conflict, digest}}

    approval = Inspectors.emisar_approval(@connection_ref, record.payload["request_id"])
    assert approval.status == :monitoring

    assert {:ok, %{approval: %{id: id}}} =
             Approvals.claim_next(@connection_ref, "monitor-after-refusal", 60)

    assert id == approval.id
  end

  test "acknowledging a diagnostic leaves its unanswered human question waiting after delivery" do
    %{claim: claim, record: record, run: run, state: state} = diagnostic_claim!()
    settle!("observed-diagnostic", record, state)

    assert {:ok, question} =
             Records.create(Records.token(claim.turn), "scheduler-history", "input_request", %{
               "choices" => [],
               "question" => "Can you grant access to the retained scheduler logs?"
             })

    read_diagnostic!(claim, run)

    continuation = %{
      "kind" => "wait",
      "wait_kind" => "input",
      "wait_ref" => question.ref,
      "deadline_at" => nil
    }

    digest = stage_diagnostic_answer!(claim, continuation)
    assert {:ok, accepted} = accept_diagnostic_answer(claim, digest)
    assert {:ok, delivery} = Custody.claim_next("deliver-diagnostic", 60, :delivery)
    assert delivery.turn.id == accepted.turn.id
    episode = delivery.episode

    assert {:ok, receipt} =
             Ryker.Work.DeliveryReceipt.new(
               accepted.turn.delivery_ref,
               episode.destination_transport,
               episode.destination_conversation_ref,
               episode.destination_thread_ref,
               "1787832000.000300"
             )

    assert {:ok, delivered} =
             Custody.confirm_delivery(
               episode.id,
               episode.key,
               delivery.turn.turn_ref,
               delivery.lease_ref,
               receipt
             )

    assert {delivered.episode.state, delivered.episode.owner_ref} ==
             {:waiting_for_input, question.ref}

    assert delivered.episode.queued_input_refs == []
    assert Repo.get!(Record, question.id).status == :open
  end

  # The Timeline and Failures redraw when an approval watch is registered or
  # observed. Until 2026-10-08 no test held a watch to announcing itself.
  test "an approval watch registered and observed reaches the pages that show it" do
    :ok = Approvals.subscribe_approvals()
    approval_wait!("announce")
    %Approval{id: approval_id} = Inspectors.emisar_approval(@connection_ref, "apr-announce")
    assert_receive {:emisar_approval_updated, ^approval_id}

    assert {:ok, %{lease_ref: lease_ref}} =
             Approvals.claim_next(@connection_ref, "approval-worker", 60)

    assert {:ok, %{status: :monitoring}} =
             Approvals.observe(
               @connection_ref,
               "apr-announce",
               lease_ref,
               run_state("announce", "running"),
               5
             )

    assert_receive {:emisar_approval_updated, ^approval_id}
  end

  defmodule ReviewPublisher do
    @behaviour Ryker.Delivery.MessagePublisher

    def transport, do: "slack"
    def publish_reaction(_request, _test_pid), do: {:error, :not_expected}

    @impl true
    def publish_message(request, test_pid) do
      {:ok, rendered} = Ryker.Slack.Renderer.render(request.document)
      send(test_pid, {:approval_message, request, rendered})

      Ryker.Work.DeliveryReceipt.new(
        request.ref,
        request.transport,
        request.conversation_ref,
        request.thread_ref,
        "1787832000.000102"
      )
    end

    @impl true
    def update_message(request, message_ref, document, test_pid) do
      send(test_pid, {:approval_update, request.ref, message_ref, document})
      :ok
    end
  end

  # An independently posted review must stay refreshable after its Work answer moves.
  test "a moved Work answer keeps the approval review in its original thread" do
    %{claim: claim, record: record} = registered!("moved-answer")
    message = Repo.get_by!(Ryker.Emisar.ApprovalMessage, turn_id: claim.turn.id)

    claim.turn
    |> Ecto.Changeset.change(
      delivery_target: %{
        "transport" => "slack",
        "conversation_ref" => message.conversation_ref,
        "thread_ref" => nil
      }
    )
    |> Repo.update!()

    assert Repo.transaction(fn ->
             Ryker.Emisar.ApprovalMessages.ensure_in_transaction(record)
           end) == {:ok, :ok}

    assert Repo.reload!(message).thread_ref == claim.episode.destination_thread_ref
  end

  for turn_status <- [:pending, :blocked, :delivery_pending] do
    @turn_status turn_status
    test "a separate review message appears while the asking turn is #{@turn_status}" do
      # A completed production worker could not save its result, so the three
      # approvals it registered never appeared in Slack. Delivery of a review
      # must have its own custody and must never take the task's current owner.
      suffix = "standalone-#{@turn_status}"
      fixture = @completion_fixture |> File.read!() |> Jason.decode!()
      identity = Map.take(fixture["run"], ~w(action_id pack_ref runner_ref))
      %{claim: claim, record: record} = registered!(suffix, identity)
      assert Ryker.Knowledge.KnowledgeSnapshot.expose(claim, []) == :ok
      if @turn_status != :pending, do: turn_status!(claim.turn, @turn_status)
      episode = Inspectors.episode(claim.episode.key)
      before_owner = {episode.owner_kind, episode.owner_ref}

      assert {:ok, adapters} =
               Ryker.Delivery.Adapters.new(%{
                 "slack" => %{
                   message_publisher: ReviewPublisher,
                   reaction_publisher: ReviewPublisher,
                   binding: self()
                 }
               })

      state = %{
        run_state(suffix, "pending_approval")
        | action_id: record.payload["action_id"],
          pack_ref: record.payload["pack_ref"],
          runner_ref: record.payload["runner_ref"]
      }

      start_supervised!(
        {Ryker.Emisar.ApprovalRuntime,
         api: ObservedAPI,
         client: {self(), state},
         connection_ref: @connection_ref,
         concurrency: 1,
         lease_seconds: 60,
         poll_interval_ms: 10,
         poll_seconds: 3,
         wait_seconds: 0,
         presentation: adapters,
         presentation_timeout_ms: 0,
         worker_ref: "review-runtime-#{suffix}"}
      )

      assert_receive {:approval_message, request, rendered}, 2_000
      assert request.thread_ref == claim.episode.destination_thread_ref
      assert request.conversation_ref == claim.episode.destination_conversation_ref
      assert Jason.encode!(rendered["blocks"]) =~ record.payload["approval_url"]
      assert rendered["text"] =~ "Emisar run"
      current = Inspectors.episode(claim.episode.key)
      assert {current.owner_kind, current.owner_ref} == before_owner
      refute_receive {:approval_message, _request, _rendered}, 100
    end
  end

  for turn_status <- [:pending, :blocked, :delivery_pending] do
    @turn_status turn_status
    test "an exact terminal run queues once without replacing a #{@turn_status} owner" do
      # The three production approvals finished while their completed answer
      # was held. They must be observed without taking that finished turn over.
      suffix = "early-terminal-#{@turn_status}"
      %{claim: claim, record: record} = registered!(suffix)
      if @turn_status != :pending, do: turn_status!(claim.turn, @turn_status)
      before = Inspectors.episode(claim.episode.key)
      resumed = settle!(suffix, record)
      assert {resumed.owner_kind, resumed.owner_ref} == {before.owner_kind, before.owner_ref}
      assert length(resumed.queued_input_refs) == 1

      assert Inspectors.emisar_approval(@connection_ref, record.payload["request_id"]).status ==
               :resumed

      assert Approvals.claim_next(@connection_ref, "already-observed", 60) == {:ok, nil}
    end
  end

  test "registers the immutable approval atomically and claims it only after delivery starts the wait" do
    %{claim: claim, record: record} = approval_wait!("claim")
    record_id = record.id

    assert %Approval{
             action_id: "nomad.alloc_restart",
             record_id: ^record_id,
             remote_status: "pending_approval",
             request_id: "apr-claim",
             status: :monitoring
           } = Inspectors.emisar_approval(@connection_ref, "apr-claim")

    assert {:ok, %{approval: approval, lease_ref: lease_ref}} =
             Approvals.claim_next(@connection_ref, "approval-worker", 60)

    assert approval.episode_id == claim.episode.id
    assert approval.lease_owner == "approval-worker"

    assert {:ok, %{approval: observed, status: :monitoring}} =
             Approvals.observe(
               @connection_ref,
               "apr-claim",
               lease_ref,
               run_state("claim", "running"),
               5
             )

    assert observed.remote_status == "running"
    assert observed.failure_count == 0
    assert observed.lease_ref == nil
    assert %DateTime{} = observed.next_attempt_at
  end

  # Andrew, 2026-10-11: "I approved but card state did not change". The Chat card for an
  # approval was drawn from the request alone, so after the run was approved, had run and Ryker
  # had reported what it found, the card still said the action was paused and still offered the
  # approval.
  test "a Chat approval card follows its approval from waiting to the run's result" do
    %{record: record} = approval_wait!("chat-card")

    assert {:ok, waiting} = ChatCard.project(Repo.get!(Record, record.id))
    assert waiting.summary == "Waiting for approval in Emisar."
    assert waiting.url == "https://emisar.example/app/acme/approvals/apr-chat-card"
    assert waiting.outcome == nil

    assert {:ok, %{lease_ref: lease_ref}} =
             Approvals.claim_next(@connection_ref, "approval-worker", 60)

    assert {:ok, %{status: :resumed}} =
             Approvals.observe(
               @connection_ref,
               "apr-chat-card",
               lease_ref,
               run_state("chat-card", "success"),
               5
             )

    assert {:ok, ran} = ChatCard.project(Repo.get!(Record, record.id))
    assert ran.summary == nil
    assert ran.url == nil

    assert %{
             word: "Succeeded",
             link: "Open run",
             href: "https://emisar.example/app/acme/runs/run-chat-card"
           } = ran.outcome

    # Andrew, 2026-10-12: a link to another site opens in a new window; this
    # one replaced the console with Emisar's page.
    html = Ryker.ControlPlane.HTML.lab_message_extras(%{cards: [ran]}) |> IO.iodata_to_binary()

    assert html =~
             ~s(<a class="lab-card-outcome-link" href="https://emisar.example/app/acme/runs/run-chat-card" target="_blank" rel="noopener noreferrer">Open run</a>)

    assert ChatCard.display_status(ran) == nil
  end

  # H3, overnight QA of 2026-10-09: a later reply in the same episode cites the approvals it still
  # waits on, so their review cards were drawn again on it. Only the asking turn's own message is
  # repainted when an approval settles, so those copies said "Waiting" for good, still waiting
  # after the approvals were cancelled. An approval is drawn on its asking turn's reply alone.
  test "separately owned review cards are absent from every Work reply" do
    %{claim: claim, record: record} = registered!("reply-card")

    assert Slack.ReplyRecords.fetch(claim.episode.id, [record.ref], claim.turn.id) == {:ok, []}

    assert Slack.ReplyRecords.fetch(claim.episode.id, [record.ref], Ecto.UUID.generate()) ==
             {:ok, []}
  end

  test "a terminal exact run resumes the same episode once without repeating the action" do
    %{claim: claim, record: record} = approval_wait!("terminal")

    # A person's reply never ends a wait only Emisar's decision may end.
    assert Records.user_resumable_wait?(record.ref, person_reply()) == false

    assert {:ok, %{lease_ref: lease_ref}} =
             Approvals.claim_next(@connection_ref, "approval-worker", 60)

    assert {:ok,
            %{
              approval: %Approval{status: :resumed, remote_status: "success"},
              episode: resumed,
              record: %Record{status: :answered},
              status: :resumed
            }} =
             Approvals.observe(
               @connection_ref,
               "apr-terminal",
               lease_ref,
               run_state("terminal", "success"),
               5
             )

    assert resumed.id == claim.episode.id
    assert resumed.state == :working
    assert resumed.owner_kind == :turn
    assert resumed.owner_ref =~ "turn:emisar-approval:"

    assert Approvals.claim_next(@connection_ref, "second-worker", 60) == {:ok, nil}

    events = Inspectors.episode_events(claim.episode.key)

    assert Enum.map(events, & &1.kind) == [
             :input_admitted,
             :event_wait_started,
             :input_admitted,
             :wait_resumed
           ]

    terminal = Enum.find(events, &(&1.kind == :input_admitted and &1.sequence == 3))
    content = get_in(terminal.payload, ["payload", "content"])

    assert content["approval_request_id"] == "apr-terminal"
    assert content["required_next_operation"] == "wait_for_run"
    assert content["run_id"] == "run-terminal"
    assert content["status"] == "success"
    assert content["verification"] =~ "Never call run_action"
  end

  # 2026-10-08: tasks ran two Emisar actions that each needed approval. The
  # watcher only looked at the approval its task waited on, so the other was
  # never polled, and settling it could not have resumed the task, which
  # waited on its sibling. Every pending approval of a waiting task is
  # watched now, and the first to settle resumes the task.
  test "an approval that settles while its task waits on another approval resumes the task" do
    %{claim: claim, record: first} = registered!("sibling-first")

    assert {:ok, second} =
             Records.create(
               Records.token(claim.turn),
               "op-sibling-second",
               "emisar_approval",
               approval_payload("sibling-second")
             )

    assert {:ok, %{episode: %{owner_ref: owner_ref}}} = wait_on!(claim, first)
    assert owner_ref == first.ref

    leases =
      Map.new(["approval-worker-one", "approval-worker-two"], fn worker ->
        assert {:ok, %{approval: approval, lease_ref: lease_ref}} =
                 Approvals.claim_next(@connection_ref, worker, 60)

        {approval.request_id, lease_ref}
      end)

    assert Map.keys(leases) == ["apr-sibling-first", "apr-sibling-second"]

    assert {:ok,
            %{
              episode: resumed,
              record: %Record{status: :answered, ref: answered_ref},
              status: :resumed
            }} =
             Approvals.observe(
               @connection_ref,
               "apr-sibling-second",
               leases["apr-sibling-second"],
               run_state("sibling-second", "success"),
               5
             )

    assert answered_ref == second.ref
    assert resumed.state == :working

    # The sibling stays pending, for the task to wait on again.
    assert Repo.get!(Record, first.id).status == :open
  end

  # A task may ask a question while an approval it asked for is pending, and
  # the question owns the wait (`Ryker.Work.Validator`). Nothing watched the
  # approval while the question was open, so one that expired in the meantime
  # left the task holding a wait it could never take again. The outcome now
  # waits in the task's queue and reaches it with the answer.
  test "an approval that settles while its task waits on a question reaches the task with the answer" do
    %{claim: claim, record: approval} = registered!("beside-question")

    assert {:ok, question} =
             Records.create(Records.token(claim.turn), "question-beside", "input_request", %{
               "choices" => ["eu-west-1", "us-east-1"],
               "question" => "Which region should I scale while the restart waits?"
             })

    assert {:ok, %{episode: %{state: :waiting_for_input}}} =
             Episodes.apply(%Command.StartWait{
               deadline_at: nil,
               episode_key: claim.episode.key,
               expected_turn_ref: claim.turn.turn_ref,
               kind: :input,
               occurred_at: ~U[2026-08-29 12:00:01.000000Z],
               wait_ref: question.ref
             })

    assert {:ok, %{approval: %{request_id: "apr-beside-question"}, lease_ref: lease_ref}} =
             Approvals.claim_next(@connection_ref, "approval-worker", 60)

    assert {:ok, %{episode: waiting, record: %Record{status: :answered, ref: answered_ref}}} =
             Approvals.observe(
               @connection_ref,
               "apr-beside-question",
               lease_ref,
               run_state("beside-question", "cancelled"),
               5
             )

    assert answered_ref == approval.ref
    assert {waiting.state, waiting.owner_ref} == {:waiting_for_input, question.ref}
    assert [outcome_ref] = waiting.queued_input_refs

    answer =
      EpisodeFixtures.admit_input(%{
        episode_id: claim.episode.id,
        episode_key: claim.episode.key,
        native_input_id: "slack:event:Ev-region",
        occurred_at: ~U[2026-08-29 12:10:00.000000Z],
        payload: %{"text" => "eu-west-1"},
        turn_ref: "turn:answer-beside-question"
      })

    resume = %Command.ResumeWait{
      episode_key: claim.episode.key,
      expected_wait: %{kind: :input, ref: question.ref},
      occurred_at: ~U[2026-08-29 12:10:00.000000Z],
      resolution_ref: Command.dedupe_key(answer),
      turn_ref: "turn:answer-beside-question"
    }

    assert {:ok, {:ok, [_admitted, %{episode: resumed}]}} =
             Repo.transaction(fn -> Episodes.apply_batch_in_transaction([answer, resume]) end)

    assert resumed.state == :working

    assert Enum.sort(resumed.active_input_refs) ==
             Enum.sort([Command.dedupe_key(answer), outcome_ref])
  end

  # Approvals beside another wait are watched (above), but the Failures list
  # and its "Watch the approval again" button still asked whether each was
  # the one the task's wait named. One whose account stopped being watched
  # was not listed, and one Emisar refused could not be watched again.
  test "an approval beside another wait is listed when it stalls" do
    %{rider: rider} = beside_another_approval!("stalled-rider")

    assert {:ok, _snapshot} =
             IntegrationSetup.disable_emisar_monitoring(@connection_ref, "control-plane:local")

    assert %{stall: :monitoring_off} = failure("production/#{rider}")
  end

  test "an approval beside another wait can be watched again once Emisar refused it" do
    %{rider: rider} = beside_another_approval!("blocked-rider")

    lease_ref =
      Enum.find_value(1..2, fn attempt ->
        assert {:ok, %{approval: approval, lease_ref: lease_ref}} =
                 Approvals.claim_next(@connection_ref, "approval-worker-#{attempt}", 60)

        if approval.request_id == rider, do: lease_ref
      end)

    assert {:ok, %Approval{status: :blocked}} =
             Approvals.block(@connection_ref, rider, lease_ref, {:emisar_http_error, 403, "no"})

    assert %{action: :rearm} = failure("production/#{rider}")
    assert {:ok, %{status: :monitoring}} = EmisarOperator.rearm("production/#{rider}")
  end

  # The same tasks watched a Terraform run beside their approvals. A watch
  # keeps the episode's one subscription while a question owns the wait; an
  # approval owning it left the watch unsubscribed. Once subscribed, the sweep
  # took it for a wait its task had left and dismissed it: episode 01a11a2f's
  # watch went two minutes after its retry, 2026-10-08.
  test "a source watch beside a pending approval keeps its subscription and stays open" do
    %{claim: claim, record: approval} = registered!("beside-watch")
    watch = watch!(claim, "beside-watch")

    assert {:ok, %{episode: waiting}} = wait_on!(claim, approval)
    assert %EventSubscription{record_id: record_id, status: :active} = ensure!(waiting)
    assert record_id == watch.id

    assert {:ok, _count} = EventSubscriptions.reconcile()
    assert Repo.get!(Record, watch.id).status == :open
    assert Repo.get_by!(EventSubscription, record_id: watch.id).status == :active
  end

  # Episodes 8e0de29c and 01a11a2f, 2026-10-08: each turn that asked for two
  # approvals blocked before its reply went out, and a retry settled and waited
  # on them. The card is the reply of the turn that asked, which never came,
  # and that was refused as permanent: all four watches blocked at their first
  # look, so neither a decision in Emisar nor the approvals' expiry would have
  # resumed either task. A silent result leaves no card either.
  for status <- [:superseded, :blocked, :settled] do
    test "an approval whose asking turn left no message (#{status}) is still watched" do
      suffix = "no-card-#{unquote(status)}"
      %{claim: claim, record: approval} = registered!(suffix)
      turn_status!(claim.turn, unquote(status))
      assert {:ok, _waiting} = wait_on!(claim, approval)

      assert ApprovalDispatcher.run_once(observer(suffix, "running")) ==
               {:ok, {:monitoring, "apr-#{suffix}", "running"}}
    end
  end

  test "an approval whose asking turn is still delivering is looked at again" do
    %{claim: claim, record: approval} = registered!("card-pending")
    turn_status!(claim.turn, :delivery_pending)
    assert {:ok, _waiting} = wait_on!(claim, approval)

    assert ApprovalDispatcher.run_once(observer("card-pending", "running")) ==
             {:ok, {:monitoring, "apr-card-pending", "running"}}
  end

  # Episode 8e0de29c, 2026-10-08: a timer can own a task's wait beside its
  # approvals (`Ryker.Work.Validator`). An approval that settles resumes the
  # task through the timer, and the sweep then dismissed the timer, so the
  # task's next turn never saw it. It stays open, and a timer whose time came
  # meanwhile fires as soon as the task waits on it again.
  test "a timer an approval's outcome woke stays open and fires when its task waits on it again" do
    %{claim: claim, record: approval} = registered!("beside-timer")
    timer = timer!(claim, "beside-timer")

    assert {:ok, %{episode: waiting}} = wait_on!(claim, timer)
    assert %EventSubscription{status: :active} = ensure!(waiting)
    resumed = settle!("beside-timer", approval)

    assert {:ok, _count} = EventSubscriptions.reconcile()
    assert Repo.get!(Record, timer.id).status == :open

    assert %EventSubscription{status: :cancelled, last_observation: %{"kind" => "released"}} =
             Repo.get_by!(EventSubscription, record_id: timer.id)

    assert {:ok, %{episode: waiting}} = wait_again!(resumed, timer)
    assert %EventSubscription{status: :active, record_id: timer_id} = ensure!(waiting)
    assert timer_id == timer.id

    assert {:ok, %{record: %Record{status: :answered, ref: fired}}} = EventWaits.resume_due()
    assert fired == timer.ref
  end

  # A timer owning the wait needs the episode's one subscription, and a watch
  # beside it may hold it. Taking it failed on the index that keeps one per
  # episode; the watch gives it up, stays open, and takes it back once an
  # approval owns the wait again.
  test "a timer takes the subscription from a watch beside it, and the watch gets it back" do
    %{claim: claim, record: first} = registered!("watch-timer")
    watch = watch!(claim, "watch-timer")
    timer = timer!(claim, "watch-timer")

    assert {:ok, second} =
             Records.create(
               Records.token(claim.turn),
               "op-watch-timer-second",
               "emisar_approval",
               approval_payload("watch-timer-second")
             )

    assert {:ok, %{episode: waiting}} = wait_on!(claim, first)
    assert %EventSubscription{record_id: watch_id} = ensure!(waiting)
    assert watch_id == watch.id
    resumed = settle!("watch-timer", first)

    assert {:ok, %{episode: waiting}} = wait_again!(resumed, timer)
    assert %EventSubscription{record_id: timer_id, status: :active} = ensure!(waiting)
    assert timer_id == timer.id
    assert Repo.get!(Record, watch.id).status == :open
    assert Repo.get_by!(EventSubscription, record_id: watch.id).status == :cancelled

    assert {:ok, %{episode: resumed}} = EventWaits.resume_due()
    assert {:ok, %{episode: waiting}} = wait_again!(resumed, second)
    assert %EventSubscription{record_id: ^watch_id, status: :active} = ensure!(waiting)
  end

  test "identity mismatches block no episode transition and transient failures retain durable custody" do
    %{claim: claim} = approval_wait!("failure")

    assert {:ok, %{lease_ref: lease_ref}} =
             Approvals.claim_next(@connection_ref, "approval-worker", 60)

    wrong = %{run_state("failure", "success") | action_id: "different.action"}

    assert Approvals.observe(@connection_ref, "apr-failure", lease_ref, wrong, 5) ==
             {:error, :emisar_approval_identity_mismatch}

    assert {:ok, deferred} =
             Approvals.defer(
               @connection_ref,
               "apr-failure",
               lease_ref,
               7,
               {:transport, :unavailable}
             )

    assert deferred.failure_count == 1
    assert deferred.last_error =~ "transport"
    assert deferred.lease_ref == nil
    assert %DateTime{} = deferred.next_attempt_at

    assert waiting = Inspectors.episode(claim.episode.key)
    assert waiting.state == :waiting_for_event

    assert Enum.map(Inspectors.episode_events(claim.episode.key), & &1.kind) == [
             :input_admitted,
             :event_wait_started
           ]
  end

  test "a blocked monitor is inspectable and can be rearmed without approving or repeating work" do
    %{claim: claim} = approval_wait!("operator")

    assert {:ok, %{lease_ref: lease_ref}} =
             Approvals.claim_next(@connection_ref, "approval-worker", 60)

    assert {:ok, %Approval{status: :blocked}} =
             Approvals.block(
               @connection_ref,
               "apr-operator",
               lease_ref,
               {:emisar_http_error, 403, "forbidden"}
             )

    assert {:ok, blocked} = EmisarOperator.fetch("production/apr-operator")
    assert blocked.request_id == "apr-operator"
    assert blocked.run_id == "run-operator"
    assert blocked.last_error =~ "forbidden"

    assert {:ok, %{action: :rearm, ref: "production/apr-operator", status: :blocked}} =
             FailureProjection.emisar("production/apr-operator")

    assert {:ok, failures} = FailureProjection.list(%{})

    assert %{kind: "emisar", ref: "production/apr-operator"} =
             Enum.find(failures, &(&1.kind == "emisar"))

    assert {:ok, rearmed} = EmisarOperator.rearm("production/apr-operator")
    assert rearmed.status == :monitoring
    assert rearmed.failure_count == 0
    assert rearmed.last_error == nil

    assert {:ok, %{approval: claimed_again}} =
             Approvals.claim_next(@connection_ref, "approval-worker-after-fix", 60)

    assert claimed_again.request_id == "apr-operator"
    assert waiting = Inspectors.episode(claim.episode.key)
    assert waiting.state == :waiting_for_event

    assert EmisarOperator.rearm("production/apr-operator") ==
             {:error, :emisar_approval_not_blocked}

    assert EmisarOperator.fetch("production/missing") == {:error, :emisar_approval_not_found}
    assert EmisarOperator.failures(0) == {:error, {:invalid_emisar_approval_operator, :limit}}
  end

  # A stopped watch whose task was then closed could only stay blocked: "Watch
  # the approval again" was refused every time because nothing waited for it,
  # and the row sat on Failures for good under a button that could never work.
  test "an approval watch nothing waits for any more closes by itself, keeps its history and leaves Failures" do
    %{claim: claim} = approval_wait!("closed-task")

    assert {:ok, %{lease_ref: lease_ref}} =
             Approvals.claim_next(@connection_ref, "approval-worker", 60)

    assert {:ok, %Approval{status: :blocked}} =
             Approvals.block(
               @connection_ref,
               "apr-closed-task",
               lease_ref,
               {:emisar_http_error, 403, "forbidden"}
             )

    assert %{kind: "emisar"} = failure("production/apr-closed-task")
    close_task!(claim.episode.key)

    # Nothing can continue from it, so it is not offered as a failure at all.
    assert failure("production/apr-closed-task") == nil
    assert FailureProjection.emisar("production/apr-closed-task") == :not_found
    refute failures_page() =~ "apr-closed-task"

    # The monitor closes it on its next idle pass, with the reason, and keeps it.
    assert ApprovalDispatcher.run_once(dispatcher()) == {:ok, {:closed, ["apr-closed-task"]}}

    closed = Inspectors.emisar_approval(@connection_ref, "apr-closed-task")
    assert closed.status == :closed
    assert closed.closed_reason == :wait_ended
    assert %DateTime{} = closed.closed_at
    assert closed.last_error =~ "403"
    assert {:ok, %{status: :closed}} = EmisarOperator.fetch("production/apr-closed-task")

    assert EmisarOperator.rearm("production/apr-closed-task") ==
             {:error, :emisar_approval_not_blocked}

    assert ApprovalDispatcher.run_once(dispatcher()) == {:ok, :idle}
  end

  # Emisar asks a client to cancel a run it no longer needs instead of leaving
  # the request open until someone decides or it expires (cancel_run in its
  # MCP API). On 2026-10-12, closing a Chat task that waited on an approval
  # left the request open in Emisar: anyone could still approve it, and the
  # action would have run with nothing waiting for its result.
  test "a request closed while its approval waits withdraws that approval in Emisar" do
    %{claim: claim} = approval_wait!("withdrawn")
    close_task!(claim.episode.key)

    assert ApprovalDispatcher.run_once(observer("withdrawn", "cancelled")) ==
             {:ok, {:closed, ["apr-withdrawn"]}}

    assert_received {:cancel_run, "run-withdrawn", reason}
    assert reason =~ "no longer needs it"

    withdrawn = Inspectors.emisar_approval(@connection_ref, "apr-withdrawn")
    assert withdrawn.status == :closed
    assert withdrawn.closed_reason == :wait_ended
    assert withdrawn.remote_status == "cancelled"

    # Withdrawn once: the next pass has nothing left to close or cancel.
    assert ApprovalDispatcher.run_once(observer("withdrawn", "cancelled")) == {:ok, :idle}
    refute_received {:cancel_run, _run_id, _reason}
  end

  test "a watch whose wait has not started yet is never closed as if nothing waited for it" do
    # The approval is registered with its turn, before the delivered result
    # starts the wait; only a closed task or an answered wait ends it.
    unstarted = registered_approval!("unstarted")

    assert ApprovalDispatcher.run_once(observer("unstarted", "running")) ==
             {:ok, {:monitoring, "apr-unstarted", "running"}}

    assert_received {:wait_for_run, "run-unstarted"}
    assert Inspectors.emisar_approval(@connection_ref, unstarted).status == :monitoring
  end

  # Turning approval monitoring off, or losing the account's token, stopped
  # every approval a task was waiting for, and nothing said so anywhere: the
  # watch was not blocked, so Failures listed nothing while tasks waited for
  # good.
  test "an approval a task waits for is a failure while its account is not watched, until it is again" do
    approval_wait!("unwatched")
    assert failure("production/apr-unwatched") == nil

    assert {:ok, _snapshot} =
             IntegrationSetup.disable_emisar_monitoring(@connection_ref, "control-plane:local")

    row = failure("production/apr-unwatched")
    assert %{kind: "emisar", stall: :monitoring_off, action: nil, status: :monitoring} = row
    assert {:ok, %{stall: :monitoring_off}} = FailureProjection.emisar("production/apr-unwatched")

    explanation = FailureExplanation.explain(row)
    assert explanation.outlook == :fix_first
    assert %{link: "Open Emisar settings"} = settings_step(explanation)
    assert explanation.summary =~ "monitoring is off"
    # The fix is in Emisar's settings; the one thing to press here leaves it as it is.
    assert Enum.flat_map(explanation.options, &List.wrap(&1[:path])) ==
             ["/actions/emisar/production%2Fapr-unwatched/leave"]

    assert failures_page() =~ "/failures/emisar/production%2Fapr-unwatched"

    assert {:ok, _snapshot} =
             IntegrationSetup.enable_emisar_monitoring(@connection_ref, "control-plane:local")

    assert failure("production/apr-unwatched") == nil

    assert {:ok, %{approval: %{request_id: "apr-unwatched"}}} =
             Approvals.claim_next(@connection_ref, "approval-worker-watched-again", 60)
  end

  test "an approval a task waits for is a failure while its account has no token, until one is saved" do
    approval_wait!("tokenless")
    assert Credentials.delete(:emisar, @connection_ref, @actor) == :ok

    row = failure("production/apr-tokenless")
    assert %{stall: :token_unavailable, action: nil} = row

    explanation = FailureExplanation.explain(row)
    assert explanation.outlook == :fix_first
    assert settings_step(explanation)
    assert explanation.summary =~ "no usable Emisar token"

    assert {:ok, %{status: :rotated}} =
             IntegrationSetup.rotate_emisar(
               @connection_ref,
               "replacement-emisar-token-long-enough",
               "control-plane:local",
               requester: SameAccountRequester
             )

    assert failure("production/apr-tokenless") == nil
  end

  test "a token Ryker cannot read stops watching, and replacing it clears the failure" do
    approval_wait!("unreadable")

    assert {:ok, %{lease_ref: lease_ref}} =
             Approvals.claim_next(@connection_ref, "approval-worker", 60)

    assert {:ok, _deferred} =
             Approvals.defer(
               @connection_ref,
               "apr-unreadable",
               lease_ref,
               300,
               {:delivery_credentials_unavailable, :credential_decryption_failed}
             )

    assert %{stall: :token_unavailable} = failure("production/apr-unreadable")

    assert {:ok, %{status: :rotated}} =
             IntegrationSetup.rotate_emisar(
               @connection_ref,
               "replacement-emisar-token-long-enough",
               "control-plane:local",
               requester: SameAccountRequester
             )

    assert failure("production/apr-unreadable") == nil

    # The next check goes out now rather than after the backoff it had reached.
    assert {:ok, %{approval: %{request_id: "apr-unreadable"}}} =
             Approvals.claim_next(@connection_ref, "approval-worker-after-token", 60)
  end

  # Emisar refusing the token blocks the watch, and the page said to replace
  # the token, then press "Watch the approval again" on every approval.
  test "an approval stopped by a refused token is watched again once the token is replaced" do
    approval_wait!("refused")

    assert {:ok, %{lease_ref: lease_ref}} =
             Approvals.claim_next(@connection_ref, "approval-worker", 60)

    assert {:ok, %Approval{status: :blocked}} =
             Approvals.block(
               @connection_ref,
               "apr-refused",
               lease_ref,
               {:emisar_http_error, 401, "unauthorized"}
             )

    row = failure("production/apr-refused")
    assert row.summary == "emisar_http_401"
    assert row |> FailureExplanation.explain() |> settings_step()

    assert {:ok, %{status: :rotated}} =
             IntegrationSetup.rotate_emisar(
               @connection_ref,
               "replacement-emisar-token-long-enough",
               "control-plane:local",
               requester: SameAccountRequester
             )

    assert failure("production/apr-refused") == nil
    assert Inspectors.emisar_approval(@connection_ref, "apr-refused").status == :monitoring

    assert {:ok, %{approval: %{request_id: "apr-refused"}}} =
             Approvals.claim_next(@connection_ref, "approval-worker-after-rotation", 60)
  end

  defp approval_wait!(suffix) do
    %{claim: claim, record: record} = registered!(suffix)
    assert {:ok, waiting} = wait_on!(claim, record)
    assert waiting.episode.state == :waiting_for_event
    %{claim: claim, record: record}
  end

  # A task waiting on one approval with a second one pending beside it; the
  # second is the rider.
  defp beside_another_approval!(suffix) do
    %{claim: claim, record: owner} = registered!("#{suffix}-owner")

    assert {:ok, _rider} =
             Records.create(
               Records.token(claim.turn),
               "op-#{suffix}",
               "emisar_approval",
               approval_payload(suffix)
             )

    assert {:ok, %{episode: %{owner_ref: owner_ref}}} = wait_on!(claim, owner)
    assert owner_ref == owner.ref
    %{claim: claim, rider: "apr-#{suffix}"}
  end

  defp watch!(claim, suffix) do
    assert {:ok, watch} =
             Records.create(Records.token(claim.turn), "watch-#{suffix}", "event_wait", %{
               "deadline_at" => nil,
               "event_matcher" => %{
                 "type" => "source_event",
                 "source_kind" => "slack",
                 "match" => %{"attachments" => [%{"title" => "Run #{suffix}"}]},
                 "poll_after" => nil,
                 "on_timeout" => nil
               },
               "kind" => "source_event",
               "verification" => "Read the run and say whether it finished."
             })

    watch
  end

  # A timer whose time has come, with the hard deadline `wait_on!/2` and
  # `wait_again!/2` start the wait with.
  defp timer!(claim, suffix) do
    assert {:ok, timer} =
             Records.create(Records.token(claim.turn), "check-#{suffix}", "event_wait", %{
               "deadline_at" => "2099-08-29T12:00:00Z",
               "event_matcher" => %{
                 "type" => "at",
                 "at" => "2026-08-29T12:00:00Z",
                 "on_timeout" => "Run the post-apply health check."
               },
               "kind" => "at",
               "verification" => "Run the post-apply health check."
             })

    timer
  end

  defp ensure!(episode) do
    assert {:ok, subscription} =
             Repo.transaction(fn ->
               case EventSubscriptions.ensure_in_transaction(episode) do
                 {:ok, value} -> value
                 {:error, reason} -> Repo.rollback(reason)
               end
             end)

    subscription
  end

  # The approval `record` (request `apr-<suffix>`) succeeds, which resumes its
  # task; the resumed episode.
  defp settle!(suffix, record, state \\ nil) do
    request_id = record.payload["request_id"]

    lease_ref =
      Enum.find_value(1..4, fn attempt ->
        case Approvals.claim_next(@connection_ref, "approval-worker-#{attempt}", 60) do
          {:ok, %{approval: %{request_id: ^request_id}, lease_ref: lease_ref}} -> lease_ref
          {:ok, _other} -> nil
        end
      end)

    assert {:ok, %{episode: resumed, status: :resumed}} =
             Approvals.observe(
               @connection_ref,
               request_id,
               lease_ref,
               state || run_state(suffix, "success"),
               5
             )

    assert resumed.state == :working
    resumed
  end

  # The resumed turn's silent result starts the episode's wait on `record`
  # again, as a turn's accepted result does.
  defp wait_again!(episode, record) do
    Episodes.apply(%Command.AcceptResult{
      decision_reason: "Waiting on #{record.ref} again.",
      delivery: :none,
      episode_key: episode.key,
      expected_turn_ref: episode.owner_ref,
      next_wait: %{deadline_at: ~U[2099-08-29 12:00:00.000000Z], kind: :event, ref: record.ref},
      occurred_at: ~U[2026-08-29 12:00:02.000000Z],
      result_ref: "result:#{episode.owner_ref}"
    })
  end

  # The claimed turn's delivered result starts the episode's wait on `record`.
  defp wait_on!(claim, record) do
    Episodes.apply(%Command.StartWait{
      deadline_at: ~U[2099-08-29 12:00:00.000000Z],
      episode_key: claim.episode.key,
      expected_turn_ref: claim.turn.turn_ref,
      kind: :event,
      occurred_at: ~U[2026-08-29 12:00:01.000000Z],
      wait_ref: record.ref
    })
  end

  # The approval as its turn records it, before the delivered result starts
  # the episode's wait for it.
  # The retained terminal response, with identities pseudonymized. No tool or
  # model is contacted; the real proxy, candidate acceptance and monitor run.
  defp diagnostic_claim! do
    fixture =
      Path.join(__DIR__, "fixtures/approval_result_already_read.json")
      |> File.read!()
      |> Jason.decode!()

    run = fixture["run"]
    identity = Map.take(run, ~w(action_id pack_ref runner_ref))
    %{claim: claim} = context = registered!("observed-diagnostic", identity)
    assert {:ok, state} = Ryker.Emisar.Client.run_state(fixture, claim.session.emisar_rpc_url)

    assert {:ok, submission} =
             Ryker.Work.Submission.new(
               %{},
               "Investigate the compute increase.",
               %{"type" => "object"},
               "work-final-live-v3"
             )

    assert {:ok, _frozen} =
             Custody.freeze_submission(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               submission
             )

    assert {:ok, _bound} =
             Custody.bind_session(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               claim.session.generation,
               claim.session.create_generation,
               "coop-observed-diagnostic"
             )

    assert {:ok, _bound} =
             Custody.bind_turn(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               claim.session.generation,
               claim.turn.submit_generation,
               "turn-observed-diagnostic"
             )

    Map.merge(context, %{run: run, state: state})
  end

  defp read_diagnostic!(claim, run) do
    Ryker.Config.put_override(:emisar_requester, ObservedResultRequester)
    Ryker.Config.put_override(:observed_approval_run, run)

    options =
      Ryker.StateTools.Router.init(
        cursor_secret: Ryker.Secret.new("host-owned-memory-cursor-secret"),
        binding: %{
          episode: claim.episode,
          session: claim.session,
          turn: claim.turn,
          state_token: Records.token(claim.turn)
        }
      )

    request = %{
      "id" => 1,
      "jsonrpc" => "2.0",
      "method" => "tools/call",
      "params" => %{
        "name" => "wait_for_run",
        "arguments" => %{"run_id" => "run-observed-diagnostic", "timeout" => "0"}
      }
    }

    conn =
      Plug.Test.conn(:post, "/mcp", Jason.encode!(request))
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Ryker.StateTools.Router.call(options)

    assert Jason.decode!(conn.resp_body)["result"]["structuredContent"]["run"] == run
  end

  defp stage_diagnostic_answer!(claim, continuation \\ %{"kind" => "complete"}) do
    candidate = ~s({"delivery":"reply","message":"The old task logs could not be retrieved."})
    digest = Ryker.Crypto.sha256_hex(candidate)

    assert {:ok, _staged} =
             Custody.stage_candidate(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               nil,
               nil,
               candidate,
               digest,
               1
             )

    assert {:ok, result} =
             Ryker.Work.Result.new(
               :reply,
               %{"message" => "The old task logs could not be retrieved."},
               nil,
               continuation
             )

    assert {:ok, _prepared} =
             Custody.prepare_validation(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               digest,
               1,
               :accept,
               result
             )

    digest
  end

  defp accept_diagnostic_answer(claim, digest) do
    Custody.accept_result(
      claim.episode.id,
      claim.episode.key,
      claim.turn.turn_ref,
      claim.lease_ref,
      digest,
      1,
      "validation-observed-diagnostic"
    )
  end

  defp registered_approval!(suffix) do
    registered!(suffix)
    "apr-#{suffix}"
  end

  defp registered!(suffix, identity \\ %{}) do
    now = ~U[2026-08-29 12:00:00.000000Z]

    command =
      EpisodeFixtures.admit_input(%{
        episode_id: Ecto.UUID.generate(),
        episode_key: "emisar-approval:#{suffix}",
        native_input_id: "source:#{suffix}",
        occurred_at: now,
        payload: %{"text" => "Perform the governed action."},
        turn_ref: "turn:#{suffix}"
      })

    assert {:ok, transition} = Episodes.apply(command)

    assert {:ok, _session} =
             WorkSessions.pin_episode(transition.episode.id, "test-policy", @policy_digest,
               environment_ref: @environment_ref
             )

    Episode
    |> Repo.get!(transition.episode.id)
    |> Ecto.Changeset.change(updated_at: ~U[2000-01-01 00:00:00.000000Z])
    |> Repo.update!()

    assert {:ok, claim} = Custody.claim_next("work:#{suffix}", 60)
    assert claim.episode.id == transition.episode.id

    assert Map.take(claim.session, [
             :emisar_connection_ref,
             :emisar_account_ref,
             :emisar_rpc_url
           ]) == %{
             emisar_connection_ref: @connection_ref,
             emisar_account_ref: "account-acme",
             emisar_rpc_url: "https://emisar.example/mcp"
           }

    assert Ryker.Knowledge.KnowledgeSnapshot.expose(claim, []) == :ok
    payload = Map.merge(approval_payload(suffix), identity)

    assert {:ok, record} =
             Records.create(
               Records.token(claim.turn),
               "op-#{suffix}",
               "emisar_approval",
               payload
             )

    %{claim: claim, record: record}
  end

  defp close_task!(episode_key) do
    assert waiting = Inspectors.episode(episode_key)

    assert {:ok, _cancelled} =
             Episodes.apply(%Command.CancelEpisode{
               cancel_ref: "cancel:#{episode_key}",
               episode_key: episode_key,
               expected_owner: %{kind: waiting.owner_kind, ref: waiting.owner_ref},
               occurred_at: ~U[2026-08-29 12:05:00.000000Z],
               reason: "Closed by slack:user:U1 from the Slack work card."
             })
  end

  defp failure(ref) do
    assert {:ok, failures} = FailureProjection.list(%{})
    Enum.find(failures, &(&1.kind == "emisar" and &1.ref == ref))
  end

  # The step a failure page leads with when Emisar's settings are what to fix.
  defp settings_step(explanation),
    do: Enum.find(explanation.options, &(&1[:recommended] && &1[:href] == "/integrations/emisar"))

  defp failures_page do
    page = Pages.page(["failures"], %{}, %{projection: Projection.callbacks()})
    assert page.status == 200
    page.body
  end

  # The dispatcher with the real presenter, reading the run of `apr-<suffix>`
  # in `status`.
  defp observer(suffix, %RunState{} = state) do
    Keyword.merge(dispatcher("approval-observer-#{suffix}"),
      api: ObservedAPI,
      client: {self(), state},
      presentation: %{},
      presenter: Ryker.Emisar.ApprovalPresenter
    )
  end

  defp observer(suffix, status) do
    state = run_state(suffix, status)
    observer(suffix, state)
  end

  # The asking turn as it ended, with the fields custody keeps for that end:
  # retried after it blocked, blocked, settled without a reply, or accepted
  # with its reply still going out.
  defp turn_status!(turn, status) do
    accepted = [
      accepted_at: ~U[2026-08-29 12:00:00.000000Z],
      candidate: "{}",
      candidate_attempt: 1,
      candidate_sha256: String.duplicate("c", 64),
      continuation: %{"kind" => "complete"},
      result_ref: "result:#{turn.id}",
      validation_intent: %{"result" => nil, "verdict" => "accept"},
      validation_intent_fingerprint: String.duplicate("d", 64),
      validation_receipt: "validation:#{turn.id}"
    ]

    released = [lease_expires_at: nil, lease_owner: nil, lease_ref: nil, next_attempt_at: nil]

    changes =
      case status do
        :delivery_pending ->
          accepted ++
            [
              delivery_document: %{"message" => "The restart waits for approval."},
              delivery_fingerprint: String.duplicate("e", 64),
              delivery_ref: "delivery:#{turn.id}"
            ]

        :settled ->
          accepted ++ released

        _ended ->
          released
      end

    Ryker.Work.Turn
    |> Repo.get!(turn.id)
    |> Ecto.Changeset.change([status: status] ++ changes)
    |> Repo.update!()
  end

  defp dispatcher(worker_ref \\ "approval-closer") do
    [
      api: UnusedAPI,
      client: :unused,
      connection_ref: @connection_ref,
      lease_seconds: 60,
      poll_seconds: 5,
      presentation: :unused,
      presenter: UnusedPresenter,
      retry_base_seconds: 2,
      retry_max_seconds: 60,
      wait_seconds: 20,
      worker_ref: worker_ref
    ]
  end

  defp approval_payload(suffix) do
    %{
      "action_id" => "nomad.alloc_restart",
      "approval_url" => "https://emisar.example/app/acme/approvals/apr-#{suffix}",
      "account_ref" => "account-acme",
      "connection_ref" => @connection_ref,
      "expires_at" => "2099-08-29T12:00:00.000000Z",
      "operation_id" => "op-#{suffix}",
      "pack_ref" => "nomad@1#sha256:abc",
      "request_id" => "apr-#{suffix}",
      "run_id" => "run-#{suffix}",
      "runner_ref" => "production-runner",
      "rpc_url" => "https://emisar.example/mcp",
      "status" => "pending_approval"
    }
  end

  defp configure_emisar! do
    {:ok, snapshot} = Settings.initialize("control-plane:local")

    {:ok, _credential} =
      Credentials.put(:emisar, @connection_ref, "emisar-token-long-enough", @actor)

    {:ok, snapshot} =
      Settings.put_emisar_connection(
        %{
          ref: @connection_ref,
          display_name: "Production approvals",
          rpc_url: "https://emisar.example/mcp",
          account_ref: "account-acme",
          account_label: "Acme production",
          enabled_for_new_work: true,
          monitoring_enabled: true,
          verified_at: ~U[2026-08-29 12:00:00.000000Z]
        },
        snapshot.installation.revision,
        "control-plane:local"
      )

    {:ok, _snapshot} =
      Settings.put_environment(
        %{
          ref: @environment_ref,
          display_name: "Production",
          emisar_connection_ref: @connection_ref
        },
        snapshot.installation.revision,
        "control-plane:local"
      )

    assert {:ok, %{connection_ref: @connection_ref}} =
             Connections.resolve(Settings.fetch!(), @environment_ref)
  end

  defp run_state(suffix, status) do
    %RunState{
      action_id: "nomad.alloc_restart",
      error_message: nil,
      operation_id: "op-#{suffix}",
      pack_ref: "nomad@1#sha256:abc",
      run_id: "run-#{suffix}",
      run_url: "https://emisar.example/app/acme/runs/run-#{suffix}",
      runner_ref: "production-runner",
      status: status
    }
  end

  defp person_reply do
    {:ok, input} =
      Ryker.Slack.Input.new(%{
        actor: %{kind: :user, ref: "U123"},
        channel_ref: "C456",
        content: %{"text" => "Go ahead."},
        event_kind: :message,
        event_ref: "Ev-approval-reply",
        message_ref: "1787832000.000200",
        occurred_at: ~U[2026-08-28 12:00:00.000000Z],
        revision: 1,
        thread_ref: "1787832000.000100",
        workspace_ref: "TAABB028FCC2E"
      })

    input
  end
end
