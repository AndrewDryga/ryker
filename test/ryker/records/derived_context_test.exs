defmodule Ryker.Records.DerivedContextTest do
  # Remembering corrections holds the global review lock for the entire sandbox
  # transaction, including the later projection assertions.
  use Ryker.DataCase, async: false
  import Ecto.Query
  alias Ryker.{Episodes, Repo}
  alias Ryker.Fixtures.Episodes, as: EpisodeFixtures
  alias Ryker.Fixtures.Knowledge, as: KnowledgeFixtures
  alias Ryker.Fixtures.Learning, as: LearningFixtures
  alias Ryker.Fixtures.WorkSessions
  alias Ryker.Inspectors
  alias Ryker.Knowledge.ConversationKnowledge
  alias Ryker.Knowledge.KnowledgeSnapshot
  alias Ryker.Learning.ConversationObservation
  alias Ryker.Learning.Observations
  alias Ryker.Learning.SourceExposure
  alias Ryker.Records
  alias Ryker.Records.DerivedContext
  alias Ryker.Records.Outcomes
  alias Ryker.StateTools.FixedTools
  alias Ryker.Work.{Custody, Final, Result, Session, Submission, Turn}

  @captured "testdata/learning/recorded-private-source-citation.json"
  @source "testdata/learning/retained-haproxy-lifecycle.json"

  test "an unexpected history rollback cannot silently remove the briefing's records" do
    documents = Stream.map([:read], fn _ -> Repo.rollback(:unexpected_rejection) end)

    assert_raise RuntimeError, ~r/history check failed.*unexpected_rejection/, fn ->
      DerivedContext.filter(documents, %Episodes.Episode{}, nil, nil)
    end
  end

  # A reviewer can see an older record absent from its parent's briefing.
  # Replaying its prose without inheriting that record's roots leaked withdrawn
  # evidence through an otherwise-authorized same-session continuation.
  test "review-only evidence is reauthorized before feedback reaches another turn" do
    {producer, source, record} = cited_source!()
    recipient = replacement!(producer)
    assert KnowledgeSnapshot.expose(recipient, []) == :ok
    review = review_feedback!(recipient, record)
    submission = %{"context" => %{"completion_review_feedback" => review}}

    assert KnowledgeSnapshot.authorize_submission(
             recipient.episode,
             recipient.session,
             submission
           ) == :ok

    assert KnowledgeFixtures.forget!(source) == :ok
    assert KnowledgeSnapshot.authorize_session(recipient.episode, recipient.session) == :ok

    assert {:error, {:work_knowledge_context_stale, _, _}} =
             KnowledgeSnapshot.authorize_submission(
               recipient.episode,
               recipient.session,
               submission
             )
  end

  test "disclosed review feedback retains its evidence withdrawal fence" do
    {producer, source, record} = cited_source!()
    recipient = replacement!(producer)
    assert KnowledgeSnapshot.expose(recipient, []) == :ok
    review = review_feedback!(recipient, record)
    submission = %{"context" => %{"completion_review_feedback" => review}}

    assert KnowledgeSnapshot.expose_submission(%{
             recipient
             | turn: %{recipient.turn | submission: submission}
           }) == :ok

    assert KnowledgeFixtures.forget!(source) == :ok

    assert {:error, {:work_knowledge_context_stale, _, _}} =
             KnowledgeSnapshot.authorize_session(recipient.episode, recipient.session)
  end

  for variant <- [:altered_feedback, :truncated_ledger, :pruned_review] do
    test "review feedback refuses #{variant}", %{} do
      {producer, _source, record} = cited_source!()
      recipient = replacement!(producer)
      assert KnowledgeSnapshot.expose(recipient, []) == :ok
      review = review_feedback!(recipient, record)
      run = Repo.get!(Ryker.Work.CompletionReview.Run, review["review_ref"])

      review =
        case unquote(variant) do
          :altered_feedback ->
            put_in(review, ["judgment", "reason"], "Unrecorded instructions.")

          :truncated_ledger ->
            prompt = Jason.encode!(%{"snapshot" => %{"records" => %{"truncated" => true}}})
            Repo.update!(Ecto.Changeset.change(run, prompt: prompt))
            review

          :pruned_review ->
            Repo.update!(Ecto.Changeset.change(run, pruned_at: DateTime.utc_now(), prompt: nil))
            review
        end

      assert {:error, {:work_knowledge_context_stale, _, _}} =
               KnowledgeSnapshot.authorize_submission(recipient.episode, recipient.session, %{
                 "context" => %{"completion_review_feedback" => review}
               })
    end
  end

  defp review_feedback!(recipient, record) do
    result = File.read!("testdata/work/completion-review-last-correction.json")
    prompt = Jason.encode!(%{"snapshot" => %{"records" => [Records.Record.document(record)]}})
    digest = String.duplicate("a", 64)

    run =
      Repo.insert!(%Ryker.Work.CompletionReview.Run{
        id: Ecto.UUID.generate(),
        turn_id: recipient.turn.id,
        generation: 1,
        candidate_sha256: digest,
        ledger_sha256: digest,
        progress_sha256: digest,
        policy: "fixture",
        policy_digest: digest,
        prompt: prompt,
        prompt_sha256: Ryker.Crypto.sha256_hex(prompt),
        output_schema: %{},
        started_at: DateTime.utc_now(),
        status: :applied,
        result: result,
        result_sha256: Ryker.Crypto.sha256_hex(result),
        validation_receipt: %{},
        stop_receipt: %{},
        remote_stopped_at: DateTime.utc_now()
      })

    %{"review_ref" => run.id, "judgment" => Jason.decode!(result)}
  end

  # Task records may survive fitting after direct guidance is trimmed. Their
  # inherited guidance receipts must still revoke the recipient's native context.
  test "inherited task records retain guidance withdrawal fences" do
    correction = Ryker.Fixtures.Corrections.correction!()

    assert {:ok, saved} =
             FixedTools.call("remember_correction", correction.arguments,
               binding: correction.binding,
               answer_authorizer: fn _ -> true end
             )

    producer = Ryker.Fixtures.Corrections.later!(correction)
    offer = Repo.fetch!(Records.Record.Query.by_ref(saved["record_ref"]))
    assert KnowledgeSnapshot.expose_submission(producer) == :ok

    assert {:ok, _record} =
             Records.create(
               Records.token(producer.turn),
               "guidance-history",
               "guidance_offer",
               offer.payload
             )

    recipient = replacement!(producer)
    assert {:ok, submission} = Inspectors.submission(recipient)
    assert submission["context"]["records"] != []
    submission = put_in(submission, ["context", "operator_context", "guidance"], [])

    assert KnowledgeSnapshot.expose_submission(%{
             recipient
             | turn: %{recipient.turn | submission: submission}
           }) == :ok

    assert KnowledgeSnapshot.authorize_session(recipient.episode, recipient.session) == :ok

    assert {:ok, _} =
             Ryker.Behaviors.set_status(saved["behavior_ref"], :deleted, saved["revision"])

    assert {:error, {:work_knowledge_context_stale, _, _}} =
             KnowledgeSnapshot.authorize_session(recipient.episode, recipient.session)
  end

  # A fitted replacement briefing can keep task records while omitting the
  # optional original note. Its inherited roots must keep their automatic role.
  test "automatic source roles survive inheritance through retained task records" do
    {producer, source, _record} = cited_source!()
    note = Repo.get!(ConversationObservation, source.id)
    document = Observations.document(note)

    automatic = %{
      "context" => %{"operator_context" => %{"continuity" => %{"observations" => [document]}}}
    }

    assert KnowledgeSnapshot.expose_submission(%{
             producer
             | turn: %{producer.turn | submission: automatic}
           }) == :ok

    recipient = replacement!(producer)
    assert {:ok, submission} = Inspectors.submission(recipient)
    assert submission["context"]["records"] != []
    submission = put_in(submission, ["context", "operator_context", "continuity"], %{})

    assert KnowledgeSnapshot.expose_submission(%{
             recipient
             | turn: %{recipient.turn | submission: submission}
           }) == :ok

    assert KnowledgeSnapshot.authorize_session(recipient.episode, recipient.session) == :ok

    note
    |> Ecto.Changeset.change(environment_ref: "another-product")
    |> Repo.update!()

    assert {:error, {:work_knowledge_context_stale, _, _}} =
             KnowledgeSnapshot.authorize_session(recipient.episode, recipient.session)

    exposure = Repo.fetch!(SourceExposure.Query.by_session_id(recipient.session.id))
    assert exposure.automatic_context == true
  end

  # A stricter historical read is still not authorization for a malformed
  # receiver. Refuse at the boundary before retaining any task prose.
  test "malformed receivers cannot authorize retained task prose" do
    {producer, _source, record} = cited_source!()
    document = record |> Records.Record.document() |> DerivedContext.record()

    assert DerivedContext.filter([document], producer.episode, "tenant-infra", %{}) == []

    assert {:error, {:work_knowledge_context_stale, _, _}} =
             DerivedContext.resolve([document], producer.episode, "tenant-infra", %{})

    assert Repo.transaction(fn ->
             KnowledgeSnapshot.producer_sources(producer.episode, producer.session, %{})
           end) == {:ok, nil}
  end

  test "own-session records cannot bypass forgotten memory in the native transcript" do
    {producer, source, record} = cited_source!()
    assert KnowledgeFixtures.forget!(source) == :ok

    assert {:error, {:work_knowledge_context_stale, _, _}} =
             KnowledgeSnapshot.authorize_session(producer.episode, producer.session)

    assert Records.model_records(producer.episode, producer.session) == []
    document = record |> Records.Record.document() |> DerivedContext.record()

    assert {:ok, {:error, {:work_knowledge_context_stale, _, _}}} =
             Repo.transaction(fn ->
               DerivedContext.resolve(
                 [document],
                 producer.episode,
                 "tenant-infra",
                 producer.session
               )
             end)
  end

  test "captured source fixtures isolate lock identities without changing the retained evidence" do
    # Async security tests shared the captured Inbox primary key with retention
    # tests but acquired the conversation lock in the opposite order. Both the
    # unique row and its Slack lock scope must be local to this replay fixture.
    raw = @source |> File.read!() |> Jason.decode!() |> Map.fetch!("inputs") |> hd()
    {producer, source, record} = cited_source!()

    refute source.id == raw["id"]
    refute source.dedupe_key == raw["dedupe_key"]
    refute source.native_input_id == raw["native_input_id"]
    refute source.source_ref == raw["source_ref"]
    refute source.destination_conversation_ref == raw["destination_conversation_ref"]
    assert producer.episode.destination_conversation_ref == source.destination_conversation_ref
    assert source.content == raw["content"]

    assert DateTime.to_naive(source.occurred_at) ==
             NaiveDateTime.from_iso8601!(raw["occurred_at"])

    assert record.payload["source_id"] == "observation:#{source.id}"
    assert record.payload["source_name"] == "observation:#{source.id}"
    assert record.payload["claim"] == captured()["arguments"]["subject"]
    assert record.payload["target"] == captured()["arguments"]["subject"]

    assert Map.take(record.payload, ~w(observation relation supersedes)) ==
             Map.take(captured()["arguments"], ~w(observation relation supersedes))
  end

  test "a retained real citation cannot launder a withdrawn source into replacement context" do
    # The actual privacy qualification rejected acceptance but retained this
    # citation. Its replacement briefing had never been tested past creation.
    {producer, source, record} = cited_source!()
    recipient = replacement!(producer)
    KnowledgeFixtures.revoke!(source)

    assert {:ok, state} = work_state(recipient)
    refute Enum.any?(state["records"], &(&1["ref"] == record.ref))
    assert {:ok, submission} = Inspectors.submission(recipient)
    refute submission["prompt"] =~ captured()["arguments"]["observation"]

    assert Repo.get!(Ryker.Records.Record, record.id).payload["observation"] ==
             captured()["arguments"]["observation"]
  end

  # Operator goal projections must never bypass the model disclosure boundary,
  # including after the independent completion reviewer was removed.
  test "the work briefing excludes goals derived from a withdrawn older source" do
    {producer, source, _record} = cited_source!()
    secret = captured()["arguments"]["observation"]

    assert {:ok, _goal} =
             Records.create(Records.token(producer.turn), "private-goal", "goal", %{
               "authority" => "read_only",
               "completion_contract" => secret,
               "id" => "verify-source",
               "kind" => "check",
               "prerequisite_goal_ids" => [],
               "read_only_repositories" => [],
               "requested_outcome" => secret,
               "required" => true,
               "stage" => "implementation",
               "writable_repository" => nil
             })

    recipient = replacement!(producer)
    KnowledgeFixtures.revoke!(source)
    assert {:ok, submission} = Inspectors.submission(recipient)

    assert KnowledgeSnapshot.expose_submission(%{
             recipient
             | turn: %{recipient.turn | submission: submission}
           }) == :ok

    refute submission["prompt"] =~ secret
  end

  test "an accepted historical answer cannot reintroduce its withdrawn source through outcomes" do
    {producer, source, _record} = cited_source!()

    settled_turn!(producer)

    producer.episode
    |> Ecto.Changeset.change(
      state: :complete,
      owner_kind: nil,
      owner_ref: nil,
      active_input_refs: []
    )
    |> Repo.update!()

    recipient = claim!("outcome-recipient", producer.episode.destination_conversation_ref)
    assert [_] = Outcomes.recall(recipient.episode)
    KnowledgeFixtures.revoke!(source)

    assert Outcomes.recall(recipient.episode) == []
    assert {:ok, submission} = Inspectors.submission(recipient)
    refute submission["prompt"] =~ captured()["candidate"]["message"]
  end

  test "a valid citation disclosed to another session inherits the later revocation fence" do
    {producer, source, record} = cited_source!()
    recipient = replacement!(producer)
    assert {:ok, state} = work_state(recipient)
    assert Enum.any?(state["records"], &(&1["ref"] == record.ref))
    assert KnowledgeSnapshot.authorize_session(recipient.episode, recipient.session) == :ok

    KnowledgeFixtures.revoke!(source)

    assert {:error, {:work_knowledge_context_stale, _, _}} =
             KnowledgeSnapshot.authorize_session(recipient.episode, recipient.session)
  end

  test "later revocation rejects acceptance even when the citation was only read through the tool" do
    {producer, source, record} = cited_source!()
    recipient = producer |> replacement!() |> prepared!(record)
    assert recipient.turn.submission["context"] == %{}
    assert {:ok, %{"records" => [_]}} = work_state(recipient)
    KnowledgeFixtures.revoke!(source)

    assert {:error, {:work_knowledge_context_stale, _, _}} =
             Custody.accept_result(
               recipient.episode.id,
               recipient.episode.key,
               recipient.turn.turn_ref,
               recipient.lease_ref,
               recipient.turn.candidate_sha256,
               recipient.turn.candidate_attempt,
               "validation:derived-source"
             )

    assert Repo.get!(Turn, recipient.turn.id).result_ref == nil
    assert Repo.get!(Turn, recipient.turn.id).delivery_ref == nil
  end

  # Four requests lost 53 finished turns after updating their own evidence.
  # Every hourly check on one of them did the same work twice.
  test "a turn can finish with its correction without making the old citation current" do
    {recipient, original, corrected, _source} = correcting_turn!()
    submission = recipient.turn.submission
    assert [%{"ref" => ref}] = submission["context"]["records"]
    assert ref == original.ref
    assert corrected.ref != ref

    assert {:error, {:work_knowledge_context_stale, _, _}} =
             KnowledgeSnapshot.authorize_submission(
               recipient.episode,
               recipient.session,
               submission
             )

    assert {:ok, _} =
             Custody.accept_result(
               recipient.episode.id,
               recipient.episode.key,
               recipient.turn.turn_ref,
               recipient.lease_ref,
               recipient.turn.candidate_sha256,
               recipient.turn.candidate_attempt,
               "validation:derived-source"
             )

    assert Repo.get!(Turn, recipient.turn.id).submission == submission
  end

  test "the corrected evidence cannot be cited again as current in a final answer" do
    {recipient, original, corrected, _source} = correcting_turn!()
    current = Records.validation_records(recipient.episode.id)
    assert Map.has_key?(current, corrected.ref)
    refute Map.has_key?(current, original.ref)
  end

  test "a correction cannot authorize another turn or a withdrawn source" do
    {recipient, _original, _corrected, source} = correcting_turn!()
    turn = recipient.turn
    other = %{turn | id: Ecto.UUID.generate()}

    assert {:error, {:work_knowledge_context_stale, _, _}} =
             KnowledgeSnapshot.authorize_turn(recipient.episode, recipient.session, other)

    assert KnowledgeSnapshot.authorize_turn(recipient.episode, recipient.session, turn) == :ok
    KnowledgeFixtures.revoke!(source)

    assert {:error, {:work_knowledge_context_stale, _, _}} =
             KnowledgeSnapshot.authorize_turn(recipient.episode, recipient.session, turn)
  end

  defp correcting_turn! do
    {producer, source, original} = cited_source!()
    recipient = replacement!(producer)
    briefing = %{"records" => [Records.Record.document(original)]}
    submission = %{"context" => briefing}

    assert KnowledgeSnapshot.expose_submission(%{
             recipient
             | turn: %{recipient.turn | submission: submission}
           }) == :ok

    arguments =
      captured()["arguments"]
      |> Map.put("source_ref", "observation:#{source.id}")
      |> Map.put("supersedes", [original.ref])

    assert {:ok, %{"record_ref" => ref}} =
             FixedTools.call("cite_source", arguments, %{binding: tool_binding(recipient)})

    {:ok, [corrected]} = Records.fetch_for_episode(recipient.episode.id, [ref])
    recipient = prepared!(recipient, corrected, briefing)
    {recipient, original, corrected, source}
  end

  test "an unchanged citation survives a fresh briefing with its exact source custody" do
    {producer, _source, record} = cited_source!()
    recipient = replacement!(producer)
    assert {:ok, submission} = Inspectors.submission(recipient)
    assert Enum.any?(submission["context"]["records"], &(&1["ref"] == record.ref))

    assert KnowledgeSnapshot.authorize_submission(
             recipient.episode,
             recipient.session,
             submission
           ) ==
             :ok

    assert KnowledgeSnapshot.expose_submission(%{
             recipient
             | turn: %{recipient.turn | submission: submission}
           }) == :ok

    assert KnowledgeSnapshot.session_sources(recipient.session.id) ==
             KnowledgeSnapshot.session_sources(producer.session.id)
  end

  test "an owned record reference cannot authorize changed projection text or another episode" do
    {producer, _source, _record} = cited_source!()
    recipient = replacement!(producer)
    assert {:ok, submission} = Inspectors.submission(recipient)

    forged =
      put_in(
        submission,
        ["context", "records", Access.at(0), "payload", "observation"],
        "forged model text"
      )

    assert {:error, {:work_knowledge_context_stale, _, _}} =
             KnowledgeSnapshot.authorize_submission(recipient.episode, recipient.session, forged)

    other = claim!("another-episode", producer.episode.destination_conversation_ref)

    assert {:error, {:work_knowledge_context_stale, _, _}} =
             KnowledgeSnapshot.authorize_submission(other.episode, other.session, submission)
  end

  test "physically removed source roots fail closed without deleting retained record history" do
    {producer, source, record} = cited_source!()
    recipient = replacement!(producer)
    assert {:ok, %{"records" => [_]}} = work_state(recipient)

    Repo.delete!(Repo.get!(ConversationObservation, source.id))
    assert Records.model_records(recipient.episode, recipient.session) == []
    assert Enum.any?(Records.retained_records(recipient.episode.id), &(&1["ref"] == record.ref))
  end

  test "erased exposure rows do not make an existing producer source-free" do
    {producer, _source, _record} = cited_source!()
    recipient = replacement!(producer)
    Repo.delete_all(from(e in SourceExposure, where: e.session_id == ^producer.session.id))
    assert Records.model_records(recipient.episode, recipient.session) == []
  end

  test "partial exposure pruning cannot be healed by another otherwise valid disclosure" do
    {producer, source, _record} = cited_source!()
    {_extra_source, knowledge} = KnowledgeFixtures.learn!(producer.episode, "tenant-infra")
    assert KnowledgeSnapshot.expose(producer, [knowledge]) == :ok
    session = Repo.get!(Session, producer.session.id)
    assert session.source_exposure_count == 2
    assert session.knowledge_exposure_count == 1

    Repo.delete_all(
      from(e in SourceExposure,
        where: e.session_id == ^session.id and e.observation_id == ^source.id
      )
    )

    assert {:error, {:work_knowledge_context_stale, _, _}} =
             KnowledgeSnapshot.expose(producer, [knowledge])

    assert Repo.get!(Session, session.id).source_exposure_count == 2
    assert Records.model_records(producer.episode, producer.session) == []
  end

  test "tracked zero is valid but a legacy record cannot be retrospectively certified" do
    producer = claim!("legacy-zero")

    assert {:ok, _record} =
             FixedTools.call("cite_source", captured()["arguments"], %{
               binding: tool_binding(producer)
             })

    assert KnowledgeSnapshot.expose(producer, []) == :ok
    assert Repo.get!(Session, producer.session.id).source_exposure_count == nil
    assert Records.model_records(producer.episode, producer.session) == []

    # This separate fresh session explicitly accounts for its source-free host
    # input before producing any model record; absence alone is not the proof.
    fresh = claim!("tracked-zero")
    assert KnowledgeSnapshot.expose(fresh, []) == :ok
    assert Repo.get!(Session, fresh.session.id).source_exposure_count == 0
    assert Repo.get!(Session, fresh.session.id).knowledge_exposure_count == 0

    assert {:ok, _record} =
             FixedTools.call("cite_source", captured()["arguments"], %{
               binding: tool_binding(fresh)
             })

    assert [_] = Records.model_records(fresh.episode, fresh.session)
  end

  test "failed exposure does not initialize custody and repeated exposure is idempotent" do
    fresh = claim!("failed-first-disclosure")

    missing = %{
      "kind" => "conversation_observation",
      "source_ref" => "observation:#{Ecto.UUID.generate()}"
    }

    assert {:error, {:work_knowledge_context_stale, _, _}} =
             KnowledgeSnapshot.expose(fresh, [missing])

    assert Repo.get!(Session, fresh.session.id).source_exposure_count == nil
    assert KnowledgeSnapshot.expose(fresh, []) == :ok
    assert KnowledgeSnapshot.expose(fresh, []) == :ok
    assert Repo.get!(Session, fresh.session.id).source_exposure_count == 0
  end

  test "later producer disclosures are inherited conservatively including knowledge withdrawal" do
    {producer, _source, _record} = cited_source!()
    {_additional_source, knowledge} = KnowledgeFixtures.learn!(producer.episode, "tenant-infra")
    assert KnowledgeSnapshot.expose(producer, [knowledge]) == :ok
    recipient = replacement!(producer)
    assert {:ok, %{"records" => [_]}} = work_state(recipient)

    # Raw observations still exist; withdrawing the learned topic independently
    # must invalidate the inherited knowledge exposure as well.
    Repo.delete_all(ConversationKnowledge)

    assert {:error, {:work_knowledge_context_stale, _, _}} =
             KnowledgeSnapshot.authorize_session(recipient.episode, recipient.session)
  end

  # 2026-11-03: an alert's briefing on the tenant install quoted six earlier
  # alerts whose sessions had seen the same topics. Accepting the answer checked
  # every topic version once per quoted session, 920 checks for 176 versions,
  # and ran past the transaction's 15 seconds on every retry: the alerts channel
  # got no answer all night. The check takes share locks, so one pass holds for
  # the whole transaction; the work must follow what was seen, not who quoted it.
  test "a topic version every quoted session saw is checked once per authorization" do
    {producer, source, record} = cited_source!()
    {_learned, knowledge} = KnowledgeFixtures.learn!(producer.episode, "tenant-infra")
    assert KnowledgeSnapshot.expose(producer, [knowledge]) == :ok
    {second, second_record} = quoting_producer!(producer, source, knowledge)
    {third, third_record} = quoting_producer!(second, source, knowledge)
    receiver = replacement!(third)
    assert KnowledgeSnapshot.expose(receiver, []) == :ok

    quoting = fn records ->
      %{"context" => %{"records" => Enum.map(records, &Records.Record.document/1)}}
    end

    assert {:ok, one} =
             topic_version_checks(fn ->
               KnowledgeSnapshot.authorize_submission(
                 receiver.episode,
                 receiver.session,
                 quoting.([record])
               )
             end)

    assert {:ok, all} =
             topic_version_checks(fn ->
               KnowledgeSnapshot.authorize_submission(
                 receiver.episode,
                 receiver.session,
                 quoting.([record, second_record, third_record])
               )
             end)

    assert one > 0
    assert all == one

    # Withdrawing the topic still refuses the briefing that quotes all three.
    Repo.delete_all(ConversationKnowledge)

    assert {:error, {:work_knowledge_context_stale, _, _}} =
             KnowledgeSnapshot.authorize_submission(
               receiver.episode,
               receiver.session,
               quoting.([record, second_record, third_record])
             )
  end

  # Work repeatedly lost its 15-second database checkout while checking sources.
  # Adding an empty group must not expand a whole topic's history again.
  test "reading one topic does not re-expand it for absent inputs, updates or inherited records" do
    receiver = claim!("topic-only")
    {_source, topic} = KnowledgeFixtures.learn!(receiver.episode, "tenant-infra", "topic-only")

    assert {:ok, reads} = source_expansions(fn -> KnowledgeSnapshot.expose(receiver, [topic]) end)
    # Normalize the topic, bound the transcript, then check the topic and
    # the disclosure separately (one expansion and one scope read each).
    assert reads in 1..6
    assert Repo.get!(Session, receiver.session.id).knowledge_exposure_count == 1
  end

  # On the tenant install a session's 181 topic versions rested on 16,605 sources, 499 of them
  # distinct, and authorizing it expanded and checked each version's sources on its own: 2.3 s
  # on 2026-11-03, growing with every topic the alerts channel learned. The sources of all the
  # versions a session saw are expanded and checked together, so the work follows the distinct
  # messages behind them, not how many versions there are.
  test "a session's topic versions have their sources checked together, not one by one" do
    one = claim!("one-topic")
    {_source, topic} = KnowledgeFixtures.learn!(one.episode, "tenant-infra", "topic-one")
    assert KnowledgeSnapshot.expose(one, [topic]) == :ok

    three = claim!("three-topics")

    topics =
      for key <- ~w(topic-a topic-b topic-c) do
        three.episode |> KnowledgeFixtures.learn!("tenant-infra", key) |> elem(1)
      end

    assert KnowledgeSnapshot.expose(three, topics) == :ok
    assert Repo.get!(Session, three.session.id).knowledge_exposure_count == 3

    assert {:ok, single} =
             source_expansions(fn ->
               KnowledgeSnapshot.authorize_session(one.episode, one.session)
             end)

    assert {:ok, several} =
             source_expansions(fn ->
               KnowledgeSnapshot.authorize_session(three.episode, three.session)
             end)

    assert single > 0
    assert several == single

    # Checked together, a forgotten source still fails the session that saw it.
    [_ | _] = forgotten = Repo.all(from(o in ConversationObservation, select: o.id))

    Repo.update_all(from(o in ConversationObservation, where: o.id in ^forgotten),
      set: [forgotten_at: DateTime.utc_now()]
    )

    assert {:error, {:work_knowledge_context_stale, _, _}} =
             KnowledgeSnapshot.authorize_session(three.episode, three.session)
  end

  test "previous deliveries in both briefing modes retain their producer source identity" do
    {producer, source, _record} = cited_source!()
    turn = settled_turn!(producer)
    document = DerivedContext.delivery_document(turn)

    contexts = [
      %{"prior_outcome" => document},
      %{
        "parent_submission_ref" => document["submission_ref"],
        "continuity" => %{
          "previous_delivery" => document["delivery"],
          "previous_turn_ref" => document["source_turn_ref"]
        }
      }
    ]

    for context <- contexts do
      assert KnowledgeSnapshot.authorize_submission(producer.episode, producer.session, %{
               "context" => context
             }) == :ok
    end

    KnowledgeFixtures.revoke!(source)

    for context <- contexts do
      assert {:error, {:work_knowledge_context_stale, _, _}} =
               KnowledgeSnapshot.authorize_submission(producer.episode, producer.session, %{
                 "context" => context
               })
    end
  end

  test "missing producer identity or pruned delivery prose is never accepted as historical context" do
    {producer, _source, _record} = cited_source!()
    turn = settled_turn!(producer)
    document = DerivedContext.delivery_document(turn)

    assert {:error, {:work_knowledge_context_stale, _, _}} =
             KnowledgeSnapshot.authorize_submission(producer.episode, producer.session, %{
               "context" => %{
                 "prior_outcome" => %{document | "source_turn_ref" => Ecto.UUID.generate()}
               }
             })

    Repo.update!(
      Ecto.Changeset.change(turn,
        delivery_document: %{"retention" => "pruned"},
        operational_pruned_at: DateTime.utc_now()
      )
    )

    assert {:error, {:work_knowledge_context_stale, _, _}} =
             KnowledgeSnapshot.authorize_submission(producer.episode, producer.session, %{
               "context" => %{"prior_outcome" => document}
             })
  end

  test "records sharing one producer do not repeat its source-lineage database work" do
    {producer, _source, record} = cited_source!()

    {[_], baseline_queries} =
      source_queries(fn -> Records.model_records(producer.episode, producer.session) end)

    # Structural repetition of the captured record, not invented model output.
    # Source roots can reach 10,000; resolving that lineage per row is quadratic.
    for index <- 1..31 do
      record
      |> Map.from_struct()
      |> Map.take(Ryker.Records.Record.__schema__(:fields))
      |> Map.merge(%{
        id: Ecto.UUID.generate(),
        ref: "record:evidence:#{Ecto.UUID.generate()}",
        operation_id: "structural-copy-#{index}",
        sequence: nil
      })
      |> then(&struct!(Ryker.Records.Record, &1))
      |> Repo.insert!()
    end

    {records, expanded_queries} =
      source_queries(fn -> Records.model_records(producer.episode, producer.session) end)

    assert length(records) == 32
    assert expanded_queries <= baseline_queries + 2
  end

  test "source-lineage query measurement ignores unrelated concurrent callers" do
    # The full gate counted another async test's exposure queries (13 vs 7),
    # making a constant-work implementation look quadratic. Telemetry handlers
    # execute in the calling process; this event is structural test interference.
    assert source_queries(fn ->
             Task.async(fn ->
               :telemetry.execute(
                 [:ryker, :repo, :query],
                 %{},
                 %{query: "SELECT 1 FROM episode_work_source_exposures"}
               )
             end)
             |> Task.await()
           end) == {:ok, 0}

    assert source_queries(fn -> Repo.aggregate(SourceExposure, :count) end) == {0, 1}
  end

  defp source_queries(fun) do
    reference = make_ref()

    :ok =
      :telemetry.attach(
        reference,
        [:ryker, :repo, :query],
        &__MODULE__.count_source_query/4,
        {self(), reference}
      )

    try do
      {fun.(), drain_source_queries(reference, 0)}
    after
      :telemetry.detach(reference)
    end
  end

  def count_source_query(_event, _measurements, %{query: query}, {owner, reference}) do
    if self() == owner and String.contains?(query, "episode_work_source_exposures"),
      do: send(owner, reference)
  end

  defp drain_source_queries(reference, count) do
    receive do
      ^reference -> drain_source_queries(reference, count + 1)
    after
      0 -> count
    end
  end

  defp settled_turn!(producer) do
    # Structural settled lifecycle, using the actual public candidate unchanged;
    # this tests host history, not a claim that the revoked live run was accepted.
    producer.turn
    |> Ecto.Changeset.change(
      status: :settled,
      candidate: Jason.encode!(captured()["candidate"]),
      candidate_sha256: Ryker.CanonicalJSON.digest(captured()["candidate"]),
      candidate_attempt: 1,
      validation_intent: %{"verdict" => "accept"},
      validation_intent_fingerprint: String.duplicate("a", 64),
      validation_receipt: "captured-validation",
      continuation: %{"kind" => "complete"},
      lease_ref: nil,
      lease_owner: nil,
      lease_expires_at: nil,
      next_attempt_at: nil,
      result_ref: "captured-result:#{producer.turn.id}",
      delivery_ref: "captured-delivery:#{producer.turn.id}",
      delivery_document: captured()["candidate"],
      delivery_fingerprint: Ryker.CanonicalJSON.digest(captured()["candidate"]),
      external_receipt: %{"message_ref" => "captured-message"},
      external_receipt_fingerprint: String.duplicate("b", 64),
      delivered_at: DateTime.utc_now(),
      accepted_at: DateTime.utc_now()
    )
    |> Repo.update!()
  end

  defp prepared!(claim, record, context \\ %{}) do
    # A valid host-contract submission without optional history isolates the
    # get_work_state disclosure fence. Only ephemeral record identity is rebound;
    # the captured model's answer text and decision remain unchanged.
    {:ok, submission} =
      Submission.new(
        context,
        "Host-contract source-custody fixture.",
        Final.json_schema(),
        "work-final-live-v3"
      )

    {:ok, turn} =
      Custody.freeze_submission(
        claim.episode.id,
        claim.turn.turn_ref,
        claim.lease_ref,
        submission
      )

    {:ok, session} =
      Custody.bind_session(
        claim.episode.id,
        turn.turn_ref,
        claim.lease_ref,
        claim.session.generation,
        claim.session.create_generation,
        "remote:#{claim.session.id}"
      )

    {:ok, turn} =
      Custody.bind_turn(
        claim.episode.id,
        turn.turn_ref,
        claim.lease_ref,
        session.generation,
        turn.submit_generation,
        "remote-turn:#{turn.id}"
      )

    candidate =
      put_in(captured(), ["candidate", "outcome", "record_refs"], [record.ref])["candidate"]

    body = Jason.encode!(candidate)
    sha = Ryker.CanonicalJSON.digest(candidate)

    {:ok, _} =
      Custody.stage_candidate(
        claim.episode.id,
        turn.turn_ref,
        claim.lease_ref,
        nil,
        nil,
        body,
        sha,
        1
      )

    {:ok, result} = Result.new(:reply, candidate)

    {:ok, turn} =
      Custody.prepare_validation(
        claim.episode.id,
        turn.turn_ref,
        claim.lease_ref,
        sha,
        1,
        :accept,
        result
      )

    %{claim | session: session, turn: turn}
  end

  defp cited_source! do
    raw =
      @source
      |> File.read!()
      |> Jason.decode!()
      |> Map.fetch!("inputs")
      |> hd()
      |> LearningFixtures.isolate_retained_input()

    source =
      LearningFixtures.retained_input!(raw, %{
        policy: "fixture",
        policy_digest: String.duplicate("a", 64)
      })

    {:ok, :ok} = Repo.transaction(fn -> Observations.record_excerpt_in_transaction(source) end)
    producer = claim!("source-producer", source.destination_conversation_ref)

    document =
      source.id |> then(&Repo.get!(ConversationObservation, &1)) |> Observations.document()

    assert KnowledgeSnapshot.expose(producer, [document]) == :ok

    # Only the host-issued observation reference changes with this fixture's
    # custody identity; the recorded model's citation prose remains verbatim.
    arguments = Map.put(captured()["arguments"], "source_ref", "observation:#{source.id}")

    assert {:ok, %{"record_ref" => ref}} =
             FixedTools.call("cite_source", arguments, %{
               binding: tool_binding(producer)
             })

    {:ok, [record]} = Records.fetch_for_episode(producer.episode.id, [ref])
    {producer, source, record}
  end

  defp claim!(suffix, conversation \\ nil) do
    id = Ecto.UUID.generate()
    conversation = conversation || "slack:T#{String.replace(id, "-", "")}:C0TENANTOPS"

    {:ok, _} =
      Episodes.apply(
        EpisodeFixtures.admit_input(%{
          episode_id: id,
          episode_key: "derived-context:#{id}",
          native_input_id: "source:#{id}",
          turn_ref: "turn:#{id}",
          payload: %{"text" => "Continue the investigation."},
          destination: %{
            transport: "slack",
            conversation_ref: conversation,
            thread_ref: suffix
          }
        })
      )

    {:ok, _} =
      WorkSessions.pin_episode(id, "fixture", String.duplicate("a", 64),
        repository_ref: "tenant-infra"
      )

    {:ok, claim} = Custody.claim_next("worker:#{id}", 60, :work)
    claim
  end

  defp replacement!(producer) do
    # Structural new native session/new owner; keep the producing turn and
    # receipts intact exactly as normal supersession does.
    producer.turn
    |> Ecto.Changeset.change(
      status: :superseded,
      lease_ref: nil,
      lease_owner: nil,
      lease_expires_at: nil,
      next_attempt_at: nil
    )
    |> Repo.update!()

    session =
      Repo.insert!(%Session{
        id: Ecto.UUID.generate(),
        episode_id: producer.episode.id,
        generation: producer.session.generation + 1,
        policy: producer.session.policy,
        policy_digest: producer.session.policy_digest,
        repository_ref: producer.session.repository_ref,
        external_ref: "replacement:#{producer.session.id}"
      })

    turn = producer.turn |> Map.from_struct() |> Map.drop([:__meta__, :id, :episode, :session])

    turn =
      struct!(
        Turn,
        Map.merge(turn, %{
          id: Ecto.UUID.generate(),
          turn_ref: "replacement:#{producer.turn.id}",
          session_id: session.id
        })
      )
      |> Repo.insert!()

    episode =
      producer.episode |> Ecto.Changeset.change(owner_ref: turn.turn_ref) |> Repo.update!()

    %{producer | episode: episode, session: session, turn: turn}
  end

  # A later session of the same episode that saw the same source and topic and
  # recorded its own citation, as each earlier alert's session had.
  defp quoting_producer!(previous, source, knowledge) do
    producer = replacement!(previous)

    document =
      source.id |> then(&Repo.get!(ConversationObservation, &1)) |> Observations.document()

    assert KnowledgeSnapshot.expose(producer, [document, knowledge]) == :ok
    arguments = Map.put(captured()["arguments"], "source_ref", "observation:#{source.id}")

    assert {:ok, %{"record_ref" => ref}} =
             FixedTools.call("cite_source", arguments, %{binding: tool_binding(producer)})

    {:ok, [record]} = Records.fetch_for_episode(producer.episode.id, [ref])
    {producer, record}
  end

  # How many topic versions `authorize` checked, by the share lock each check
  # takes on the revision it reads; {:ok, count} only when it authorized.
  defp topic_version_checks(authorize) do
    handler = {__MODULE__, make_ref()}
    reference = make_ref()

    :ok =
      :telemetry.attach(
        handler,
        [:ryker, :repo, :query],
        &__MODULE__.record_topic_check/4,
        {self(), reference}
      )

    try do
      case authorize.() do
        :ok -> {:ok, count_topic_checks(reference)}
        refused -> refused
      end
    after
      :telemetry.detach(handler)
    end
  end

  @doc false
  def record_topic_check(_event, _measurements, %{query: query}, {owner, reference}) do
    if self() == owner and String.contains?(query, ~s(FROM "conversation_knowledge_revisions")) and
         String.contains?(query, "FOR SHARE"),
       do: send(owner, {reference, :checked})
  end

  # How many statements `authorize` sent that expand sources (`ryker_learning_roots`);
  # {:ok, count} only when it authorized.
  defp source_expansions(authorize) do
    handler = {__MODULE__, make_ref()}
    reference = make_ref()

    :ok =
      :telemetry.attach(
        handler,
        [:ryker, :repo, :query],
        &__MODULE__.record_source_expansion/4,
        {self(), reference}
      )

    try do
      case authorize.() do
        :ok -> {:ok, count_topic_checks(reference)}
        refused -> refused
      end
    after
      :telemetry.detach(handler)
    end
  end

  @doc false
  def record_source_expansion(_event, _measurements, %{query: query}, {owner, reference}) do
    if self() == owner and String.contains?(query, "ryker_learning_roots("),
      do: send(owner, {reference, :checked})
  end

  defp count_topic_checks(reference, count \\ 0) do
    receive do
      {^reference, :checked} -> count_topic_checks(reference, count + 1)
    after
      0 -> count
    end
  end

  defp work_state(claim) do
    FixedTools.call(
      "get_work_state",
      %{"limit" => 64},
      %{binding: tool_binding(claim)}
    )
  end

  defp tool_binding(claim), do: Map.put(claim, :state_token, Records.token(claim.turn))
  defp captured, do: @captured |> File.read!() |> Jason.decode!()
end
