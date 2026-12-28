defmodule Ryker.Work.ExecutorTest do
  # Correction-result tests now take the installation-wide review lock, which
  # the sandbox retains until every later execution assertion finishes.
  use Ryker.DataCase, async: false
  import Ryker.TestHelpers, only: [clocks_past!: 2, digest: 1, eventually: 2]
  import Ecto.Query
  alias Ryker.Artifacts
  alias Ryker.Artifacts.Outputs
  alias Ryker.CanonicalJSON
  alias Ryker.ControlPlane.{EpisodeProjection, FailureProjection, ModelRequests}
  alias Ryker.Crypto
  alias Ryker.Episodes
  alias Ryker.Fixtures.Episodes, as: EpisodeFixtures
  alias Ryker.Fixtures.Knowledge, as: KnowledgeFixtures
  alias Ryker.Fixtures.Personalization
  alias Ryker.Fixtures.WorkerJob
  alias Ryker.Fixtures.WorkSessions
  alias Ryker.Inspectors
  alias Ryker.Knowledge.ConversationKnowledge
  alias Ryker.Knowledge.KnowledgeSnapshot
  alias Ryker.Records
  alias Ryker.Records.Record
  alias Ryker.Repo
  alias Ryker.StateTools.FixedTools
  alias Ryker.TestSupport.FakeWorkCoopAPI, as: FakeAPI
  alias Ryker.Work.{Activity, Cancellation, Custody, DeliveryReceipt, Dispatcher, Executor, Final}
  alias Ryker.Work.{OperationKeys, Result, Session, StateBinding}

  @now ~U[2026-08-28 12:00:00.000000Z]

  # Current recall alone did not retract facts/preferences from a frozen
  # briefing or the native transcript. Prove the actual provider boundary.
  for {fixture, source} <- [personal_context!: :facts, preference_context!: :preferences] do
    @tag :personalization
    test "withdrawn #{source} never reach an unsent provider turn" do
      {claim, saved} = apply(Personalization, unquote(fixture), [])
      withdraw_personalization!(unquote(source), saved)
      {:ok, fake} = fake_for(claim, [captured_complete_reply()])
      assert {:ok, %{status: :accepted}} = Executor.run(claim, options(fake))
      assert [submitted] = Map.values(FakeAPI.state(fake).frozen_submissions)
      assert_personalization_absent(submitted, unquote(source))
    end

    @tag :personalization
    test "a native transcript containing withdrawn #{source} rotates before provider reuse" do
      {claim, saved} = apply(Personalization, unquote(fixture), [])
      assert KnowledgeSnapshot.expose_submission(claim) == :ok

      assert {:ok, session} =
               Custody.bind_session(
                 claim.episode.id,
                 claim.turn.turn_ref,
                 claim.lease_ref,
                 claim.session.generation,
                 claim.session.create_generation,
                 "remote:personal:#{claim.episode.id}"
               )

      claim = %{claim | session: session}
      withdraw_personalization!(unquote(source), saved)
      {:ok, fake} = fake_for(claim, [captured_complete_reply()])

      create_session = fn fallback ->
        FakeAPI.update(fake, fn state ->
          %{state | session: Map.put(state.session, "id", "remote:personal-replacement")}
        end)

        fallback.()
      end

      assert {:ok, %{status: :accepted, turn: answered}} =
               Executor.run(claim, protocol_options(fake, %{create_session: create_session}))

      refute answered.session_id == session.id
      assert [submitted] = Map.values(FakeAPI.state(fake).frozen_submissions)
      assert_personalization_absent(submitted, unquote(source))
    end
  end

  defp withdraw_personalization!(:facts, saved) do
    expected_digest = CanonicalJSON.digest(saved.fact)
    Ryker.People.forget_fact(saved.id, expected_digest)
  end

  defp withdraw_personalization!(:preferences, saved),
    do: Ryker.Behaviors.set_status(saved.ref, :deleted, saved.revision)

  defp assert_personalization_absent(submitted, :facts),
    do: assert(get_in(submitted, ["context", "operator_context", "person_asking"]) == nil)

  defp assert_personalization_absent(submitted, :preferences),
    do: assert(get_in(submitted, ["context", "operator_context", "preferences"]) in [nil, %{}])

  # Retained correction words and complete reply are harvested fixtures.
  # Removing a saved rule before submission must remove it from provider input.
  test "deleted correction guidance never reaches an unsent provider turn" do
    correction = Ryker.Fixtures.Corrections.correction!()

    assert {:ok, saved} =
             FixedTools.call("remember_correction", correction.arguments,
               binding: correction.binding,
               answer_authorizer: fn _ -> true end
             )

    claim = correction |> Ryker.Fixtures.Corrections.later!() |> Map.delete(:state_token)
    [guidance] = claim.turn.submission["context"]["operator_context"]["guidance"]
    assert guidance["behavior_ref"] == saved["behavior_ref"]

    assert {:ok, _} =
             Ryker.Behaviors.set_status(saved["behavior_ref"], :deleted, saved["revision"])

    assert Ryker.Behaviors.model_context(claim.episode, nil, nil)["guidance"] == []

    {:ok, fake} = fake_for(claim, [captured_complete_reply()])
    assert {:ok, %{status: :accepted}} = Executor.run(claim, options(fake))
    assert [submitted] = Map.values(FakeAPI.state(fake).frozen_submissions)
    assert get_in(submitted, ["context", "operator_context", "guidance"]) in [nil, []]
  end

  test "a native transcript containing withdrawn guidance rotates before another provider turn" do
    correction = Ryker.Fixtures.Corrections.correction!()

    assert {:ok, saved} =
             FixedTools.call("remember_correction", correction.arguments,
               binding: correction.binding,
               answer_authorizer: fn _ -> true end
             )

    claim = correction |> Ryker.Fixtures.Corrections.later!() |> Map.delete(:state_token)
    assert KnowledgeSnapshot.expose_submission(claim) == :ok

    assert {:ok, session} =
             Custody.bind_session(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               claim.session.generation,
               claim.session.create_generation,
               "remote:guidance:#{claim.episode.id}"
             )

    claim = %{claim | session: session}

    assert {:ok, _} =
             Ryker.Behaviors.set_status(saved["behavior_ref"], :deleted, saved["revision"])

    {:ok, fake} = fake_for(claim, [captured_complete_reply()])

    create_session = fn fallback ->
      FakeAPI.update(fake, fn state ->
        %{state | session: Map.put(state.session, "id", "remote:guidance-replacement")}
      end)

      fallback.()
    end

    assert {:ok, %{status: :accepted, turn: answered}} =
             Executor.run(claim, protocol_options(fake, %{create_session: create_session}))

    refute answered.session_id == claim.session.id
    assert [submitted] = Map.values(FakeAPI.state(fake).frozen_submissions)
    assert get_in(submitted, ["context", "operator_context", "guidance"]) in [nil, []]
    assert Repo.get!(Session, claim.session.id).guidance_exposures[saved["behavior_ref"]]
  end

  # A pending pre-upgrade row can bind for the first time after migration.
  # Do not spend a Work retry before replacing its unproven native custody.
  test "an older unbound session replaces unproven guidance custody before its first submission" do
    claim = claim_episode!("older-unbound-guidance")
    session = claim.session |> Ecto.Changeset.change(guidance_exposures: nil) |> Repo.update!()
    claim = %{claim | session: session}
    {:ok, fake} = fake_for(claim, [captured_complete_reply()])

    create_session = fn fallback ->
      FakeAPI.update(fake, fn state ->
        %{state | session: Map.put(state.session, "id", "older-guidance:#{state.create_count}")}
      end)

      fallback.()
    end

    assert {:ok, %{status: :accepted, turn: answered}} =
             Executor.run(claim, protocol_options(fake, %{create_session: create_session}))

    refute answered.session_id == session.id
    assert FakeAPI.state(fake).submit_count == 1
  end

  for origin <- [:automated, :human_followup, :human_followup_rotated] do
    test "an unchanged #{origin} notification settles into an event-only wait without a Slack delivery" do
      # The harvested TFC turn posted another unchanged-status reply at 11:16 UTC.
      # Exercise its approved silent equivalent through real validation and custody.
      claim =
        if unquote(origin) in [:human_followup, :human_followup_rotated],
          do: claim_after_human_reply!(),
          else: claim_episode!("quiet-tfc", nil, :live, nil, nil, nil, "slack:app:B0BHPQTBMA7")

      claim =
        if unquote(origin) == :human_followup_rotated do
          assert {:ok, rotated} =
                   Custody.rotate_session(
                     claim.episode.id,
                     claim.turn.turn_ref,
                     claim.lease_ref,
                     claim.session.generation
                   )

          %{claim | session: rotated.session, turn: rotated.turn}
        else
          claim
        end

      assert {:ok, wait} =
               Records.create(Records.token(claim.turn), "quiet-wait", "event_wait", %{
                 "kind" => "source_event",
                 "deadline_at" => nil,
                 "event_matcher" => %{
                   "type" => "source_event",
                   "source_kind" => "slack",
                   "match" => %{
                     "bot_id" => "B0BHPQTBMA7",
                     "attachments" => [%{"title" => "Run run-k9CpPp3nWjQrkCMG"}]
                   },
                   "poll_after" => nil,
                   "on_timeout" => nil
                 },
                 "verification" => "Verify the exact run outcome from its next notification."
               })

      harvested = "testdata/work/terraform-unchanged-wait.json" |> File.read!() |> Jason.decode!()

      candidate =
        harvested["candidate"]
        |> Map.merge(%{
          "delivery" => "none",
          "message" => nil,
          "decision_reason" => "No lifecycle change."
        })
        |> put_in(["outcome", "record_refs"], [wait.ref])
        |> Jason.encode!()

      visible_fallback =
        candidate
        |> Jason.decode!()
        |> Map.merge(%{
          "delivery" => "reply",
          "message" => "Still pending.",
          "decision_reason" => nil
        })
        |> Jason.encode!()

      {:ok, fake} = fake_for(claim, [candidate, visible_fallback])
      FakeAPI.update(fake, fn state -> %{state | submit_count: 1} end)

      assert {:ok, %{status: :accepted, turn: turn}} = Executor.run(claim, options(fake))
      assert turn.status == :settled

      if unquote(origin) == :human_followup_rotated,
        do: assert(turn.submission["context"]["mode"] == "full")

      assert turn.delivery_ref == nil
      assert turn.delivery_document == nil
      episode = Repo.get!(Ryker.Episodes.Episode, claim.episode.id)
      assert episode.state == :waiting_for_event
      assert episode.owner_ref == wait.ref
      assert episode.owner_deadline_at == nil
      subscription = Repo.get_by!(Ryker.Waits.EventSubscription, record_id: wait.id)
      assert subscription.status == :active
      assert subscription.poll_after == nil
      assert Custody.claim_next("quiet-wait-proof", 60, :work) == {:ok, nil}
      assert FakeAPI.state(fake).validations |> Enum.map(& &1.verdict) == [:accept]
    end
  end

  test "an automated receipt retains the delivered question and clears working without another reply" do
    # Three cancellation receipts after a delivered question caused two extra
    # replies and a misleading working indicator on 2026-10-27.
    claim = claim_after_human_reply!(:input)
    question = Repo.get_by!(Record, episode_id: claim.episode.id, kind: "input_request")

    candidate =
      silent("The cancellation is already reported; the delivered question remains unanswered.")
      |> Jason.decode!()
      |> put_in(["outcome", "state"], "waiting_for_input")
      |> put_in(["outcome", "record_refs"], [question.ref])
      |> Jason.encode!()

    {:ok, fake} = fake_for(claim, [candidate])
    FakeAPI.update(fake, fn state -> %{state | submit_count: 1} end)

    assert {:ok, %{status: :accepted, turn: turn, episode: episode}} =
             Executor.run(claim, options(fake))

    assert turn.status == :settled
    assert turn.delivery_ref == nil
    assert turn.delivery_document == nil
    assert episode.state == :waiting_for_input
    assert episode.owner_ref == question.ref
    assert Custody.claim_next("quiet-question-proof", 60, :work) == {:ok, nil}
    assert FakeAPI.state(fake).validations |> Enum.map(& &1.verdict) == [:accept]
    status_episode = %{episode | destination_conversation_ref: "slack:T123:C456"}

    assert [%{phase: :waiting_for_input, status: ""}] =
             Ryker.Slack.ThreadStatusProjection.targets([], [status_episode], %{}, "T123")
  end

  test "a follow-up cannot reuse knowledge hidden in the previous native session" do
    # Empty current recall does not erase the transcript of a warm provider session.
    claim = claim_with_bound_empty_session!("withdrawn-session-knowledge")
    {source, document} = KnowledgeFixtures.learn!(claim.episode)
    assert KnowledgeSnapshot.expose(claim, [document]) == :ok
    KnowledgeFixtures.revoke!(source)
    {:ok, fake} = fake_for(claim, [reply("Continue without withdrawn memory.")])

    create_session = fn fallback ->
      FakeAPI.update(fake, fn state ->
        %{state | session: Map.put(state.session, "id", "remote:knowledge-replacement")}
      end)

      fallback.()
    end

    assert {:ok, %{status: :accepted}} =
             Executor.run(claim, protocol_options(fake, %{create_session: create_session}))

    turn = Repo.get!(Ryker.Work.Turn, claim.turn.id)
    refute turn.session_id == claim.session.id
    assert turn.submission["context"]["mode"] == "full"

    assert get_in(turn.submission, ["context", "operator_context", "continuity", "knowledge"]) in [
             nil,
             []
           ]
  end

  for memory_kind <- [:knowledge, :observation] do
    test "tool-recalled #{memory_kind} is rechecked even when absent from the frozen briefing" do
      claim = accepted_intent_turn!("withdrawn-tool-knowledge")
      {source, _document} = KnowledgeFixtures.learn!(claim.episode)
      if unquote(memory_kind) == :observation, do: Repo.delete_all(ConversationKnowledge)
      binding = Map.put(claim, :state_token, "test-token")

      expected_kind = "conversation_#{unquote(memory_kind)}"

      assert {:ok, %{"memories" => memories}} =
               FixedTools.call(
                 "search_memory",
                 %{
                   "query" => "draft-ai-suggestions",
                   "scope" => "current_channel",
                   "limit" => 10,
                   "kinds" => ["continuity"],
                   "after" => nil,
                   "before" => nil,
                   "time_basis" => "source",
                   "cursor" => nil
                 },
                 %{
                   binding: binding,
                   cursor_secret: Ryker.Secret.new("work-executor-search-cursor-test")
                 }
               )

      assert Enum.any?(memories, &(&1["kind"] == expected_kind))

      KnowledgeFixtures.revoke!(source)

      result =
        Custody.accept_result(
          claim.episode.id,
          claim.episode.key,
          claim.turn.turn_ref,
          claim.lease_ref,
          claim.turn.candidate_sha256,
          claim.turn.candidate_attempt,
          "validation:tool-memory"
        )

      assert Repo.get!(Ryker.Work.Turn, claim.turn.id).result_ref == nil

      assert {:error, {:work_knowledge_context_stale, _, _}} =
               result
    end
  end

  test "a source withdrawn by the final session read never reaches model submission" do
    # The early check passed, then the remote revision read raced source deletion.
    claim = claim_with_bound_empty_session!("late-knowledge-revocation-draft-ai-suggestions")
    {source, _document} = KnowledgeFixtures.learn!(claim.episode)
    {:ok, submission} = Inspectors.submission(claim)
    assert [_] = get_in(submission, ["context", "operator_context", "continuity", "knowledge"])

    {:ok, turn} =
      Custody.freeze_submission(
        claim.episode.id,
        claim.turn.turn_ref,
        claim.lease_ref,
        submission
      )

    claim = %{claim | turn: turn}
    {:ok, fake} = fake_for(claim, [reply("Must not use withdrawn memory.")])
    counter = make_ref()

    get_session = fn fallback ->
      reads = Process.get(counter, 0) + 1
      Process.put(counter, reads)
      if reads == 2, do: KnowledgeFixtures.revoke!(source)
      fallback.()
    end

    result = Executor.run(claim, protocol_options(fake, %{get_session: get_session}))
    assert FakeAPI.state(fake).submissions == []

    assert {:error, {:work_knowledge_context_stale, _, _}} =
             result

    assert Process.get(counter) >= 2
  end

  # A queued retry can outlive the source that supplied its briefing, and a person can edit the
  # message a fact came from while Ryker answers it. Andrew did that in Chat on 2026-10-01 and the
  # reply never came: "Model work stopped". The frozen briefing was refused before Coop saw the
  # turn, and nothing built it again. Withdrawn knowledge still never reaches the model; a turn
  # Coop has not seen is built again from what is current.
  test "a turn whose frozen knowledge was withdrawn before Coop saw it is rebuilt without it" do
    claim = claim_with_bound_empty_session!("withdrawn-knowledge")
    {:ok, submission} = Inspectors.submission(claim)
    withdrawn = "knowledge:#{Ecto.UUID.generate()}"

    context =
      put_in(submission["context"], ["operator_context", "continuity", "knowledge"], [
        %{"source_ref" => withdrawn, "version" => 1}
      ])

    submission = %{submission | "context" => context}

    {:ok, turn} =
      Custody.freeze_submission(
        claim.episode.id,
        claim.turn.turn_ref,
        claim.lease_ref,
        submission
      )

    claim = %{claim | turn: turn}
    {:ok, fake} = fake_for(claim, [reply("Answered from what is current.")])

    assert {:ok, %{status: :accepted, turn: answered}} = Executor.run(claim, options(fake))
    assert [submitted] = FakeAPI.state(fake).submissions
    refute submitted.prompt =~ withdrawn
    refute answered.submission_fingerprint == turn.submission_fingerprint
  end

  # Two busy threads replaced 111 turns after validation changed. A handoff
  # already received before submit belongs in the first inference.
  test "a Slack handoff after freezing reaches the first model call without expanding authority" do
    [_, workspace, channel] = String.split(EpisodeFixtures.conversation_ref(), ":")
    thread = "1787832000.000100"

    record = fn text, message, parent, actor ->
      {:ok, input} =
        Ryker.Slack.Input.new(%{
          actor: %{kind: :user, ref: actor},
          channel_ref: channel,
          content: %{"text" => text},
          event_kind: :message,
          event_ref: "Ev-" <> message,
          message_ref: message,
          occurred_at: @now,
          revision: 1,
          thread_ref: parent,
          workspace_ref: workspace
        })

      {:ok, _entry} = Ryker.Ingress.Inbox.record(input)
      input
    end

    request = record.("Which URL do I use?", thread, nil, "UASK")

    claim =
      claim_episode!(
        "handoff",
        Ryker.Ingress.Input.document(request),
        :live,
        nil,
        nil,
        nil,
        "slack:user:UASK"
      )

    {:ok, session} =
      Custody.bind_session(
        claim.episode.id,
        claim.turn.turn_ref,
        claim.lease_ref,
        claim.session.generation,
        claim.session.create_generation,
        "remote:#{claim.episode.id}"
      )

    claim = %{claim | session: session}
    {:ok, prepared} = Ryker.Work.SubmissionBuilder.prepare(claim)
    assert %{"inputs" => []} = prepared.thread_receipt

    {:ok, frozen} =
      Custody.freeze_submission(
        claim.episode.id,
        claim.turn.turn_ref,
        claim.lease_ref,
        prepared.submission,
        thread_receipt: prepared.thread_receipt
      )

    claim = %{claim | turn: frozen}
    record.("I’m doing it rn", "1787832001.000100", thread, "UHELP")
    {:ok, fake} = fake_for(claim, [simple_candidate(), reply("Answered from what is current.")])
    result = Executor.run(claim, options(fake))
    assert [submitted] = FakeAPI.state(fake).submissions
    assert submitted.prompt =~ "I’m doing it rn"
    assert [%{verdict: :accept}] = FakeAPI.state(fake).validations
    assert {:ok, %{status: :accepted, turn: answered}} = result
    assert [_opening] = answered.submission["context"]["inputs"]["items"]
    assert [%{"actor_ref" => "UHELP"}] = answered.submission["context"]["thread_updates"]
  end

  # Fresh recall was scoped, but saved automatic context still authorized the
  # wrong product. Rebuild unsent work without spending another native session.
  test "a saved foreign automatic briefing is rebuilt before the provider sees it" do
    claim = claim_with_bound_empty_session!("foreign-frozen-context")
    {source, document} = KnowledgeFixtures.learn!(claim.episode)
    foreign = move_knowledge_environment!(source, document, "another-product")
    {:ok, submission} = Inspectors.submission(claim)

    context =
      put_in(submission["context"], ["operator_context", "continuity", "knowledge"], [foreign])

    submission = %{submission | "context" => context}

    {:ok, turn} =
      Custody.freeze_submission(
        claim.episode.id,
        claim.turn.turn_ref,
        claim.lease_ref,
        submission
      )

    claim = %{claim | turn: turn}
    candidate = captured_complete_reply()
    {:ok, fake} = fake_for(claim, [candidate])

    assert {:ok, %{status: :accepted, turn: answered}} = Executor.run(claim, options(fake))
    assert [submitted] = Map.values(FakeAPI.state(fake).frozen_submissions)

    assert get_in(submitted, ["context", "operator_context", "continuity", "knowledge"]) in [
             nil,
             []
           ]

    assert answered.session_id == claim.session.id
    refute answered.submission_fingerprint == turn.submission_fingerprint
  end

  test "a native transcript with foreign automatic roots rotates before continuing" do
    claim = claim_with_bound_empty_session!("foreign-native-context")
    {source, document} = KnowledgeFixtures.learn!(claim.episode)
    {:ok, submission} = Inspectors.submission(claim)

    context =
      put_in(submission["context"], ["operator_context", "continuity", "knowledge"], [document])

    disclosure = %{submission | "context" => context}

    assert KnowledgeSnapshot.expose_submission(%{
             claim
             | turn: %{claim.turn | submission: disclosure}
           }) == :ok

    move_knowledge_environment!(source, document, "another-product")
    candidate = captured_complete_reply()
    {:ok, fake} = fake_for(claim, [candidate])

    create_session = fn fallback ->
      FakeAPI.update(fake, fn state ->
        %{state | session: Map.put(state.session, "id", "remote:environment-replacement")}
      end)

      fallback.()
    end

    assert {:ok, %{status: :accepted, turn: answered}} =
             Executor.run(claim, protocol_options(fake, %{create_session: create_session}))

    refute answered.session_id == claim.session.id
    assert answered.submission["context"]["mode"] == "full"
    assert [submitted] = Map.values(FakeAPI.state(fake).frozen_submissions)

    assert get_in(submitted, ["context", "operator_context", "continuity", "knowledge"]) in [
             nil,
             []
           ]

    assert Repo.exists?(Ryker.Learning.SourceExposure.Query.by_session_id(claim.session.id))
  end

  # A person edited the message a fact came from after Coop had the turn. Acceptance refused the
  # finished answer, the turn stopped for a person, and "finish saving" refused it again: the
  # answer was stranded (2026-10-04 review). The worker hands the turn to a new one, which runs
  # on what is current and never sees the withdrawn fact.
  test "an answer whose briefing was withdrawn after Coop had the turn is answered again" do
    claim = claim_with_bound_empty_session!("withdrawn-after-submit-draft-ai-suggestions")
    {source, _document} = KnowledgeFixtures.learn!(claim.episode)

    {:ok, fake} =
      fake_for(claim, [
        reply("Answered from the withdrawn fact."),
        reply("Answered from what is current.")
      ])

    submit_turn = fn fallback ->
      submitted = fallback.()
      KnowledgeFixtures.revoke!(source)
      submitted
    end

    assert {:ok,
            {:deferred,
             {:work_rerun_pending,
              {:work_completion_blocked, _proof, {:work_knowledge_context_stale, _, _}}}}} =
             Dispatcher.run_claim(claim,
               worker_ref: "withdrawn-after-submit",
               executor_options: protocol_options(fake, %{submit_turn: submit_turn})
             )

    stopped = Repo.get!(Ryker.Work.Turn, claim.turn.id)

    assert [_fact] =
             get_in(stopped.submission, ["context", "operator_context", "continuity", "knowledge"])

    assert stopped.status == :cancel_pending
    assert stopped.result_ref == nil
    assert stopped.cancellation_intent["new_turn_ref"] == "turn:rerun:#{claim.turn.id}"

    dispatcher_options = [worker_ref: "withdrawn-rerun", executor_options: options(fake)]
    assert {:ok, {:executed, %{status: :transferred}}} = Dispatcher.run_once(dispatcher_options)

    assert {:ok, {:executed, %{status: :accepted} = rerun}} =
             Dispatcher.run_once(dispatcher_options)

    assert rerun.turn.turn_ref == "turn:rerun:#{claim.turn.id}"
    assert length(FakeAPI.state(fake).submissions) == 2

    assert get_in(rerun.turn.submission, [
             "context",
             "operator_context",
             "continuity",
             "knowledge"
           ]) in [
             nil,
             []
           ]
  end

  # Host validation replaces the model's preview receipt but keeps a fence
  # through acceptance: late state must never bless an already frozen answer.
  test "new durable records after validation cannot silently change the accepted state" do
    claim = accepted_intent_turn!("late-record-validation")

    assert {:ok, _record} =
             Records.create(Records.token(claim.turn), "late-question", "input_request", %{
               "question" => "Which revision?",
               "choices" => []
             })

    assert Custody.accept_result(
             claim.episode.id,
             claim.episode.key,
             claim.turn.turn_ref,
             claim.lease_ref,
             claim.turn.candidate_sha256,
             claim.turn.candidate_attempt,
             "validation:late-record"
           ) == {:error, :work_validation_state_changed}

    assert Repo.get!(Ryker.Work.Turn, claim.turn.id).result_ref == nil
  end

  test "withdrawn knowledge is rechecked inside result acceptance before delivery is created" do
    # Provider execution may finish after a source is withdrawn; acceptance is a separate fence.
    claim = accepted_intent_turn!("withdrawn-acceptance")

    context =
      Map.put(claim.turn.submission["context"], "operator_context", %{
        "continuity" => %{
          "knowledge" => [%{"source_ref" => "knowledge:#{Ecto.UUID.generate()}", "version" => 1}]
        }
      })

    claim.turn
    |> Ecto.Changeset.change(submission: %{claim.turn.submission | "context" => context})
    |> Repo.update!()

    assert {:error, {:work_knowledge_context_stale, _, _}} =
             Custody.accept_result(
               claim.episode.id,
               claim.episode.key,
               claim.turn.turn_ref,
               claim.lease_ref,
               claim.turn.candidate_sha256,
               claim.turn.candidate_attempt,
               "validation:withdrawn"
             )

    unchanged = Repo.get!(Ryker.Work.Turn, claim.turn.id)
    assert unchanged.status == claim.turn.status
    assert unchanged.result_ref == nil
  end

  defmodule ProtocolAPI do
    @moduledoc false
    @behaviour Ryker.Coop.API
    alias Ryker.TestSupport.FakeWorkCoopAPI, as: FakeAPI

    def capabilities(client) do
      dispatch(client, :capabilities, fn ->
        {:ok,
         %{
           "repository_freshness_receipt_versions" => [2]
         }}
      end)
    end

    def capabilities(client, session) do
      case Map.fetch(client.overrides, :session_capabilities) do
        {:ok, function} when is_function(function, 1) -> function.(session)
        {:ok, response} -> response
        :error -> capabilities(client)
      end
    end

    def operation_by_key(client, "ryker:completion-review:" <> _rest = key),
      do: FakeAPI.operation_by_key(client.fake, key)

    def operation_by_key(client, key) do
      dispatch(client, :operation_by_key, fn -> FakeAPI.operation_by_key(client.fake, key) end)
    end

    def prepare_create_session(
          client,
          "ryker:completion-review:" <> _rest = key,
          policy,
          task,
          source
        ),
        do: FakeAPI.prepare_create_session(client.fake, key, policy, task, source)

    def prepare_create_session(client, key, policy, task, source) do
      dispatch(client, :prepare_create_session, fn ->
        FakeAPI.prepare_create_session(client.fake, key, policy, task, source)
      end)
    end

    def create_session(client, "ryker:completion-review:" <> _rest = key, policy, task, source),
      do: FakeAPI.create_session(client.fake, key, policy, task, source)

    def create_session(client, key, policy, task, source) do
      dispatch(client, :create_session, fn ->
        FakeAPI.create_session(client.fake, key, policy, task, source)
      end)
    end

    def fence_create_session(client, key, policy, task, source) do
      dispatch(client, :fence_create_session, fn ->
        FakeAPI.fence_create_session(client.fake, key, policy, task, source)
      end)
    end

    def get_session(client, session_id),
      do: dispatch(client, :get_session, fn -> FakeAPI.get_session(client.fake, session_id) end)

    def get_changes(client, session_id),
      do: dispatch(client, :get_changes, fn -> FakeAPI.get_changes(client.fake, session_id) end)

    def get_changes_page(client, session_id, patch_offset, patch_limit) do
      dispatch(client, :get_changes_page, fn ->
        FakeAPI.get_changes_page(client.fake, session_id, patch_offset, patch_limit)
      end)
    end

    def close_session(client, session_id, key, revision) do
      dispatch(client, :close_session, fn ->
        FakeAPI.close_session(client.fake, session_id, key, revision)
      end)
    end

    def submit_turn(client, session_id, key, revision, prompt, schema) do
      dispatch(client, :submit_turn, fn ->
        FakeAPI.submit_turn(client.fake, session_id, key, revision, prompt, schema)
      end)
    end

    def submit_frozen_turn(
          client,
          session_id,
          key,
          revision,
          submission,
          binding,
          artifacts
        ) do
      dispatch(client, :submit_turn, fn ->
        FakeAPI.submit_frozen_turn(
          client.fake,
          session_id,
          key,
          revision,
          submission,
          binding,
          artifacts
        )
      end)
    end

    def fence_frozen_turn(
          client,
          session_id,
          key,
          revision,
          submission,
          binding,
          artifacts
        ) do
      dispatch(client, :fence_frozen_turn, fn ->
        FakeAPI.fence_frozen_turn(
          client.fake,
          session_id,
          key,
          revision,
          submission,
          binding,
          artifacts
        )
      end)
    end

    def get_turn(client, session_id, turn_id) do
      dispatch(client, :get_turn, fn -> FakeAPI.get_turn(client.fake, session_id, turn_id) end)
    end

    def get_output_artifact(client, session_id, turn_id, artifact_id) do
      dispatch(client, :get_output_artifact, fn ->
        FakeAPI.get_output_artifact(client.fake, session_id, turn_id, artifact_id)
      end)
    end

    def validate_candidate(client, session_id, turn_id, key, sha256, verdict) do
      dispatch(client, :validate_candidate, fn ->
        FakeAPI.validate_candidate(
          client.fake,
          session_id,
          turn_id,
          key,
          sha256,
          verdict
        )
      end)
    end

    def validate_frozen_candidate(
          client,
          session_id,
          turn_id,
          "ryker:completion-review:" <> _rest = key,
          attempt,
          sha256,
          verdict
        ) do
      FakeAPI.validate_frozen_candidate(
        client.fake,
        session_id,
        turn_id,
        key,
        attempt,
        sha256,
        verdict
      )
    end

    def validate_frozen_candidate(client, session_id, turn_id, key, _attempt, sha256, verdict),
      do: validate_candidate(client, session_id, turn_id, key, sha256, verdict)

    def cancel_turn(client, session_id, turn_id, key, revision) do
      dispatch(client, :cancel_turn, fn ->
        FakeAPI.cancel_turn(client.fake, session_id, turn_id, key, revision)
      end)
    end

    defp dispatch(client, name, fallback) do
      case Map.fetch(client.overrides, name) do
        :error -> fallback.()
        {:ok, function} when is_function(function, 1) -> function.(fallback)
        {:ok, response} -> response
      end
    end
  end

  test "source preparation cannot launch work after the original caller's lease expires" do
    claim = claim_episode!("source-outlives-lease")
    {:ok, fake} = FakeAPI.start_link([reply("Must not run.")])
    parent = self()

    prepare = fn _fallback ->
      Repo.get!(Ryker.Work.Turn, claim.turn.id)
      |> Ecto.Changeset.change(lease_expires_at: DateTime.add(Repo.now!(), -1, :second))
      |> Repo.update!()

      send(parent, :source_prepared_after_lease_expired)
      :ok
    end

    assert {:error, _reason} =
             Executor.run(claim, protocol_options(fake, %{prepare_create_session: prepare}))

    assert_received :source_prepared_after_lease_expired
    assert FakeAPI.state(fake).create_count == 0
    assert FakeAPI.state(fake).submit_count == 0
  end

  # Preparing a repository's source can take minutes (the first mirror of a
  # large repository takes over five) and nothing renewed the turn's lease
  # while it ran. The lease lapsed, a second slot claimed the turn and spent an
  # attempt, and the first then failed on its stale lease; repeated, that spent
  # every one of the turn's eight attempts.
  test "a source preparation that outlasts the lease keeps the turn" do
    claim = claim_episode!("preparation-outlasts-lease")
    {:ok, fake} = fake_for(claim, [reply("Prepared before anyone else took the turn.")])
    parent = self()

    # The claim's lease runs out before the preparation ends.
    expiry = DateTime.add(Repo.now!(), 2, :second)
    lease_expires!(claim, expiry)

    prepare = fn fallback ->
      clocks_past!(expiry, [:database])
      send(parent, {:second_slot, Custody.claim_next("worker:second-slot", 60, :work)})
      fallback.()
    end

    # The fleet answers a create with an operation it finishes later.
    create_session = fn fallback ->
      assert {:ok, %{"operation" => operation}} = fallback.()
      {:ok, %{"operation" => %{operation | "state" => "running"}}}
    end

    options =
      fake
      |> protocol_options(%{prepare_create_session: prepare, create_session: create_session})
      |> Keyword.merge(
        lease_seconds: 3,
        max_block_ms: 100,
        monotonic_ms: fn -> System.monotonic_time(:millisecond) end
      )

    assert {:ok, %{status: :accepted}} = Executor.run(claim, options)
    assert_received {:second_slot, {:ok, nil}}
    assert FakeAPI.state(fake).create_count == 1

    assert Repo.get!(Ryker.Work.Turn, claim.turn.id).work_attempt_count ==
             claim.turn.work_attempt_count
  end

  # The renewals run in a process of their own beside the preparation. The
  # Work slot rescues a database error and lives on, so renewals that outlived
  # a preparation which raised would keep its turn from ever being taken again.
  test "a source preparation that raises takes its lease renewals with it" do
    claim = claim_episode!("preparation-raises")
    {:ok, fake} = fake_for(claim, [reply("Never reached.")])
    expiry = DateTime.add(Repo.now!(), 500, :millisecond)
    lease_expires!(claim, expiry)

    prepare = fn _fallback ->
      raise DBConnection.ConnectionError, "the connection pool went away"
    end

    options =
      fake
      |> protocol_options(%{prepare_create_session: prepare})
      |> Keyword.merge(
        lease_seconds: 1,
        max_block_ms: 100,
        monotonic_ms: fn -> System.monotonic_time(:millisecond) end
      )

    assert_raise DBConnection.ConnectionError, fn -> Executor.run(claim, options) end

    # Not even past the first renewal the heartbeat would have made.
    refute eventually(
             fn -> Repo.get!(Ryker.Work.Turn, claim.turn.id).lease_expires_at != expiry end,
             700
           )
  end

  test "the Timeline shows a Work turn the exact prompt Coop received" do
    # Andrew, 2026-09-28: "make sure we don't render one but send other one".
    # The worker is sent the frozen submission, and the Timeline must draw the
    # same stored bytes rather than anything rebuilt, including every field
    # the host added, such as what Ryker can reach from the conversation.
    claim =
      claim_episode!("prompt-truth", %{
        "text" => "Which tools are available? List runners and packs"
      })

    {:ok, fake} = FakeAPI.start_link([reply("Two runners are connected.")])

    assert {:ok, %{status: :accepted, turn: turn}} =
             Executor.run(claim, [connected: %{github: true, slack: true}] ++ options(fake))

    assert [sent] = FakeAPI.state(fake).submissions
    stored = Repo.get!(Ryker.Work.Turn, turn.id).submission
    assert sent.prompt == stored["prompt"]
    assert sent.schema == stored["output_schema"]
    assert Jason.decode!(sent.prompt)["work"]["connected"]["github"]

    prompt_id = "work-#{turn.id}-request"

    assert {:ok, timeline} =
             ModelRequests.timeline(claim.episode.key, %{
               "disclosed" => [prompt_id]
             })

    briefing =
      Enum.find(timeline.items, &(&1[:request_id] == turn.id and &1.phase == :submission))

    shown = Enum.find(briefing.sections, &(&1.id == "request")).artifact
    assert shown.text == sent.prompt
    refute shown.redacted

    contract = Enum.find(briefing.sections, &(&1.id == "contract")).artifact
    assert Jason.decode!(contract.text) == sent.schema
  end

  test "activity narration failure never costs the accepted answer" do
    claim = claim_episode!("activity-unavailable")

    {:ok, fake} =
      FakeAPI.start_link([reply("The answer still completes.")],
        activity_error: {:coop_unavailable, :activity_stream}
      )

    assert {:ok, %{status: :accepted, turn: %{status: :delivery_pending}}} =
             Executor.run(claim, options(fake))

    session_id = FakeAPI.state(fake).session["id"]
    assert [{^session_id, 0, 1_000} | _rest] = FakeAPI.state(fake).activity_requests
    assert Activity.page_for_episode(claim.episode.id).events == []
  end

  test "local fleet submission reaches Work and returns its checkpointed accepted answer" do
    id = Ecto.UUID.generate()

    policy = fn environment, repository ->
      {:ok,
       %{
         name: "work-contributor",
         digest: String.duplicate("a", 64),
         environment_ref: environment,
         repository_ref: repository
       }}
    end

    assert {:ok, job} =
             Ryker.Operator.FleetJobs.submit(
               id,
               %{environment: "local", repository: "ryker"},
               "Verify the fleet change.",
               policy
             )

    assert {:ok, claim} = Custody.claim_next("local-fleet-test", 60, :work)
    assert claim.episode.id == job.episode_id
    task = claim.session.workspace_task
    assert task["offer_ref"] == "operator-fleet-job:" <> id

    {:ok, fake} =
      FakeAPI.start_link([reply("Fleet result retained.")],
        changes: [
          FakeAPI.initial_changes(),
          workspace_changes(
            committed: [%{"path" => "lib/fleet.ex", "status" => "modified"}],
            fork_head: "fleet-commit",
            fork_tree: "fleet-tree"
          )
        ],
        workspace_task: %{
          "offer_ref" => task["offer_ref"],
          "id" => "task:fleet",
          "queue_id" => "queue:fleet",
          "task_id" => "task:fleet",
          "draft_sha256" => String.duplicate("d", 64)
        }
      )

    assert {:ok, %{status: :accepted}} = Executor.run(claim, options(fake))
    [submission] = Map.values(FakeAPI.state(fake).frozen_submissions)
    assert Jason.encode!(submission) =~ "Verify the fleet change."
    assert Jason.encode!(submission) =~ "operator-fleet-job:#{id}"
    assert [_checkpoint] = FakeAPI.state(fake).checkpoint_keys

    assert {:ok, %{result: "Fleet result retained.", turn_status: :delivery_pending}} =
             Ryker.Operator.FleetJobs.fetch(id)
  end

  test "accepted writable work is checkpointed before local delivery custody is released" do
    claim = claim_episode!("writable-checkpoint")

    workspace_task = %{
      "authority_limits" => ["must not deploy"],
      "offer_ref" => "record:task_offer:writable-checkpoint",
      "prompt" => "Change the parser without losing the workspace.",
      "source_refs" => [],
      "success_checks" => ["focused tests pass"],
      "title" => "Checkpoint writable work"
    }

    session =
      task_session!(claim.session, "ryker", workspace_task)

    claim = %{claim | session: session}

    # An infrastructure draft opened with an internal status update and the
    # entire original request. The reviewer needed the impact, the change and
    # what had been checked. Keep that description separate from the reply.
    description =
      """
      ## Why

      A dependency rollout restarted the story engine and both gateways, causing HTTP 502s.

      ## What changes

      Give the apps stable dependency addresses and follow endpoint moves without restarting them.

      ## Verification

      Terraform checks and a local reconnect test passed. Production failover still needs verification.
      """
      |> String.trim()

    candidate =
      reply("Writable milestone complete.")
      |> Jason.decode!()
      |> Map.put("pull_request_body", description)
      |> Jason.encode!()

    {:ok, fake} =
      FakeAPI.start_link([candidate, reply("Writable milestone complete.")],
        workspace_task: %{
          "offer_ref" => workspace_task["offer_ref"],
          "id" => "task:checkpoint",
          "queue_id" => "queue:checkpoint",
          "task_id" => "task:checkpoint",
          "draft_sha256" => String.duplicate("d", 64)
        },
        changes: [
          FakeAPI.initial_changes(),
          workspace_changes(
            committed: [%{"path" => "lib/parser.ex", "status" => "modified"}],
            fork_head: "task-commit",
            fork_tree: "task-tree"
          )
        ]
      )

    assert {:ok, %{status: :accepted, turn: %{status: :delivery_pending}}} =
             Executor.run(claim, options(fake))

    offer =
      Repo.get_by!(Record,
        episode_id: claim.episode.id,
        kind: "publication_offer",
        operation_id: "host:publication:ready"
      )

    assert offer.turn_id == claim.turn.id
    assert offer.status == :open

    # A workspace task label alone is not an authenticated task confirmation.
    # Automatic checks must use the confirmed offer, not model-supplied intent.
    refute Repo.exists?(
             from(publication in Ryker.Publication.Publication,
               where: publication.record_id == ^offer.id
             )
           )

    assert offer.payload == %{
             "body" => description,
             "title" => "Checkpoint writable work"
           }

    assert [key] = FakeAPI.state(fake).checkpoint_keys
    assert key =~ "ryker:work:checkpoint:#{claim.turn.id}:a1:"

    [submission] = Map.values(FakeAPI.state(fake).frozen_submissions)

    assert submission["context"]["workspace"]["refreshed_base"]["sha"] ==
             FakeAPI.initial_changes()["parent_head"]

    assert "pull_request_body" in submission["output_schema"]["required"]
    instructions = submission["prompt"] |> Jason.decode!() |> Map.fetch!("instructions")
    assert instructions =~ "title, pull_request_body."
    assert instructions =~ ~s("pull_request_body":null)

    settled = Repo.get!(Ryker.Work.Turn, claim.turn.id)
    assert settled.delivery_document["message"] == "Writable milestone complete."
    refute Map.has_key?(settled.delivery_document, "pull_request_body")
    assert get_in(settled.delivery_document, ["outcome", "record_refs"]) == []
  end

  test "a credential refusal corrects the staged answer before checkpoint or delivery" do
    # A production answer completed successfully and then spent every retry trying to save
    # a checkpoint containing a credential. Keep the candidate and correction in one turn.
    assert_preflight_correction("credential_refused", "contains a credential")
  end

  # A finished comparison was stranded after one try. The byte limit can
  # trip before Coop counts the files or returns changes to the caller.
  test "a path list overflow is corrected before the answer leaves the worker" do
    detail = "checkpoint untracked path list exceeds its bound"

    assert_preflight_correction(
      {:error, {:coop_error, 409, "invalid_session_state", detail}},
      "untracked paths"
    )
  end

  defp assert_preflight_correction(refusal, expected) do
    claim = claim_episode!("credential-preflight")
    ref = "record:task_offer:credential-preflight"
    session = task_session!(claim.session, "ryker", %{"offer_ref" => ref, "title" => "Save work"})
    claim = %{claim | session: session}

    {:ok, fake} =
      FakeAPI.start_link([reply("Work complete."), reply("Workspace corrected and work saved.")],
        workspace_task: %{
          "offer_ref" => ref,
          "id" => "task:preflight",
          "queue_id" => "queue:preflight",
          "task_id" => "task:preflight",
          "draft_sha256" => String.duplicate("d", 64)
        },
        checkpoint_preflights: [refusal, "clean"],
        changes: [
          FakeAPI.initial_changes(),
          workspace_changes(committed: [%{"path" => "lib/parser.ex", "status" => "modified"}])
        ]
      )

    assert {:ok, %{status: :accepted, turn: turn}} = Executor.run(claim, options(fake))
    assert turn.id == claim.turn.id
    state = FakeAPI.state(fake)
    assert state.submit_count == 1
    assert [%{violations: [correction]}, %{violations: []}] = state.validations
    assert correction =~ expected
    assert [_key] = state.checkpoint_keys
    assert turn.delivery_document["message"] == "Workspace corrected and work saved."
  end

  test "verification uses task custody and finishes unchanged without publication" do
    # The recorded request ran 31 tests, then two host corrections demanded a
    # commit forbidden by its instruction. The task must finish on its evidence.
    fixture = Jason.decode!(File.read!("test/ryker/work/fixtures/verification_only_task.json"))

    final =
      fixture["candidate"]
      |> Map.update!("message", &(String.split(&1, "\n\nAutomatic completion") |> hd()))
      |> put_in(["outcome", "state"], "complete")
      |> Jason.encode!()

    claim = claim_episode!("verification-task")

    task = %{
      "offer_ref" => "record:task_offer:verification",
      "purpose" => "verification",
      "title" => "Verify tests",
      "prompt" => fixture["request"]
    }

    claim = %{claim | session: task_session!(claim.session, "ryker", task)}

    {:ok, fake} =
      FakeAPI.start_link([final],
        workspace_task: %{
          "offer_ref" => task["offer_ref"],
          "id" => "task:verify",
          "queue_id" => "queue:verify",
          "task_id" => "task:verify",
          "draft_sha256" => String.duplicate("d", 64)
        },
        changes: []
      )

    remote = FakeAPI.state(fake).session
    source = remote["source"]

    changes =
      workspace_changes(
        base_commit: remote["base_commit"],
        fork_head: source["selected_commit"],
        fork_tree: source["admitted_tree"],
        admitted_source_tree: source["admitted_tree"]
      )

    Agent.update(fake, &%{&1 | changes: [changes]})

    assert {:ok, %{status: :accepted, turn: %{status: :delivery_pending}}} =
             Executor.run(claim, options(fake))

    refute Repo.exists?(
             from(record in Record,
               where:
                 record.episode_id == ^claim.episode.id and record.kind == "publication_offer"
             )
           )

    assert Repo.get!(Ryker.Work.Turn, claim.turn.id).continuation == %{"kind" => "complete"}
  end

  # The offer needed the final message as its description, so writable work
  # that finished without one (`delivery: none`) could never be finalized, and
  # the failure read as a Coop protocol error (2026-10-04 review).
  test "writable work that finishes without a message still offers its change" do
    # Started by an app, not a person, so the work may finish without a reply.
    claim = claim_episode!("writable-silent", nil, :live, nil, nil, nil, "slack:app:B0BHPQTBMA7")

    workspace_task = %{
      "authority_limits" => ["must not deploy"],
      "offer_ref" => "record:task_offer:writable-silent",
      "prompt" => "Change the parser without losing the workspace.",
      "source_refs" => [],
      "success_checks" => ["focused tests pass"],
      "title" => "Checkpoint silent work"
    }

    session =
      task_session!(claim.session, "ryker", workspace_task)

    claim = %{claim | session: session}

    {:ok, fake} =
      FakeAPI.start_link([silent("The parser change is committed; the thread needs no reply.")],
        workspace_task: %{
          "offer_ref" => workspace_task["offer_ref"],
          "id" => "task:silent",
          "queue_id" => "queue:silent",
          "task_id" => "task:silent",
          "draft_sha256" => String.duplicate("d", 64)
        },
        changes: [
          FakeAPI.initial_changes(),
          workspace_changes(
            committed: [%{"path" => "lib/parser.ex", "status" => "modified"}],
            fork_head: "silent-commit",
            fork_tree: "silent-tree"
          )
        ]
      )

    assert {:ok, %{status: :accepted}} = Executor.run(claim, options(fake))

    offer =
      Repo.get_by!(Record,
        episode_id: claim.episode.id,
        kind: "publication_offer",
        operation_id: "host:publication:ready"
      )

    assert offer.payload == %{
             "body" => "The parser change is committed; the thread needs no reply.",
             "title" => "Checkpoint silent work"
           }
  end

  test "unsupported writable execution is rejected before creating a worker or spending a model turn" do
    # The hosted-runner task finished useful work before discovering its adapter
    # could not checkpoint it. Reject the unsupported topology before any write.
    claim = claim_episode!("writable-checkpoint-required")

    workspace_task = %{
      "authority_limits" => ["must not deploy"],
      "offer_ref" => "record:task_offer:writable-checkpoint-required",
      "prompt" => "Change the parser without losing the workspace.",
      "source_refs" => [],
      "success_checks" => ["focused tests pass"],
      "title" => "Checkpoint writable work"
    }

    session =
      task_session!(claim.session, "ryker", workspace_task)

    claim = %{claim | session: session}

    {:ok, fake} =
      FakeAPI.start_link([reply("Writable milestone complete.")],
        changes: [
          workspace_changes(
            committed: [%{"path" => "lib/parser.ex", "status" => "modified"}],
            fork_head: "task-commit",
            fork_tree: "task-tree"
          )
        ]
      )

    executor_options =
      fake
      |> options()
      |> Keyword.merge(api: ProtocolAPI, client: %{fake: fake, overrides: %{}})

    assert Executor.run(claim, executor_options) ==
             {:error, {:invalid_work_executor, :workspace_checkpoint_api}}

    assert FakeAPI.state(fake).create_count == 0
    assert FakeAPI.state(fake).submit_count == 0

    refute Repo.get_by(Record,
             episode_id: claim.episode.id,
             kind: "publication_offer",
             operation_id: "host:publication:ready"
           )

    assert Repo.get!(Ryker.Work.Turn, claim.turn.id).status == :pending
  end

  for {label, evidence} <- [
        {"a worker that does not export it", nil},
        {"an export that fails",
         {:error, {:coop_error, 503, "unavailable", "registry unreadable"}}},
        {"an exporter that raises", :raise},
        {"a transport that dies mid-read", :exit},
        {"an export that violates its own contract", %{"version" => 1, "broken" => true}}
      ] do
    test "the evidence hook changes nothing about the turn when there is #{label}" do
      # Observation must never change what was observed. The submission is frozen
      # before the run, so its exact bytes and fingerprint are compared against
      # themselves afterwards; the effects are compared against the same turn run
      # with no exporter at all. A failing recorder may not buy or spend one
      # model call, one external effect, or one byte of the frozen prompt.
      #
      # These claims are about the HOOK: this fixture has no fleet placement, so
      # the capture skips before any read, which is exactly the common path and
      # the one where an added query would be cheapest to miss. The read itself
      # and each of its failure modes are exercised against a real placement in
      # Ryker.CoopFleet.SessionEvidenceTest.
      reference = accepted_turn_without_evidence!()
      claim = claim_episode!("evidence-noninterference-#{System.unique_integer([:positive])}")

      assert {:ok, submission} = Inspectors.submission(claim)

      assert {:ok, frozen} =
               Custody.freeze_submission(
                 claim.episode.id,
                 claim.turn.turn_ref,
                 claim.lease_ref,
                 submission
               )

      claim = %{claim | turn: frozen}

      {:ok, fake} =
        fake_for(claim, [simple_candidate()], session_evidence: unquote(Macro.escape(evidence)))

      assert {:ok, %{status: :accepted, turn: turn}} = Executor.run(claim, options(fake))

      # The exact frozen bytes, unchanged by anything the recorder did.
      assert turn.submission == frozen.submission
      assert turn.submission_fingerprint == frozen.submission_fingerprint
      assert turn.submission_fingerprint == Ryker.CanonicalJSON.digest(frozen.submission)

      # The decision, the accepted answer and the effect counts are the ones the
      # same turn reaches with no exporter in the picture at all.
      assert turn.status == reference.turn.status
      assert turn.candidate_attempt == reference.turn.candidate_attempt
      assert turn.delivery_document["message"] == "Handled exactly as asked."

      state = FakeAPI.state(fake)
      assert state.submit_count == reference.state.submit_count
      assert length(state.create_keys) == length(reference.state.create_keys)
      assert length(state.checkpoint_keys) == length(reference.state.checkpoint_keys)
      assert state.validations == reference.state.validations

      # No placement means no read at all, whatever the exporter would have
      # done, and no failure mode records an absence as an observation.
      assert state.session_evidence_reads == 0

      assert Inspectors.session_evidences(claim.session.id) == []
    end
  end

  test "checkpointed unfinished work delivers its question without offering publication" do
    # The actual runner bump stopped on missing Docker. A saved workspace is not
    # evidence of completion and must not manufacture a publication-ready offer.
    {claim, fake} = completed_runner_wait!("checkpoint-wait")

    assert {:ok, %{status: :accepted, turn: turn}} = Executor.run(claim, options(fake))
    refute Repo.get_by(Record, episode_id: claim.episode.id, kind: "publication_offer")
    assert turn.status == :delivery_pending
    assert turn.continuation["wait_kind"] == "input"
    assert turn.delivery_document["message"] =~ "lacks Docker"
    assert length(FakeAPI.state(fake).checkpoint_keys) == 1
    assert FakeAPI.state(fake).submit_count == 0
  end

  test "writable work requires the exact approved task binding before model submission" do
    # A checkpoint callback alone cannot repair the incident: the remote task
    # was never host-bound. An unrelated or missing binding cannot authorize work.
    for binding <- [nil, %{"offer_ref" => "record:task_offer:another"}] do
      claim = claim_episode!("unbound-writable-#{System.unique_integer([:positive])}")

      session =
        task_session!(claim.session, "emisar", %{"offer_ref" => "record:task_offer:runner"})

      {:ok, fake} = fake_for(%{claim | session: session}, [reply("Must not run.")])

      FakeAPI.update(fake, fn state ->
        %{
          state
          | session:
              Map.merge(state.session, %{
                "repository_read_only" => false,
                "workspace_task" => binding
              })
        }
      end)

      assert Executor.run(%{claim | session: session}, options(fake)) ==
               {:error, {:coop_protocol_error, :workspace_task_binding}}

      assert FakeAPI.state(fake).submit_count == 0
    end
  end

  # 2026-10-12, a question on draft PR AndrewDryga/test#24: the worker picked the finished
  # answer's checkpoint up 42 s late, and the answer waited unsent for a click. A passing
  # failure while saving is tried again on its own, from the saved answer.
  test "a passing checkpoint failure saves the finished answer on the next attempt by itself" do
    {claim, fake} = completed_runner_wait!("checkpoint-retry")
    FakeAPI.update(fake, &Map.put(&1, :checkpoint_error, {:coop_unavailable, :checkpoint_store}))

    assert Dispatcher.run_claim(claim,
             worker_ref: "completion-retry",
             executor_options: options(fake)
           ) == {:ok, {:deferred, {:coop_unavailable, :checkpoint_store}}}

    waiting = Repo.get!(Ryker.Work.Turn, claim.turn.id)
    assert waiting.status == :pending
    assert waiting.cancellation_intent == nil
    assert waiting.completion_receipt["candidate_sha256"] == claim.turn.candidate_sha256
    assert FakeAPI.state(fake).session["state"] == "open"

    waiting
    |> Ecto.Changeset.change(next_attempt_at: DateTime.add(DateTime.utc_now(), -60, :second))
    |> Repo.update!()

    FakeAPI.update(fake, &Map.put(&1, :checkpoint_error, nil))
    assert {:ok, resumed} = Custody.claim_next("completion-retry-resume", 60, :work)
    assert resumed.turn.id == claim.turn.id

    assert {:ok, %{status: :accepted}} = Executor.run(resumed, options(fake))
    assert FakeAPI.state(fake).submit_count == 0
    assert FakeAPI.state(fake).create_count == 0
    assert FakeAPI.state(fake).validations == []
  end

  # October 27: queueing a disk refusal on the same terminal command would
  # strand a completed answer forever, even after the worker regained space.
  test "a terminal storage refusal resumes checkpointing with the saved answer after capacity returns" do
    {claim, fake} = completed_runner_wait!("checkpoint-capacity")
    refusal = {:coop_error, 503, "storage_unavailable", "refusing a new workspace"}
    FakeAPI.update(fake, &Map.put(&1, :checkpoint_error, refusal))

    assert {:ok, {:deferred, _reason}} =
             Dispatcher.run_claim(claim,
               worker_ref: "checkpoint-capacity",
               executor_options: options(fake),
               max_attempts: 1
             )

    waiting = Repo.get!(Ryker.Work.Turn, claim.turn.id)
    assert waiting.status == :pending
    assert waiting.checkpoint_retry_generation == claim.turn.checkpoint_retry_generation + 1
    assert waiting.work_attempt_count == claim.turn.work_attempt_count - 1
    assert waiting.candidate == claim.turn.candidate
    assert waiting.completion_receipt["candidate_sha256"] == claim.turn.candidate_sha256
    old_key = OperationKeys.checkpoint(claim.turn)
    assert FakeAPI.state(fake).checkpoint_results[old_key] == {:error, refusal}

    waiting
    |> Ecto.Changeset.change(next_attempt_at: DateTime.add(DateTime.utc_now(), -60, :second))
    |> Repo.update!()

    FakeAPI.update(fake, &Map.put(&1, :checkpoint_error, nil))
    assert {:ok, resumed} = Custody.claim_next("checkpoint-capacity-resume", 60, :work)

    assert {:ok, {:executed, %{status: :accepted}}} =
             Dispatcher.run_claim(resumed,
               worker_ref: "checkpoint-capacity-resume",
               executor_options: options(fake),
               max_attempts: 1
             )

    state = FakeAPI.state(fake)
    assert state.checkpoint_keys == [old_key, OperationKeys.checkpoint(waiting)]
    assert state.checkpoint_results[old_key] == {:error, refusal}
    assert state.submit_count == 0
    assert state.create_count == 0
    assert state.validations == []
  end

  # Coop after 15.0.0 answers a capture 503 when it could not check the default branch, and
  # keeps that answer under the key: "retry with a new idempotency key". Retried under the
  # same key, every attempt replayed the saved 503 until the task stopped for a person.
  test "a capture refused for an unchecked default branch is retried under a new key" do
    {claim, fake} = completed_runner_wait!("checkpoint-default-branch")

    refusal =
      {:coop_error, 503, "repository_unavailable",
       "workspace checkpoint contains a credential past the session base, and the job's default branch could not be refreshed to check whether it came from there; retry with a new idempotency key"}

    FakeAPI.update(fake, &Map.put(&1, :checkpoint_error, refusal))

    assert {:ok, {:deferred, _reason}} =
             Dispatcher.run_claim(claim,
               worker_ref: "checkpoint-default-branch",
               executor_options: options(fake),
               max_attempts: 8
             )

    waiting = Repo.get!(Ryker.Work.Turn, claim.turn.id)
    assert waiting.status == :pending
    assert waiting.checkpoint_retry_generation == claim.turn.checkpoint_retry_generation + 1
    assert waiting.completion_receipt["candidate_sha256"] == claim.turn.candidate_sha256
    old_key = OperationKeys.checkpoint(claim.turn)
    assert OperationKeys.checkpoint(waiting) != old_key
    assert FakeAPI.state(fake).checkpoint_results[old_key] == {:error, refusal}

    waiting
    |> Ecto.Changeset.change(next_attempt_at: DateTime.add(DateTime.utc_now(), -60, :second))
    |> Repo.update!()

    FakeAPI.update(fake, &Map.put(&1, :checkpoint_error, nil))
    assert {:ok, resumed} = Custody.claim_next("checkpoint-default-branch-resume", 60, :work)

    assert {:ok, {:executed, %{status: :accepted}}} =
             Dispatcher.run_claim(resumed,
               worker_ref: "checkpoint-default-branch-resume",
               executor_options: options(fake),
               max_attempts: 8
             )

    state = FakeAPI.state(fake)
    assert state.checkpoint_keys == [old_key, OperationKeys.checkpoint(waiting)]
    assert state.submit_count == 0
    assert state.create_count == 0
  end

  test "a checkpoint refused while the worker parks can resume the completed result" do
    {claim, fake} = completed_runner_wait!("checkpoint-not-parked")
    refusal = {:coop_error, 409, "invalid_session_state", "checkpoint requires a parked runtime"}
    FakeAPI.update(fake, &Map.put(&1, :checkpoint_error, refusal))

    assert {:ok, {:deferred, _reason}} =
             Dispatcher.run_claim(claim,
               worker_ref: "checkpoint-not-parked",
               executor_options: options(fake)
             )

    waiting = Repo.get!(Ryker.Work.Turn, claim.turn.id)
    assert waiting.status == :pending
    assert waiting.checkpoint_retry_generation == claim.turn.checkpoint_retry_generation + 1
    assert waiting.completion_receipt["candidate_sha256"] == claim.turn.candidate_sha256
    assert FakeAPI.state(fake).submit_count == 0
  end

  test "an unproven checkpoint outcome retains its key and its completed answer" do
    {claim, fake} = completed_runner_wait!("checkpoint-uncertain-capacity")
    key = OperationKeys.checkpoint(claim.turn)

    FakeAPI.update(fake, fn state ->
      state
      |> Map.put(:checkpoint_error, {:coop_error, 503, "storage_unavailable", "no space"})
      |> put_in([:known_operations, key], %{
        "method" => "CheckpointWorkspace",
        "state" => "uncertain",
        "error_code" => "storage_unavailable"
      })
    end)

    assert {:ok, {:deferred, _reason}} =
             Dispatcher.run_claim(claim,
               worker_ref: "checkpoint-uncertain-capacity",
               executor_options: options(fake)
             )

    waiting = Repo.get!(Ryker.Work.Turn, claim.turn.id)
    assert OperationKeys.checkpoint(waiting) == key
    assert waiting.candidate == claim.turn.candidate
    assert waiting.completion_receipt["candidate_sha256"] == claim.turn.candidate_sha256
  end

  test "a refused checkpoint preserves the answer and names the repair without spending retries" do
    # A credential refusal was hidden as a 500, spending every finalization
    # retry and leaving a completed production task with no useful diagnosis.
    {claim, fake} = completed_runner_wait!("checkpoint-refused")

    refusal =
      {:coop_error, 409, "invalid_session_state", "workspace checkpoint contains a credential"}

    FakeAPI.update(fake, &Map.put(&1, :checkpoint_error, refusal))

    assert {:ok, {:blocked, ^refusal}} =
             Dispatcher.run_claim(claim,
               worker_ref: "checkpoint-refused",
               executor_options: options(fake),
               max_attempts: 8
             )

    blocked = Repo.get!(Ryker.Work.Turn, claim.turn.id)
    assert blocked.status == :blocked
    assert blocked.work_attempt_count == claim.turn.work_attempt_count
    assert blocked.cancellation_intent == nil
    assert blocked.candidate == claim.turn.candidate
    assert blocked.completion_receipt["candidate_sha256"] == claim.turn.candidate_sha256

    assert Ryker.Work.FailureCause.explain(blocked.last_error_detail).cause =~
             "workspace checkpoint contains a credential"

    assert FakeAPI.state(fake).session["state"] == "open"
    assert FakeAPI.state(fake).cancel_keys == []
    assert FakeAPI.state(fake).submit_count == 0
    assert FakeAPI.state(fake).create_count == 0
  end

  test "a completed checkpoint failure preserves the answer and retries finalization without model replay" do
    # The generic stop path closed the completed runner session and stranded its
    # patch. Finalization recovery must retain the exact turn, answer and worker.
    # Its attempts spent, a passing failure stops for a person like any other.
    # 2026-10-24: a terminal native checkpoint failure is replayed forever under
    # its key. An explicit recovery needs a fresh snapshot identity, not a model replay.
    {claim, fake} = completed_runner_wait!("checkpoint-recovery")

    fixture =
      "test/ryker/emisar/fixtures/approval_finished_before_result.json"
      |> File.read!()
      |> Jason.decode!()

    assert fixture["worker_error"]["code"] == "coop_error"

    FakeAPI.update(
      fake,
      &Map.put(
        &1,
        :checkpoint_error,
        {:coop_error, 500, "internal_error", "internal server error"}
      )
    )

    assert {:ok, {:blocked, _reason}} =
             Dispatcher.run_claim(claim,
               worker_ref: "completion-test",
               executor_options: options(fake),
               max_attempts: 1
             )

    blocked = Repo.get!(Ryker.Work.Turn, claim.turn.id)
    assert blocked.status == :blocked
    assert blocked.cancellation_intent == nil
    assert blocked.candidate == claim.turn.candidate
    assert blocked.completion_receipt["candidate_sha256"] == claim.turn.candidate_sha256
    assert FakeAPI.state(fake).session["state"] == "open"
    assert FakeAPI.state(fake).cancel_keys == []

    # The live turn had spent eight claims. Lowering the configured cap must
    # still leave an explicitly authorized finalization attempt, not reset history.
    blocked = blocked |> Ecto.Changeset.change(work_attempt_count: 8) |> Repo.update!()
    assert {:ok, episode} = retry_inspected_work(claim)
    assert episode.owner_ref == claim.turn.turn_ref
    retried = Repo.get!(Ryker.Work.Turn, claim.turn.id)

    assert Ryker.Work.OperationKeys.checkpoint(retried) !=
             Ryker.Work.OperationKeys.checkpoint(blocked)

    assert retried.candidate == blocked.candidate
    assert retried.completion_receipt == blocked.completion_receipt
    assert {:ok, resumed} = Custody.claim_next("completion-resume", 60, :work)
    assert resumed.turn.id == claim.turn.id
    assert resumed.session.id == claim.session.id
    FakeAPI.update(fake, &Map.put(&1, :checkpoint_error, nil))

    assert resumed.turn.work_attempt_count == 9

    assert {:ok, {:executed, %{status: :accepted}}} =
             Dispatcher.run_claim(resumed,
               worker_ref: "completion-resume",
               executor_options: options(fake),
               max_attempts: 1
             )

    assert FakeAPI.state(fake).submit_count == 0
    assert FakeAPI.state(fake).create_count == 0
    assert FakeAPI.state(fake).validations == []
  end

  test "expired completion claims exhaust only their authorized budget and preserve the result" do
    # October 24: the generic lifetime cap cancelled a retained completed
    # workspace. Repeated process death must remain bounded without cancellation.
    {claim, fake} = completed_runner_wait!("completion-budget-crash")
    FakeAPI.update(fake, &Map.put(&1, :checkpoint_error, {:coop_unavailable, :checkpoint_store}))

    assert {:ok, {:blocked, _}} =
             Dispatcher.run_claim(claim,
               worker_ref: "completion-budget",
               executor_options: options(fake),
               max_attempts: 1
             )

    blocked = Repo.get!(Ryker.Work.Turn, claim.turn.id)
    blocked |> Ecto.Changeset.change(work_attempt_count: 8) |> Repo.update!()
    assert {:ok, _episode} = retry_inspected_work(claim)
    assert {:ok, first} = Custody.claim_next("completion-budget-crash", 60, :work)
    assert first.turn.work_attempt_count == 9
    assert first.turn.completion_retry_base_count == 8

    first.turn
    |> Ecto.Changeset.change(lease_expires_at: DateTime.add(DateTime.utc_now(), -60, :second))
    |> Repo.update!()

    assert {:ok, second} = Custody.claim_next("completion-budget-reclaimed", 60, :work)
    assert second.turn.work_attempt_count == 10
    assert second.turn.completion_retry_base_count == 8

    assert Dispatcher.run_claim(second,
             worker_ref: "completion-budget-reclaimed",
             executor_options:
               protocol_options(fake, %{get_turn: fn _ -> flunk("executor ran") end}),
             max_attempts: 1
           ) == {:ok, {:blocked, {:work_retry_exhausted, :attempts}}}

    stopped = Repo.get!(Ryker.Work.Turn, claim.turn.id)
    assert stopped.status == :blocked
    assert stopped.work_attempt_count == 10
    assert stopped.completion_retry_base_count == 8
    assert stopped.cancellation_intent == nil
    assert stopped.completion_receipt == blocked.completion_receipt
    assert stopped.candidate == blocked.candidate
    assert FakeAPI.state(fake).session["state"] == "open"
    assert FakeAPI.state(fake).cancel_keys == []
    assert FakeAPI.state(fake).submit_count == 0
    assert FakeAPI.state(fake).create_count == 0
  end

  # 2026-10-12 live: a Chat watch's deadline turn was bound to its session's placement, its
  # submit failed undelivered when the worker missed its polls and the placement ended, and
  # every later attempt derived the new placement's binding and stopped on
  # work_state_tools_binding_conflict. The person never heard the watch had ended. A turn
  # whose submit never reached a worker gave its old token to no model.
  test "a turn whose submit never reached a worker takes the current state tools binding" do
    claim = claim_episode!("unsent-rebind")
    stale = String.duplicate("e", 64)

    assert {:ok, _turn} =
             Custody.bind_state_tools(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               "https://ryker.example/v1/state-tools/mcp",
               stale
             )

    candidate = reply("Answered after its placement changed.")

    claim = %{claim | turn: Repo.get!(Ryker.Work.Turn, claim.turn.id)}
    {:ok, fake} = FakeAPI.start_link([candidate])

    run_options =
      options(fake)
      |> Keyword.put(:state_tools_endpoint, "https://ryker.example/v1/state-tools/mcp")
      |> Keyword.put(:state_tools_secret, Ryker.Secret.new("controller-state-tools-secret"))

    assert {:ok, %{status: :accepted}} = Executor.run(claim, run_options)

    [binding] = FakeAPI.state(fake).bindings
    persisted = Repo.get!(Ryker.Work.Turn, claim.turn.id)
    refute persisted.state_tools_token_sha256 == stale
    assert persisted.state_tools_token_sha256 == Crypto.sha256_hex(binding["token"])
  end

  # A placement change stopped a watch before it had a worker turn. A prepared
  # submit can outlive the controller even when its command was never recorded.
  test "a fenced submit missing from the operation journal takes the new binding once" do
    work = claim_with_bound_session!("prepared-rebind")
    endpoint = "https://ryker.example/v1/state-tools/mcp"
    stale = String.duplicate("e", 64)

    assert {:ok, _} =
             Custody.bind_state_tools(
               work.episode.id,
               work.turn.turn_ref,
               work.lease_ref,
               endpoint,
               stale
             )

    assert prepare_remote_operation(work, :submit_turn, turn_key(work), 1, fn -> :ok end) == :ok
    work = %{work | turn: Repo.reload!(work.turn)}
    {:ok, fake} = fake_for(work, [reply("Answered after the placement changed.")])

    binding = [
      state_tools_endpoint: endpoint,
      state_tools_secret: Ryker.Secret.new("controller-state-tools-secret")
    ]

    for {response, expected} <- [
          {{:ok, succeeded_operation("SubmitTurn", "turn", "already-submitted")},
           :work_state_tools_binding_conflict},
          {{:error, {:coop_unavailable, :timeout}}, {:coop_unavailable, :timeout}}
        ] do
      run = Keyword.merge(protocol_options(fake, %{operation_by_key: response}), binding)
      assert {:error, ^expected} = Executor.run(work, run)
      assert FakeAPI.state(fake).submit_count == 0
      assert Repo.reload!(work.turn).state_tools_token_sha256 == stale
    end

    run = Keyword.merge(options(fake), binding)
    assert {:ok, %{status: :accepted}} = Executor.run(work, run)
    assert FakeAPI.state(fake).submit_count == 1
    refute Repo.reload!(work.turn).state_tools_token_sha256 == stale
  end

  test "a completed writable session closed before checkpointing cannot be blindly replayed" do
    # The September 9 incident is already closed. Retrying would create a new
    # session without the stranded patch, so both UI and host must refuse it.
    {claim, _fake} = completed_runner_wait!("closed-checkpoint-recovery")
    source = "testdata/work/hosted-runner-waiting.json" |> File.read!() |> Jason.decode!()

    assert {:ok, _} =
             Custody.request_block(
               claim.episode.id,
               claim.episode.key,
               claim.turn.turn_ref,
               claim.lease_ref,
               source["last_error_detail"]
             )

    assert {:ok, stopping} = Custody.claim_next("closed-completion", 60, :work)

    assert {:ok, receipt} =
             Cancellation.terminal_receipt(
               claim.session.coop_session_id,
               claim.turn.coop_turn_id,
               "completed",
               nil,
               "closed",
               "ryker:work:cancel-close:#{claim.turn.id}:g1"
             )

    assert {:ok, _} =
             Custody.settle_cancellation(
               claim.episode.id,
               claim.episode.key,
               claim.turn.turn_ref,
               stopping.lease_ref,
               receipt
             )

    assert retry_inspected_work(claim) == {:error, :work_completed_workspace_recovery_required}

    assert Repo.get!(Ryker.Work.Turn, claim.turn.id).candidate == claim.turn.candidate

    # Eligibility follows the closed uncheckpointed workspace, not one exact
    # historical error string. Other finalization failures are just as stranded.
    Repo.get!(Ryker.Work.Turn, claim.turn.id)
    |> Ecto.Changeset.change(last_error_detail: "{:coop_unavailable, :checkpoint_store}")
    |> Repo.update!()

    assert {:ok, recovery} = FailureProjection.work(claim.episode.key)
    assert recovery.action == nil
    assert recovery.work_recovery.next_step =~ "restore the work"
    assert retry_inspected_work(claim) == {:error, :work_completed_workspace_recovery_required}
  end

  test "completed reconciliation retains its final activity without rerunning work" do
    # A completed state can be the first observation after restart. It still
    # owes the episode its final tool history, independently of checkpointing.
    {claim, fake} = completed_runner_wait!("completion-activity")

    event = %{
      "id" => "event:completion:1",
      "session_id" => claim.session.coop_session_id,
      "turn_id" => claim.turn.coop_turn_id,
      "sequence" => 1,
      "type" => "tool.completed",
      "version" => 1,
      "occurred_at" => DateTime.to_iso8601(@now),
      "payload" => %{"tool_call_id" => "tool:completion:1", "status" => "completed"}
    }

    FakeAPI.update(fake, &Map.put(&1, :activity_events, [event]))
    assert {:ok, %{status: :accepted}} = Executor.run(claim, options(fake))
    assert [%{kind: "tool.completed"}] = Activity.page_for_episode(claim.episode.id).events
    assert FakeAPI.state(fake).submit_count == 0
  end

  test "a saved result with failed delivery links to delivery recovery rather than work execution" do
    # Completion receipts remain as history after acceptance; they cannot own
    # the next failure or hide the actual delivery recovery page.
    {claim, fake} = completed_runner_wait!("completed-delivery-recovery")
    assert {:ok, %{status: :accepted}} = Executor.run(claim, options(fake))
    assert {:ok, delivery} = Custody.claim_next("failed-completed-delivery", 60, :delivery)

    assert {:ok, _} =
             Custody.block_delivery(
               delivery.episode.id,
               delivery.turn.turn_ref,
               delivery.lease_ref,
               "slack_unavailable",
               "unavailable"
             )

    assert {:ok, detail} = EpisodeProjection.fetch(claim.episode.key)
    assert detail.trace.stopped.headline == "The reply could not be delivered"

    assert detail.trace.stopped.href ==
             "/failures/delivery/" <> delivery.turn.id

    assert FailureProjection.work(claim.episode.key) == :not_found

    assert {:ok, _} =
             FailureProjection.fetch("delivery", delivery.turn.delivery_ref)
  end

  test "custody refuses a recovery confirmation after the stopped turn changes" do
    # A browser check alone cannot fence a concurrent retry between inspection
    # and the locked mutation. The old save-only confirmation must stay inert.
    {claim, fake} = completed_runner_wait!("stale-completion-confirmation")
    FakeAPI.update(fake, &Map.put(&1, :checkpoint_error, {:coop_unavailable, :checkpoint_store}))

    assert {:ok, {:blocked, _}} =
             Dispatcher.run_claim(claim,
               worker_ref: "stale-confirmation",
               executor_options: options(fake),
               max_attempts: 1
             )

    fingerprint = Repo.get!(Ryker.Work.Turn, claim.turn.id) |> Custody.recovery_fingerprint()
    assert {:ok, _} = Custody.retry_blocked(claim.episode.key, fingerprint)
    assert {:ok, next} = Custody.claim_next("changed-completion", 60, :work)

    # An explicit retry now owns a fresh bounded finalization budget. Its
    # transient failure may retry once, without resetting that budget again.
    assert Dispatcher.run_claim(next,
             worker_ref: "stale-confirmation",
             executor_options: options(fake),
             max_attempts: 2
           ) == {:ok, {:deferred, {:coop_unavailable, :checkpoint_store}}}

    deferred = Repo.get!(Ryker.Work.Turn, claim.turn.id)
    assert deferred.completion_retry_base_count == 1

    deferred
    |> Ecto.Changeset.change(next_attempt_at: DateTime.add(DateTime.utc_now(), -60, :second))
    |> Repo.update!()

    assert {:ok, final} = Custody.claim_next("completion-budget-last", 60, :work)
    assert final.turn.completion_retry_base_count == 1
    assert final.turn.work_attempt_count == 3

    assert {:ok, {:blocked, _}} =
             Dispatcher.run_claim(final,
               worker_ref: "stale-confirmation",
               executor_options: options(fake),
               max_attempts: 2
             )

    assert Custody.retry_blocked(claim.episode.key, fingerprint) ==
             {:error, :work_recovery_changed}

    assert Repo.get!(Ryker.Work.Turn, claim.turn.id).status == :blocked
    assert FakeAPI.state(fake).submit_count == 0
  end

  test "invalid executor settings cannot cancel a previously completed worker" do
    # Configuration is validated before the completion-only executor branch;
    # its failure must not slip back into the destructive generic stop path.
    {claim, fake} = completed_runner_wait!("completion-invalid-settings")
    FakeAPI.update(fake, &Map.put(&1, :checkpoint_error, {:coop_unavailable, :checkpoint_store}))

    assert {:ok, {:blocked, _}} =
             Dispatcher.run_claim(claim,
               worker_ref: "completion-settings",
               executor_options: options(fake),
               max_attempts: 1
             )

    assert {:ok, _} = retry_inspected_work(claim)
    assert {:ok, resumed} = Custody.claim_next("completion-settings-resume", 60, :work)

    assert {:ok, {:blocked, _}} =
             Dispatcher.run_claim(resumed,
               worker_ref: "completion-settings",
               executor_options: Keyword.put(options(fake), :max_block_ms, -1)
             )

    turn = Repo.get!(Ryker.Work.Turn, claim.turn.id)
    assert turn.status == :blocked
    assert turn.cancellation_intent == nil
    assert FakeAPI.state(fake).cancel_keys == []
  end

  test "a work executor without an explicit Coop adapter refuses before Coop" do
    # A missing adapter used to fall back to the local Unix-socket client, which
    # is eval-only and left the release: the executor must refuse the claim
    # before creating a session, not fail at its first Coop call.
    claim = claim_episode!("no-adapter")
    {:ok, fake} = FakeAPI.start_link([reply("Investigation complete.")])

    assert Executor.run(claim, Keyword.delete(options(fake), :api)) ==
             {:error, {:invalid_work_executor, :options}}

    assert Executor.run(claim, Keyword.put(options(fake), :api, nil)) ==
             {:error, {:invalid_work_executor, :api}}

    assert Repo.get!(Ryker.Work.Turn, claim.turn.id).status == :pending
    assert FakeAPI.state(fake).create_count == 0
  end

  test "confirmed completion is durable before fallible host finalization starts" do
    # A process crash between remote completion and checkpointing must not erase
    # the fence that prevents workspace replacement and model replay on restart.
    {claim, fake} = completed_runner_wait!("completion-crash-fence")
    marker = make_ref()

    overrides = %{
      get_turn: fn fallback ->
        Process.put(marker, true)
        fallback.()
      end,
      get_session: fn fallback ->
        if Process.get(marker) do
          turn = Repo.get!(Ryker.Work.Turn, claim.turn.id)
          assert is_map(turn.completion_receipt)
          assert turn.completion_receipt["candidate_sha256"] == claim.turn.candidate_sha256
          raise "Simulated host finalization crash"
        end

        fallback.()
      end
    }

    assert_raise RuntimeError, "Simulated host finalization crash", fn ->
      Executor.run(claim, protocol_options(fake, overrides))
    end

    assert Repo.get!(Ryker.Work.Turn, claim.turn.id).cancellation_intent == nil
  end

  test "completion recovery cannot replace a lost worker or reenter candidate validation" do
    # Once completion is confirmed, even an unavailable/changed remote must not
    # send the retained answer back through model execution or provider repair.
    for failure <- [:connection, :placement, :state, :receipt] do
      {claim, fake} = completed_runner_wait!("completion-fence-#{failure}")

      FakeAPI.update(
        fake,
        &Map.put(&1, :checkpoint_error, {:coop_unavailable, :checkpoint_store})
      )

      assert {:ok, {:blocked, _}} =
               Dispatcher.run_claim(claim,
                 worker_ref: "completion-fence",
                 executor_options: options(fake),
                 max_attempts: 1
               )

      # The recovery page explains a stopped completion from this code alone;
      # a constant here left the reason only inside the inspected detail.
      blocked = Repo.get!(Ryker.Work.Turn, claim.turn.id)
      assert blocked.status == :blocked
      assert blocked.last_error_code == "coop_unavailable"

      assert {:ok, _} = retry_inspected_work(claim)
      assert {:ok, resumed} = Custody.claim_next("completion-fence-resume", 60, :work)
      proof = resumed.turn.completion_receipt

      executor_options =
        case failure do
          :connection ->
            protocol_options(fake, %{get_session: {:error, {:coop_unavailable, :offline}}})

          :placement ->
            protocol_options(fake, %{
              get_session: {:error, {:coop_session_replacement_required, resumed.session.id, 1}}
            })

          :state ->
            FakeAPI.update(fake, fn state ->
              %{state | turn: Map.put(state.turn, "state", "running")}
            end)

            options(fake)

          :receipt ->
            FakeAPI.update(fake, fn state ->
              %{state | turn: Map.put(state.turn, "validation_receipt", "validation:changed")}
            end)

            options(fake)
        end

      assert {:error, {:work_completion_blocked, ^proof, _}} =
               Executor.run(resumed, executor_options)

      assert FakeAPI.state(fake).create_count == 0
      assert FakeAPI.state(fake).submit_count == 0
      assert FakeAPI.state(fake).validations == []
      # Leave each failed test item parked before claiming the next fixture.
      assert {:ok, _} =
               Custody.block_completion(
                 resumed.episode.id,
                 resumed.turn.turn_ref,
                 resumed.lease_ref,
                 proof,
                 "work_completion_blocked",
                 "Worker unavailable."
               )
    end
  end

  test "a completed turn retains exact measured usage timing and effective target" do
    claim = claim_episode!("usage")

    {:ok, fake} =
      FakeAPI.start_link([reply("Measured investigation complete.")],
        session_target: "claude:opus/high@work",
        turn_queued_at: "2026-08-28T11:59:50Z",
        turn_started_at: "2026-08-28T11:59:55Z",
        turn_finished_at: "2026-08-28T12:00:00Z",
        turn_usage: %{
          "cached_input_tokens" => 800,
          "cost_recorded" => true,
          "cost_usd" => 0.0125,
          "input_tokens" => 1_200,
          "output_tokens" => 300,
          "reasoning_tokens" => 25
        }
      )

    assert {:ok, %{status: :accepted, turn: turn}} = Executor.run(claim, options(fake))
    assert turn.execution_target == "claude:opus/high@work"
    assert turn.usage_input_tokens == 1_200
    assert turn.usage_cached_input_tokens == 800
    assert turn.usage_output_tokens == 300
    assert turn.usage_reasoning_tokens == 25
    assert Decimal.equal?(turn.usage_cost_usd, Decimal.new("0.0125"))
    assert turn.usage_cost_recorded
    assert turn.usage_queued_ms == 5_000
    assert turn.usage_provider_ms == 5_000
    assert turn.usage_host_ms >= 0
    assert turn.remote_queued_at == ~U[2026-08-28 11:59:50.000000Z]
    assert turn.remote_started_at == ~U[2026-08-28 11:59:55.000000Z]
    assert turn.remote_finished_at == ~U[2026-08-28 12:00:00.000000Z]
  end

  test "a provider that reports no usage remains explicitly unmeasured" do
    claim = claim_episode!("usage-unmeasured")
    {:ok, fake} = FakeAPI.start_link([reply("Unmeasured investigation complete.")])

    assert {:ok, %{status: :accepted, turn: turn}} = Executor.run(claim, options(fake))
    assert is_nil(turn.usage_input_tokens)
    assert is_nil(turn.usage_cost_recorded)
    assert is_nil(turn.usage_queued_ms)
  end

  # QA, 2026-09-25: asked "what does this system do?" in Chat, with no Slack,
  # GitHub or Emisar connected, the model answered that "Slack lookup tools are
  # available" and that "the host controls its access": it could only guess
  # what was connected from tool names. The work context now says it.
  test "the work context says what Ryker can reach from this conversation" do
    claim = claim_episode!("connected-context")
    {:ok, fake} = FakeAPI.start_link([reply("Nothing is connected yet.")])

    run_options = Keyword.put(options(fake), :connected, %{github: false, slack: false})
    assert {:ok, %{status: :accepted}} = Executor.run(claim, run_options)

    [submitted] = FakeAPI.state(fake).submissions
    work = submitted.prompt |> Jason.decode!() |> Map.fetch!("work")

    assert work["connected"] == %{
             "emisar" => false,
             "github" => false,
             "repositories" => [],
             "slack" => false
           }

    # The environment's repositories, the one this work changes first, and its
    # Emisar account.
    session = %{
      claim.session
      | emisar_connection_ref: "production",
        repository_context: %{
          "context_ref" => "production",
          "parallel_goal_limit" => 2,
          "primary_repository" => "ryker",
          "read_only_repositories" => ["docs"]
        }
    }

    assert {:ok, submission} =
             Inspectors.submission(%{claim | session: session},
               connected: %{github: true, slack: false}
             )

    assert %{"emisar" => true, "github" => true, "repositories" => ["ryker", "docs"]} =
             submission["context"]["connected"]

    # Nothing is claimed when the running system did not say.
    unsaid = claim_episode!("connected-context-unsaid")
    {:ok, fake} = FakeAPI.start_link([reply("Done.")])
    assert {:ok, %{status: :accepted}} = Executor.run(unsaid, options(fake))
    [submitted] = FakeAPI.state(fake).submissions
    refute Map.has_key?(Jason.decode!(submitted.prompt)["work"], "connected")
  end

  test "one Work session freezes and sends its dedicated state-tools binding" do
    claim = claim_episode!("state-tools-binding")
    candidate = reply("Bound work complete.")

    {:ok, fake} = FakeAPI.start_link([candidate])

    run_options =
      options(fake)
      |> Keyword.put(:state_tool_capabilities, [:schedules])
      |> Keyword.put(:state_tools_endpoint, "https://ryker.example/v1/state-tools/mcp")
      |> Keyword.put(:state_tools_secret, Ryker.Secret.new("controller-state-tools-secret"))

    assert {:ok, %{status: :accepted}} = Executor.run(claim, run_options)

    state = FakeAPI.state(fake)
    assert [binding] = state.bindings
    assert binding["endpoint"] == "https://ryker.example/v1/state-tools/mcp"
    assert Regex.match?(~r/\A[0-9a-f]{64}[A-Za-z0-9_-]{43}\z/, binding["token"])
    assert StateBinding.scope_matches?(binding["token"], StateBinding.local_scope(claim.session))

    persisted = Repo.get!(Ryker.Work.Turn, claim.turn.id)
    assert persisted.state_tools_endpoint == binding["endpoint"]

    assert persisted.state_tools_token_sha256 ==
             Crypto.sha256_hex(binding["token"])

    [submitted] = state.submissions
    assert submitted.controller_tools == binding
    tool_names = submitted.prompt |> Jason.decode!() |> get_in(["work", "controller_tools"])
    refute "wait_for" in tool_names
    assert "propose_automation" in tool_names
  end

  # 2026-11-19: a verified rebase spent its two remaining answer attempts on
  # the missing validate_final receipt. The commit and eleven passing tests
  # never reached publication. These are the retained, pseudonymized answers.
  test "a valid submitted answer finishes without a model-side validation call" do
    claim = claim_episode!("host-final-validation")
    fixture = File.read!("test/fixtures/work/rebase_final_candidates.json") |> Jason.decode!()
    candidate = Enum.at(fixture["candidates"], 1)

    {:ok, fake} =
      FakeAPI.start_link([candidate, candidate],
        on_validation_reject: &flunk("valid completed work was rejected: #{inspect(&1)}")
      )

    run_options =
      options(fake)
      |> Keyword.put(:state_tools_endpoint, "https://ryker.example/v1/state-tools/mcp")
      |> Keyword.put(:state_tools_secret, Ryker.Secret.new("controller-state-tools-secret"))

    assert {:ok, %{status: :accepted, turn: turn}} = Executor.run(claim, run_options)
    assert turn.candidate == candidate
    assert Enum.map(FakeAPI.state(fake).validations, & &1.verdict) == [:accept]
    assert FakeAPI.state(fake).submit_count == 1
  end

  test "the exact authenticated input artifact reaches Coop from durable custody" do
    data = "Slack attachment bytes"

    assert {:ok, artifact} =
             Artifacts.put(%{
               data: data,
               media_type: "text/plain",
               name: "diagnostic.txt",
               source_kind: "slack",
               source_ref: "T123:F-executor"
             })

    claim =
      claim_episode!("artifact-submit", %{
        "files" => [
          %{
            "artifact_ref" => artifact.ref,
            "media_type" => artifact.media_type,
            "name" => artifact.name,
            "sha256" => artifact.sha256,
            "status" => "available"
          }
        ],
        "text" => "Inspect this diagnostic."
      })

    {:ok, fake} = fake_for(claim, [reply("The diagnostic is healthy.")])
    assert {:ok, %{status: :accepted}} = Executor.run(claim, options(fake))

    assert [%{artifacts: [submitted]}] = FakeAPI.state(fake).submissions
    assert submitted["data"] == data
    assert submitted["sha256"] == artifact.sha256

    persisted = Ryker.Repo.get!(Ryker.Work.Turn, claim.turn.id)
    assert persisted.submission["input_artifact_refs"] == [artifact.ref]
  end

  test "a referenced Coop output artifact is verified and retained before delivery custody" do
    data = <<137, 80, 78, 71, 13, 10, 26, 10, "generated-chart">>
    sha256 = digest(data)
    artifact_ref = "artifact_#{binary_part(sha256, 0, 24)}"

    metadata = %{
      "bytes" => byte_size(data),
      "id" => artifact_ref,
      "media_type" => "image/png",
      "name" => "service-load.png",
      "sha256" => sha256
    }

    remote = Map.put(metadata, "data", data)
    claim = claim_episode!("output-artifact")

    candidate =
      Jason.encode!(%{
        "decision_reason" => nil,
        "delivery" => "reply",
        "message" => "The requested chart is attached.",
        "outcome" => %{
          "artifact_refs" => [artifact_ref],
          "record_refs" => [],
          "state" => "complete"
        }
      })

    {:ok, fake} =
      FakeAPI.start_link([candidate],
        output_artifact_metadata: [metadata],
        output_artifacts: %{artifact_ref => remote}
      )

    assert {:ok, %{status: :accepted, turn: turn}} = Executor.run(claim, options(fake))
    assert turn.status == :delivery_pending

    assert {:ok, [stored]} =
             Outputs.fetch_many(turn.id, [artifact_ref])

    assert stored.data == data
    assert stored.name == "service-load.png"
    assert stored.sha256 == sha256
  end

  test "a generated filename is repaired to Coop's durable artifact reference in the same turn" do
    # A real image turn produced valid bytes, but the model only knew the saved
    # filename. Three generic semantic rejections then exhausted the turn even
    # though Coop had already issued the durable artifact identity.
    data = <<137, 80, 78, 71, 13, 10, 26, 10, "handoff-chart">>
    sha256 = digest(data)
    artifact_ref = "artifact_#{binary_part(sha256, 0, 24)}"

    metadata = %{
      "bytes" => byte_size(data),
      "id" => artifact_ref,
      "media_type" => "image/png",
      "name" => "handoff-summary.png",
      "sha256" => sha256
    }

    filename_candidate =
      reply("The requested chart is attached.")
      |> Jason.decode!()
      |> put_in(["outcome", "artifact_refs"], ["handoff-summary.png"])
      |> Jason.encode!()

    reference_candidate =
      reply("The requested chart is attached.")
      |> Jason.decode!()
      |> put_in(["outcome", "artifact_refs"], [artifact_ref])
      |> Jason.encode!()

    claim = claim_episode!("output-artifact-filename-repair")

    {:ok, fake} =
      fake_for(claim, [filename_candidate, reference_candidate],
        output_artifact_metadata: [metadata],
        output_artifacts: %{artifact_ref => Map.put(metadata, "data", data)}
      )

    run_options =
      options(fake)
      |> Keyword.put(:state_tools_endpoint, "https://ryker.example/v1/state-tools/mcp")
      |> Keyword.put(:state_tools_secret, Ryker.Secret.new("controller-state-tools-secret"))

    assert {:ok, %{status: :accepted, turn: turn}} = Executor.run(claim, run_options)
    assert Enum.map(FakeAPI.state(fake).validations, & &1.verdict) == [:reject, :accept]

    assert FakeAPI.state(fake).validations |> hd() |> Map.fetch!(:violations) |> hd() =~
             artifact_ref

    assert {:ok, [_stored]} = Outputs.fetch_many(turn.id, [artifact_ref])
  end

  test "output artifact custody rejects missing, malformed, and crossed remote bytes" do
    data = <<137, 80, 78, 71, 13, 10, 26, 10, "generated-chart">>
    sha256 = digest(data)
    artifact_ref = "artifact_#{binary_part(sha256, 0, 24)}"

    metadata = %{
      "bytes" => byte_size(data),
      "id" => artifact_ref,
      "media_type" => "image/png",
      "name" => "service-load.png",
      "sha256" => sha256
    }

    candidate =
      Jason.encode!(%{
        "decision_reason" => nil,
        "delivery" => "reply",
        "message" => "The requested chart is attached.",
        "outcome" => %{
          "artifact_refs" => [artifact_ref],
          "record_refs" => [],
          "state" => "complete"
        }
      })

    cases = [
      {:crossed_identity, Map.put(Map.put(metadata, "data", data), "id", "artifact_other"),
       {:coop_protocol_error, :output_artifact_identity}},
      {:malformed_payload, Map.put(metadata, "data", 42),
       {:coop_protocol_error, :output_artifact}},
      {:missing_payload, nil, {:coop_error, 404, "artifact_not_found", "artifact not found"}}
    ]

    Enum.each(cases, fn {suffix, remote, expected_error} ->
      claim = claim_episode!("output-artifact-#{suffix}")
      artifacts = if is_nil(remote), do: %{}, else: %{artifact_ref => remote}

      {:ok, fake} =
        fake_for(claim, [candidate],
          output_artifact_metadata: [metadata],
          output_artifacts: artifacts
        )

      # A completed provider turn must remain recoverable even when its output
      # artifact fails validation. The unsafe bytes are still rejected exactly.
      assert {:error, {:work_completion_blocked, proof, ^expected_error}} =
               Executor.run(claim, options(fake))

      assert proof["candidate_sha256"] == digest(candidate)

      assert Outputs.fetch_many(claim.turn.id, [artifact_ref]) ==
               {:error, :work_output_artifact_not_found}
    end)

    missing_metadata = claim_episode!("output-artifact-missing-metadata")

    {:ok, fake} =
      fake_for(missing_metadata, [candidate],
        output_artifact_metadata: [metadata],
        output_artifacts: %{artifact_ref => Map.put(metadata, "data", data)}
      )

    strip_metadata = fn fallback ->
      {:ok, response} = fallback.()
      {:ok, update_in(response, ["turn"], &Map.put(&1, "output_artifacts", []))}
    end

    assert {:error,
            {:work_completion_blocked, _proof,
             {:coop_protocol_error, :accepted_artifact_metadata}}} =
             Executor.run(
               missing_metadata,
               protocol_options(fake, %{validate_candidate: strip_metadata})
             )
  end

  test "an approval resolved before validation refreshes custody without rejecting the model" do
    # Approval arrived during completion review. Its now-answered record was
    # reported as nonexistent and spent an otherwise valid answer's attempts.
    claim = bound_turn!("approval-arrived-during-review")

    run =
      "testdata/emisar/run_action_pending_approval.json"
      |> File.read!()
      |> Jason.decode!()
      |> Map.fetch!("runs")
      |> hd()

    payload =
      run
      |> Map.take(~w(action_id operation_id pack_ref run_id runner_ref status))
      |> Map.merge(%{
        "approval_url" => run["approval"]["url"],
        "request_id" => run["approval"]["request_id"],
        "expires_at" => DateTime.to_iso8601(DateTime.add(Repo.now!(), 1, :day))
      })

    ref = "record:emisar_approval:" <> String.replace(Ecto.UUID.generate(), "-", "")
    assert {:ok, prepared} = Ryker.Emisar.ApprovalContract.prepare(payload, ref)

    approval =
      %{
        id: Ecto.UUID.generate(),
        episode_id: claim.episode.id,
        turn_id: claim.turn.id,
        ref: ref,
        kind: "emisar_approval",
        operation_id: "approval-race",
        status: :open,
        payload: prepared.payload,
        continuation: prepared.continuation,
        payload_fingerprint: CanonicalJSON.digest(prepared.payload)
      }
      |> Record.Changeset.insert(Repo.now!())
      |> Repo.insert!()

    captured =
      "test/ryker/emisar/fixtures/approval_finished_before_result.json"
      |> File.read!()
      |> Jason.decode!()

    candidate =
      captured["recorded_result"]
      |> Jason.decode!()
      |> put_in(["outcome", "record_refs"], [approval.ref])
      |> Jason.encode!()

    assert {:ok, turn} =
             Custody.stage_candidate(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               nil,
               nil,
               candidate,
               digest(candidate),
               1
             )

    # Match production's database clock; Ecto's host clock can lag the
    # candidate receipt and invert these two events even on one machine.
    approval |> Record.Changeset.answer(Repo.now!()) |> Repo.update!()

    settings = %{
      validation_context: fn current ->
        Ryker.Work.ValidationContext.build(current.episode, current.turn)
      end
    }

    assert Ryker.Work.Executor.Validation.ensure_validation_intent(
             %{claim | turn: turn},
             digest(candidate),
             1,
             [],
             settings
           ) == {:error, :work_wait_state_changed}

    assert Repo.get!(Ryker.Work.Turn, turn.id).validation_intent == nil
    assert Repo.get!(Ryker.Work.Turn, turn.id).validation_history == []
    assert Repo.get!(Record, approval.id).status == :answered

    settings = %{
      validation_context: fn current ->
        Ryker.Work.ValidationContext.build(current.episode, current.turn)
      end
    }

    # An already-answered reference is not this race. It must not let an
    # invalid candidate buy itself fresh model turns indefinitely.
    response = Repo.one!(Ryker.Work.CandidateResponse.Query.current_attempt(turn))

    Repo.get!(Record, approval.id)
    |> Ecto.Changeset.change(updated_at: DateTime.add(response.recorded_at, -1, :second))
    |> Repo.update!()

    assert {:ok, checked} =
             Ryker.Work.Executor.Validation.ensure_validation_intent(
               %{claim | turn: turn},
               digest(candidate),
               1,
               [],
               settings
             )

    assert checked.turn.validation_intent["verdict"] == "reject"
  end

  test "a semantic rejection repairs in the same Coop turn and keeps one accepted result" do
    # Production had 98 correction events across 41 recent episodes; the host
    # must return useful violations without starting another model session.
    claim = claim_episode!("same-turn-repair")

    {:ok, fake} =
      FakeAPI.start_link([
        silent("No reply is needed."),
        reply("I checked the request and here is the answer.")
      ])

    assert {:ok, execution} = Executor.run(claim, options(fake))
    assert execution.status == :accepted

    assert execution.turn.delivery_document["message"] ==
             "I checked the request and here is the answer."

    state = FakeAPI.state(fake)
    assert state.create_count == 1
    assert state.submit_count == 1
    assert Enum.map(state.validations, & &1.verdict) == [:reject, :accept]

    assert state.validations |> hd() |> Map.fetch!(:violations) |> hd() =~
             "explicit human request"
  end

  test "an unrenderable Slack result repairs in the same Coop turn before delivery custody" do
    claim = claim_episode!("slack-presentation-repair")

    refs =
      Enum.map(1..21, fn index ->
        assert {:ok, record} =
                 Records.create(
                   Records.token(claim.turn),
                   "presentation-offer-#{index}",
                   "memory_offer",
                   %{
                     "expires_in" => "30d",
                     "kind" => "alias",
                     "repository" => nil,
                     "scope" => "conversation",
                     "subject" => "Service #{index}",
                     "value" => "A proposed service alias.",
                     "visibility" => "conversation"
                   }
                 )

        record.ref
      end)

    {:ok, fake} =
      FakeAPI.start_link([
        reply_with_records("This result is too large for Slack.", refs),
        reply("The bounded result is ready.")
      ])

    assert {:ok, %{status: :accepted, turn: turn}} = Executor.run(claim, options(fake))
    assert turn.delivery_document["message"] == "The bounded result is ready."

    state = FakeAPI.state(fake)
    assert Enum.map(state.validations, & &1.verdict) == [:reject, :accept]

    violation = state.validations |> hd() |> Map.fetch!(:violations) |> hd()
    assert violation =~ "cannot be rendered safely"
    assert violation =~ "invalid_slack_render"

    assert state.submit_count == 1
  end

  test "shadow execution submits an observe-only schema and settles without repair" do
    claim = claim_episode!("shadow-observe-only", nil, :shadow)

    {:ok, fake} =
      FakeAPI.start_link([
        silent("Would retain the read-only assessment without posting.")
      ])

    assert {:ok, execution} = Executor.run(claim, options(fake))
    assert execution.status == :accepted
    assert execution.episode.execution_mode == :shadow
    assert execution.episode.state == :complete
    assert execution.turn.status == :settled
    assert execution.turn.delivery_ref == nil

    state = FakeAPI.state(fake)
    assert state.create_count == 1
    assert state.submit_count == 1
    assert Enum.map(state.validations, & &1.verdict) == [:accept]

    [submission] = state.submissions
    assert submission.schema == Final.json_schema(:shadow)
    assert submission.prompt =~ "This is an observe-only evaluation"
    refute submission.prompt =~ ~s("execution_mode":"shadow")
  end

  test "a valid answer is accepted without starting an independent reviewer even for a frozen old briefing" do
    # The extra model could reject a genuine human approval wait and force
    # work/replies that the worker could not usefully perform (2026-10-27).
    claim = claim_episode!("no-completion-review")
    {:ok, submission} = Inspectors.submission(claim)
    submission = put_in(submission, ["context", "completion_review_required"], true)

    {:ok, turn} =
      Custody.freeze_submission(
        claim.episode.id,
        claim.turn.turn_ref,
        claim.lease_ref,
        submission
      )

    claim = %{claim | turn: turn}
    {:ok, fake} = fake_for(claim, [captured_complete_reply()])

    assert {:ok, %{status: :accepted}} = Executor.run(claim, options(fake))
    assert Repo.aggregate(Ryker.Work.CompletionReview.Run, :count) == 0
    assert FakeAPI.state(fake).create_count == 1
    assert FakeAPI.state(fake).submit_count == 1
    assert Enum.map(FakeAPI.state(fake).validations, & &1.verdict) == [:accept]
  end

  test "an open required goal is corrected in the same turn instead of failing finalization" do
    # run_dab83e5b spent 43 finalization attempts because a required goal was
    # still open. The validator must give the model an actionable correction
    # before Coop accepts the result, while retaining the same logical turn.
    claim = claim_episode!("open-required-goal")
    token = Records.token(claim.turn)

    assert {:ok, _goal} =
             Records.create(token, "goal-check-workers", "goal", %{
               "authority" => "read_only",
               "completion_contract" => "A current worker observation is recorded.",
               "id" => "check-workers",
               "kind" => "check",
               "requested_outcome" => "Check worker health",
               "required" => true,
               "stage" => "self_review"
             })

    assert {:ok, question} =
             Records.create(token, "question-worker-signal", "input_request", %{
               "choices" => ["Provide metric source", "Stop"],
               "question" => "Which worker-health source should I inspect?"
             })

    waiting =
      Jason.encode!(%{
        "decision_reason" => nil,
        "delivery" => "reply",
        "message" => "Which worker-health source should I inspect?",
        "outcome" => %{
          "artifact_refs" => [],
          "record_refs" => [question.ref],
          "state" => "waiting_for_input"
        }
      })

    {:ok, fake} = FakeAPI.start_link([reply("Everything is complete."), waiting])

    assert {:ok, %{status: :accepted, turn: turn}} = Executor.run(claim, options(fake))
    assert turn.delivery_document["outcome"]["state"] == "waiting_for_input"

    state = FakeAPI.state(fake)
    assert state.create_count == 1
    assert state.submit_count == 1
    assert Enum.map(state.validations, & &1.verdict) == [:reject, :accept]

    violations = state.validations |> hd() |> Map.fetch!(:violations)
    assert Enum.any?(violations, &String.contains?(&1, "check-workers"))
    assert Enum.any?(violations, &String.contains?(&1, "update_goal"))
  end

  test "an omitted durable wait is repaired in the same Coop turn" do
    # A real model-world run created a wait and then returned complete without
    # its ref. Accepting that candidate completed the episode but left the wait
    # open forever, so retention could never discard the Coop workspace.
    claim = claim_episode!("omitted-durable-wait")

    assert {:ok, wait} =
             Records.create(Records.token(claim.turn), "verify-rollout", "event_wait", %{
               "deadline_at" => "2099-08-28T12:30:00.000000Z",
               "event_matcher" => %{"revision" => "756bb648", "state" => "verification_due"},
               "kind" => "deployment_health",
               "verification" => "Verify Airflow revision 756bb648."
             })

    waiting =
      Jason.encode!(%{
        "decision_reason" => nil,
        "delivery" => "reply",
        "message" => "I will verify revision 756bb648 after the observation window.",
        "outcome" => %{
          "artifact_refs" => [],
          "record_refs" => [wait.ref],
          "state" => "waiting_for_event"
        }
      })

    {:ok, fake} = FakeAPI.start_link([reply("The rollout is complete."), waiting])

    assert {:ok, %{status: :accepted, turn: turn}} = Executor.run(claim, options(fake))
    assert turn.delivery_document["outcome"]["state"] == "waiting_for_event"
    assert turn.delivery_document["outcome"]["record_refs"] == [wait.ref]

    state = FakeAPI.state(fake)
    assert state.submit_count == 1
    assert Enum.map(state.validations, & &1.verdict) == [:reject, :accept]

    assert state.validations |> hd() |> Map.fetch!(:violations) |> hd() =~
             "Open durable waits cannot be abandoned"
  end

  test "an unfinished writable answer is corrected before an oversized working copy can strand it" do
    # A finished verification report sat unsent after Coop refused to save its
    # working copy with more than 4,096 untracked files. Correct the candidate
    # while the same model turn can still put its scratch files outside the copy.
    claim = claim_episode!("unfinished-checkpoint-file-limit")
    offer_ref = "record:task_offer:unfinished-checkpoint"
    task = %{"offer_ref" => offer_ref, "title" => "Verify the candidate"}
    claim = %{claim | session: task_session!(claim.session, "ryker", task)}

    assert {:ok, question} =
             Records.create(Records.token(claim.turn), "checkpoint-input", "input_request", %{
               "choices" => ["Resume in a Docker-capable workspace", "Stop"],
               "question" =>
                 "Can this task resume in a Docker-capable workspace to finish validation?"
             })

    recorded = "testdata/work/hosted-runner-waiting.json" |> File.read!() |> Jason.decode!()

    candidate =
      recorded["candidate"]
      |> put_in(["outcome", "record_refs"], [question.ref])
      |> Jason.encode!()

    paths = for index <- 1..4_096, do: %{"path" => "scratch/#{index}", "status" => "??"}
    extra = %{"path" => "scratch/overflow", "status" => "??"}
    queue = %{"path" => ".agent/tasks/.coop-queue.json", "status" => "??"}

    task_file = %{
      "path" => ".agent/tasks/01_ready/task:checkpoint/notes/wait.md",
      "status" => "??"
    }

    {:ok, fake} =
      FakeAPI.start_link([candidate, candidate],
        workspace_task: %{
          "offer_ref" => offer_ref,
          "id" => "task:checkpoint",
          "queue_id" => "queue:checkpoint",
          "task_id" => "task:checkpoint",
          "draft_sha256" => String.duplicate("d", 64)
        },
        changes: [
          FakeAPI.initial_changes(),
          workspace_changes(untracked: [queue, task_file, extra | paths]),
          workspace_changes(untracked: [queue, task_file | paths])
        ]
      )

    assert {:ok, %{status: :accepted, turn: turn}} = Executor.run(claim, options(fake))
    assert turn.delivery_document["outcome"]["state"] == "waiting_for_input"
    assert turn.candidate_attempt == 2
    state = FakeAPI.state(fake)
    assert state.submit_count == 1
    assert Enum.map(state.validations, & &1.verdict) == [:reject, :accept]
    assert [%{violations: [correction]} | _] = state.validations
    assert correction =~ "4096"
    assert correction =~ "untracked"
    assert [key] = state.checkpoint_keys
    assert key =~ ":a2:"
  end

  test "verification recovers from a file-limit refusal without waiving its source check" do
    # Coop's fenced verification digest also uses the file-count limit. It can
    # refuse before it has returned any changes for Ryker to count.
    assert_verified_overflow("checkpoint contains too many untracked files", "untracked files")
  end

  test "correcting an oversized path list still requires the exact submitted source" do
    assert_verified_overflow(
      "checkpoint untracked path list exceeds its bound",
      "untracked paths"
    )
  end

  defp assert_verified_overflow(detail, expected) do
    claim = claim_episode!("fenced-verification-checkpoint-file-limit")
    offer_ref = "operator-fleet-job:checkpoint-verification"
    source_digest = digest("submitted source")

    task = %{
      "offer_ref" => offer_ref,
      "purpose" => "verification",
      "title" => "Verify the submitted candidate",
      "verification_input_sha256" => source_digest
    }

    claim = %{claim | session: task_session!(claim.session, "ryker", task)}
    candidate = captured_complete_reply()

    refusal = {:error, {:coop_error, 409, "invalid_session_state", detail}}

    changed_source =
      Map.put(workspace_changes([]), "working_source_digest", digest("changed source"))

    verified_source = Map.put(workspace_changes([]), "working_source_digest", source_digest)

    {:ok, fake} =
      FakeAPI.start_link([candidate, candidate, candidate],
        workspace_task: %{
          "offer_ref" => offer_ref,
          "id" => "task:verification",
          "queue_id" => "queue:verification",
          "task_id" => "task:verification",
          "draft_sha256" => String.duplicate("d", 64)
        },
        changes: [refusal, changed_source, verified_source]
      )

    assert {:ok, %{status: :accepted, turn: turn}} = Executor.run(claim, options(fake))

    assert turn.candidate_attempt == 3
    state = FakeAPI.state(fake)
    assert state.submit_count == 1

    assert state.verification_requests ==
             List.duplicate({state.session["id"], state.turn["id"], digest(candidate)}, 3)

    assert [overflow, changed, %{verdict: :accept}] = state.validations
    assert overflow.verdict == :reject
    assert Enum.any?(overflow.violations, &String.contains?(&1, expected))
    assert changed.verdict == :reject

    assert Enum.any?(
             changed.violations,
             &String.contains?(&1, "Restore the submitted working copy")
           )

    assert [key] = state.checkpoint_keys
    assert key =~ ":a3:"
  end

  test "uncommitted engineering work is corrected and committed in the same Coop turn" do
    # A completion claim must not escape while intended repository changes are
    # still staged, unstaged, untracked, or conflicted. The correction belongs
    # to the same logical Coop turn so the workspace and accepted work survive.
    claim = claim_episode!("engineering-completion")
    token = Records.token(claim.turn)

    assert {:ok, _goal} =
             Records.create(token, "goal-engineering", "goal", %{
               "authority" => "repository_write",
               "completion_contract" => "The requested implementation is committed.",
               "id" => "implement-feature",
               "kind" => "engineering",
               "requested_outcome" => "Implement the requested feature",
               "required" => true,
               "stage" => "implementation",
               "writable_repository" => "ryker"
             })

    assert {:ok, _goal_state} =
             Records.create(token, "goal-engineering-complete", "goal_state", %{
               "detail" => "Implementation completed in the workspace.",
               "goal_id" => "implement-feature",
               "state" => "completed"
             })

    dirty = workspace_changes(staged: [%{"path" => "lib/feature.ex", "status" => "modified"}])

    committed =
      workspace_changes(
        committed: [%{"path" => "lib/feature.ex", "status" => "modified"}],
        fork_head: "commit-feature",
        fork_tree: "tree-feature"
      )

    {:ok, fake} =
      FakeAPI.start_link(
        [reply("The implementation is complete."), reply("The implementation is committed.")],
        changes: [dirty, committed]
      )

    assert {:ok, %{status: :accepted}} = Executor.run(claim, options(fake))

    state = FakeAPI.state(fake)
    assert state.submit_count == 1
    assert state.changes_count == 2
    assert Enum.map(state.validations, & &1.verdict) == [:reject, :accept]
    assert state.validations |> hd() |> Map.fetch!(:violations) |> hd() =~ "uncommitted"
  end

  test "malformed workspace evidence cannot authorize an engineering completion" do
    invalid_changes = [
      :invalid,
      workspace_changes(base_commit: nil),
      workspace_changes(fork_head: <<0>>),
      workspace_changes(fork_tree: String.duplicate("x", 257)),
      workspace_changes(admitted_source_tree: 42),
      workspace_changes(committed: :invalid),
      workspace_changes(staged: :invalid),
      workspace_changes(unstaged: :invalid),
      workspace_changes(untracked: :invalid),
      workspace_changes(conflicts: :invalid)
    ]

    for {changes, index} <- Enum.with_index(invalid_changes, 1) do
      claim = claim_episode!("malformed-workspace-#{index}")
      token = Records.token(claim.turn)

      assert {:ok, _goal} =
               Records.create(token, "goal-malformed-workspace-#{index}", "goal", %{
                 "authority" => "repository_write",
                 "completion_contract" => "The requested implementation is committed.",
                 "id" => "implement-feature-#{index}",
                 "kind" => "engineering",
                 "requested_outcome" => "Implement the requested feature",
                 "required" => true,
                 "stage" => "implementation",
                 "writable_repository" => "ryker"
               })

      {:ok, fake} =
        FakeAPI.start_link([reply("The implementation is complete.")], changes: [changes])

      FakeAPI.update(fake, fn state ->
        %{state | session: %{state.session | "id" => "remote_work_malformed_#{index}"}}
      end)

      assert Executor.run(claim, options(fake)) ==
               {:error, {:coop_protocol_error, :workspace_changes}}

      state = FakeAPI.state(fake)
      assert state.submit_count == 1
      assert state.validations == []
    end
  end

  test "one logical completion cannot combine different writable repositories" do
    claim = claim_episode!("repository-goal-conflict")
    token = Records.token(claim.turn)

    Enum.each([{"api", "ryker"}, {"worker", "coop"}], fn {goal_id, repository} ->
      assert {:ok, _goal} =
               Records.create(token, "goal-#{goal_id}", "goal", %{
                 "authority" => "repository_write",
                 "completion_contract" => "The requested implementation is committed.",
                 "id" => goal_id,
                 "kind" => "engineering",
                 "requested_outcome" => "Implement #{goal_id}",
                 "required" => true,
                 "stage" => "implementation",
                 "writable_repository" => repository
               })

      assert {:ok, _state} =
               Records.create(token, "goal-state-#{goal_id}", "goal_state", %{
                 "detail" => "Implementation completed in the workspace.",
                 "goal_id" => goal_id,
                 "state" => "completed"
               })
    end)

    {:ok, fake} =
      FakeAPI.start_link([reply("Both repository changes are complete.")],
        changes: [workspace_changes(committed: [%{"path" => "lib/change.ex"}])]
      )

    assert Executor.run(claim, options(fake)) ==
             {:error, {:invalid_work_state, :repository_write_goals}}

    assert FakeAPI.state(fake).validations == []
  end

  test "a lost validation response reconciles the exact candidate without another model turn" do
    claim = claim_episode!("validation-response-loss")

    {:ok, fake} =
      FakeAPI.start_link([reply("This answer survives the lost response.")],
        lose_first_validation_response: true
      )

    assert {:ok, execution} = Executor.run(claim, options(fake))
    assert execution.status == :accepted
    assert execution.turn.validation_receipt != nil

    state = FakeAPI.state(fake)
    assert state.submit_count == 1
    assert length(state.validation_keys) == 1
    assert state.operation_calls[hd(state.validation_keys)] >= 1
  end

  test "a lost submit response reconciles one remote turn from the frozen submission" do
    claim = claim_episode!("submit-response-loss")

    {:ok, fake} =
      FakeAPI.start_link([reply("The original turn was recovered.")],
        lose_first_submit_response: true
      )

    assert {:ok, execution} = Executor.run(claim, options(fake))
    assert execution.status == :accepted

    state = FakeAPI.state(fake)
    assert state.submit_count == 1
    assert length(Enum.uniq(state.turn_keys)) == 1
    assert state.operation_calls[hd(state.turn_keys)] >= 1
  end

  test "only the exact recoverable cleanup failure spends validation identity" do
    candidate = reply("Validation cleanup can be retried safely.")
    candidate_sha256 = digest(candidate)

    retry_claim = claim_episode!("validation-cleanup-retry")
    {:ok, retry_fake} = FakeAPI.start_link([candidate])

    retry_key =
      "ryker:work:validate:#{retry_claim.turn.id}:a1:g1:#{candidate_sha256}:accept"

    FakeAPI.seed_operation(
      retry_fake,
      retry_key,
      failed_operation("session_cleanup_error", "ValidateTurnCandidate")
    )

    assert {:error,
            {:work_generation_spent, :validation,
             {:coop_operation_failed, "session_cleanup_error", _detail}}} =
             Executor.run(retry_claim, options(retry_fake))

    retried = Ryker.Repo.get!(Ryker.Work.Turn, retry_claim.turn.id)
    assert retried.validation_generation == 2

    blocked_claim = claim_episode!("validation-invalid-blocked")
    {:ok, blocked_fake} = FakeAPI.start_link([candidate])
    FakeAPI.seed_turn(blocked_fake, "remote_work_blocked", "unused", "running")

    blocked_key =
      "ryker:work:validate:#{blocked_claim.turn.id}:a1:g1:#{candidate_sha256}:accept"

    failure = failed_operation("invalid_request", "ValidateTurnCandidate")
    FakeAPI.seed_operation(blocked_fake, blocked_key, failure)

    assert {:error,
            {:work_execution_blocked, {:coop_operation_failed, "invalid_request", _detail}}} =
             Executor.run(blocked_claim, options(blocked_fake))

    blocked = Ryker.Repo.get!(Ryker.Work.Turn, blocked_claim.turn.id)
    assert blocked.validation_generation == 1
  end

  test "a lost Coop cancel response is proven from the remote turn before the episode stops" do
    work = bound_turn!("cancel-response-loss")

    {:ok, fake} =
      fake_for(work, [], lose_first_cancel_response: true)

    FakeAPI.seed_turn(
      fake,
      work.session.coop_session_id,
      work.turn.coop_turn_id,
      "running"
    )

    assert {:ok, requested} =
             Custody.request_cancel(
               work.episode.id,
               work.episode.key,
               work.turn.turn_ref,
               "cancel:#{work.turn.id}",
               "Stopped by the operator."
             )

    assert requested.status == :pending
    assert {:ok, claim} = Custody.claim_next("worker:cancel-runtime", 60)

    assert {:ok, execution} = Executor.run(claim, options(fake))
    assert execution.status == :cancelled
    assert execution.episode.state == :cancelled
    assert execution.turn.status == :superseded

    state = FakeAPI.state(fake)
    assert length(state.cancel_keys) == 1
    assert state.lost_cancel_response
    assert state.turn["state"] == "cancelled"
  end

  test "cancellation keeps its frozen state binding after the placement expires" do
    work = bound_turn!("cancel-after-placement-expired")
    worker_id = "worker-cancel-expired-#{Ecto.UUID.generate()}"
    %{rows: [[now]]} = Repo.query!("SELECT clock_timestamp()")

    Repo.insert!(%Ryker.CoopFleet.Worker{
      id: worker_id,
      workspace_ref: "workspace-cancel-expired",
      certificate_sha256: String.duplicate("c", 64),
      protocol_version: "2",
      build_version: "coop-test",
      clock_at: now,
      sandbox_digest: String.duplicate("d", 64),
      capabilities: [%{"name" => "controller-tools", "version" => "1"}],
      capacity: %{
        "cooldown_until" => nil,
        "session_slots_free" => 1,
        "session_slots_total" => 1,
        "state" => "eligible",
        "turn_slots_free" => 1,
        "turn_slots_total" => 1,
        "workspace_slots_free" => 1,
        "workspace_slots_total" => 1
      },
      state: :eligible,
      last_seen_at: now
    })

    requirements = %{"repository_ref" => work.session.repository_ref}

    placement =
      Repo.insert!(%Ryker.CoopFleet.Placement{
        id: Ecto.UUID.generate(),
        session_id: work.session.id,
        episode_id: work.episode.id,
        worker_id: worker_id,
        generation: 1,
        lease_ref: "lease-cancel-expired",
        lease_expires_at: DateTime.add(now, 60, :second),
        state: :active,
        requirements: requirements,
        requirements_fingerprint: Ryker.CanonicalJSON.digest(requirements)
      })

    endpoint = "https://ryker.example/v1/state-tools/mcp"
    secret = Ryker.Secret.new("controller-state-tools-secret")

    assert {:ok, binding} =
             StateBinding.derive(
               work.session,
               work.turn,
               StateBinding.placement_scope(placement),
               endpoint,
               secret
             )

    assert {:ok, turn} =
             Custody.bind_state_tools(
               work.episode.id,
               work.turn.turn_ref,
               work.lease_ref,
               binding.endpoint,
               binding.token_sha256
             )

    work = %{work | turn: turn}
    {:ok, fake} = fake_for(work, [])
    FakeAPI.seed_turn(fake, work.session.coop_session_id, work.turn.coop_turn_id, "running")

    FakeAPI.update(fake, fn state ->
      %{
        state
        | turn: Map.put(state.turn, "controller_tools_digest", StateBinding.binding_digest(turn))
      }
    end)

    assert {:ok, _requested} =
             Custody.request_cancel(
               work.episode.id,
               work.episode.key,
               work.turn.turn_ref,
               "cancel:expired-placement:#{work.turn.id}",
               "Stopped after its worker placement expired."
             )

    placement |> Ecto.Changeset.change(state: :replaced) |> Repo.update!()
    assert {:ok, claim} = Custody.claim_next("worker:cancel-expired-placement", 60, :work)

    run_options =
      fake
      |> options()
      |> Keyword.put(:state_tools_endpoint, endpoint)
      |> Keyword.put(:state_tools_secret, secret)

    # Both repaired Slack turns spent every cancellation retry on a placement
    # that could never become current again, despite their frozen binding being intact.
    assert {:ok, execution} = Executor.run(claim, run_options)
    assert execution.status == :cancelled
    assert execution.episode.state == :cancelled
    assert FakeAPI.state(fake).turn["state"] == "cancelled"
  end

  test "stop reconciles an admitted submit whose turn response was lost" do
    work = claim_with_bound_session!("cancel-lost-submit-binding")
    {:ok, fake} = fake_for(work, [])
    remote_turn_id = "remote-turn:lost-submit:#{work.turn.id}"

    assert {:ok, turn} =
             Custody.renew(work.episode.id, work.turn.turn_ref, work.lease_ref, 60)

    work = %{work | turn: turn}

    assert prepare_remote_operation(work, :submit_turn, turn_key(work), 1, fn ->
             FakeAPI.seed_operation(
               fake,
               turn_key(work),
               succeeded_operation("SubmitTurn", "turn", remote_turn_id)
             )

             FakeAPI.seed_turn(fake, work.session.coop_session_id, remote_turn_id, "running")
             :ok
           end) == :ok

    assert {:ok, requested} =
             Custody.request_cancel(
               work.episode.id,
               work.episode.key,
               work.turn.turn_ref,
               "cancel:lost-submit:#{work.turn.id}",
               "Stopped while the submit response was unresolved."
             )

    assert requested.status == :pending
    assert requested.turn.status == :cancel_pending
    assert requested.turn.coop_turn_id == nil
    assert requested.turn.next_attempt_at == nil

    assert {:ok, cancel_claim} = Custody.claim_next("worker:cancel-lost-submit", 60, :work)
    assert cancel_claim.turn.coop_turn_id == nil

    assert {:ok, execution} = Executor.run(cancel_claim, options(fake))
    assert execution.status == :cancelled
    assert execution.episode.state == :cancelled
    assert execution.turn.coop_turn_id == remote_turn_id
    assert FakeAPI.state(fake).turn["state"] == "cancelled"
  end

  # Found live 2026-09-28: the worker's state was started afresh, so it no
  # longer had the #test thread's session. The next turn stopped on
  # {:coop_error, 404, "session_not_found"}, and its stop asked the worker
  # about that session and got the same 404 on every attempt: the request
  # read "stopping" and held Andrew's next messages behind it. The worker is
  # the authority on its own sessions; nothing can run in one it does not have.
  test "a stop whose session the worker no longer has completes" do
    work = claim_with_bound_session!("cancel-session-gone")
    {:ok, fake} = fake_for(work, [reply("Never delivered.")])

    assert {:ok, _requested} =
             Custody.request_cancel(
               work.episode.id,
               work.episode.key,
               work.turn.turn_ref,
               "cancel:session-gone:#{work.turn.id}",
               "Stop a turn whose session the worker lost."
             )

    assert {:ok, cancel_claim} = Custody.claim_next("worker:cancel-session-gone", 60)

    gone =
      protocol_options(fake, %{
        get_session: {:error, {:coop_error, 404, "session_not_found", "session not found"}}
      })

    assert {:ok, execution} = Executor.run(cancel_claim, gone)
    assert execution.status == :cancelled
    assert execution.episode.state == :cancelled

    stopped = Repo.get!(Ryker.Work.Turn, work.turn.id)
    assert stopped.cancellation_receipt["kind"] == "absent_turn"
    assert stopped.cancellation_receipt["remote_session_id"] == work.session.coop_session_id
    assert stopped.cancellation_receipt["session_state"] == "discarded"
  end

  # A create proved failed has no resource to close. Missing local binding or
  # an expired worker lease alone is not that proof: a live create can finish
  # later and must retain its custody until its actual outcome is resolved.
  test "a stop whose create is proved failed completes without a remote session" do
    work = claim_episode!("cancel-create-replacement")
    {:ok, fake} = fake_for(work, [reply("unused")])
    key = create_key(work)

    assert Custody.with_mutation_fence(
             work.episode.id,
             work.turn.turn_ref,
             work.lease_ref,
             %{
               kind: :create_session,
               lease_seconds: 60,
               operation_key: key,
               operation_revision: nil
             },
             fn -> {:error, :simulated_loss_before_operation_reservation} end
           ) == {:error, :simulated_loss_before_operation_reservation}

    assert {:ok, _requested} =
             Custody.request_cancel(
               work.episode.id,
               work.episode.key,
               work.turn.turn_ref,
               "cancel:create-replacement:#{work.turn.id}",
               "Stop a turn whose create was proved failed."
             )

    assert {:ok, cancel_claim} = Custody.claim_next("worker:cancel-create-replacement", 60)

    lost =
      protocol_options(fake, %{
        fence_create_session:
          {:ok, failed_operation("operation_not_enqueued", "CreateRemoteSession")}
      })

    assert {:ok, execution} = Executor.run(cancel_claim, lost)
    assert execution.status == :cancelled
    assert execution.episode.state == :cancelled

    stopped = Repo.get!(Ryker.Work.Turn, work.turn.id)
    assert stopped.cancellation_receipt["kind"] == "absent_turn"
    assert stopped.cancellation_receipt["remote_session_id"] == nil
  end

  # Found live 2026-10-11: a preference request was declared absent when its
  # worker lease lapsed, but its unresolved create later succeeded. The false
  # cancellation receipt left that remote session without local custody.
  test "a lost worker lease cannot prove an unresolved create absent" do
    work = claim_episode!("cancel-unresolved-create-placement-lapse")
    {:ok, fake} = fake_for(work, [reply("unused")])
    key = create_key(work)

    assert Custody.with_mutation_fence(
             work.episode.id,
             work.turn.turn_ref,
             work.lease_ref,
             %{
               kind: :create_session,
               lease_seconds: 60,
               operation_key: key,
               operation_revision: nil
             },
             fn -> {:error, :simulated_lost_create_response} end
           ) == {:error, :simulated_lost_create_response}

    assert {:ok, _requested} =
             Custody.request_cancel(
               work.episode.id,
               work.episode.key,
               work.turn.turn_ref,
               "cancel:unresolved-create:#{work.turn.id}",
               "Stop must first resolve the create already in flight."
             )

    assert {:ok, cancel_claim} = Custody.claim_next("worker:cancel-unresolved-create", 60)

    assert Executor.run(
             cancel_claim,
             protocol_options(fake, %{
               fence_create_session: {:ok, running_operation("CreateRemoteSession")},
               operation_by_key: placement_lost(work)
             })
           ) == {:error, {:work_poll_window_elapsed, :operation}}

    assert {:error,
            {:work_cancellation_unresolved,
             {:session_create_fence, {:error, {:coop_session_replacement_required, _, 1}}}}} =
             Executor.run(
               cancel_claim,
               protocol_options(fake, %{fence_create_session: placement_lost(work)})
             )

    stopped = Repo.get!(Ryker.Work.Turn, work.turn.id)
    assert stopped.status == :cancel_pending
    assert stopped.cancellation_receipt == nil
    assert stopped.remote_operation_kind == :create_session
    assert stopped.remote_operation_key == key
  end

  # The same worker reset, before any stop: a turn whose bound session the
  # worker says it does not have starts a new session, as a lost placement
  # does, instead of stopping the request.
  test "a turn whose session the worker no longer has continues on a new one" do
    claim = claim_with_bound_empty_session!("session-gone-rotation")
    {:ok, fake} = fake_for(claim, [reply("Answered on a new session.")])

    # The fake then creates a session of a new id, as a worker does.
    FakeAPI.update(fake, fn state ->
      %{state | session: Map.put(state.session, "state", "discarded")}
    end)

    {:ok, seen} = Agent.start_link(fn -> false end)

    get_session = fn fallback ->
      if Agent.get_and_update(seen, &{&1, true}),
        do: fallback.(),
        else: {:error, {:coop_error, 404, "session_not_found", "session not found"}}
    end

    assert {:ok, %{status: :accepted}} =
             Executor.run(claim, protocol_options(fake, %{get_session: get_session}))

    generations =
      Repo.all(
        from(session in Ryker.Work.Session,
          where: session.episode_id == ^claim.episode.id,
          select: session.generation,
          order_by: [asc: session.generation]
        )
      )

    assert generations == [1, 2]
  end

  test "stop fences a frozen submit without creating work after authority was revoked" do
    work = claim_with_bound_session!("cancel-submit-before-operation-journal")
    {:ok, fake} = fake_for(work, [reply("This turn must be cancelled, not delivered.")])
    key = turn_key(work)

    assert Custody.with_mutation_fence(
             work.episode.id,
             work.turn.turn_ref,
             work.lease_ref,
             %{
               kind: :submit_turn,
               lease_seconds: 60,
               operation_key: key,
               operation_revision: 1
             },
             fn -> {:error, :simulated_loss_before_operation_reservation} end
           ) == {:error, :simulated_loss_before_operation_reservation}

    assert {:ok, requested} =
             Custody.request_cancel(
               work.episode.id,
               work.episode.key,
               work.turn.turn_ref,
               "cancel:pre-journal-submit:#{work.turn.id}",
               "Stop while Coop may still admit the frozen submit."
             )

    assert requested.turn.remote_operation_kind == :submit_turn
    assert requested.turn.remote_operation_revision == 1
    assert {:ok, cancel_claim} = Custody.claim_next("worker:cancel-pre-journal-submit", 60)

    assert {:ok, execution} = Executor.run(cancel_claim, options(fake))
    assert execution.status == :cancelled
    assert execution.episode.state == :cancelled

    state = FakeAPI.state(fake)
    assert state.submit_count == 0
    assert state.submissions == []
    assert state.fence_frozen_keys == [key]
    assert state.turn == nil
  end

  test "stop fences a frozen create without creating a session after authority was revoked" do
    work = claim_episode!("cancel-create-before-operation-journal")
    {:ok, fake} = fake_for(work, [reply("unused")])
    key = create_key(work)

    assert Custody.with_mutation_fence(
             work.episode.id,
             work.turn.turn_ref,
             work.lease_ref,
             %{
               kind: :create_session,
               lease_seconds: 60,
               operation_key: key,
               operation_revision: nil
             },
             fn -> {:error, :simulated_loss_before_operation_reservation} end
           ) == {:error, :simulated_loss_before_operation_reservation}

    assert {:ok, requested} =
             Custody.request_cancel(
               work.episode.id,
               work.episode.key,
               work.turn.turn_ref,
               "cancel:pre-journal-create:#{work.turn.id}",
               "Stop while Coop may still admit the frozen create."
             )

    assert requested.turn.remote_operation_kind == :create_session
    assert {:ok, cancel_claim} = Custody.claim_next("worker:cancel-pre-journal-create", 60)

    assert {:ok, execution} = Executor.run(cancel_claim, options(fake))
    assert execution.status == :cancelled
    assert execution.episode.state == :cancelled

    state = FakeAPI.state(fake)
    assert state.create_count == 0
    assert state.create_keys == []
    assert state.fence_create_keys == [key]
  end

  test "stop fences the exact create instead of trusting a present hashless lookup" do
    work = claim_episode!("cancel-create-fence-conflict")
    {:ok, fake} = fake_for(work, [reply("unused")])
    key = create_key(work)
    remote_session_id = FakeAPI.state(fake).session["id"]

    assert Custody.with_mutation_fence(
             work.episode.id,
             work.turn.turn_ref,
             work.lease_ref,
             %{
               kind: :create_session,
               lease_seconds: 60,
               operation_key: key,
               operation_revision: nil
             },
             fn -> {:error, :simulated_loss_before_operation_reservation} end
           ) == {:error, :simulated_loss_before_operation_reservation}

    assert {:ok, _requested} =
             Custody.request_cancel(
               work.episode.id,
               work.episode.key,
               work.turn.turn_ref,
               "cancel:create-fence-conflict:#{work.turn.id}",
               "Stop must not adopt another create request that reused this key."
             )

    assert {:ok, cancel_claim} = Custody.claim_next("worker:create-fence-conflict", 60)

    wrong_operation =
      succeeded_operation("CreateRemoteSession", "session", remote_session_id)

    FakeAPI.seed_operation(fake, key, wrong_operation)

    overrides = %{
      fence_create_session:
        {:error, {:coop_error, 409, "idempotency_conflict", "the key belongs to another body"}}
    }

    assert {:error,
            {:work_cancellation_unresolved,
             {:fence_idempotency_conflict, {:coop_error, 409, "idempotency_conflict", _detail}}}} =
             Executor.run(cancel_claim, protocol_options(fake, overrides))

    assert Map.get(FakeAPI.state(fake).operation_calls, key, 0) == 0
    assert FakeAPI.state(fake).session["state"] == "open"
  end

  test "stop never trusts a hashless lookup after a lost submit fence response" do
    work = claim_with_bound_session!("cancel-submit-fence-conflict")
    {:ok, fake} = fake_for(work, [reply("unused")])
    key = turn_key(work)
    wrong_turn_id = "remote-turn:wrong-body:#{work.turn.id}"

    FakeAPI.seed_turn(fake, work.session.coop_session_id, wrong_turn_id, "running")

    assert Custody.with_mutation_fence(
             work.episode.id,
             work.turn.turn_ref,
             work.lease_ref,
             %{
               kind: :submit_turn,
               lease_seconds: 60,
               operation_key: key,
               operation_revision: 1
             },
             fn -> {:error, :simulated_loss_before_operation_reservation} end
           ) == {:error, :simulated_loss_before_operation_reservation}

    assert {:ok, _requested} =
             Custody.request_cancel(
               work.episode.id,
               work.episode.key,
               work.turn.turn_ref,
               "cancel:submit-fence-conflict:#{work.turn.id}",
               "Stop must not adopt another submit request that reused this key."
             )

    assert {:ok, cancel_claim} = Custody.claim_next("worker:submit-fence-conflict", 60)
    {:ok, lookup_count} = Agent.start_link(fn -> 0 end)

    wrong_operation = succeeded_operation("SubmitTurn", "turn", wrong_turn_id)

    overrides = %{
      fence_frozen_turn: {:error, {:coop_unavailable, :simulated_fence_response_loss}},
      operation_by_key: first_not_found_then(lookup_count, wrong_operation)
    }

    assert Executor.run(cancel_claim, protocol_options(fake, overrides)) ==
             {:error,
              {:work_cancellation_unresolved,
               {:turn_submit_fence, {:error, {:coop_unavailable, :simulated_fence_response_loss}}}}}

    assert Agent.get(lookup_count, & &1) == 0
    assert FakeAPI.state(fake).turn["state"] == "running"
    assert FakeAPI.state(fake).cancel_keys == []
  end

  test "stop reconciles a succeeded create journal before closing the proven session" do
    work = claim_episode!("cancel-succeeded-create-journal")
    {:ok, fake} = fake_for(work, [reply("unused")])
    key = create_key(work)

    assert {:ok, %{"operation" => operation, "session" => remote_session}} =
             prepare_remote_operation(work, :create_session, key, nil, fn ->
               FakeAPI.create_session(
                 fake,
                 key,
                 work.session.policy,
                 work.session.external_ref,
                 nil
               )
             end)

    assert operation["method"] == "CreateRemoteSession"
    assert remote_session["state"] == "open"

    assert {:ok, requested} =
             Custody.request_cancel(
               work.episode.id,
               work.episode.key,
               work.turn.turn_ref,
               "cancel:succeeded-create:#{work.turn.id}",
               "Stop after the create response was lost."
             )

    assert requested.turn.coop_turn_id == nil
    assert {:ok, cancel_claim} = Custody.claim_next("worker:cancel-succeeded-create", 60)
    assert {:ok, execution} = Executor.run(cancel_claim, options(fake))

    assert execution.status == :cancelled
    assert execution.remote_session_id == remote_session["id"]
    assert execution.remote_turn_id == nil
    assert FakeAPI.state(fake).session["state"] == "closed"
  end

  test "stop distinguishes a failed create with no resource from an uncertain create" do
    failed = claim_episode!("cancel-failed-create-journal")
    {:ok, failed_fake} = fake_for(failed, [reply("unused")])

    assert prepare_remote_operation(failed, :create_session, create_key(failed), nil, fn ->
             FakeAPI.seed_operation(
               failed_fake,
               create_key(failed),
               failed_operation("repository_unavailable", "CreateRemoteSession")
             )

             :ok
           end) == :ok

    assert {:ok, _requested} =
             Custody.request_cancel(
               failed.episode.id,
               failed.episode.key,
               failed.turn.turn_ref,
               "cancel:failed-create:#{failed.turn.id}",
               "Stop after Coop proved no session was created."
             )

    assert {:ok, failed_claim} = Custody.claim_next("worker:cancel-failed-create", 60)
    assert {:ok, failed_execution} = Executor.run(failed_claim, options(failed_fake))
    assert failed_execution.status == :cancelled
    assert failed_execution.remote_session_id == nil
    assert failed_execution.remote_turn_id == nil
    assert FakeAPI.state(failed_fake).create_count == 0

    uncertain = claim_episode!("cancel-uncertain-create-journal")
    {:ok, uncertain_fake} = fake_for(uncertain, [reply("unused")])
    uncertainty = uncertain_operation("operation_uncertain", "CreateRemoteSession")

    assert prepare_remote_operation(
             uncertain,
             :create_session,
             create_key(uncertain),
             nil,
             fn ->
               FakeAPI.seed_operation(uncertain_fake, create_key(uncertain), uncertainty)
               :ok
             end
           ) == :ok

    assert {:ok, _requested} =
             Custody.request_cancel(
               uncertain.episode.id,
               uncertain.episode.key,
               uncertain.turn.turn_ref,
               "cancel:uncertain-create:#{uncertain.turn.id}",
               "Keep custody until Coop proves the create outcome."
             )

    assert {:ok, uncertain_claim} = Custody.claim_next("worker:cancel-uncertain-create", 60)

    assert Executor.run(uncertain_claim, options(uncertain_fake)) ==
             {:error,
              {:work_cancellation_unresolved,
               {:coop_operation_uncertain, "operation_uncertain", "simulated operation_uncertain"}}}
  end

  test "confirmed, uncertain, and still-running session creation have distinct custody" do
    failed_claim = claim_episode!("create-failed")
    {:ok, failed_fake} = FakeAPI.start_link([reply("unused")])

    FakeAPI.seed_operation(
      failed_fake,
      create_key(failed_claim),
      failed_operation("no_capacity", "CreateRemoteSession")
    )

    assert {:error,
            {:work_generation_spent, :session_create,
             {:coop_operation_failed, "no_capacity", _detail}}} =
             Executor.run(failed_claim, options(failed_fake))

    assert Ryker.Repo.get!(Ryker.Work.Session, failed_claim.session.id).create_generation ==
             2

    uncertain_claim = claim_episode!("create-uncertain")
    {:ok, uncertain_fake} = FakeAPI.start_link([reply("unused")])

    FakeAPI.seed_operation(
      uncertain_fake,
      create_key(uncertain_claim),
      uncertain_operation("operation_uncertain", "CreateRemoteSession")
    )

    assert {:error,
            {:work_execution_blocked, {:coop_operation_uncertain, "operation_uncertain", _detail}}} =
             Executor.run(uncertain_claim, options(uncertain_fake))

    running_claim = claim_episode!("create-running")
    {:ok, running_fake} = FakeAPI.start_link([reply("unused")])

    FakeAPI.seed_operation(
      running_fake,
      create_key(running_claim),
      running_operation("CreateRemoteSession")
    )

    assert Executor.run(running_claim, Keyword.put(options(running_fake), :max_polls, 1)) ==
             {:error, {:work_poll_window_elapsed, :operation}}
  end

  # A retained task kept running publication with the image's old tool versions.
  # Its old session is still authoritative until the exact workspace can move.
  @tag :tmp_dir
  test "an idle saved implementation gets the new review tools before a fresh turn", %{
    tmp_dir: root
  } do
    {claim, fake, settings} = retained_review!(root)
    original = claim.session
    save_review_checkpoint!(original, settings.client.bridge_options)

    assert {:ok, moved, _remote} = Executor.Sessions.ensure_session(claim, settings)
    assert moved.session.generation == original.generation + 1
    assert moved.turn.session_id == moved.session.id
    assert moved.session.workspace_task == original.workspace_task
    assert moved.session.worker_job_document["source"] == original.worker_job_document["source"]

    assert ["/bin/sh", "-ec", _, "ryker-review", "make", "test"] =
             moved.session.worker_job_document["check"]["argv"]

    assert Repo.reload!(original).worker_job_digest == original.worker_job_digest
    assert FakeAPI.state(fake).create_count == 1
    assert FakeAPI.state(fake).submit_count == 0
  end

  @tag :tmp_dir
  test "an old review job keeps the working copy when a safe handoff is unproven", %{
    tmp_dir: root
  } do
    {claim, fake, settings} = retained_review!(root)
    assert {:ok, ^claim, _remote} = Executor.Sessions.ensure_session(claim, settings)
    save_review_checkpoint!(claim.session, settings.client.bridge_options)

    for changes <- [%{remote_operation_kind: :submit_turn}, %{submission: %{}}] do
      pending = %{claim | turn: struct!(claim.turn, changes)}
      assert {:ok, ^pending, _remote} = Executor.Sessions.ensure_session(pending, settings)
    end

    missing = put_in(settings.client.bridge_options[:body_root], Path.join(root, "absent"))
    assert {:ok, ^claim, _remote} = Executor.Sessions.ensure_session(claim, missing)
    FakeAPI.update(fake, &put_in(&1.session["queued_turn_count"], 1))
    assert {:ok, ^claim, _remote} = Executor.Sessions.ensure_session(claim, settings)
    FakeAPI.update(fake, &put_in(&1.session["queued_turn_count"], 0))
    FakeAPI.update(fake, &put_in(&1.session["revision"], 3))
    assert {:ok, ^claim, _remote} = Executor.Sessions.ensure_session(claim, settings)
    assert FakeAPI.state(fake).create_count == 0
  end

  defp retained_review!(root) do
    {claim, fake, source, _changes} = refresh_task!(:retained_task)
    base = String.duplicate("1", 40)

    source = %{
      source
      | "base_commit" => base,
        "selected_commit" => base,
        "default_commit" => base
    }

    job =
      claim.session.worker_job_document
      |> put_in(["source", "binding"], source)
      |> put_in(["egress", "mode"], "open")
      |> put_in(["check", "argv"], ["make", "test"])
      |> Map.put("runtime", %{
        "version" => 1,
        "dockerfile" => "",
        "compose" => "",
        "environment" => %{}
      })

    {:ok, digest} = Ryker.CoopFleet.JobSpec.digest(job)
    session = claim.session |> Session.Changeset.pin_worker_job(job, digest) |> Repo.update!()
    claim = %{claim | session: session}

    FakeAPI.update(fake, fn state ->
      remote =
        Map.merge(state.session, %{
          "job_digest" => digest,
          "base_commit" => base,
          "source" => source,
          "activity" => "parked",
          "queued_turn_count" => 0,
          "revision" => 2
        })

      %{state | session: remote}
    end)

    prepare = fn fallback ->
      next =
        Repo.get_by!(Session, episode_id: session.episode_id, generation: session.generation + 1)

      assert {:ok, _prepared} = Ryker.CoopFleet.JobAuthority.ensure_pinned(next, root)
      FakeAPI.update(fake, &put_in(&1.session["id"], "replacement:#{next.id}"))
      fallback.()
    end

    options = [body_root: root, checkpoint_key: Ryker.Secret.new(:binary.copy(<<8>>, 32))]

    settings =
      protocol_options(fake, %{prepare_create_session: prepare})
      |> Map.new()
      |> Map.merge(%{claim: claim, heartbeat_key: make_ref(), heartbeat_interval_ms: 10_000})
      |> update_in([:client], &Map.put(&1, :bridge_options, options))

    {claim, fake, settings}
  end

  defp save_review_checkpoint!(session, options),
    do: save_review_checkpoint!(session, options, place_session!(session.external_ref))

  defp save_review_checkpoint!(session, options, placement) do
    payload = %{
      "coop_session_id" => session.coop_session_id,
      "expected_revision" => 2,
      "repository_ref" => session.repository_ref,
      "session_ref" => session.id
    }

    assert {:ok, command} =
             Ryker.CoopFleet.ControlPlane.enqueue_command(
               placement.id,
               "checkpoint_workspace",
               payload,
               "checkpoint:#{session.id}"
             )

    {descriptor, bundle} = Ryker.Fixtures.WorkspaceCheckpoint.build(%{session_ref: session.id})

    command
    |> Ecto.Changeset.change(
      completed_at: DateTime.utc_now(),
      operation_key: command.idempotency_key,
      result: %{"status" => 200, "body" => %{"checkpoint" => descriptor}},
      result_fingerprint: digest("checkpoint"),
      status: :succeeded
    )
    |> Repo.update!()

    key = options[:checkpoint_key]
    reference = Map.take(descriptor["bundle"], ~w(sha256 byte_size))

    assert Ryker.CoopFleet.Bodies.put(
             options[:body_root],
             command.id,
             :response,
             reference,
             [bundle],
             key
           ) == :ok

    Repo.insert!(%Ryker.CoopFleet.WorkspaceCheckpointTransfer{
      id: Ecto.UUID.generate(),
      command_id: command.id,
      body_command_id: command.id,
      worker_id: placement.worker_id,
      session_ref: session.id,
      placement_generation: placement.generation,
      repository_ref: session.repository_ref,
      checkpoint_ref: descriptor["checkpoint_ref"],
      descriptor: descriptor,
      encryption_key_sha256: digest(Ryker.Secret.reveal(key)),
      bundle_sha256: reference["sha256"],
      bundle_byte_size: reference["byte_size"]
    })
  end

  test "a new logical turn rotates an exhausted Coop session before freezing its briefing" do
    claim = claim_with_bound_empty_session!("exhausted-session-rotation")
    {:ok, fake} = fake_for(claim, [reply("The replacement session completed the work.")])

    FakeAPI.update(fake, fn state ->
      %{state | session: Map.put(state.session, "state", "exhausted")}
    end)

    assert {:ok, execution} = Executor.run(claim, options(fake))
    assert execution.status == :accepted

    sessions =
      Ryker.Repo.all(
        from(session in Ryker.Work.Session,
          where: session.episode_id == ^claim.episode.id,
          order_by: [asc: session.generation]
        )
      )

    assert Enum.map(sessions, & &1.generation) == [1, 2]
    assert List.last(sessions).coop_session_id =~ ":replacement:1"

    persisted_turn = Ryker.Repo.get!(Ryker.Work.Turn, claim.turn.id)
    assert persisted_turn.session_id == List.last(sessions).id
    assert persisted_turn.submission["context"]["mode"] == "full"
  end

  # Editing a Chat message on 2026-09-25 stopped its reply for good. The new
  # request moved the conversation onto a fresh Coop session, and the executor
  # bound the turn's state tools before that session was placed on a worker,
  # so the binding named no placement. Once the fleet had placed it, the next
  # step derived the placement's binding, found the first one, and blocked the
  # turn as a binding conflict; only "Run the task again" got it moving.
  test "a session moved to its next generation binds its state tools where it was placed" do
    claim = claim_with_bound_empty_session!("rotated-session-placement")
    endpoint = "https://ryker.example/v1/state-tools/mcp"
    candidate = reply("The replacement session completed the work.")

    {:ok, fake} = fake_for(claim, [candidate], on_create_session: &place_session!/1)

    FakeAPI.update(fake, fn state ->
      %{state | session: Map.put(state.session, "state", "exhausted")}
    end)

    run_options =
      fake
      |> options()
      |> Keyword.put(:state_tools_endpoint, endpoint)
      |> Keyword.put(:state_tools_secret, Ryker.Secret.new("controller-state-tools-secret"))

    assert {:ok, %{status: :accepted}} = Executor.run(claim, run_options)

    turn = Repo.get!(Ryker.Work.Turn, claim.turn.id)
    session = Repo.get!(Session, turn.session_id)
    assert session.generation == 2
    placement = Repo.get_by!(Ryker.CoopFleet.Placement, session_id: session.id)

    assert [binding] = FakeAPI.state(fake).bindings
    assert binding["endpoint"] == endpoint
    assert StateBinding.scope_matches?(binding["token"], StateBinding.placement_scope(placement))
    assert turn.state_tools_token_sha256 == Crypto.sha256_hex(binding["token"])
  end

  test "a new repository session waits for freshness v2 before remote creation" do
    claim = claim_episode!("new-session-capability-wait")

    session =
      claim.session
      |> Ecto.Changeset.change(repository_ref: "ryker")
      |> Repo.update!()

    claim = %{claim | session: session}
    {:ok, fake} = fake_for(claim, [reply("Run only with current repository evidence.")])

    incompatible =
      protocol_options(fake, %{
        session_capabilities: {:error, {:coop_error, 404, "not_found", "resource not found"}}
      })

    assert Executor.run(claim, incompatible) ==
             {:error, {:coop_upgrade_required, :repository_freshness_v2}}

    assert FakeAPI.state(fake).create_count == 0
    assert FakeAPI.state(fake).submit_count == 0

    malformed =
      protocol_options(fake, %{
        session_capabilities:
          {:ok,
           %{
             "repository_freshness_receipt_versions" => [2, 2]
           }}
      })

    assert Executor.run(claim, malformed) ==
             {:error, {:coop_upgrade_required, :repository_freshness_v2}}

    assert FakeAPI.state(fake).create_count == 0

    assert {:ok, %{status: :accepted}} = Executor.run(claim, protocol_options(fake, %{}))
    assert FakeAPI.state(fake).create_count == 1
    assert FakeAPI.state(fake).submit_count == 1
  end

  # On Dec 17 a reboot caught a coding task between turns. Rotation stranded
  # an unpublished commit on the first worker and the replacement could not
  # start without a checkpoint. The returning worker still had the session.
  @tag :tmp_dir
  test "a fresh turn waits for its only working copy when the placement lapses", %{
    tmp_dir: root
  } do
    {claim, fake, settings} = retained_review!(root)
    session = claim.session
    placement = place_session!(session.external_ref)

    assert {:ok, _submitted} =
             Ryker.CoopFleet.ControlPlane.enqueue_command(
               placement.id,
               "submit_turn",
               %{
                 "coop_session_id" => session.coop_session_id,
                 "expected_revision" => 2,
                 "submission" => %{"prompt" => "Continue the exact task."}
               },
               "previous:#{session.id}"
             )

    lost = placement_lost(claim)
    offline = put_in(settings.client.overrides[:get_session], lost)
    assert Executor.Sessions.ensure_session(claim, offline) == lost
    assert reloaded(claim).turn.session_id == session.id
    assert [^session] = episode_sessions(claim)
    assert FakeAPI.state(fake).create_count == 0
    assert {:ok, ^claim, _remote} = Executor.Sessions.ensure_session(claim, settings)

    save_review_checkpoint!(session, settings.client.bridge_options, placement)
    assert {:ok, moved, _remote} = Executor.Sessions.ensure_session(claim, offline)
    assert moved.session.generation == session.generation + 1
    assert moved.session.workspace_task == session.workspace_task
    assert FakeAPI.state(fake).create_count == 1
  end

  test "a lost fleet placement rotates the immutable Work session before reconstruction" do
    claim = claim_with_bound_empty_session!("fleet-placement-rotation")
    candidate = reply("The reconstructed session completed the work.")

    {:ok, fake} = fake_for(claim, [candidate])

    FakeAPI.update(fake, fn state ->
      %{state | session: Map.put(state.session, "state", "discarded")}
    end)

    replacement_error =
      {:error, {:coop_session_replacement_required, claim.session.id, claim.session.generation}}

    {:ok, replacement_seen} = Agent.start_link(fn -> false end)

    get_session = fn fallback ->
      first? = Agent.get_and_update(replacement_seen, &{not &1, true})
      if first?, do: replacement_error, else: fallback.()
    end

    client = %{
      fake: fake,
      overrides: %{get_session: get_session}
    }

    run_options =
      fake
      |> options()
      |> Keyword.merge(api: ProtocolAPI, client: client)
      |> Keyword.put(:state_tools_endpoint, "https://ryker.example/v1/state-tools/mcp")
      |> Keyword.put(:state_tools_secret, Ryker.Secret.new("controller-state-tools-secret"))

    assert {:ok, %{status: :accepted}} = Executor.run(claim, run_options)

    sessions =
      Repo.all(
        from(session in Ryker.Work.Session,
          where: session.episode_id == ^claim.episode.id,
          order_by: [asc: session.generation]
        )
      )

    assert Enum.map(sessions, & &1.generation) == [1, 2]
    replacement = List.last(sessions)
    assert replacement.coop_session_id != claim.session.coop_session_id

    persisted_turn = Repo.get!(Ryker.Work.Turn, claim.turn.id)

    assert {:ok, expected_binding} =
             StateBinding.derive(
               replacement,
               persisted_turn,
               StateBinding.local_scope(replacement),
               "https://ryker.example/v1/state-tools/mcp",
               Ryker.Secret.new("controller-state-tools-secret")
             )

    assert [submitted_binding] = FakeAPI.state(fake).bindings
    assert submitted_binding["token"] == expected_binding.token

    assert {:ok, stale_binding} =
             StateBinding.derive(
               claim.session,
               persisted_turn,
               StateBinding.local_scope(claim.session),
               "https://ryker.example/v1/state-tools/mcp",
               Ryker.Secret.new("controller-state-tools-secret")
             )

    refute stale_binding.token == expected_binding.token
  end

  # Found live 2026-09-12 — an operator retry of a failed create blocked instantly on
  # work_remote_operation_in_flight and every further retry repeated it; the documented
  # recovery path had no exit. The fleet fails an unbound session whose placement is gone
  # closed forever (coop_fleet/control_plane_test, "a bound session reacquires its worker"),
  # so the create never reaches a worker and no durable command is ever enqueued. The host
  # had still written the fence before the call, so the session replacement the lost
  # placement forces was refused as "an operation is in flight" on every later attempt.
  test "a create the fleet never enqueued does not fence its session replacement" do
    claim = claim_episode!("retry-fence-unenqueued-create")
    {:ok, fake} = fake_for(claim, [reply("The replacement session completed the work.")])

    placement_lost =
      {:error, {:coop_session_replacement_required, claim.session.id, claim.session.generation}}

    {:ok, attempts} = Agent.start_link(fn -> 0 end)

    refuse_first_create = fn fallback ->
      case Agent.get_and_update(attempts, &{&1, &1 + 1}) do
        0 -> placement_lost
        _later -> fallback.()
      end
    end

    assert {:ok, %{status: :accepted}} =
             Executor.run(claim, protocol_options(fake, %{create_session: refuse_first_create}))

    sessions = episode_sessions(claim)
    assert Enum.map(sessions, & &1.generation) == [1, 2]

    [original, replacement] = sessions

    # Nothing was spent on a key Coop never saw, and exactly one create reached a worker.
    assert original.create_generation == 1
    assert replacement.create_generation == 1
    assert FakeAPI.state(fake).create_keys == ["ryker:work:create:#{replacement.id}:g1"]
  end

  # The other half of the same fence, and the reason it exists: while the outcome of a
  # create is genuinely unknown the host must never replace the session, because the
  # replacement's create would be a second remote session for the same work. Uncertain,
  # unfinished, and unreachable are all unknown.
  test "a create whose outcome is unknown never gets a second remote create" do
    uncertain = claim_episode!("retry-fence-uncertain-create")
    {:ok, uncertain_fake} = fake_for(uncertain, [reply("unused")])
    {:ok, uncertain_reads} = Agent.start_link(fn -> 0 end)

    assert {:error,
            {:work_execution_blocked,
             {:coop_operation_uncertain, "operation_uncertain", _uncertain_detail}}} =
             Executor.run(
               uncertain,
               protocol_options(uncertain_fake, %{
                 create_session: fn _fallback -> placement_lost(uncertain) end,
                 operation_by_key:
                   first_not_found_then(
                     uncertain_reads,
                     uncertain_operation("operation_uncertain", "CreateRemoteSession")
                   )
               })
             )

    assert FakeAPI.state(uncertain_fake).create_count == 0
    assert Enum.map(episode_sessions(uncertain), & &1.generation) == [1]

    running = claim_episode!("retry-fence-running-create")
    {:ok, running_fake} = fake_for(running, [reply("unused")])
    {:ok, running_reads} = Agent.start_link(fn -> 0 end)

    assert Executor.run(
             running,
             running_fake
             |> protocol_options(%{
               create_session: fn _fallback -> placement_lost(running) end,
               operation_by_key:
                 first_not_found_then(running_reads, running_operation("CreateRemoteSession"))
             })
             |> Keyword.put(:max_polls, 1)
           ) == {:error, {:work_poll_window_elapsed, :operation}}

    assert FakeAPI.state(running_fake).create_count == 0
    assert Enum.map(episode_sessions(running), & &1.generation) == [1]

    unreachable = claim_episode!("retry-fence-unreachable-create")
    {:ok, unreachable_fake} = fake_for(unreachable, [reply("unused")])
    {:ok, unreachable_reads} = Agent.start_link(fn -> 0 end)

    lose_reconciliation = fn _fallback ->
      Agent.get_and_update(unreachable_reads, fn
        0 -> {:not_found, 1}
        count -> {placement_lost(unreachable), count + 1}
      end)
    end

    assert Executor.run(
             unreachable,
             protocol_options(unreachable_fake, %{
               create_session: fn _fallback -> placement_lost(unreachable) end,
               operation_by_key: lose_reconciliation
             })
           ) == placement_lost(unreachable)

    assert FakeAPI.state(unreachable_fake).create_count == 0
    assert Enum.map(episode_sessions(unreachable), & &1.generation) == [1]
  end

  # Found live 2026-10-11: an ordinary preference request stopped after two
  # attempts when a slow worker missed its heartbeat during session creation.
  # Its create was still running; losing the placement was not proof it failed.
  test "an unresolved create preserves the worker's placement generation across session rotation" do
    first = claim_episode!("unresolved-create-placement-lapse")

    assert {:ok, replacement} =
             Custody.replace_session_after_placement_loss(
               first.episode.id,
               first.turn.turn_ref,
               first.lease_ref,
               first.session.generation
             )

    claim = %{first | session: replacement.session, turn: replacement.turn}
    assert claim.session.generation == 2
    placement_failure = {:error, {:coop_session_replacement_required, claim.session.id, 1}}
    {:ok, fake} = fake_for(claim, [reply("unused")])
    {:ok, reads} = Agent.start_link(fn -> 0 end)

    lose_reconciliation = fn _fallback ->
      Agent.get_and_update(reads, fn
        0 -> {:not_found, 1}
        1 -> {{:ok, running_operation("CreateRemoteSession")}, 2}
        count -> {placement_failure, count + 1}
      end)
    end

    assert Executor.run(
             claim,
             protocol_options(fake, %{
               create_session: fn fallback ->
                 {:ok, _created} = fallback.()
                 {:ok, %{"operation" => running_operation("CreateRemoteSession")}}
               end,
               operation_by_key: lose_reconciliation
             })
           ) == placement_failure

    assert FakeAPI.state(fake).create_count == 1
    assert Enum.map(episode_sessions(claim), & &1.generation) == [1, 2]
    assert reloaded(claim).turn.remote_operation_kind == :create_session
  end

  test "a reconciled create leaves nothing behind that blocks the next attempt" do
    claim = claim_episode!("retry-fence-reconciled-create")
    {:ok, reconciled_fake} = fake_for(claim, [reply("unused")])

    FakeAPI.seed_operation(
      reconciled_fake,
      create_key(claim),
      failed_operation("invalid_request", "CreateRemoteSession")
    )

    assert {:error,
            {:work_generation_spent, :session_create,
             {:coop_operation_failed, "invalid_request", _detail}}} =
             Executor.run(claim, options(reconciled_fake))

    next = reloaded(claim)
    assert next.session.create_generation == 2

    # The resolved create holds nothing shut: the next attempt loses its placement
    # before it can create anything, and the session replacement proceeds.
    {:ok, fake} = fake_for(next, [reply("The replacement session completed the work.")])
    {:ok, reads} = Agent.start_link(fn -> 0 end)

    lose_first_read = fn fallback ->
      case Agent.get_and_update(reads, &{&1, &1 + 1}) do
        0 -> placement_lost(next)
        _later -> fallback.()
      end
    end

    assert {:ok, %{status: :accepted}} =
             Executor.run(next, protocol_options(fake, %{operation_by_key: lose_first_read}))

    assert [spent, replacement] = episode_sessions(claim)
    assert spent.create_generation == 2
    assert FakeAPI.state(fake).create_keys == ["ryker:work:create:#{replacement.id}:g1"]
  end

  test "one attempt spends one create generation and an accepted create is never replayed" do
    claim = claim_episode!("retry-fence-generation-ledger")
    {:ok, failed_fake} = fake_for(claim, [reply("unused")])

    FakeAPI.seed_operation(
      failed_fake,
      create_key(claim),
      failed_operation("invalid_request", "CreateRemoteSession")
    )

    assert {:error, {:work_generation_spent, :session_create, _reason}} =
             Executor.run(claim, options(failed_fake))

    spent = reloaded(claim)
    assert spent.session.create_generation == 2
    assert FakeAPI.state(failed_fake).create_count == 0

    {:ok, accepted_fake} = fake_for(spent, [reply("The second generation completed the work.")])
    assert {:ok, %{status: :accepted}} = Executor.run(spent, options(accepted_fake))

    bound = Repo.get!(Session, claim.session.id)
    assert bound.coop_session_id != nil
    assert bound.create_generation == 2

    assert FakeAPI.state(accepted_fake).create_keys == [
             "ryker:work:create:#{bound.id}:g2"
           ]
  end

  # Manual test, 2026-10-10: a Chat reply's turn was running at Coop when a worker poll waited
  # past the skew limit and was refused, so its session's placement lease ran out. The next
  # attempt read the session as needing replacement, and a turn Coop already runs cannot move
  # to another session: the rotation refused it (`work_turn_already_bound`) and the reply
  # stopped for a person, its answer ("6") lost. The next poll renewed the same placement two
  # seconds later. A running turn waits for its session's worker instead, and stops only once
  # its attempts run out.
  test "a running turn whose session's placement lapsed stays on its session" do
    claim = bound_turn!("bound-turn-placement-lapsed")
    {:ok, fake} = fake_for(claim, [])

    lapsed =
      {:error, {:coop_session_replacement_required, claim.session.id, claim.session.generation}}

    client = %{fake: fake, overrides: %{get_session: fn _fallback -> lapsed end}}
    run_options = fake |> options() |> Keyword.merge(api: ProtocolAPI, client: client)

    assert Executor.run(claim, run_options) == lapsed

    assert Repo.aggregate(
             from(session in Ryker.Work.Session, where: session.episode_id == ^claim.episode.id),
             :count
           ) == 1

    assert FakeAPI.state(fake).submit_count == 0
  end

  test "a bound turn remains pollable after its immutable session becomes exhausted" do
    claim = bound_turn!("bound-turn-exhausted-session")
    {:ok, fake} = fake_for(claim, [])

    FakeAPI.update(fake, fn state ->
      session = Map.put(state.session, "state", "exhausted")

      turn = %{
        "id" => claim.turn.coop_turn_id,
        "revision" => 1,
        "session_id" => claim.session.coop_session_id,
        "state" => "running"
      }

      %{state | session: session, turn: turn}
    end)

    assert Executor.run(claim, Keyword.put(options(fake), :max_polls, 1)) ==
             {:error, {:work_poll_window_elapsed, :turn}}

    assert FakeAPI.state(fake).submit_count == 0
  end

  test "remote session and turn resources must match their pinned local identity" do
    wrong_session = claim_with_bound_empty_session!("wrong-session-identity")
    {:ok, wrong_session_fake} = fake_for(wrong_session, [reply("unused")])

    change_session_id = fn fallback ->
      {:ok, session} = fallback.()
      {:ok, Map.put(session, "id", "remote:another-episode")}
    end

    assert Executor.run(
             wrong_session,
             protocol_options(wrong_session_fake, %{get_session: change_session_id})
           ) == {:error, {:coop_protocol_error, :session_identity}}

    wrong_authority = claim_with_bound_empty_session!("wrong-session-authority")
    {:ok, wrong_authority_fake} = fake_for(wrong_authority, [reply("unused")])

    change_job_digest = fn fallback ->
      {:ok, session} = fallback.()
      {:ok, Map.put(session, "job_digest", String.duplicate("f", 64))}
    end

    assert Executor.run(
             wrong_authority,
             protocol_options(wrong_authority_fake, %{get_session: change_job_digest})
           ) == {:error, {:coop_protocol_error, :session_authority}}

    expected_authority = String.duplicate("d", 64)

    wrong_execution_authority =
      claim_with_bound_empty_session!("wrong-session-execution-authority", expected_authority)

    {:ok, wrong_execution_authority_fake} = fake_for(wrong_execution_authority, [reply("unused")])

    change_job_ref = fn fallback ->
      {:ok, session} = fallback.()
      {:ok, Map.put(session, "job_ref", "another-job")}
    end

    assert Executor.run(
             wrong_execution_authority,
             protocol_options(wrong_execution_authority_fake, %{
               get_session: change_job_ref
             })
           ) == {:error, {:coop_protocol_error, :session_authority}}

    wrong_turn_session = bound_turn!("wrong-turn-session")
    {:ok, wrong_turn_session_fake} = fake_for(wrong_turn_session, [])

    FakeAPI.seed_turn(
      wrong_turn_session_fake,
      wrong_turn_session.session.coop_session_id,
      wrong_turn_session.turn.coop_turn_id,
      "running"
    )

    change_turn_session = fn fallback ->
      {:ok, turn} = fallback.()
      {:ok, Map.put(turn, "session_id", "remote:another-session")}
    end

    assert Executor.run(
             wrong_turn_session,
             protocol_options(wrong_turn_session_fake, %{get_turn: change_turn_session})
           ) == {:error, {:coop_protocol_error, :turn_session_identity}}

    wrong_turn = bound_turn!("wrong-turn-identity")
    {:ok, wrong_turn_fake} = fake_for(wrong_turn, [])

    FakeAPI.seed_turn(
      wrong_turn_fake,
      wrong_turn.session.coop_session_id,
      wrong_turn.turn.coop_turn_id,
      "running"
    )

    change_turn_id = fn fallback ->
      {:ok, turn} = fallback.()
      {:ok, Map.put(turn, "id", "remote:another-turn")}
    end

    assert Executor.run(
             wrong_turn,
             protocol_options(wrong_turn_fake, %{get_turn: change_turn_id})
           ) == {:error, {:coop_protocol_error, :turn_identity}}

    wrong_binding = bound_turn!("wrong-turn-binding")

    assert {:ok, binding} =
             StateBinding.derive(
               wrong_binding.session,
               wrong_binding.turn,
               StateBinding.local_scope(wrong_binding.session),
               "https://ryker.example/v1/state-tools/mcp",
               Ryker.Secret.new("controller-state-tools-secret")
             )

    assert {:ok, bound_binding_turn} =
             Custody.bind_state_tools(
               wrong_binding.episode.id,
               wrong_binding.turn.turn_ref,
               wrong_binding.lease_ref,
               binding.endpoint,
               binding.token_sha256
             )

    wrong_binding = %{wrong_binding | turn: bound_binding_turn}
    {:ok, wrong_binding_fake} = fake_for(wrong_binding, [])

    FakeAPI.seed_turn(
      wrong_binding_fake,
      wrong_binding.session.coop_session_id,
      wrong_binding.turn.coop_turn_id,
      "running"
    )

    change_binding_digest = fn fallback ->
      {:ok, turn} = fallback.()
      {:ok, Map.put(turn, "controller_tools_digest", String.duplicate("f", 64))}
    end

    binding_options =
      wrong_binding_fake
      |> protocol_options(%{get_turn: change_binding_digest})
      |> Keyword.put(:state_tools_endpoint, binding.endpoint)
      |> Keyword.put(:state_tools_secret, Ryker.Secret.new("controller-state-tools-secret"))

    assert Executor.run(wrong_binding, binding_options) ==
             {:error, {:coop_protocol_error, :turn_authority}}
  end

  # Each check before a turn's submit asked the worker for the session again,
  # about 0.8 s through the worker each time: 13.5 reads per Work session in
  # the week to 2026-10-07, and four before a writable task's first turn,
  # four seconds before the model saw anything (2026-10-04 review).
  test "a turn reads its worker session once to check it and once to submit it" do
    claim = claim_with_bound_empty_session!("one-session-read")
    {:ok, fake} = fake_for(claim, [reply("Read once.")])
    reads = make_ref()

    get_session = fn fallback ->
      if FakeAPI.state(fake).submit_count == 0,
        do: Process.put(reads, Process.get(reads, 0) + 1)

      fallback.()
    end

    run_options =
      fake
      |> protocol_options(%{get_session: get_session})
      |> Keyword.put(:require_project_isolation, true)
      |> Keyword.put(:require_repository_read_only, true)

    assert {:ok, %{status: :accepted}} = Executor.run(claim, run_options)
    assert Process.get(reads) == 2
  end

  test "an evaluation turn cannot start in a repository-writable Coop session" do
    claim = claim_with_bound_empty_session!("eval-session-must-be-read-only")
    {:ok, fake} = fake_for(claim, [reply("must not run")])

    FakeAPI.update(fake, fn state ->
      %{state | session: Map.put(state.session, "repository_read_only", false)}
    end)

    assert Executor.run(
             claim,
             Keyword.put(options(fake), :require_repository_read_only, true)
           ) == {:error, {:coop_protocol_error, :session_repository_write_authority}}

    assert FakeAPI.state(fake).submit_count == 0
  end

  test "an evaluation turn cannot inherit Coop project environment or MCP authority" do
    for field <- ["project_env", "project_mcp"] do
      claim = claim_with_bound_empty_session!("eval-session-isolated-#{field}")
      {:ok, fake} = fake_for(claim, [reply("must not run")])

      FakeAPI.update(fake, fn state ->
        %{state | session: Map.put(state.session, field, true)}
      end)

      assert Executor.run(
               claim,
               Keyword.put(options(fake), :require_project_isolation, true)
             ) == {:error, {:coop_protocol_error, :session_project_authority}}

      assert FakeAPI.state(fake).submit_count == 0
    end
  end

  test "an evaluation freezes the exact trusted Coop workspace map before model submission" do
    claim =
      claim_with_bound_repository_context!(
        "eval-workspace-map",
        "ryker",
        ["tenant-rivals-scraper"]
      )

    {:ok, fake} = fake_for(claim, [reply("The repository is available.")])

    companion = %{
      "base_commit" => "41af103a96d71c93887fe2b4dc9eed2d75f8fcb7",
      "name" => "tenant-rivals-scraper",
      "path" => "/coop/repositories/tenant-rivals-scraper"
    }

    freshness = [
      %{
        "fetched_at" => "2026-09-04T08:00:00Z",
        "name" => "primary",
        "remote_identity" => "origin",
        "requested_revision" => "refs/heads/main",
        "resolved_revision" => "5d1fa43d2efe46e8409dde0e93e79af93fb6622f",
        "stale_base_revision" => "31aa07bf02fa06445e4032980cfa6f66fd31290a",
        "stale_base_status" => "stale",
        "version" => 2,
        "workspace_base_revision" => "5d1fa43d2efe46e8409dde0e93e79af93fb6622f"
      },
      %{
        "fetched_at" => "2026-09-04T08:00:01Z",
        "name" => "tenant-rivals-scraper",
        "remote_identity" => "origin",
        "requested_revision" => "refs/heads/main",
        "resolved_revision" => "41af103a96d71c93887fe2b4dc9eed2d75f8fcb7",
        "stale_base_status" => "unknown",
        "version" => 2
      }
    ]

    binding =
      source_binding(%{"kind" => "default"},
        base_commit: "5d1fa43d2efe46e8409dde0e93e79af93fb6622f",
        default_commit: "5d1fa43d2efe46e8409dde0e93e79af93fb6622f",
        selected_commit: "5d1fa43d2efe46e8409dde0e93e79af93fb6622f",
        selected_ref: "refs/heads/main"
      )

    bind_source_session!(
      fake,
      binding,
      "5d1fa43d2efe46e8409dde0e93e79af93fb6622f",
      [companion],
      freshness
    )

    run_options =
      options(fake)
      |> Keyword.put(:require_project_isolation, true)
      |> Keyword.put(:require_repository_read_only, true)
      |> Keyword.put(:workspace_requirements, [
        Map.take(companion, ["base_commit", "name"])
      ])

    assert {:ok, %{status: :accepted, turn: accepted}} = Executor.run(claim, run_options)

    assert get_in(accepted.submission, ["context", "workspace"]) == %{
             "companions" => [Map.put(companion, "read_only", true)],
             "context_ref" => "platform",
             "source" => binding,
             "freshness" => %{
               "owner" => "coop",
               "repositories" => [
                 Enum.at(freshness, 0),
                 freshness
                 |> Enum.at(1)
                 |> Map.put("stale_base_revision", nil)
                 |> Map.put("workspace_base_revision", nil)
               ],
               "status" => "recorded"
             },
             "parallel_goal_limit" => 2,
             "primary" => %{
               "base_commit" => "5d1fa43d2efe46e8409dde0e93e79af93fb6622f",
               "name" => "ryker",
               "path" => ".",
               "read_only" => true
             }
           }

    assert accepted.submission_fingerprint ==
             Ryker.CanonicalJSON.digest(accepted.submission)

    missing = claim_with_bound_empty_session!("eval-workspace-map-missing")
    {:ok, missing_fake} = fake_for(missing, [reply("Must not run.")])

    assert Executor.run(
             missing,
             options(missing_fake)
             |> Keyword.put(:workspace_requirements, [
               Map.take(companion, ["base_commit", "name"])
             ])
           ) == {:error, {:coop_protocol_error, :session_workspace}}

    assert FakeAPI.state(missing_fake).submit_count == 0

    context_missing =
      claim_with_bound_repository_context!(
        "eval-repository-context-missing",
        "ryker",
        ["tenant-rivals-scraper"]
      )

    {:ok, context_missing_fake} =
      fake_for(context_missing, [reply("Must not run without the frozen companion.")])

    assert Executor.run(context_missing, options(context_missing_fake)) ==
             {:error, {:coop_protocol_error, :repository_context}}

    assert FakeAPI.state(context_missing_fake).submit_count == 0
  end

  test "a Coop session without owner-issued repository freshness never reaches the model" do
    claim = claim_with_bound_empty_session!("missing-workspace-freshness")
    {:ok, fake} = fake_for(claim, [reply("Must not run.")])

    FakeAPI.update(fake, fn state ->
      %{
        state
        | session:
            Map.drop(state.session, ["repository_freshness", "repository_freshness_status"])
      }
    end)

    assert Executor.run(claim, options(fake)) ==
             {:error, {:coop_protocol_error, :repository_freshness}}

    assert FakeAPI.state(fake).submit_count == 0
  end

  test "freshness correlation distinguishes the selected head from the configured default head" do
    selected = String.duplicate("3", 40)
    default_head = String.duplicate("2", 40)
    merge_base = String.duplicate("1", 40)
    alpha_head = String.duplicate("4", 40)
    zulu_head = String.duplicate("5", 40)

    source = %{"kind" => "pull_request", "number" => 91}
    claim = claim_with_bound_source_session!("source-workspace-freshness", "ryker", source)
    {:ok, fake} = fake_for(claim, [reply("The repositories are pinned.")])

    companions = [
      %{"base_commit" => zulu_head, "name" => "zulu", "path" => "/coop/repositories/zulu"},
      %{"base_commit" => alpha_head, "name" => "alpha", "path" => "/coop/repositories/alpha"}
    ]

    binding =
      source_binding(source,
        base_commit: merge_base,
        default_commit: default_head,
        selected_commit: selected,
        selected_ref: "refs/pull/91/head"
      )

    freshness = [
      source_receipt("primary", default_head, "refs/heads/main", merge_base),
      source_receipt("zulu", zulu_head, "refs/heads/main", nil),
      source_receipt("alpha", alpha_head, "refs/heads/main", nil),
      source_receipt("source", selected, "refs/pull/91/head", nil)
    ]

    bind_source_session!(fake, binding, merge_base, companions, freshness)

    assert {:ok, %{status: :accepted, turn: accepted}} = Executor.run(claim, options(fake))
    workspace = get_in(accepted.submission, ["context", "workspace"])
    assert Enum.map(workspace["companions"], & &1["name"]) == ["alpha", "zulu"]
    assert workspace["primary"]["base_commit"] == merge_base
    assert workspace["source"] == binding
    assert workspace["source"]["selected_commit"] == selected

    # Selecting the primary source changes nothing about the companions: they
    # keep their operator-configured heads and stay read-only.
    assert Enum.map(workspace["companions"], &{&1["base_commit"], &1["read_only"]}) ==
             [{alpha_head, true}, {zulu_head, true}]

    assert workspace["freshness"]["repositories"] ==
             Enum.map(freshness, fn item ->
               item
               |> Map.put_new("stale_base_revision", nil)
               |> Map.put_new("workspace_base_revision", nil)
             end)
  end

  # A rebase stopped at an unauthenticated fetch in the box. The worker's
  # changes read imports the current default into Git without moving HEAD.
  # Its parent must reach the first prompt, before any model attempt.
  for scope <- [:new_pr, :retained_task] do
    test "a #{scope} implementation starts with the refreshed parent and keeps the admitted source" do
      {claim, fake, source, changes} = refresh_task!(unquote(scope))

      assert Executor.run(claim, options(fake)) == {:error, {:coop_unavailable, :submit}}
      state = FakeAPI.state(fake)
      assert [submitted] = Map.values(state.frozen_submissions)
      workspace = submitted["context"]["workspace"]

      assert workspace["refreshed_base"] == %{
               "ref" => source["default_ref"],
               "sha" => changes["parent_head"]
             }

      assert workspace["source"] == source
      assert workspace["primary"]["base_commit"] == source["base_commit"]
      assert submitted["prompt"] =~ changes["parent_head"]
      refute submitted["prompt"] =~ changes["patch"]
      assert state.changes_page_requests == [{state.session["id"], 0, 1}]

      # A transport retry must replay the same frozen briefing even as the
      # remote branch moves.
      retry = %{claim | turn: Repo.reload!(claim.turn), session: Repo.reload!(claim.session)}
      assert Executor.run(retry, options(fake)) == {:error, {:coop_unavailable, :submit}}
      assert FakeAPI.state(fake).changes_page_requests == state.changes_page_requests
      assert FakeAPI.state(fake).frozen_submissions == state.frozen_submissions
    end
  end

  test "an unverified parent or a failed source refresh stops work before submission" do
    {claim, fake, _source, changes} = refresh_task!(:retained_task)

    for invalid <- [
          Map.delete(changes, "parent_head"),
          Map.put(changes, "parent_head", "origin/main"),
          Map.put(changes, "parent_head", String.duplicate("4", 64)),
          Map.put(changes, "base_commit", changes["parent_head"]),
          Map.put(changes, "admitted_source_tree", changes["parent_head"])
        ] do
      FakeAPI.update(fake, &%{&1 | changes: [invalid]})

      assert Executor.run(claim, options(fake)) ==
               {:error, {:coop_protocol_error, :refreshed_base}}
    end

    failure = {:error, {:coop_error, 503, "repository_unavailable", "refresh failed"}}
    FakeAPI.update(fake, &%{&1 | changes: [failure]})
    assert Executor.run(claim, options(fake)) == failure
    assert is_nil(Repo.reload!(claim.turn).submission)
    assert FakeAPI.state(fake).frozen_submissions == %{}
  end

  test "the refreshed default cannot come from a different repository than the PR" do
    {claim, fake, _source, _changes} = refresh_task!(:new_pr)
    target = Map.put(claim.session.publication_target, "repository_id", 18)
    session = claim.session |> Ecto.Changeset.change(publication_target: target) |> Repo.update!()

    assert Executor.run(%{claim | session: session}, options(fake)) ==
             {:error, {:coop_protocol_error, :refreshed_base}}

    assert FakeAPI.state(fake).changes_page_requests == []
    assert FakeAPI.state(fake).frozen_submissions == %{}
  end

  for scope <- [:verification, :other_base] do
    test "#{scope} does not suggest the default branch as a rebase target" do
      {claim, fake, _source, _changes} = refresh_task!(unquote(scope))
      assert Executor.run(claim, options(fake)) == {:error, {:coop_unavailable, :submit}}
      assert FakeAPI.state(fake).changes_page_requests == []
      refute Repo.reload!(claim.turn).submission["context"]["workspace"]["refreshed_base"]
    end
  end

  test "a default selection needs no separate source receipt" do
    default_head = String.duplicate("7", 40)
    source = %{"kind" => "default"}
    claim = claim_with_bound_source_session!("source-default-workspace", "ryker", source)
    {:ok, fake} = fake_for(claim, [reply("Starting from the configured default.")])

    binding =
      source_binding(source,
        base_commit: default_head,
        default_commit: default_head,
        selected_commit: default_head,
        selected_ref: "refs/heads/main"
      )

    freshness = [source_receipt("primary", default_head, "refs/heads/main", default_head)]
    bind_source_session!(fake, binding, default_head, [], freshness)

    assert {:ok, %{status: :accepted, turn: accepted}} = Executor.run(claim, options(fake))
    workspace = get_in(accepted.submission, ["context", "workspace"])
    assert workspace["source"] == binding
  end

  test "default and branch selections both require their frozen source binding" do
    claim =
      claim_with_bound_source_session!("source-local-default", "ryker", %{"kind" => "default"})

    {:ok, fake} = fake_for(claim, [reply("Starting from the local default.")])

    FakeAPI.update(fake, fn state ->
      %{state | session: Map.delete(state.session, "source")}
    end)

    assert Executor.run(claim, options(fake)) ==
             {:error, {:coop_protocol_error, :repository_source}}

    assert FakeAPI.state(fake).submit_count == 0

    branch = %{"kind" => "branch", "name" => "feature/payments"}
    selected = claim_with_bound_source_session!("source-local-branch", "ryker", branch)
    {:ok, selected_fake} = fake_for(selected, [reply("Must not run.")])

    FakeAPI.update(selected_fake, fn state ->
      %{state | session: Map.delete(state.session, "source")}
    end)

    assert Executor.run(selected, options(selected_fake)) ==
             {:error, {:coop_protocol_error, :repository_source}}

    assert FakeAPI.state(selected_fake).submit_count == 0
  end

  # A commit selection has no advertised ref, so the only evidence that the
  # configured remote still serves the object is its own receipt. Accepting the
  # workspace without one would accept whatever happened to be cached locally.
  test "a selected commit without fresh remote evidence never reaches the model" do
    selected = String.duplicate("a", 40)
    default_head = String.duplicate("2", 40)
    source = %{"kind" => "commit", "sha" => selected}
    claim = claim_with_bound_source_session!("source-commit-unproven", "ryker", source)
    {:ok, fake} = fake_for(claim, [reply("Must not run.")])

    binding =
      source_binding(source,
        base_commit: default_head,
        default_commit: default_head,
        selected_commit: selected,
        selected_ref: nil
      )

    freshness = [source_receipt("primary", default_head, "refs/heads/main", default_head)]
    bind_source_session!(fake, binding, default_head, [], freshness)

    assert Executor.run(claim, options(fake)) ==
             {:error, {:coop_protocol_error, :repository_freshness}}

    assert FakeAPI.state(fake).submit_count == 0
  end

  test "a selected commit proven by the configured remote reaches the model" do
    selected = String.duplicate("a", 40)
    default_head = String.duplicate("2", 40)
    source = %{"kind" => "commit", "sha" => selected}
    claim = claim_with_bound_source_session!("source-commit-proven", "ryker", source)
    {:ok, fake} = fake_for(claim, [reply("Reviewing the exact commit.")])

    binding =
      source_binding(source,
        base_commit: default_head,
        default_commit: default_head,
        selected_commit: selected,
        selected_ref: nil
      )

    freshness = [
      source_receipt("primary", default_head, "refs/heads/main", default_head),
      source_receipt("source", selected, selected, nil)
    ]

    bind_source_session!(fake, binding, default_head, [], freshness)

    assert {:ok, %{status: :accepted, turn: accepted}} = Executor.run(claim, options(fake))
    assert get_in(accepted.submission, ["context", "workspace", "source"]) == binding
  end

  test "a binding that answers another request or another head never reaches the model" do
    selected = String.duplicate("3", 40)
    default_head = String.duplicate("2", 40)
    source = %{"kind" => "branch", "name" => "feature/payments"}

    binding =
      source_binding(source,
        base_commit: default_head,
        default_commit: default_head,
        selected_commit: selected,
        selected_ref: "refs/heads/feature/payments"
      )

    freshness = [
      source_receipt("primary", default_head, "refs/heads/main", default_head),
      source_receipt("source", selected, "refs/heads/feature/payments", nil)
    ]

    other_request =
      binding
      |> Map.put("requested", %{"kind" => "branch", "name" => "feature/billing"})
      |> Map.put("selected_ref", "refs/heads/feature/billing")

    cases = [
      {"answers-another-request", other_request, default_head},
      {"missing-binding", nil, default_head},
      {"moved-creation-base", binding, String.duplicate("9", 40)}
    ]

    for {suffix, returned, base_commit} <- cases do
      claim = claim_with_bound_source_session!("source-#{suffix}", "ryker", source)
      {:ok, fake} = fake_for(claim, [reply("Must not run.")])
      bind_source_session!(fake, returned, base_commit, [], freshness)

      assert Executor.run(claim, options(fake)) ==
               {:error, {:coop_protocol_error, :repository_source}},
             "expected #{suffix} to be refused"

      assert FakeAPI.state(fake).submit_count == 0
    end
  end

  # Historical source metadata cannot be upgraded into a new execution grant.
  test "a historical jobless session cannot run while a new bare job can" do
    selected = String.duplicate("3", 40)
    default_head = String.duplicate("2", 40)

    # Coop already bound this session to a branch before Ryker persisted
    # selectors. The binding is reported as it is and never compared to a
    # request the session never made.
    binding =
      source_binding(%{"kind" => "branch", "name" => "feature/legacy"},
        base_commit: default_head,
        default_commit: default_head,
        selected_commit: selected,
        selected_ref: "refs/heads/feature/legacy"
      )

    freshness = [
      source_receipt("primary", default_head, "refs/heads/main", default_head),
      source_receipt("source", selected, "refs/heads/feature/legacy", nil)
    ]

    claim = claim_with_bound_empty_session!("source-historical-session")
    assert claim.session.repository_source == nil
    {:ok, fake} = fake_for(claim, [reply("Must not run.")], job_backed: false)
    bind_source_session!(fake, binding, default_head, [], freshness)

    assert Executor.run(claim, options(fake)) ==
             {:error, {:coop_protocol_error, :session_authority}}

    assert FakeAPI.state(fake).submit_count == 0
    assert Ryker.Repo.get!(Ryker.Work.Session, claim.session.id).repository_source == nil

    # Workspace-free work with no binding at all keeps running as before.
    unbound = claim_with_bound_empty_session!("source-unbound-session")
    {:ok, unbound_fake} = fake_for(unbound, [reply("No source at all.")])

    FakeAPI.update(unbound_fake, fn state ->
      %{state | session: Map.delete(state.session, "source")}
    end)

    assert {:ok, %{status: :accepted, turn: accepted}} =
             Executor.run(unbound, options(unbound_fake))

    refute Map.has_key?(get_in(accepted.submission, ["context", "workspace"]), "source")
  end

  test "source-bound work is refused before creation without version-2 freshness receipts" do
    source = %{"kind" => "branch", "name" => "feature/payments"}
    claim = claim_with_source_session!("source-old-worker", "ryker", source)

    {:ok, fake} = FakeAPI.start_link([reply("Must not run.")])

    options =
      protocol_options(fake, %{
        capabilities: {:ok, %{"repository_freshness_receipt_versions" => [1]}}
      })

    assert Executor.run(claim, options) ==
             {:error, {:coop_upgrade_required, :repository_freshness_v2}}

    assert FakeAPI.state(fake).create_count == 0
  end

  test "a submit revision conflict spends only the submit generation" do
    claim = claim_with_bound_session!("submit-conflict")
    {:ok, fake} = fake_for(claim, [reply("unused")])

    FakeAPI.seed_operation(
      fake,
      turn_key(claim),
      failed_operation("revision_conflict", "SubmitTurn")
    )

    assert {:error,
            {:work_generation_spent, :turn_submit,
             {:coop_operation_failed, "revision_conflict", _detail}}} =
             Executor.run(claim, options(fake))

    reloaded = Ryker.Repo.get!(Ryker.Work.Turn, claim.turn.id)
    assert reloaded.submit_generation == 2
    assert reloaded.coop_turn_id == nil
    assert reloaded.submission == claim.turn.submission
  end

  # Coop answered a submit 500 when a store read failed before it reserved the
  # operation (2026-11). The fleet client reads that answer, with no operation
  # behind it, as a failed submit (`CoopFleet.ClientTest`); before, the saved
  # 500 replayed under the same key until the turn's attempts ran out.
  test "a submit Coop failed before reserving it is sent again and answered" do
    claim = claim_with_bound_session!("submit-server-error")
    {:ok, fake} = fake_for(claim, [reply("Answered on the second submit.")])
    first_key = turn_key(claim)

    submit = fn fallback ->
      if Map.has_key?(FakeAPI.state(fake).known_operations, first_key) do
        fallback.()
      else
        FakeAPI.seed_operation(fake, first_key, %{
          "error_code" => "internal_error",
          "error_detail" => "internal server error",
          "id" => "fleet-command:submit-server-error",
          "method" => "SubmitTurn",
          "state" => "failed"
        })

        {:error, {:coop_error, 500, "internal_error", "internal server error"}}
      end
    end

    options = [
      worker_ref: "submit-server-error",
      executor_options: protocol_options(fake, %{submit_turn: submit})
    ]

    assert {:ok, {:deferred, _reason}} = Dispatcher.run_claim(claim, options)

    waiting = Repo.get!(Ryker.Work.Turn, claim.turn.id)
    assert waiting.status == :pending
    assert waiting.submit_generation == claim.turn.submit_generation + 1
    assert waiting.last_error_detail =~ ~s(:coop_operation_failed, "internal_error")
    assert FakeAPI.state(fake).submit_count == 0

    waiting
    |> Ecto.Changeset.change(next_attempt_at: DateTime.add(DateTime.utc_now(), -60, :second))
    |> Repo.update!()

    assert {:ok, resumed} = Custody.claim_next("submit-server-error-resume", 60, :work)
    second_key = turn_key(resumed)
    refute second_key == first_key

    assert {:ok, {:executed, %{status: :accepted}}} = Dispatcher.run_claim(resumed, options)

    state = FakeAPI.state(fake)
    assert state.submit_count == 1
    assert Map.keys(state.frozen_submissions) == [second_key]
  end

  test "terminal and unknown remote turn states are never silently replayed" do
    Enum.each(~w(failed interrupted budget_exhausted cancelled), fn state ->
      work = bound_turn!("terminal-#{state}")
      {:ok, fake} = fake_for(work, [])
      FakeAPI.seed_turn(fake, work.session.coop_session_id, work.turn.coop_turn_id, state)

      assert {:error, {:work_turn_terminal, ^state, nil, nil}} =
               Executor.run(work, options(fake))

      assert FakeAPI.state(fake).submit_count == 0
    end)

    unknown = bound_turn!("unknown-state")
    {:ok, fake} = fake_for(unknown, [])
    FakeAPI.seed_turn(fake, unknown.session.coop_session_id, unknown.turn.coop_turn_id, "paused")

    assert Executor.run(unknown, options(fake)) ==
             {:error, {:coop_protocol_error, :turn_state}}
  end

  # OpenAI's model was "at capacity" on 2026-10-13. A turn Coop failed for that says when it
  # failed, so the dispatcher can run it again once its wait from then is over.
  # Eight retries reloaded one missing provider transcript and left a production
  # diagnostic request unanswered. The earlier sent failure stays historical;
  # only the later pre-send missing-transcript proof permits retiring its session.
  test "a missing provider conversation is recovered instead of waiting for an outage" do
    work = bound_turn!("missing-provider-conversation")
    {:ok, fake} = fake_for(work, [])

    fixture =
      File.read!("test/ryker/work/fixtures/missing_provider_conversation.json") |> Jason.decode!()

    missing = fixture["missing_rollout"]

    FakeAPI.seed_turn(
      fake,
      work.session.coop_session_id,
      work.turn.coop_turn_id,
      "failed",
      missing
    )

    assert Executor.run(work, options(fake)) ==
             {:error,
              {:work_provider_context_lost, missing["error_code"], missing["error_detail"]}}

    assert FakeAPI.state(fake).submit_count == 0
    assert Repo.reload!(work.turn).submission == work.turn.submission
  end

  test "a poisoned provider session closes before its replacement receives the full briefing" do
    work = bound_turn!("replace-missing-provider-conversation")
    {:ok, fake} = fake_for(work, [reply("The replacement completed the investigation.")])

    fixture =
      File.read!("test/ryker/work/fixtures/missing_provider_conversation.json") |> Jason.decode!()

    missing = fixture["missing_rollout"]

    FakeAPI.seed_turn(
      fake,
      work.session.coop_session_id,
      work.turn.coop_turn_id,
      "failed",
      missing
    )

    assert {:ok, _} =
             Custody.request_rerun(
               work.episode.id,
               work.episode.key,
               work.turn.turn_ref,
               work.turn.id,
               work.lease_ref
             )

    assert {:ok, stopping} = Custody.claim_next("missing-conversation-stop", 60, :work)
    assert {:ok, %{status: :transferred}} = Executor.run(stopping, options(fake))
    stopped = Repo.reload!(work.turn)
    assert stopped.cancellation_receipt["session_state"] == "closed"
    assert stopped.cancellation_receipt["close_operation_ref"] != nil
    assert stopped.submission == work.turn.submission

    assert {:ok, replacement} = Custody.claim_next("missing-conversation-replacement", 60, :work)
    assert {:ok, %{status: :accepted}} = Executor.run(replacement, options(fake))
    renewed = Repo.reload!(replacement.turn)
    session = Repo.get!(Session, renewed.session_id)
    assert session.generation == work.session.generation + 1
    assert session.coop_session_id != work.session.coop_session_id
    assert renewed.submission["context"]["mode"] == "full"
    assert Repo.reload!(work.turn).submission == work.turn.submission
  end

  for kind <- [:sent_failure, :sent_missing, :unknown_send] do
    test "a #{kind} failure keeps its existing transfer conversation" do
      fixture =
        File.read!("test/ryker/work/fixtures/missing_provider_conversation.json")
        |> Jason.decode!()

      native =
        case unquote(kind) do
          :sent_failure -> fixture["first_sent_failure"]
          :sent_missing -> Map.put(fixture["missing_rollout"], "send_state", "sent")
          :unknown_send -> Map.delete(fixture["missing_rollout"], "send_state")
        end

      work = bound_turn!("keep-provider-conversation-#{unquote(kind)}")
      {:ok, fake} = fake_for(work, [])

      FakeAPI.seed_turn(
        fake,
        work.session.coop_session_id,
        work.turn.coop_turn_id,
        "failed",
        native
      )

      assert {:ok, _} =
               Custody.request_rerun(
                 work.episode.id,
                 work.episode.key,
                 work.turn.turn_ref,
                 work.turn.id,
                 work.lease_ref
               )

      assert {:ok, stopping} = Custody.claim_next("keep-provider-conversation-stop", 60, :work)
      assert {:ok, %{status: :transferred}} = Executor.run(stopping, options(fake))
      stopped = Repo.reload!(work.turn)
      assert stopped.cancellation_receipt["session_state"] == "open"
      assert stopped.cancellation_receipt["close_operation_ref"] == nil
    end
  end

  test "a missing transcript cannot abandon a coding workspace during transfer" do
    work = bound_turn!("keep-writable-provider-conversation")

    workspace_task = %{
      "authority_limits" => [],
      "offer_ref" => "record:task_offer:keep-writable-provider-conversation",
      "prompt" => "Preserve the unfinished parser changes.",
      "source_refs" => [],
      "success_checks" => ["focused tests pass"],
      "title" => "Preserve unfinished work"
    }

    work = %{work | session: task_session!(work.session, "ryker", workspace_task)}
    {:ok, fake} = fake_for(work, [])

    fixture =
      File.read!("test/ryker/work/fixtures/missing_provider_conversation.json") |> Jason.decode!()

    FakeAPI.seed_turn(
      fake,
      work.session.coop_session_id,
      work.turn.coop_turn_id,
      "failed",
      fixture["missing_rollout"]
    )

    assert {:ok, _} =
             Custody.request_rerun(
               work.episode.id,
               work.episode.key,
               work.turn.turn_ref,
               work.turn.id,
               work.lease_ref
             )

    assert {:ok, stopping} = Custody.claim_next("keep-writable-provider-stop", 60, :work)
    assert {:ok, %{status: :transferred}} = Executor.run(stopping, options(fake))
    assert Repo.reload!(work.turn).cancellation_receipt["session_state"] == "open"
  end

  test "unresolved closure retains ownership of a lost provider conversation" do
    work = bound_turn!("missing-provider-close-refused")
    {:ok, fake} = fake_for(work, [])

    fixture =
      File.read!("test/ryker/work/fixtures/missing_provider_conversation.json") |> Jason.decode!()

    FakeAPI.seed_turn(
      fake,
      work.session.coop_session_id,
      work.turn.coop_turn_id,
      "failed",
      fixture["missing_rollout"]
    )

    assert {:ok, _} =
             Custody.request_rerun(
               work.episode.id,
               work.episode.key,
               work.turn.turn_ref,
               work.turn.id,
               work.lease_ref
             )

    assert {:ok, stopping} = Custody.claim_next("missing-provider-close-stop", 60, :work)

    settings =
      protocol_options(fake, %{
        close_session: fn _fallback ->
          {:error, {:coop_error, 409, "session_cleanup_error", "Session cleanup is unresolved"}}
        end
      })

    assert {:error, _reason} = Executor.run(stopping, settings)
    assert Repo.reload!(work.episode).owner_ref == work.turn.turn_ref
    assert Repo.reload!(work.turn).status == :cancel_pending
    assert Repo.reload!(work.turn).cancellation_receipt == nil
  end

  test "a turn the provider couldn't serve says when it failed" do
    work = bound_turn!("provider-outage")
    {:ok, fake} = fake_for(work, [])

    detail =
      "provider service unavailable: Selected model is at capacity. Please try a different model."

    FakeAPI.seed_turn(fake, work.session.coop_session_id, work.turn.coop_turn_id, "failed", %{
      "error_code" => "acp_protocol_error",
      "error_detail" => detail,
      "finished_at" => "2026-10-13T06:08:35Z"
    })

    assert Executor.run(work, options(fake)) ==
             {:error,
              {:work_provider_unavailable, ~U[2026-10-13 06:08:35Z], "acp_protocol_error", detail}}

    assert FakeAPI.state(fake).submit_count == 0
  end

  # Two watches lost their answers when the adapter exited without a network hint.
  test "an adapter crash can retry only when the worker confirms no prompt was sent" do
    assert_pre_send_retry(
      "acp_process_error",
      "ACP child closed before its response (exit status 2; stderr 1 lines, 36 bytes, shape 9965618345e4)"
    )
  end

  # A rollout follow-up was left open after an adapter deadline. A fresh
  # turn is safe only when the prior prompt provably never left the worker.
  test "an adapter deadline can retry only with explicit proof of no send" do
    assert_pre_send_retry("acp_timeout", "turn deadline exceeded")
  end

  # A correction after a paid answer can rotate providers, resetting send_state
  # before the deadline. A fresh Work run would repeat any actions in that answer.
  test "a provider rotation before a correction cannot replay the rejected turn" do
    claim = claim_episode!("rotated-correction-deadline")

    {:ok, fake} =
      fake_for(claim, [silent("This invalid first candidate must be repaired."), reply("Unused.")])

    rotated = fn fallback ->
      assert {:ok, %{"turn" => next}} = fallback.()

      failed =
        next
        |> Map.delete("candidate")
        |> Map.merge(%{
          "state" => "failed",
          "send_state" => "none",
          "error_code" => "acp_timeout",
          "error_detail" => "turn deadline exceeded",
          "validation_attempt" => 1,
          "validation_error" => "rejected"
        })

      FakeAPI.update(fake, &%{&1 | turn: failed})
      {:ok, %{"turn" => failed}}
    end

    result = Executor.run(claim, protocol_options(fake, %{validate_candidate: rotated}))
    assert [%{verdict: :reject}] = FakeAPI.state(fake).validations
    assert Repo.reload!(claim.turn).candidate_attempt == 1

    assert result ==
             {:error, {:work_turn_terminal, "failed", "acp_timeout", "turn deadline exceeded"}}

    # On resumption the final snapshot alone may have lost the correction fields.
    FakeAPI.update(
      fake,
      &%{&1 | turn: Map.drop(&1.turn, ~w(validation_attempt validation_error))}
    )

    resumed = %{claim | turn: Repo.reload!(claim.turn), session: Repo.reload!(claim.session)}
    assert Executor.run(resumed, options(fake)) == result
    assert FakeAPI.state(fake).submit_count == 1
  end

  # A deadline left one task unfinished. Never buy another run if an earlier
  # provider sent a prompt, even if the latest provider reports no send.
  test "a deadline respects prior validation, usage and send evidence before provider hints" do
    work = bound_turn!("deadline-evidence")
    {:ok, fake} = fake_for(work, [])

    assert_terminal = fn fields ->
      detail = fields["error_detail"] || "turn deadline exceeded"

      failed =
        Map.merge(
          %{"error_code" => "acp_timeout", "error_detail" => detail, "send_state" => "none"},
          fields
        )

      FakeAPI.seed_turn(
        fake,
        work.session.coop_session_id,
        work.turn.coop_turn_id,
        "failed",
        failed
      )

      assert {:error, {:work_turn_terminal, "failed", "acp_timeout", ^detail}} =
               Executor.run(work, options(fake))
    end

    assert_terminal.(%{
      "send_state" => "sent",
      "error_detail" => "turn deadline exceeded: provider connection failed"
    })

    assert_terminal.(%{
      "send_state" => "intent",
      "error_detail" => "turn deadline exceeded: provider rate limited the turn"
    })

    assert_terminal.(%{"validation_attempt" => 1})
    assert_terminal.(%{"validation_error" => "rejected"})
    assert_terminal.(%{"usage" => nil})
    assert_terminal.(%{"usage" => %{"output_tokens" => 1}})
    assert_terminal.(%{})
    assert FakeAPI.state(fake).submit_count == 0
  end

  defp assert_pre_send_retry(code, detail) do
    work = bound_turn!("adapter-exit")
    {:ok, fake} = fake_for(work, [])

    for state <- ["intent", "sent", nil, "none"] do
      FakeAPI.seed_turn(fake, work.session.coop_session_id, work.turn.coop_turn_id, "failed", %{
        "error_code" => code,
        "error_detail" => detail,
        "send_state" => state,
        "finished_at" => "2026-12-15T20:05:07Z"
      })

      if state == "none" do
        assert {:error, {:work_provider_unavailable, ~U[2026-12-15 20:05:07Z], ^code, ^detail}} =
                 Executor.run(work, options(fake))
      else
        assert {:error, {:work_turn_terminal, "failed", ^code, ^detail}} =
                 Executor.run(work, options(fake))
      end

      assert FakeAPI.state(fake).submit_count == 0
    end
  end

  # On 2026-11-22 a worker lost its ACP child before sending the prompt and
  # the task stopped for an operator instead of waiting out the network failure.
  test "a network-related ACP exit before sending the prompt can retry" do
    work = bound_turn!("provider-network-exit")
    {:ok, fake} = fake_for(work, [])

    detail =
      "ACP child closed before its response (exit status 1; stderr 3 lines, 476 bytes, shape 53eec274bc29; mentions network)"

    failure = %{
      "error_code" => "acp_process_error",
      "error_detail" => detail,
      "finished_at" => "2026-11-22T06:05:15.962389924Z",
      "send_state" => "none"
    }

    FakeAPI.seed_turn(
      fake,
      work.session.coop_session_id,
      work.turn.coop_turn_id,
      "failed",
      failure
    )

    assert Executor.run(work, options(fake)) ==
             {:error,
              {:work_provider_unavailable, ~U[2026-11-22 06:05:15.962389Z], "acp_process_error",
               detail}}

    for sent_state <- ["intent", "sent"] do
      FakeAPI.seed_turn(
        fake,
        work.session.coop_session_id,
        work.turn.coop_turn_id,
        "failed",
        %{failure | "send_state" => sent_state}
      )

      assert Executor.run(work, options(fake)) ==
               {:error, {:work_turn_terminal, "failed", "acp_process_error", detail}}
    end

    assert FakeAPI.state(fake).submit_count == 0
  end

  # The provider's exhausted HTTP 429 retries stopped a live task on 2026-10-28.
  test "a provider rate limit keeps its failure time for automatic queue recovery" do
    work = bound_turn!("provider-throttle")
    {:ok, fake} = fake_for(work, [])

    detail =
      "provider rate limited the turn: exceeded retry limit, last status: 429 Too Many Requests"

    FakeAPI.seed_turn(fake, work.session.coop_session_id, work.turn.coop_turn_id, "failed", %{
      "error_code" => "rate_limited",
      "error_detail" => detail,
      "finished_at" => "2026-10-28T06:08:35Z"
    })

    assert Executor.run(work, options(fake)) ==
             {:error, {:work_provider_limited, ~U[2026-10-28 06:08:35Z], "rate_limited", detail}}

    assert FakeAPI.state(fake).submit_count == 0
  end

  test "a rate limit without provider timing uses the retained turn time for backoff" do
    work = bound_turn!("provider-throttle-no-time")
    {:ok, fake} = fake_for(work, [])

    FakeAPI.seed_turn(fake, work.session.coop_session_id, work.turn.coop_turn_id, "failed", %{
      "error_code" => "rate_limited"
    })

    assert Executor.run(work, options(fake)) ==
             {:error, {:work_provider_limited, work.turn.inserted_at, "rate_limited", nil}}
  end

  test "a queued remote turn has a bounded wait and renews a long-lived local lease" do
    work = bound_turn!("queued-timeout")
    {:ok, fake} = fake_for(work, [])
    FakeAPI.seed_turn(fake, work.session.coop_session_id, work.turn.coop_turn_id, "queued")

    counter = start_supervised!({Agent, fn -> 0 end})

    monotonic = fn -> Agent.get_and_update(counter, fn value -> {value, value + 25_000} end) end

    assert Executor.run(
             work,
             options(fake)
             |> Keyword.put(:lease_seconds, 60)
             |> Keyword.put(:max_polls, 1)
             |> Keyword.put(:monotonic_ms, monotonic)
           ) == {:error, {:work_poll_window_elapsed, :turn}}

    reloaded = Ryker.Repo.get!(Ryker.Work.Turn, work.turn.id)
    assert reloaded.lease_ref == work.lease_ref
    assert DateTime.compare(reloaded.lease_expires_at, work.turn.lease_expires_at) in [:gt, :eq]
  end

  test "malformed candidate and completed receipts stop at the Coop protocol boundary" do
    malformed = bound_turn!("malformed-candidate")
    {:ok, malformed_fake} = fake_for(malformed, [])

    FakeAPI.update(malformed_fake, fn state ->
      turn = %{
        "candidate" => %{
          "attempt" => 1,
          "message" => reply("Wrong digest."),
          "sha256" => String.duplicate("0", 64)
        },
        "id" => malformed.turn.coop_turn_id,
        "revision" => 1,
        "session_id" => malformed.session.coop_session_id,
        "state" => "awaiting_validation"
      }

      %{state | turn: turn}
    end)

    assert Executor.run(malformed, options(malformed_fake)) ==
             {:error, {:coop_protocol_error, :candidate_digest}}

    completed = accepted_intent_turn!("missing-receipt")
    {:ok, completed_fake} = fake_for(completed, [])

    FakeAPI.update(completed_fake, fn state ->
      turn = %{
        "assistant_message" => completed.turn.candidate,
        "id" => completed.turn.coop_turn_id,
        "revision" => 2,
        "session_id" => completed.session.coop_session_id,
        "state" => "completed",
        "validation_attempt" => completed.turn.candidate_attempt,
        "validation_candidate_sha256" => completed.turn.candidate_sha256
      }

      %{state | turn: turn}
    end)

    assert Executor.run(completed, options(completed_fake)) ==
             {:error, {:coop_protocol_error, :validation_receipt}}
  end

  test "a completed receipt belongs to the exact staged candidate attempt" do
    claim = accepted_intent_turn!("stale-completed-attempt", 2)
    {:ok, fake} = fake_for(claim, [])

    FakeAPI.update(fake, fn state ->
      completed = %{
        "assistant_message" => claim.turn.candidate,
        "id" => claim.turn.coop_turn_id,
        "session_id" => claim.session.coop_session_id,
        "state" => "completed",
        "validation_attempt" => 1,
        "validation_candidate_sha256" => claim.turn.candidate_sha256,
        "validation_receipt" => "validation:stale-attempt"
      }

      %{state | turn: completed}
    end)

    assert Executor.run(claim, options(fake)) ==
             {:error, {:coop_protocol_error, :validation_attempt}}

    persisted = Ryker.Repo.get!(Ryker.Work.Turn, claim.turn.id)
    assert persisted.status == :pending
    assert persisted.result_ref == nil
  end

  test "invalid validation context fails locally before Coop is mutated" do
    Enum.each(
      [fn _claim -> :invalid end, fn _claim -> {:error, :context_unavailable} end],
      fn validation_context ->
        claim = claim_episode!("bad-context-#{System.unique_integer([:positive])}")
        {:ok, fake} = FakeAPI.start_link([reply("Must not be validated.")])

        FakeAPI.update(fake, fn state ->
          %{state | session: %{state.session | "id" => "remote:#{claim.episode.id}"}}
        end)

        expected =
          if validation_context.(claim) == :invalid,
            do: {:error, {:invalid_work_executor, :validation_context}},
            else: {:error, :context_unavailable}

        assert Executor.run(
                 claim,
                 Keyword.put(options(fake), :validation_context, validation_context)
               ) == expected

        assert FakeAPI.state(fake).validations == []
      end
    )
  end

  test "remote cancellation failure, uncertainty, and preexisting terminal state are explicit" do
    terminal = cancel_claim!("already-terminal", "completed")
    {:ok, terminal_fake} = fake_for(terminal, [])

    FakeAPI.seed_turn(
      terminal_fake,
      terminal.session.coop_session_id,
      terminal.turn.coop_turn_id,
      "completed"
    )

    assert {:ok, %{status: :cancelled}} = Executor.run(terminal, options(terminal_fake))
    assert FakeAPI.state(terminal_fake).cancel_keys == []

    failed = cancel_claim!("cancel-failed", "running")
    {:ok, failed_fake} = fake_for(failed, [])
    FakeAPI.seed_turn(failed_fake, failed.session.coop_session_id, failed.turn.coop_turn_id)

    FakeAPI.seed_operation(
      failed_fake,
      OperationKeys.cancel(failed.turn.id, 1),
      failed_operation("revision_conflict", "CancelTurn")
    )

    assert {:error,
            {:work_generation_spent, :cancellation,
             {:coop_operation_failed, "revision_conflict", _detail}}} =
             Executor.run(failed, options(failed_fake))

    unresolved = cancel_claim!("cancel-uncertain", "running")
    {:ok, unresolved_fake} = fake_for(unresolved, [])

    FakeAPI.seed_turn(
      unresolved_fake,
      unresolved.session.coop_session_id,
      unresolved.turn.coop_turn_id
    )

    FakeAPI.seed_operation(
      unresolved_fake,
      OperationKeys.cancel(unresolved.turn.id, 1),
      uncertain_operation("operation_uncertain", "CancelTurn")
    )

    assert {:error,
            {:work_cancellation_unresolved,
             {:coop_operation_uncertain, "operation_uncertain", _detail}}} =
             Executor.run(unresolved, options(unresolved_fake))
  end

  test "successful operation journals recover session and turn resources" do
    session_claim = claim_episode!("journal-session")
    {:ok, session_fake} = fake_for(session_claim, [reply("Recovered session operation.")])

    FakeAPI.seed_operation(
      session_fake,
      create_key(session_claim),
      succeeded_operation(
        "CreateRemoteSession",
        "session",
        "remote:#{session_claim.episode.id}"
      )
    )

    assert {:ok, %{status: :accepted}} = Executor.run(session_claim, options(session_fake))
    assert FakeAPI.state(session_fake).create_count == 0

    turn_claim = claim_with_bound_session!("journal-turn")
    {:ok, turn_fake} = fake_for(turn_claim, [reply("Recovered turn operation.")])

    strip_turn = fn fallback ->
      {:ok, %{"operation" => operation, "turn" => _turn}} = fallback.()
      {:ok, %{"operation" => operation}}
    end

    assert {:ok, %{status: :accepted}} =
             Executor.run(
               turn_claim,
               protocol_options(turn_fake, %{submit_turn: strip_turn})
             )

    assert FakeAPI.state(turn_fake).submit_count == 1
  end

  test "a malformed successful mutation response reconciles the exact operation journal" do
    create_claim = claim_episode!("malformed-success-create")
    {:ok, create_fake} = fake_for(create_claim, [reply("Recovered malformed create response.")])

    malformed_after_commit = fn fallback ->
      _committed_response = fallback.()
      {:ok, %{"unexpected" => true}}
    end

    assert {:ok, %{status: :accepted}} =
             Executor.run(
               create_claim,
               protocol_options(create_fake, %{create_session: malformed_after_commit})
             )

    submit_claim = claim_with_bound_session!("malformed-success-submit")
    {:ok, submit_fake} = fake_for(submit_claim, [reply("Recovered malformed submit response.")])

    assert {:ok, %{status: :accepted}} =
             Executor.run(
               submit_claim,
               protocol_options(submit_fake, %{submit_turn: malformed_after_commit})
             )

    validation_claim = claim_episode!("malformed-success-validation")

    {:ok, validation_fake} =
      fake_for(validation_claim, [reply("Recovered malformed validation response.")])

    assert {:ok, %{status: :accepted}} =
             Executor.run(
               validation_claim,
               protocol_options(validation_fake, %{validate_candidate: malformed_after_commit})
             )

    cancellation_claim = cancel_claim!("malformed-success-cancel", "running")
    {:ok, cancellation_fake} = fake_for(cancellation_claim, [])

    FakeAPI.seed_turn(
      cancellation_fake,
      cancellation_claim.session.coop_session_id,
      cancellation_claim.turn.coop_turn_id,
      "running"
    )

    assert {:ok, %{status: :cancelled}} =
             Executor.run(
               cancellation_claim,
               protocol_options(cancellation_fake, %{
                 cancel_turn: malformed_after_commit,
                 close_session: malformed_after_commit
               })
             )
  end

  test "malformed create, submit, and resource envelopes cannot enter durable custody" do
    create_claim = claim_episode!("bad-create-envelope")
    {:ok, create_fake} = fake_for(create_claim, [reply("unused")])

    assert Executor.run(
             create_claim,
             protocol_options(create_fake, %{create_session: {:ok, %{"unexpected" => true}}})
           ) ==
             {:error,
              {:coop_mutation_response_unresolved, :create_session, :create_session_response}}

    revision_claim = claim_with_bound_session!("bad-session-revision")
    {:ok, revision_fake} = fake_for(revision_claim, [reply("unused")])

    assert Executor.run(
             revision_claim,
             protocol_options(revision_fake, %{
               get_session:
                 {:ok,
                  %{
                    "external_ref" => revision_claim.session.external_ref,
                    "id" => revision_claim.session.coop_session_id,
                    "job_ref" => revision_claim.session.external_ref,
                    "job_digest" => FakeAPI.state(revision_fake).session["job_digest"],
                    "state" => "open"
                  }}
             })
           ) == {:error, {:coop_protocol_error, :resource_revision}}

    submit_claim = claim_with_bound_session!("bad-submit-envelope")
    {:ok, submit_fake} = fake_for(submit_claim, [reply("unused")])

    assert Executor.run(
             submit_claim,
             protocol_options(submit_fake, %{submit_turn: {:ok, %{"unexpected" => true}}})
           ) ==
             {:error, {:coop_mutation_response_unresolved, :submit_turn, :submit_turn_response}}

    turn_claim = claim_with_bound_session!("bad-turn-resource")
    {:ok, turn_fake} = fake_for(turn_claim, [reply("unused")])

    assert Executor.run(
             turn_claim,
             protocol_options(turn_fake, %{submit_turn: {:ok, %{"turn" => %{}}}})
           ) ==
             {:error,
              {:coop_mutation_response_unresolved, :submit_turn,
               {:coop_protocol_error, :turn_resource}}}
  end

  test "direct validation cleanup and uncertainty reconcile the exact remote candidate" do
    cleanup_claim = claim_episode!("direct-cleanup")
    {:ok, cleanup_fake} = fake_for(cleanup_claim, [reply("Cleanup retry.")])

    cleanup_error =
      {:error, {:coop_error, 503, "session_cleanup_error", "cleanup unavailable"}}

    assert Executor.run(
             cleanup_claim,
             protocol_options(cleanup_fake, %{validate_candidate: cleanup_error})
           ) ==
             {:error,
              {:work_generation_spent, :validation,
               {:coop_error, 503, "session_cleanup_error", "cleanup unavailable"}}}

    uncertain_claim = claim_episode!("direct-validation-uncertain")
    {:ok, uncertain_fake} = fake_for(uncertain_claim, [reply("Uncertain validation.")])

    uncertain_error =
      {:error, {:coop_error, 409, "operation_uncertain", "outcome unknown"}}

    assert Executor.run(
             uncertain_claim,
             protocol_options(uncertain_fake, %{validate_candidate: uncertain_error})
           ) ==
             {:error,
              {:work_execution_blocked,
               {:coop_error, 409, "operation_uncertain", "outcome unknown"}}}

    malformed_claim = claim_episode!("bad-validation-envelope")
    {:ok, malformed_fake} = fake_for(malformed_claim, [reply("Malformed validation.")])

    assert Executor.run(
             malformed_claim,
             protocol_options(malformed_fake, %{
               validate_candidate: {:ok, %{"unexpected" => true}}
             })
           ) ==
             {:error,
              {:coop_mutation_response_unresolved, :validate_candidate, :validation_response}}
  end

  test "an uncertain reject that already resumed the turn keeps the same model turn alive" do
    claim = claim_episode!("uncertain-reject-resumed")

    {:ok, fake} =
      fake_for(claim, [
        silent("This invalid first candidate must be repaired."),
        reply("The repaired answer remains in the same logical turn.")
      ])

    uncertain_after_reject = fn fallback ->
      assert {:ok, %{"turn" => _next_candidate}} = fallback.()

      FakeAPI.update(fake, fn state ->
        %{state | turn: state.turn |> Map.put("candidate", nil) |> Map.put("state", "queued")}
      end)

      {:error, {:coop_error, 409, "operation_uncertain", "response lost after reject"}}
    end

    assert Executor.run(
             claim,
             protocol_options(fake, %{validate_candidate: uncertain_after_reject})
             |> Keyword.put(:max_polls, 1)
           ) == {:error, {:work_poll_window_elapsed, :turn}}

    state = FakeAPI.state(fake)
    assert state.submit_count == 1
    assert Enum.map(state.validations, & &1.verdict) == [:reject]
    assert state.turn["state"] == "queued"
  end

  # A local lint correction was ready, but eight worker-side 500s consumed its
  # retry budget. A terminal validation failure can safely retry the same answer.
  test "a terminal internal validation failure spends its key and preserves the candidate" do
    claim = claim_episode!("terminal-validation-server-error")
    {:ok, fake} = fake_for(claim, [reply("The existing check passed.")])
    reason = {:coop_operation_failed, "internal_error", "internal server error"}

    fail_validation = fn _fallback ->
      {:ok,
       %{
         "operation" => %{
           "method" => "ValidateTurnCandidate",
           "state" => "failed",
           "error_code" => "internal_error",
           "error_detail" => "internal server error"
         }
       }}
    end

    assert Executor.run(claim, protocol_options(fake, %{validate_candidate: fail_validation})) ==
             {:error, {:work_generation_spent, :validation, reason}}

    turn = Repo.get!(Ryker.Work.Turn, claim.turn.id)
    assert turn.validation_generation > claim.turn.validation_generation
    assert is_binary(turn.candidate_sha256)
    assert turn.validation_intent["verdict"] == "accept"

    assert {:ok, %{status: :accepted}} = Executor.run(%{claim | turn: turn}, options(fake))
    assert FakeAPI.state(fake).submit_count == 1
  end

  test "direct cancellation conflicts and uncertain outcomes preserve remote custody" do
    conflict = cancel_claim!("direct-cancel-conflict", "running")
    {:ok, conflict_fake} = fake_for(conflict, [])
    FakeAPI.seed_turn(conflict_fake, conflict.session.coop_session_id, conflict.turn.coop_turn_id)

    conflict_error =
      {:error, {:coop_error, 409, "revision_conflict", "remote advanced"}}

    assert Executor.run(
             conflict,
             protocol_options(conflict_fake, %{cancel_turn: conflict_error})
           ) ==
             {:error,
              {:work_generation_spent, :cancellation,
               {:coop_error, 409, "revision_conflict", "remote advanced"}}}

    uncertain = cancel_claim!("direct-cancel-uncertain", "running")
    {:ok, uncertain_fake} = fake_for(uncertain, [])

    FakeAPI.seed_turn(
      uncertain_fake,
      uncertain.session.coop_session_id,
      uncertain.turn.coop_turn_id
    )

    uncertain_error =
      {:error, {:coop_error, 409, "operation_uncertain", "outcome unknown"}}

    assert Executor.run(
             uncertain,
             protocol_options(uncertain_fake, %{cancel_turn: uncertain_error})
           ) ==
             {:error,
              {:work_cancellation_unresolved,
               {:coop_error, 409, "operation_uncertain", "outcome unknown"}}}

    malformed = cancel_claim!("bad-cancel-envelope", "running")
    {:ok, malformed_fake} = fake_for(malformed, [])

    FakeAPI.seed_turn(
      malformed_fake,
      malformed.session.coop_session_id,
      malformed.turn.coop_turn_id
    )

    assert Executor.run(
             malformed,
             protocol_options(malformed_fake, %{cancel_turn: {:ok, %{"unexpected" => true}}})
           ) ==
             {:error, {:coop_mutation_response_unresolved, :cancel_turn, :cancel_turn_response}}
  end

  test "executor rejects unsafe settings and claims without touching work" do
    claim = claim_episode!("invalid-options")
    {:ok, fake} = fake_for(claim, [reply("unused")])
    valid = options(fake)

    cases = [
      {Keyword.put(valid, :api, "module"), :api},
      {Keyword.put(valid, :lease_seconds, 0), :lease_seconds},
      # Computing the heartbeat before validation raised on a fractional lease.
      {Keyword.put(valid, :lease_seconds, 1.5), :lease_seconds},
      {Keyword.put(valid, :max_block_ms, 20_000), :max_block_ms},
      {Keyword.put(valid, :max_polls, 0), :max_polls},
      {Keyword.put(valid, :monotonic_ms, :clock), :monotonic_ms},
      {Keyword.put(valid, :poll_interval_ms, 20_000), :poll_interval_ms},
      {Keyword.put(valid, :sleep, :sleep), :sleep},
      {Keyword.put(valid, :validation_context, :context), :validation_context}
    ]

    Enum.each(cases, fn {invalid, field} ->
      assert Executor.run(claim, invalid) == {:error, {:invalid_work_executor, field}}
    end)

    assert Executor.run(claim, Keyword.put(valid, :unknown, true)) ==
             {:error, {:invalid_work_executor, :options}}

    # An answer is checked on PostgreSQL's clock, which acceptance and every wait use; the
    # executor's own host clock let a deadline pass one check and fail the other (2026-10-04
    # review).
    assert Executor.run(claim, Keyword.put(valid, :now, fn -> @now end)) ==
             {:error, {:invalid_work_executor, :options}}

    assert Executor.run(claim, :invalid) == {:error, {:invalid_work_executor, :options}}
    assert Executor.run(%{}, valid) == {:error, {:invalid_work_executor, :claim}}

    delivery = %{claim | turn: %{claim.turn | status: :delivery_pending}}
    assert Executor.run(delivery, valid) == {:error, :work_delivery_requires_gateway}

    settled = %{claim | turn: %{claim.turn | status: :settled}}
    assert Executor.run(settled, valid) == {:error, :work_turn_not_executable}

    malformed_submission = %{claim | turn: %{claim.turn | submission: "not-a-document"}}
    assert Executor.run(malformed_submission, valid) == {:error, :work_submission_missing}

    assert Executor.run(claim, api: FakeAPI) ==
             {:error, {:invalid_work_executor, :options}}
  end

  test "session creation reconciles both operation-only and lost-response outcomes" do
    Enum.each([:operation_only, :lost_response], fn mode ->
      claim = claim_episode!("create-reconcile-#{mode}")
      {:ok, fake} = fake_for(claim, [reply("Recovered create #{mode}.")])

      override = fn fallback ->
        {:ok, %{"operation" => operation, "session" => _session}} = fallback.()

        case mode do
          :operation_only -> {:ok, %{"operation" => operation}}
          :lost_response -> {:error, {:coop_transport_error, :response_lost}}
        end
      end

      assert {:ok, %{status: :accepted}} =
               Executor.run(claim, protocol_options(fake, %{create_session: override}))

      assert FakeAPI.state(fake).create_count == 1
    end)
  end

  test "session and operation protocol failures cannot bind guessed resources" do
    operation_error = claim_episode!("operation-read-error")
    {:ok, operation_fake} = fake_for(operation_error, [reply("unused")])

    assert Executor.run(
             operation_error,
             protocol_options(operation_fake, %{operation_by_key: {:error, :journal_down}})
           ) == {:error, :journal_down}

    bad_session = claim_episode!("bad-session-resource")
    {:ok, session_fake} = fake_for(bad_session, [reply("unused")])

    assert Executor.run(
             bad_session,
             protocol_options(session_fake, %{create_session: {:ok, %{"session" => %{}}}})
           ) ==
             {:error,
              {:coop_mutation_response_unresolved, :create_session,
               {:coop_protocol_error, :session_resource}}}

    bad_operation = claim_episode!("bad-operation-state")
    {:ok, bad_operation_fake} = fake_for(bad_operation, [reply("unused")])

    FakeAPI.seed_operation(
      bad_operation_fake,
      create_key(bad_operation),
      %{"id" => "op-invalid", "state" => "mystery"}
    )

    assert Executor.run(bad_operation, options(bad_operation_fake)) ==
             {:error, {:coop_protocol_error, :operation_state}}
  end

  test "turn submission distinguishes direct conflict, uncertainty, and journal failure" do
    conflict = claim_with_bound_session!("direct-submit-conflict")
    {:ok, conflict_fake} = fake_for(conflict, [reply("unused")])
    conflict_error = {:error, {:coop_error, 409, "revision_conflict", "stale revision"}}

    assert Executor.run(
             conflict,
             protocol_options(conflict_fake, %{submit_turn: conflict_error})
           ) ==
             {:error,
              {:work_generation_spent, :turn_submit,
               {:coop_error, 409, "revision_conflict", "stale revision"}}}

    uncertain = claim_with_bound_session!("submit-uncertain")
    {:ok, uncertain_fake} = fake_for(uncertain, [reply("unused")])

    FakeAPI.seed_operation(
      uncertain_fake,
      turn_key(uncertain),
      uncertain_operation("operation_uncertain", "SubmitTurn")
    )

    assert {:error,
            {:work_execution_blocked, {:coop_operation_uncertain, "operation_uncertain", _detail}}} =
             Executor.run(uncertain, options(uncertain_fake))

    journal_error = claim_with_bound_session!("submit-journal-error")
    {:ok, journal_fake} = fake_for(journal_error, [reply("unused")])

    assert Executor.run(
             journal_error,
             protocol_options(journal_fake, %{operation_by_key: {:error, :journal_down}})
           ) == {:error, :journal_down}
  end

  test "a restarted validator reuses the exact frozen intent and candidate" do
    claim = accepted_intent_turn!("frozen-intent-resume")
    {:ok, fake} = fake_for(claim, [])

    FakeAPI.update(fake, fn state ->
      turn = %{
        "candidate" => %{
          "attempt" => claim.turn.candidate_attempt,
          "message" => claim.turn.candidate,
          "sha256" => claim.turn.candidate_sha256
        },
        "id" => claim.turn.coop_turn_id,
        "revision" => 1,
        "session_id" => claim.session.coop_session_id,
        "state" => "awaiting_validation"
      }

      %{state | turn: turn}
    end)

    assert {:ok, %{status: :accepted}} = Executor.run(claim, options(fake))
    assert Enum.map(FakeAPI.state(fake).validations, & &1.verdict) == [:accept]

    malformed = bound_turn!("candidate-shape")
    {:ok, malformed_fake} = fake_for(malformed, [])

    FakeAPI.update(malformed_fake, fn state ->
      turn = %{
        "candidate" => %{"attempt" => 1},
        "id" => malformed.turn.coop_turn_id,
        "revision" => 1,
        "session_id" => malformed.session.coop_session_id,
        "state" => "awaiting_validation"
      }

      %{state | turn: turn}
    end)

    assert Executor.run(malformed, options(malformed_fake)) ==
             {:error, {:coop_protocol_error, :candidate}}
  end

  test "a validation-context provider may return its durable snapshot explicitly" do
    claim = claim_episode!("explicit-validation-context")
    {:ok, fake} = fake_for(claim, [reply("Used the supplied host context.")])

    context = %{
      "artifact_refs" => [],
      "guidance_requirements" => [],
      "records" => %{},
      "visible_reply_required" => true
    }

    assert {:ok, %{status: :accepted}} =
             Executor.run(
               claim,
               Keyword.put(options(fake), :validation_context, fn _claim -> {:ok, context} end)
             )
  end

  # The session works on a confirmed task in `repository_ref`.
  defp task_session!(session, repository_ref, workspace_task) do
    session
    |> Ecto.Changeset.change(repository_ref: repository_ref, workspace_task: workspace_task)
    |> Repo.update!()
  end

  defp retry_inspected_work(claim) do
    fingerprint = Repo.get!(Ryker.Work.Turn, claim.turn.id) |> Custody.recovery_fingerprint()
    Custody.retry_blocked(claim.episode.key, fingerprint)
  end

  defp claim_episode!(suffix), do: claim_episode!(suffix, nil, :live)

  defp claim_after_human_reply!(wait_kind \\ :event) do
    first = claim_episode!("quiet-human-followup")

    candidate = initial_wait_reply(first, wait_kind)
    {:ok, fake} = FakeAPI.start_link([candidate])

    assert {:ok, %{turn: accepted}} = Executor.run(first, options(fake))

    assert {:ok, _} =
             Episodes.apply(
               EpisodeFixtures.admit_input(%{
                 actor_ref: "slack:app:B0BHPQTBMA7",
                 episode_id: first.episode.id,
                 episode_key: first.episode.key,
                 native_input_id: "tfc-unchanged-followup",
                 destination: %{
                   transport: first.episode.destination_transport,
                   conversation_ref: first.episode.destination_conversation_ref,
                   thread_ref: first.episode.destination_thread_ref
                 },
                 occurred_at: DateTime.add(@now, 1),
                 payload: %{"text" => "Run still pending"},
                 turn_ref: "queued:tfc-followup"
               })
             )

    assert {:ok, delivery} = Custody.claim_next("quiet-human-delivery", 60, :delivery)

    assert {:ok, receipt} =
             DeliveryReceipt.new(
               accepted.delivery_ref,
               first.episode.destination_transport,
               first.episode.destination_conversation_ref,
               first.episode.destination_thread_ref,
               "1787932807.004100"
             )

    assert {:ok, _} =
             Custody.confirm_delivery(
               first.episode.id,
               first.episode.key,
               first.turn.turn_ref,
               delivery.lease_ref,
               receipt
             )

    assert {:ok, next} = Custody.claim_next("quiet-human-next", 60, :work)
    next
  end

  defp initial_wait_reply(first, :input) do
    assert {:ok, question} =
             Records.create(Records.token(first.turn), "verify", "input_request", %{
               "question" => "Can you share the verification output?",
               "choices" => []
             })

    reply("Can you share the verification output?")
    |> Jason.decode!()
    |> put_in(["outcome", "state"], "waiting_for_input")
    |> put_in(["outcome", "record_refs"], [question.ref])
    |> Jason.encode!()
  end

  defp initial_wait_reply(_first, :event),
    do: reply("The plan is ready; I will report the apply outcome.")

  defp claim_episode!(suffix, payload), do: claim_episode!(suffix, payload, :live)

  defp claim_episode!(suffix, payload, execution_mode),
    do: claim_episode!(suffix, payload, execution_mode, nil)

  defp claim_episode!(suffix, payload, execution_mode, authority_digest) do
    claim_episode!(suffix, payload, execution_mode, authority_digest, nil, nil)
  end

  defp claim_episode!(
         suffix,
         payload,
         execution_mode,
         authority_digest,
         repository_ref,
         repository_context,
         actor_ref \\ "slack:user:U-stage3"
       ) do
    id = Ecto.UUID.generate()

    command =
      EpisodeFixtures.admit_input(%{
        actor_ref: actor_ref,
        episode_id: id,
        episode_key: "work-executor:#{suffix}:#{id}",
        execution_mode: execution_mode,
        native_input_id: "slack-message:#{suffix}:#{id}",
        occurred_at: @now,
        payload: payload || %{"text" => "Please handle #{suffix}."},
        turn_ref: "turn:#{suffix}:#{id}"
      })

    assert {:ok, _transition} = Episodes.apply(command)

    assert {:ok, _session} =
             WorkSessions.pin_episode(id, "work-read-only", String.duplicate("a", 64),
               authority_digest: authority_digest,
               repository_ref: repository_ref,
               repository_context: repository_context
             )

    assert {:ok, claim} = Custody.claim_next("worker:#{suffix}", 60, :work)
    :ok = Ryker.Knowledge.KnowledgeSnapshot.expose(claim, [])
    claim
  end

  # A routine deployment answer without a fresh measurement must never
  # consume an acceptance or post to the originating Slack thread.
  test "verification with no independent evidence yields to investigation before acceptance" do
    claim = claim_episode!("verify-proof")

    pin = %{
      "kind" => "deployment_readiness",
      "opening" => claim.turn.turn_ref,
      "policy" => claim.session.policy,
      "policy_digest" => claim.session.policy_digest
    }

    session = claim.session |> Session.Changeset.pin_verification(pin) |> Repo.update!()
    claim = %{claim | session: session}
    {:ok, fake} = fake_for(claim, [simple_candidate()])
    assert Executor.run(claim, options(fake)) == {:error, :work_verification_escalated}
    turn = Repo.reload!(claim.turn)
    refute turn.validation_intent
    refute turn.delivery_document
  end

  # A reported result beside a measured one still cannot verify a rollout.
  # A source-code excerpt cannot prove running health even when inspected.
  test "verification needs fresh runtime evidence and escalates conflicting or mixed support" do
    claim = claim_episode!("rollout-proof")
    claim = %{claim | session: %{claim.session | verification: %{"kind" => "terraform_apply"}}}
    id = Ecto.UUID.generate()
    observed = verification_record!(claim.turn, id, "supports", true)
    reported = verification_record!(claim.turn, id, "supports", false)
    final = %{state: :complete, record_refs: [observed.ref]}
    escalate = {:error, :work_verification_escalated}
    assert Ryker.Work.Verification.validate(claim, final) == escalate

    Repo.insert!(%Ryker.StateTools.CallRecord{
      turn_id: claim.turn.id,
      status: "completed",
      tool: "wait_for_run",
      called_at: @now,
      answered_at: @now,
      emisar_run: %{"status" => "success", "run_id" => id},
      diagnostic_sources: %{id => [observed.payload["source_excerpt_digest"]]}
    })

    assert Ryker.Work.Verification.validate(claim, final) == :ok
    observer = %{claim | turn: %{claim.turn | turn_ref: "turn:recheck:#{claim.turn.id}"}}
    assert Ryker.Work.Verification.validate(observer, final) == :ok
    mixed = %{final | record_refs: [observed.ref, reported.ref]}
    assert Ryker.Work.Verification.validate(claim, mixed) == escalate
    assert Ryker.Work.Verification.validate(observer, mixed) == {:error, :work_recheck_unresolved}
    verification_record!(claim.turn, id, "contradicts", true)
    assert Ryker.Work.Verification.validate(claim, final) == escalate
  end

  defp verification_record!(turn, source, relation, observed) do
    id = Ecto.UUID.generate()

    payload = %{
      "source_id" => source,
      "relation" => relation,
      "source_excerpt_digest" => Ryker.Crypto.sha256_hex(source)
    }

    Repo.insert!(%Ryker.Records.Record{
      episode_id: turn.episode_id,
      turn_id: turn.id,
      kind: "evidence",
      operation_id: id,
      payload: payload,
      payload_fingerprint: Ryker.CanonicalJSON.digest(payload),
      directly_observed: observed,
      ref: "record:evidence:#{id}",
      status: :open
    })
  end

  # One accepted turn with no exporter in the picture at all: the baseline every
  # evidence-collection variant above has to reproduce exactly.
  defp accepted_turn_without_evidence! do
    claim = claim_episode!("evidence-baseline-#{System.unique_integer([:positive])}")
    candidate = simple_candidate()
    {:ok, fake} = fake_for(claim, [candidate])

    assert {:ok, %{status: :accepted, turn: turn}} = Executor.run(claim, options(fake))

    %{turn: turn, state: FakeAPI.state(fake), candidate: candidate}
  end

  defp simple_candidate do
    Jason.encode!(%{
      "decision_reason" => nil,
      "delivery" => "reply",
      "message" => "Handled exactly as asked.",
      "outcome" => %{"artifact_refs" => [], "record_refs" => [], "state" => "complete"}
    })
  end

  defp options(fake) do
    [
      api: FakeAPI,
      client: fake,
      lease_seconds: 60,
      max_block_ms: 1_000,
      max_polls: 20,
      monotonic_ms: fn -> 0 end,
      poll_interval_ms: 0,
      sleep: fn _milliseconds -> :ok end
    ]
  end

  defp bound_turn!(suffix) do
    claim = claim_episode!(suffix)

    assert {:ok, submission} = Inspectors.submission(claim)

    assert {:ok, turn} =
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
               "coop-session:#{claim.episode.id}"
             )

    assert {:ok, turn} =
             Custody.bind_turn(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               session.generation,
               turn.submit_generation,
               "coop-turn:#{claim.episode.id}"
             )

    %{claim | session: session, turn: turn}
  end

  defp claim_with_bound_session!(suffix) do
    claim = claim_episode!(suffix)
    assert {:ok, submission} = Inspectors.submission(claim)

    assert {:ok, turn} =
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
               "remote:#{claim.episode.id}"
             )

    %{claim | session: session, turn: turn}
  end

  # Keep the retained complete reply bytes; these cases test the host's
  # disclosure/rotation boundary rather than asking a model to recreate it.
  defp captured_complete_reply do
    "testdata/work/terraform-automation-recovery.json"
    |> File.read!()
    |> Jason.decode!()
    |> Map.fetch!("invalid_validation_calls")
    |> hd()
    |> Jason.encode!()
  end

  defp move_knowledge_environment!(source, document, environment_ref) do
    source.id
    |> Ryker.Learning.ConversationObservation.Query.by_id()
    |> Repo.fetch!()
    |> Ecto.Changeset.change(environment_ref: environment_ref, environment_known: true)
    |> Repo.update!()

    "knowledge:" <> id = document["source_ref"]

    id
    |> ConversationKnowledge.Query.by_id()
    |> Repo.fetch!()
    |> Ecto.Changeset.change(environment_ref: environment_ref, environment_known: true)
    |> Repo.update!()

    Map.merge(document, %{"environment_ref" => environment_ref, "environment_known" => true})
  end

  defp claim_with_bound_empty_session!(suffix, authority_digest \\ nil) do
    claim = claim_episode!(suffix, nil, :live, authority_digest)

    assert {:ok, session} =
             Custody.bind_session(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               claim.session.generation,
               claim.session.create_generation,
               "remote:#{claim.episode.id}"
             )

    %{claim | session: session}
  end

  defp claim_with_bound_repository_context!(suffix, repository_ref, read_only_repositories) do
    repository_context = %{
      "context_ref" => "platform",
      "parallel_goal_limit" => 2,
      "primary_repository" => repository_ref,
      "read_only_repositories" => read_only_repositories
    }

    claim =
      claim_episode!(suffix, nil, :live, nil, repository_ref, repository_context)

    assert {:ok, session} =
             Custody.bind_session(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               claim.session.generation,
               claim.session.create_generation,
               "remote:#{claim.episode.id}"
             )

    %{claim | session: session}
  end

  defp accepted_intent_turn!(suffix, attempt \\ 1) do
    claim = bound_turn!(suffix)
    candidate = reply("Validated answer.")
    sha256 = digest(candidate)

    assert {:ok, _staged_turn} =
             Custody.stage_candidate(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               nil,
               nil,
               candidate,
               sha256,
               attempt
             )

    assert {:ok, result} = Result.new(:reply, Jason.decode!(candidate))

    assert {:ok, turn} =
             Custody.prepare_validation(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               sha256,
               attempt,
               :accept,
               result
             )

    %{claim | turn: turn}
  end

  defp completed_runner_wait!(suffix) do
    claim = bound_turn!(suffix)
    harvested = "testdata/work/hosted-runner-waiting.json" |> File.read!() |> Jason.decode!()
    candidate = Jason.encode!(harvested["candidate"])
    sha256 = digest(candidate)

    session =
      task_session!(claim.session, "emisar", %{
        "title" => "Bump hosted runner",
        "offer_ref" => "record:task_offer:runner"
      })

    assert {:ok, _} =
             Custody.stage_candidate(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               nil,
               nil,
               candidate,
               sha256,
               1
             )

    assert {:ok, result} =
             Result.new(:reply, harvested["candidate"], nil, %{
               "kind" => "wait",
               "wait_kind" => "input",
               "deadline_at" => nil,
               "wait_ref" => hd(harvested["candidate"]["outcome"]["record_refs"])
             })

    assert {:ok, turn} =
             Custody.prepare_validation(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               sha256,
               1,
               :accept,
               result
             )

    claim = %{claim | session: session, turn: turn}
    {:ok, fake} = fake_for(claim, [])

    FakeAPI.update(fake, fn state ->
      %{
        state
        | turn: %{
            "assistant_message" => candidate,
            "id" => turn.coop_turn_id,
            "session_id" => session.coop_session_id,
            "state" => "completed",
            "validation_attempt" => 1,
            "validation_candidate_sha256" => sha256,
            "validation_receipt" => "validation:runner-completed"
          }
      }
    end)

    {claim, fake}
  end

  defp cancel_claim!(suffix, _remote_state) do
    work = bound_turn!(suffix)

    assert {:ok, _requested} =
             Custody.request_cancel(
               work.episode.id,
               work.episode.key,
               work.turn.turn_ref,
               "cancel:#{work.turn.id}",
               "Stopped by the operator."
             )

    assert {:ok, claim} = Custody.claim_next("worker:cancel:#{suffix}", 60, :work)
    :ok = Ryker.Knowledge.KnowledgeSnapshot.expose(claim, [])
    claim
  end

  # Places the session the fake just created on a worker, as the fleet does
  # once Coop has the session: its state tools are scoped to this placement.
  defp place_session!(coop_task_ref) do
    session = Repo.get_by!(Session, external_ref: coop_task_ref)
    worker_id = "worker-#{session.id}"
    %{rows: [[now]]} = Repo.query!("SELECT clock_timestamp()")

    Repo.insert!(%Ryker.CoopFleet.Worker{
      id: worker_id,
      workspace_ref: "workspace-#{session.id}",
      certificate_sha256: String.duplicate("c", 64),
      protocol_version: "2",
      build_version: "coop-test",
      clock_at: now,
      sandbox_digest: String.duplicate("d", 64),
      capabilities: [%{"name" => "controller-tools", "version" => "1"}],
      capacity: %{
        "cooldown_until" => nil,
        "session_slots_free" => 1,
        "session_slots_total" => 1,
        "state" => "eligible",
        "turn_slots_free" => 1,
        "turn_slots_total" => 1,
        "workspace_slots_free" => 1,
        "workspace_slots_total" => 1
      },
      state: :eligible,
      last_seen_at: now
    })

    requirements = %{"repository_ref" => session.repository_ref}

    Repo.insert!(%Ryker.CoopFleet.Placement{
      id: Ecto.UUID.generate(),
      session_id: session.id,
      episode_id: session.episode_id,
      worker_id: worker_id,
      generation: 1,
      lease_ref: "lease-#{session.id}",
      lease_expires_at: DateTime.add(now, 300, :second),
      state: :active,
      requirements: requirements,
      requirements_fingerprint: Ryker.CanonicalJSON.digest(requirements)
    })
  end

  defp fake_for(claim, candidates, options \\ []) do
    saved = Repo.reload!(claim.session)

    pinned =
      if Keyword.get(options, :job_backed, true),
        do: WorkerJob.pin!(saved),
        else: saved

    with {:ok, fake} <- FakeAPI.start_link(candidates, options) do
      FakeAPI.update(fake, fn state ->
        session =
          Map.merge(state.session, %{
            "external_ref" => Session.coop_task_ref(claim.session),
            "id" => claim.session.coop_session_id || "remote:#{claim.episode.id}",
            "job_ref" => claim.session.external_ref,
            "job_digest" => pinned.worker_job_digest
          })

        %{state | session: session}
      end)

      {:ok, fake}
    end
  end

  defp claim_with_source_session!(suffix, repository_ref, source) do
    id = Ecto.UUID.generate()

    assert {:ok, _transition} =
             Episodes.apply(
               EpisodeFixtures.admit_input(%{
                 actor_ref: "slack:user:U-stage3",
                 episode_id: id,
                 episode_key: "work-executor:#{suffix}:#{id}",
                 execution_mode: :live,
                 native_input_id: "slack-message:#{suffix}:#{id}",
                 occurred_at: @now,
                 payload: %{"text" => "Please handle #{suffix}."},
                 turn_ref: "turn:#{suffix}:#{id}"
               })
             )

    assert {:ok, _session} =
             WorkSessions.pin_episode(id, "work-read-only", String.duplicate("a", 64),
               repository_ref: repository_ref,
               repository_source: source
             )

    assert {:ok, claim} = Custody.claim_next("worker:#{suffix}", 60, :work)
    :ok = Ryker.Knowledge.KnowledgeSnapshot.expose(claim, [])
    claim
  end

  defp claim_with_bound_source_session!(suffix, repository_ref, source) do
    claim = claim_with_source_session!(suffix, repository_ref, source)

    assert {:ok, session} =
             Custody.bind_session(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               claim.session.generation,
               claim.session.create_generation,
               "remote:#{claim.episode.id}"
             )

    %{claim | session: session}
  end

  # Structural stand-ins for Coop's version-1 binding and its freshness
  # receipts: the shapes are the frozen contract, the object ids are not
  # harvested from a real remote.
  defp source_binding(requested, values) do
    %{
      "admitted_tree" => Keyword.get(values, :admitted_tree, String.duplicate("e", 40)),
      "base_commit" => Keyword.fetch!(values, :base_commit),
      "default_commit" => Keyword.fetch!(values, :default_commit),
      "default_ref" => "refs/heads/main",
      "kind" => requested["kind"],
      "remote_identity" => "origin",
      "requested" => requested,
      "resolved_at" => "2026-09-11T08:00:00Z",
      "selected_commit" => Keyword.fetch!(values, :selected_commit),
      "selected_ref" => Keyword.fetch!(values, :selected_ref),
      "version" => 1
    }
    |> then(fn binding ->
      case requested do
        %{"kind" => "pull_request", "number" => number} ->
          Map.put(binding, "pull_request_number", number)

        _other ->
          binding
      end
    end)
  end

  defp refresh_task!(scope) do
    selected = String.duplicate("3", 40)
    parent = String.duplicate("4", 40)

    {claim, target, receipts} =
      if scope in [:new_pr, :other_base] do
        request = %{"kind" => "commit", "sha" => selected}
        claim = claim_with_source_session!("refresh-pr", "ryker", request)
        base_ref = if scope == :other_base, do: "refs/heads/release", else: "refs/heads/main"

        target =
          Ryker.Fixtures.GitHubActions.publication_target(%{
            "head_commit" => selected,
            "base_ref" => base_ref
          })

        {claim, target, [source_receipt("source", selected, selected, nil)]}
      else
        request = %{"kind" => "default"}
        claim = claim_with_bound_source_session!("refresh-task", "ryker", request)
        {claim, nil, []}
      end

    task = %{
      "offer_ref" => "record:task_offer:refresh",
      "purpose" => if(scope == :verification, do: "verification", else: "implementation"),
      "title" => "Refresh the base"
    }

    session =
      claim.session
      |> Ecto.Changeset.change(workspace_task: task, publication_target: target)
      |> Repo.update!()
      |> WorkerJob.pin!()

    claim = %{claim | session: session}
    source = session.worker_job_document["source"]["binding"]
    base = source["base_commit"]

    changes =
      FakeAPI.initial_changes(source)
      |> Map.merge(%{"parent_head" => parent, "patch" => "omitted patch bytes"})

    {:ok, fake} =
      fake_for(claim, [],
        changes: [changes],
        submit_errors: List.duplicate({:error, {:coop_unavailable, :submit}}, 2),
        workspace_task: %{
          "offer_ref" => task["offer_ref"],
          "id" => "task:refresh",
          "queue_id" => "queue:refresh",
          "task_id" => "task:refresh",
          "draft_sha256" => String.duplicate("d", 64)
        }
      )

    freshness = [source_receipt("primary", base, "refs/heads/main", base) | receipts]
    bind_source_session!(fake, source, base, [], freshness)
    {claim, fake, source, changes}
  end

  defp source_receipt(name, resolved, requested, workspace_base) do
    %{
      "fetched_at" => "2026-09-11T08:00:00Z",
      "name" => name,
      "remote_identity" => "origin",
      "requested_revision" => requested,
      "resolved_revision" => resolved,
      "stale_base_status" => "unknown",
      "version" => 2
    }
    |> then(fn receipt ->
      if workspace_base,
        do: Map.put(receipt, "workspace_base_revision", workspace_base),
        else: receipt
    end)
  end

  defp bind_source_session!(fake, binding, base_commit, companions, freshness) do
    FakeAPI.update(fake, fn state ->
      session =
        state.session
        |> Map.put("base_commit", base_commit)
        |> Map.put("companions", companions)
        |> Map.put("repository_freshness", freshness)
        |> Map.put("repository_freshness_status", "recorded")

      session =
        if binding,
          do: Map.put(session, "source", binding),
          else: Map.delete(session, "source")

      %{state | session: session}
    end)
  end

  defp protocol_options(fake, overrides) do
    options(%{fake: fake, overrides: overrides})
    |> Keyword.put(:api, ProtocolAPI)
  end

  defp lease_expires!(claim, expiry) do
    {1, nil} =
      Repo.update_all(from(turn in Ryker.Work.Turn, where: turn.id == ^claim.turn.id),
        set: [lease_expires_at: expiry]
      )
  end

  defp prepare_remote_operation(claim, kind, key, revision, function) do
    Custody.with_mutation_fence(
      claim.episode.id,
      claim.turn.turn_ref,
      claim.lease_ref,
      %{
        kind: kind,
        lease_seconds: 60,
        operation_key: key,
        operation_revision: revision
      },
      function
    )
  end

  defp first_not_found_then(counter, operation) do
    fn _fallback ->
      Agent.get_and_update(counter, fn
        0 -> {:not_found, 1}
        count -> {{:ok, operation}, count + 1}
      end)
    end
  end

  defp reply(message) do
    Jason.encode!(%{
      "decision_reason" => nil,
      "delivery" => "reply",
      "message" => message,
      "outcome" => %{
        "artifact_refs" => [],
        "record_refs" => [],
        "state" => "complete"
      }
    })
  end

  defp reply_with_records(message, record_refs) do
    Jason.encode!(%{
      "decision_reason" => nil,
      "delivery" => "reply",
      "message" => message,
      "outcome" => %{
        "artifact_refs" => [],
        "record_refs" => record_refs,
        "state" => "complete"
      }
    })
  end

  defp workspace_changes(overrides) do
    overrides = Map.new(overrides)

    %{
      "base_commit" => Map.get(overrides, :base_commit, "base-commit"),
      "committed" => Map.get(overrides, :committed, []),
      "conflicts" => Map.get(overrides, :conflicts, []),
      "fork_head" => Map.get(overrides, :fork_head, "base-commit"),
      "fork_tree" => Map.get(overrides, :fork_tree, "base-tree"),
      "parent_head" => "parent-head",
      "parent_divergence" => %{
        "ahead" => 0,
        "base_to_fork" => 0,
        "base_to_parent" => 0,
        "behind" => 0,
        "diverged" => false
      },
      "patch_bytes" => 0,
      "patch_has_more" => false,
      "patch_next_offset" => 0,
      "patch_offset" => 0,
      "staged" => Map.get(overrides, :staged, []),
      "truncated" => false,
      "unstaged" => Map.get(overrides, :unstaged, []),
      "untracked" => Map.get(overrides, :untracked, [])
    }
    |> maybe_put_admitted_source_tree(overrides)
  end

  defp maybe_put_admitted_source_tree(changes, %{admitted_source_tree: tree}),
    do: Map.put(changes, "admitted_source_tree", tree)

  defp maybe_put_admitted_source_tree(changes, _overrides), do: changes

  defp silent(reason) do
    Jason.encode!(%{
      "decision_reason" => reason,
      "delivery" => "none",
      "message" => nil,
      "outcome" => %{
        "artifact_refs" => [],
        "record_refs" => [],
        "state" => "complete"
      }
    })
  end

  defp failed_operation(code, method) do
    %{
      "error_code" => code,
      "error_detail" => "simulated #{code}",
      "id" => "op_failed_#{code}",
      "method" => method,
      "state" => "failed"
    }
  end

  defp uncertain_operation(code, method) do
    %{
      "error_code" => code,
      "error_detail" => "simulated #{code}",
      "id" => "op_uncertain_#{code}",
      "method" => method,
      "state" => "uncertain"
    }
  end

  defp running_operation(method) do
    %{"id" => "op_running", "method" => method, "state" => "running"}
  end

  defp succeeded_operation(method, type, id) do
    %{
      "id" => "op_#{type}_#{id}",
      "method" => method,
      "resource_id" => id,
      "resource_type" => type,
      "state" => "succeeded"
    }
  end

  defp placement_lost(claim),
    do: {:error, {:coop_session_replacement_required, claim.session.id, claim.session.generation}}

  defp reloaded(claim) do
    %{
      claim
      | session: Repo.get!(Session, claim.session.id),
        turn: Repo.get!(Ryker.Work.Turn, claim.turn.id)
    }
  end

  defp episode_sessions(claim) do
    Repo.all(
      from(session in Session,
        where: session.episode_id == ^claim.episode.id,
        order_by: [asc: session.generation]
      )
    )
  end

  defp create_key(claim),
    do: "ryker:work:create:#{claim.session.id}:g#{claim.session.create_generation}"

  defp turn_key(claim) do
    "ryker:work:turn:#{claim.turn.id}:g#{claim.turn.submit_generation}:#{claim.turn.submission_fingerprint}"
  end
end
