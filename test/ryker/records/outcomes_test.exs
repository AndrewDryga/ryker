defmodule Ryker.Records.OutcomesTest do
  use Ryker.DataCase, async: true
  import Ryker.TestHelpers, only: [digest: 1]
  alias Ryker.Episodes
  alias Ryker.Fixtures.Episodes, as: EpisodeFixtures
  alias Ryker.Fixtures.WorkSessions
  alias Ryker.Inspectors
  alias Ryker.Knowledge.KnowledgeSnapshot
  alias Ryker.Records
  alias Ryker.Records.Outcomes
  alias Ryker.Records.Record
  alias Ryker.Repo
  alias Ryker.Work.{Cancellation, Custody, DeliveryReceipt, OperationKeys, Result, Submission}

  @now ~U[2026-08-28 12:00:00.000000Z]

  test "finishing a partial verification never turns its answer into a completed check" do
    # A later request must not take a finished run as proof of the check it could not run.
    conversation = "slack:TOUTCOME:CCHECK"
    prior = claim_episode!("partial", "Verify the candidate", conversation)

    complete!(prior, "The overlap and its control were not run.", %{
      "state" => "blocked",
      "record_refs" => ["record:goal_state:verification"],
      "artifact_refs" => []
    })

    reader = claim_episode!("reader", "Earlier investigation", conversation)
    assert [outcome] = Outcomes.recall(reader.episode)
    assert outcome["state"] == "blocked"
    refute outcome["verified"]
    changed = Map.put(outcome, "state", "complete")

    assert [] ==
             Records.DerivedContext.filter(
               [Records.DerivedContext.outcome(changed)],
               reader.episode,
               nil,
               nil
             )
  end

  test "older outcome examples leave room for the current work briefing" do
    # A production event-wait resumption blocked before submitting its 1.8 KB
    # input: 68 KB of optional older outcomes crowded its required context out.
    conversation = "slack:TOUTCOME:CBUDGET"

    for index <- 1..6 do
      prior = claim_episode!("budget-prior-#{index}", "Earlier investigation", conversation)

      for evidence <- 1..12 do
        assert {:ok, _record} =
                 Records.create(Records.token(prior.turn), "fact-#{evidence}", "evidence", %{
                   "claim_id" => "prior-fact-#{evidence}",
                   "observation" => String.duplicate("Observed fact. ", 200),
                   "source_name" => "Recorded source",
                   "source_type" => "monitoring"
                 })
      end

      complete!(prior, "Earlier investigation finished.")
    end

    text = String.duplicate("CURRENT_REQUEST ", 4_000)
    reader = claim_episode!("budget-reader", text, conversation)
    offered = Outcomes.recall(reader.episode)
    assert length(offered) == 6

    assert {:ok, %{submission: submission, ledger: ledger}} =
             Ryker.Work.SubmissionBuilder.prepare(reader)

    context = submission["context"]
    assert [current] = context["inputs"]["items"]
    assert current["content"]["text"] == text
    assert current["current"]
    assert byte_size(Ryker.CanonicalJSON.encode!(context)) <= 160 * 1_024
    assert length(context["related_outcomes"]) in 1..5

    assert ledger["related_outcomes"] == %{
             "eligible" => 6,
             "included" => length(context["related_outcomes"])
           }

    assert Outcomes.recall(reader.episode) == offered
  end

  # Retained history reached the 15-second transaction deadline before Work
  # could submit: all 24 candidate transcripts were reauthorized to return six.
  test "older outcomes beyond the selected six do not expand source custody work" do
    older = claim_episode!("bounded-old", "Older outcome", "slack:TOUTCOME:CBOUND")
    complete!(older, "Older result")

    older.episode
    |> Ecto.Changeset.change(state: :cancelled)
    |> Repo.update!()

    recent =
      for n <- 1..6 do
        claim = claim_episode!("bounded-#{n}", "Recent outcome", "slack:TOUTCOME:CBOUND")
        complete!(claim, "Recent result #{n}")
        claim.episode.id
      end

    probe = claim_episode!("bounded-reader", "Recall outcomes", "slack:TOUTCOME:CBOUND")

    {baseline, baseline_work} =
      Ryker.QueryWork.statements(fn -> Outcomes.recall(probe.episode) end)

    assert MapSet.new(baseline, & &1["episode_ref"]) == MapSet.new(recent)

    older.episode
    |> Ecto.Changeset.change(state: :complete)
    |> Repo.update!()

    {outcomes, work} = Ryker.QueryWork.statements(fn -> Outcomes.recall(probe.episode) end)
    assert outcomes == baseline

    assert Ryker.QueryWork.count(work, "episode_work_source_exposures") ==
             Ryker.QueryWork.count(baseline_work, "episode_work_source_exposures")
  end

  # Shared-infrastructure health findings were twice treated as another product's.
  # Routing fences cannot protect a separate history lane that drops its producer's environment.
  test "automatic outcomes stay in the receiver's environment and retain their producer identity" do
    producer =
      claim_episode!(
        "scope-producer",
        "Inspect service health",
        "slack:TOUTCOME:CSCOPE",
        :fixture,
        "product-a"
      )

    complete!(producer, "Checkout recovered after the pool ceiling changed.")

    foreign =
      claim_episode!(
        "scope-foreign",
        "Inspect service health",
        "slack:TOUTCOME:CSCOPE",
        :fixture,
        "product-b"
      )

    assert Outcomes.recall(foreign.episode, "shared-infra") == []

    same =
      claim_episode!(
        "scope-same",
        "Inspect service health",
        "slack:TOUTCOME:CSCOPE",
        :fixture,
        "product-a"
      )

    [outcome] = Outcomes.recall(same.episode, "shared-infra")
    assert outcome["episode_ref"] == producer.episode.id
    assert outcome["environment_ref"] == "product-a"
    wrapped = Records.DerivedContext.outcome(outcome)

    assert {:ok, {:ok, _}} =
             Repo.transaction(fn ->
               Records.DerivedContext.resolve(
                 [wrapped],
                 same.episode,
                 "shared-infra",
                 same.session
               )
             end)

    assert {:ok, {:error, {:work_knowledge_context_stale, _, _}}} =
             Repo.transaction(fn ->
               Records.DerivedContext.resolve(
                 [wrapped],
                 foreign.episode,
                 "shared-infra",
                 foreign.session
               )
             end)
  end

  # Harvested 2026-10-28 from the crash investigation: source-message learning
  # kept an ownership correction but not this tool-backed diagnosis. No tenant
  # identity is retained. The separate outcome path must carry both certainty levels.
  test "a later briefing recalls a saved cause and its limits without a learned topic" do
    producer = claim_episode!("heap-cause", "Investigate engine crashes", "slack:TOUTCOME:CHEAP")

    cause =
      "Production engine crashes are caused by V8 JavaScript heap exhaustion near 2 GB despite a 4 GB task allocation."

    limitation =
      "This establishes the immediate failure mechanism; it does not identify the retaining object graph or prove a memory leak."

    assert {:ok, evidence} =
             Records.create(Records.token(producer.turn), "heap-evidence", "evidence", %{
               "claim_id" => "heap-exhaustion",
               "source_id" =>
                 Ryker.Fixtures.Cases.read_log!(
                   producer.turn,
                   "FATAL ERROR: Heap limit reached near 2 GiB"
                 ),
               "source_excerpt" => "FATAL ERROR: Heap limit reached near 2 GiB",
               "source_name" => "Task stderr",
               "source_type" => "monitoring",
               "target" => "production-engine",
               "observation" =>
                 "Exact current production engine stderr contains at least two V8 fatal JavaScript heap out-of-memory failures."
             })

    assert {:ok, _earlier} =
             Records.create(Records.token(producer.turn), "unrelated-note", "finding", %{
               "status" => "explained",
               "what" => "A different worker restarted during its planned upgrade.",
               "reason" => "The scheduler replaced its allocation.",
               "cause_evidence" => [evidence.ref]
             })

    assert {:ok, finding} =
             Records.create(Records.token(producer.turn), "heap-finding", "finding", %{
               "status" => "explained",
               "what" => cause,
               "reason" => limitation,
               "cause_evidence" => [evidence.ref],
               "scope" => "Production engine"
             })

    assert {:ok, original} =
             Records.create(Records.token(producer.turn), "crash-unexplained", "finding", %{
               "status" => "unexplained",
               "what" => "The process restarted.",
               "reason" => "Its cause was initially unknown."
             })

    complete!(producer, cause <> " " <> limitation)

    reader = claim_episode!("heap-recall", "Why did the engine crash?", "slack:TOUTCOME:CHEAP")
    assert [outcome] = Outcomes.recall(reader.episode)

    assert Enum.any?(
             outcome["records"],
             &(&1["ref"] == finding.ref and &1["payload"]["reason"] == limitation)
           )

    assert {:ok, submission} = Inspectors.submission(reader)
    assert submission["prompt"] =~ cause
    assert submission["prompt"] =~ limitation
    retained = Repo.get_by!(Ryker.Memories.CaseRecord, episode_id: producer.episode.id)
    assert retained.cause == cause <> " " <> limitation
    assert retained.outcome =~ limitation

    assert {:ok, _closed} =
             Ryker.Records.Findings.mark_explained(original.id, finding.id, "test-operator")

    assert Repo.get!(Ryker.Memories.CaseRecord, retained.id).current
    assert {:ok, _forgotten} = Ryker.Records.Findings.forget(finding.id)
    refute Repo.get!(Ryker.Memories.CaseRecord, retained.id).current
  end

  test "a reopened investigation cannot revive a retained case from corrected evidence" do
    producer =
      claim_episode!("corrected-case", "Find the cause of dropped requests", "slack:TOUTCOME:CA")

    token = Records.token(producer.turn)
    cause = "The old link reset the connection."

    evidence = %{
      "claim_id" => "connection-reset",
      "source_id" => Ryker.Fixtures.Cases.read_log!(producer.turn, "upstream connection reset"),
      "source_excerpt" => "upstream connection reset",
      "source_name" => "Gateway log",
      "source_type" => "monitoring",
      "target" => "gateway",
      "observation" => "The log recorded a reset."
    }

    assert {:ok, original} = Records.create(token, "original-observation", "evidence", evidence)

    assert {:ok, old} =
             Records.create(token, "old-cause", "finding", %{
               "what" => cause,
               "status" => "explained",
               "cause_evidence" => [original.ref]
             })

    complete!(producer, cause)
    retained = Repo.get_by!(Ryker.Memories.CaseRecord, episode_id: producer.episode.id)
    assert retained.current and retained.cause == cause

    assert {:ok, _} =
             Episodes.apply(
               EpisodeFixtures.admit_input(%{
                 destination: destination(producer),
                 episode_id: producer.episode.id,
                 episode_key: producer.episode.key,
                 native_input_id: "source:case-correction",
                 occurred_at: DateTime.add(@now, 10, :second),
                 payload: %{"text" => "That log came from a different request."},
                 turn_ref: "turn:case-correction"
               })
             )

    refute Repo.get!(Ryker.Memories.CaseRecord, retained.id).current
    assert {:ok, next} = Custody.claim_next("worker:case-correction", 60)
    next = bind_remote!(next, :fixture)
    token = Records.token(next.turn)

    assert {:ok, corrected} =
             Records.create(
               token,
               "correct-observation",
               "evidence",
               %{
                 evidence
                 | "claim_id" => "other-request",
                   "observation" => "An unrelated request produced the reset."
               }
               |> Map.put("supersedes", [original.ref])
             )

    second = "The retry occurred in a different request."

    assert {:ok, _} =
             Records.create(token, "current-finding", "finding", %{
               "what" => second,
               "status" => "explained",
               "cause_evidence" => [corrected.ref]
             })

    # A still valid second conclusion cannot bring the unsupported first one back in the answer.
    complete!(next, cause <> " " <> second)
    refute Repo.get!(Ryker.Memories.CaseRecord, retained.id).current

    refute Repo.exists?(
             Ryker.Records.Record.Query.supported_explanations(producer.episode.id)
             |> Ryker.Records.Record.Query.by_id(old.id)
           )

    reader = claim_episode!("corrected-reader", "Why were requests dropped?", "slack:TOUTCOME:CA")
    assert Outcomes.recall(reader.episode) == []
  end

  test "a reviewer's own message can support a reply without minting an independent finding or case" do
    {:ok, scenario} =
      Ryker.Evals.WorldCase.load(
        "testdata/scenarios/pr-review-ties-a-check-to-the-image-it-tested"
      )

    [input] = scenario.events

    {:ok, native} =
      Ryker.Evals.WorldInputs.world_input(input, 1, scenario, "reported-case", Repo.now!(), %{
        "text" => "Review the described media filter."
      })

    {:ok, _} = Ryker.Ingress.Inbox.record(native)

    claim =
      claim_episode!(
        "reported-preview",
        "Review the described media filter.",
        %{
          actor_ref: Ryker.Ingress.Input.actor_ref(native),
          native_input_id: native.native_input_id,
          payload: Ryker.Ingress.Input.document(native),
          destination: native.destination
        },
        :briefing
      )

    [%{"source_ref" => source, "current" => true}] =
      get_in(claim.turn.submission, ["context", "inputs", "items"])

    options = %{
      binding:
        Map.put(
          Map.take(claim, [:turn, :session, :episode]),
          :state_token,
          Records.token(claim.turn)
        )
    }

    {:ok, %{"record_ref" => ref}} =
      Ryker.StateTools.Tools.call(
        "cite_source",
        %{
          "source_ref" => source,
          "subject" => "Preview cache",
          "relation" => "supports",
          "supersedes" => [],
          "observation" => "The reviewer says the cache remembers only the first preview."
        },
        options
      )

    claim_text = "A later upload may show a stale preview."

    {:ok, result} =
      Ryker.StateTools.Tools.call(
        "record_finding",
        %{
          "status" => "explained",
          "what" => claim_text,
          "reason" => "This follows from the reviewer's description.",
          "scope" => "Preview cache",
          "cause_evidence" => [ref]
        },
        options
      )

    assert result["disposition"] == "reply_only" and result["evidence_refs"] == [ref]
    # A genuine inspection later in the same turn cannot vouch for the earlier citation.
    Ryker.Fixtures.Cases.read_log!(
      claim.turn,
      "The reviewer says the cache remembers only the first preview.",
      source
    )

    settled = complete!(claim, claim_text)
    assert settled.turn.delivery_document["message"] == claim_text
    assert Ryker.ControlPlane.FindingsProjection.list(%{}).items == []
    assert Ryker.ControlPlane.FindingsProjection.list(%{"view" => "filed"}).items == []
    refute Repo.get_by(Ryker.Memories.CaseRecord, episode_id: claim.episode.id)
    refute Repo.get_by!(Record, ref: ref).directly_observed

    report = %{
      record_history: [],
      runtime: %{},
      deliveries: [settled.turn.delivery_document],
      source_calls: []
    }

    assert Ryker.Evals.WorldAssertions.failures(scenario, report, [settled], :model_world) == []
  end

  test "assessment evidence must verify each causal claim and unrelated observations are never listed as checked" do
    claim =
      claim_episode!("mixed-assessment", "Investigate checkout delays.", "slack:TOUTCOME:CMIXED")

    token = Records.token(claim.turn)
    source = Ryker.Fixtures.Cases.read_log!(claim.turn, "queue_depth=991 exhausted=true")

    {:ok, direct} =
      Records.create(token, "queue", "evidence", %{
        "source_id" => source,
        "source_name" => "Queue telemetry",
        "source_type" => "monitoring",
        "source_excerpt" => "queue_depth=991 exhausted=true",
        "claim_id" => "queue",
        "observation" => "The queue reached capacity."
      })

    {:ok, report} =
      Records.create(token, "cache", "evidence", %{
        "source_name" => "Design discussion",
        "source_type" => "repository",
        "claim_id" => "cache",
        "observation" => "The cache might ignore the new limit."
      })

    answer = "The cache ignored its configured limit."

    {:ok, assessment} =
      Records.create(token, "claimed-cause", "alert_assessment", %{
        "verdict" => "confirmed_issue",
        "cause_status" => "identified",
        "cause" => answer,
        "cause_claim_ids" => ["cache", "queue"],
        "evidence_refs" => [direct.ref, report.ref],
        "impact" => "Slow checkouts.",
        "immediate_action" => "Inspect cache sizing.",
        "long_term_solution" => "Confirm the configuration.",
        "verification" => "A reviewer agreed."
      })

    refute assessment.directly_observed
    complete!(claim, answer)
    refute Repo.get_by(Ryker.Memories.CaseRecord, episode_id: claim.episode.id)
    other = claim_episode!("mixed-reader", "Why were checkouts slow?", "slack:TOUTCOME:CMIXED")
    assert Outcomes.recall(other.episode) == []
  end

  test "an operator can select a reported diagnosis after reviewing its original and unfiled evidence" do
    claim = claim_episode!("human-diagnosis", "Inspect the restart.", "slack:TOUTCOME:CHUMAN")
    token = Records.token(claim.turn)

    {:ok, evidence} =
      Records.create(token, "handoff", "evidence", %{
        "source_name" => "Incident handoff",
        "claim_id" => "restart",
        "source_type" => "slack",
        "observation" => "The on-call engineer reports a memory limit kill."
      })

    cause = "A memory limit killed the process."

    {:ok, diagnosis} =
      Records.create(token, "reported-cause", "finding", %{
        "status" => "explained",
        "what" => cause,
        "cause_evidence" => [evidence.ref]
      })

    {:ok, open} =
      Records.create(token, "unknown", "finding", %{
        "status" => "unexplained",
        "what" => "The process restarted."
      })

    complete!(claim, cause)

    assert {:ok, diagnosis} =
             Records.Findings.restore_to_findings(
               diagnosis.id,
               DateTime.to_iso8601(diagnosis.updated_at),
               "operator:7"
             )

    refute Repo.get_by(Ryker.Memories.CaseRecord, episode_id: claim.episode.id)
    {:ok, selected} = Records.Findings.mark_explained(open.id, diagnosis.id, "operator:7")
    assert selected.finding_resolved_by == "operator:7"
    kept = Repo.get_by!(Ryker.Memories.CaseRecord, episode_id: claim.episode.id)
    assert kept.current and kept.cause == cause
    assert kept.attempted_actions == []
    {:ok, _} = Records.Findings.forget(diagnosis.id)
    refute Repo.get!(Ryker.Memories.CaseRecord, kept.id).current
  end

  test "a report that contains a credential is withheld even with a cited diagnosis" do
    claim = claim_episode!("sensitive-case", "Investigate the replica", "slack:TOUTCOME:CHEAP")
    cause = "The volume reached its hard limit."

    {:ok, ev} =
      Records.create(Records.token(claim.turn), "size", "evidence", %{
        "claim_id" => "volume-limit",
        "source_id" =>
          Ryker.Fixtures.Cases.read_log!(claim.turn, "volume usage reached hard limit"),
        "source_excerpt" => "volume usage reached hard limit",
        "observation" => "No more space",
        "source_name" => "Metrics",
        "source_type" => "monitoring"
      })

    {:ok, _finding} =
      Records.create(Records.token(claim.turn), "size-cause", "finding", %{
        "status" => "explained",
        "what" => cause,
        "reason" => "The writes were rejected.",
        "cause_evidence" => [ev.ref]
      })

    complete!(claim, cause <> " RYKER_CHECKPOINT_KEY=" <> String.duplicate("q", 36))
    refute Repo.get_by(Ryker.Memories.CaseRecord, episode_id: claim.episode.id)
  end

  test "foreign history cannot crowd an older local outcome out of the candidate limit" do
    producer =
      claim_episode!(
        "crowded-producer",
        "Inspect service health",
        "slack:TOUTCOME:CCROWDED",
        :fixture,
        "product-a"
      )

    complete!(producer, "Checkout recovered after the pool ceiling changed.")

    producer.episode
    |> Ecto.Changeset.change(updated_at: ~U[2026-01-01 00:00:00.000000Z])
    |> Repo.update!()

    for index <- 1..24 do
      foreign =
        claim_episode!(
          "crowded-#{index}",
          "Inspect service health",
          "slack:TOUTCOME:CCROWDED",
          :fixture,
          "product-b"
        )

      complete!(foreign, "The original retained result.")
    end

    current =
      claim_episode!(
        "crowded-reader",
        "Inspect service health",
        "slack:TOUTCOME:CCROWDED",
        :fixture,
        "product-a"
      )

    assert [outcome] = Outcomes.recall(current.episode, "shared-infra")
    assert outcome["episode_ref"] == producer.episode.id
  end

  test "completed and blocked episodes are recalled only inside their conversation" do
    completed =
      claim_episode!("completed", "private checkout latency incident", "slack:TOUTCOME:CA")

    assert {:ok, evidence} =
             Records.create(Records.token(completed.turn), "latency-evidence", "evidence", %{
               "claim_id" => "checkout-latency",
               "source_id" =>
                 Ryker.Fixtures.Cases.read_log!(
                   completed.turn,
                   "pool exhausted; checkout p99=3.4s"
                 ),
               "source_excerpt" => "pool exhausted; checkout p99=3.4s",
               "observation" => "Checkout p99 reached 3.4 seconds.",
               "source_name" => "Grafana",
               "source_type" => "monitoring",
               "target" => "payments-gateway"
             })

    assert {:ok, _assessment} =
             Records.create(
               Records.token(completed.turn),
               "latency-assessment",
               "alert_assessment",
               %{
                 "cause" => "The payments gateway connection pool was exhausted.",
                 "cause_claim_ids" => ["checkout-latency"],
                 "cause_status" => "identified",
                 "evidence_refs" => [evidence.ref],
                 "impact" => "Checkout p99 tripled.",
                 "immediate_action" => "Raised the pool ceiling to 200.",
                 "long_term_solution" => "Right-size the pool from measured concurrency.",
                 "verdict" => "confirmed_issue",
                 "verification" => "Checkout p99 held below 400ms for ten minutes."
               }
             )

    complete!(completed, "Checkout recovered after the pool ceiling changed.")

    assert Repo.get_by!(Ryker.Memories.CaseRecord, episode_id: completed.episode.id).cause ==
             "The payments gateway connection pool was exhausted."

    blocked = claim_episode!("blocked", "worker is failing health checks", "slack:TOUTCOME:CA")

    assert {:ok, _finding} =
             Records.create(Records.token(blocked.turn), "blocked-finding", "finding", %{
               "status" => "unexplained",
               "what" => "The worker repeatedly exits before it becomes healthy."
             })

    block!(blocked, "Repository access is unavailable.")

    probe = claim_episode!("probe", "Is this related?", "slack:TOUTCOME:CA")
    outcomes = Outcomes.recall(probe.episode)

    assert Enum.map(outcomes, & &1["state"]) == ["blocked", "complete"]

    completed_outcome = Enum.find(outcomes, &(&1["episode_ref"] == completed.episode.id))
    assert completed_outcome["verified"]
    assert completed_outcome["trigger"]["text"] =~ "checkout latency"
    assert completed_outcome["result"]["message"] =~ "Checkout recovered"
    assert Enum.any?(completed_outcome["records"], &(&1["kind"] == "alert_assessment"))

    blocked_outcome = Enum.find(outcomes, &(&1["episode_ref"] == blocked.episode.id))
    refute blocked_outcome["verified"]
    assert blocked_outcome["blocker"] =~ "Repository access"

    assert {:ok, submission} = Inspectors.submission(probe)
    assert submission["context"]["related_outcomes"] == outcomes
    assert submission["prompt"] =~ "payments gateway connection pool"

    other_room = claim_episode!("other-room", "What happened elsewhere?", "slack:TOUTCOME:CB")
    assert Outcomes.recall(other_room.episode) == []
  end

  test "cancelled and reopened episodes are not recalled as resolved outcomes" do
    cancelled = claim_episode!("cancelled", "cancel this investigation", "slack:TOUTCOME:CC")
    cancel!(cancelled)

    completed = claim_episode!("reopened", "initial lifecycle", "slack:TOUTCOME:CC")
    complete!(completed, "Initially resolved.")

    assert {:ok, _reopened} =
             Episodes.apply(
               EpisodeFixtures.admit_input(%{
                 destination: destination(completed),
                 episode_id: completed.episode.id,
                 episode_key: completed.episode.key,
                 native_input_id: "source:reopened:second",
                 occurred_at: DateTime.add(@now, 10, :second),
                 payload: %{"text" => "The symptom returned."},
                 turn_ref: "turn:reopened:second"
               })
             )

    probe = claim_episode!("cancelled-probe", "Recall prior work", "slack:TOUTCOME:CC")
    refs = MapSet.new(Outcomes.recall(probe.episode), & &1["episode_ref"])

    refute MapSet.member?(refs, cancelled.episode.id)
    refute MapSet.member?(refs, completed.episode.id)
  end

  test "frozen outcomes survive unrelated producer metadata and later record additions" do
    # A source-proven frozen result must not become stale because a sibling
    # episode receives another audit row or its diagnostics are updated.
    completed = claim_episode!("frozen-history", "Historical outcome", "slack:TOUTCOME:CFROZEN")
    complete!(completed, "The original retained result.")
    blocked = claim_episode!("frozen-blocked", "Blocked history", "slack:TOUTCOME:CFROZEN")
    block!(blocked, "The original retained blocker.")

    probe =
      claim_episode!("frozen-reader", "Recall prior work", "slack:TOUTCOME:CFROZEN", :briefing)

    submission = probe.turn.submission
    assert length(submission["context"]["related_outcomes"]) == 2
    assert KnowledgeSnapshot.authorize_submission(probe.episode, probe.session, submission) == :ok

    completed.episode
    |> Ecto.Changeset.change(updated_at: DateTime.add(DateTime.utc_now(), 1, :second))
    |> Repo.update!()

    blocked.turn
    |> Ecto.Changeset.change(last_error_detail: "Later unrelated diagnostic.")
    |> Repo.update!()

    # Structurally append an audit record, not a new captured model answer.
    payload = %{"observation" => "Later unrelated audit row."}

    Repo.insert!(%Record{
      id: Ecto.UUID.generate(),
      episode_id: completed.episode.id,
      turn_id: completed.turn.id,
      kind: "evidence",
      operation_id: "later-audit-row",
      payload: payload,
      payload_fingerprint: Ryker.CanonicalJSON.digest(payload),
      ref: "record:evidence:#{Ecto.UUID.generate()}",
      status: :open
    })

    assert KnowledgeSnapshot.authorize_submission(probe.episode, probe.session, submission) == :ok
    assert %{episode: %{state: :complete}} = complete!(probe, "Historical context remains valid.")
  end

  defp claim_episode!(suffix, text, conversation_ref, context \\ :fixture, environment_ref \\ nil) do
    id = Ecto.UUID.generate()

    overrides =
      if is_map(conversation_ref),
        do: conversation_ref,
        else: %{
          destination: %{
            conversation_ref: conversation_ref,
            thread_ref: "thread:#{suffix}",
            transport: "slack"
          }
        }

    command =
      %{
        episode_id: id,
        episode_key: "outcome:#{suffix}:#{id}",
        native_input_id: "source:#{suffix}:#{id}",
        occurred_at: @now,
        payload: %{"text" => text},
        turn_ref: "turn:#{suffix}:#{id}"
      }
      |> Map.merge(overrides)
      |> EpisodeFixtures.admit_input()

    assert {:ok, _transition} = Episodes.apply(command)

    assert {:ok, _session} =
             WorkSessions.pin_episode(
               command.episode_id,
               "work-read-only",
               String.duplicate("a", 64),
               environment_ref: environment_ref,
               repository_ref: if(environment_ref, do: "shared-infra")
             )

    assert {:ok, claim} = Custody.claim_next("worker:#{suffix}", 60)
    bind_remote!(claim, context)
  end

  defp bind_remote!(claim, context) do
    submission = submission!(claim, context)

    assert {:ok, frozen} =
             Custody.freeze_submission(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               submission
             )

    assert KnowledgeSnapshot.expose_submission(%{claim | turn: frozen}) == :ok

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

  defp submission!(claim, :briefing) do
    assert {:ok, submission} = Inspectors.submission(claim)
    submission
  end

  defp submission!(claim, :fixture) do
    assert {:ok, submission} =
             Submission.new(
               %{"input" => claim.episode.key},
               "Investigate the frozen input.",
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

  defp complete!(claim, message, outcome \\ nil) do
    document =
      if outcome, do: %{"message" => message, "outcome" => outcome}, else: %{"message" => message}

    candidate = Jason.encode!(Map.put(document, "delivery", "reply"))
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

    assert {:ok, result} = Result.new(:reply, document)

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

    assert {:ok, delivery} = Custody.claim_next("delivery:#{claim.turn.id}", 60, :delivery)

    assert {:ok, receipt} =
             DeliveryReceipt.new(
               accepted.turn.delivery_ref,
               claim.episode.destination_transport,
               claim.episode.destination_conversation_ref,
               claim.episode.destination_thread_ref,
               "message:#{claim.turn.id}"
             )

    assert {:ok, settled} =
             Custody.confirm_delivery(
               claim.episode.id,
               claim.episode.key,
               claim.turn.turn_ref,
               delivery.lease_ref,
               receipt
             )

    settled
  end

  defp block!(claim, reason) do
    assert {:ok, _requested} =
             Custody.request_block(
               claim.episode.id,
               claim.episode.key,
               claim.turn.turn_ref,
               claim.lease_ref,
               reason
             )

    assert {:ok, cancellation} = Custody.claim_next("worker:block:#{claim.turn.id}", 60)

    assert {:ok, receipt} =
             Cancellation.terminal_receipt(
               claim.session.coop_session_id,
               claim.turn.coop_turn_id,
               "cancelled",
               OperationKeys.cancel(claim.turn.id, 1),
               "closed",
               "ryker:work:cancel-close:#{claim.turn.id}:g1"
             )

    assert {:ok, blocked} =
             Custody.settle_cancellation(
               claim.episode.id,
               claim.episode.key,
               claim.turn.turn_ref,
               cancellation.lease_ref,
               receipt
             )

    blocked
  end

  defp cancel!(claim) do
    cancel_ref = "cancel:#{claim.turn.id}"

    assert {:ok, _requested} =
             Custody.request_cancel(
               claim.episode.id,
               claim.episode.key,
               claim.turn.turn_ref,
               cancel_ref,
               "Stopped by the operator."
             )

    assert {:ok, cancellation} = Custody.claim_next("worker:cancel:#{claim.turn.id}", 60)

    assert {:ok, receipt} =
             Cancellation.terminal_receipt(
               claim.session.coop_session_id,
               claim.turn.coop_turn_id,
               "cancelled",
               OperationKeys.cancel(claim.turn.id, 1),
               "closed",
               "ryker:work:cancel-close:#{claim.turn.id}:g1"
             )

    assert {:ok, cancelled} =
             Custody.settle_cancellation(
               claim.episode.id,
               claim.episode.key,
               claim.turn.turn_ref,
               cancellation.lease_ref,
               receipt
             )

    cancelled
  end

  defp destination(claim) do
    %{
      conversation_ref: claim.episode.destination_conversation_ref,
      thread_ref: claim.episode.destination_thread_ref,
      transport: claim.episode.destination_transport
    }
  end
end
