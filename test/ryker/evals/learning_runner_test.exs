defmodule Ryker.Evals.LearningRunnerTest do
  use Ryker.DataCase, async: false
  alias Mix.Tasks.Ryker.LearningEval
  alias Ryker.Config
  alias Ryker.Evals.{Job, LearningQuality, LearningRunner}
  alias Ryker.Ingress.RecallText
  alias Ryker.TestSupport.FakeCoopAPI, as: Fake

  defmodule HostAPI do
    @moduledoc "Offline dispatcher plumbing: constructed contract output, never a recorded model answer."
    def capabilities(_client) do
      {:ok,
       %{
         "repository_freshness_receipt_versions" => [2]
       }}
    end

    defdelegate operation_by_key(client, key), to: Fake
    defdelegate prepare_create_session(client, key, policy, ref, source), to: Fake
    defdelegate fence_create_session(client, key, policy, ref, source), to: Fake
    defdelegate cancel_turn(client, sid, tid, key, revision), to: Fake

    def get_session(client, sid),
      do: in_session(client, sid, fn -> Fake.get_session(client, sid) end)

    def get_turn(client, sid, tid),
      do: in_session(client, sid, fn -> Fake.get_turn(client, sid, tid) end)

    def plan_discard(client, sid, key, revision, dirty, unmerged) do
      in_session(client, sid, fn ->
        Fake.plan_discard(client, sid, key, revision, dirty, unmerged)
      end)
    end

    def discard_session(client, sid, key, plan),
      do: in_session(client, sid, fn -> Fake.discard_session(client, sid, key, plan) end)

    def create_session(client, key, policy, ref, source) do
      Agent.update(client, fn state ->
        sessions =
          Map.put(
            Map.get(state, :eval_sessions, %{}),
            state.session["id"],
            Map.delete(state, :eval_sessions)
          )

        state
        |> Map.put(:eval_sessions, sessions)
        |> Map.put(:turn, nil)
        |> Map.put(:closed, false)
        |> Map.put(:discarded, false)
        |> Map.update!(
          :session,
          &Map.merge(&1, %{"id" => "remote_#{ref}", "revision" => 1, "state" => "open"})
        )
      end)

      result = Fake.create_session(client, key, policy, ref, source)

      if Agent.get(client, &Map.get(&1, :eval_cross_job, false)) do
        Agent.update(client, &put_in(&1, [:session, "job_digest"], String.duplicate("b", 64)))

        case result do
          {:ok, %{"session" => session}} ->
            {:ok, %{"session" => Map.put(session, "job_digest", String.duplicate("b", 64))}}

          other ->
            other
        end
      else
        result
      end
    end

    def submit_frozen_turn(
          client,
          sid,
          key,
          revision,
          %{"contract_version" => version} = submission,
          nil,
          []
        )
        when version in ["work-final-live-v4", "work-final-live-v5"] do
      # Existing explicitly synthetic host-contract fixture; this tests custody
      # and recall exposure, not whether its unrelated answer is factually good.
      fixture =
        File.read!(
          "testdata/scenarios/ordinary-thread-question-gets-natural-answer/scenario.json"
        )
        |> Jason.decode!()

      body =
        get_in(fixture, [
          "host_replay",
          "model_events",
          Access.at(0),
          "candidates",
          Access.at(0),
          "document"
        ])

      body = Map.put(body, "message", Fake.state(client)[:eval_probe_message] || body["message"])

      Agent.update(client, &%{&1 | candidates: [Jason.encode!(body)], turn: nil})

      Fake.submit_turn(
        client,
        sid,
        key,
        revision,
        submission["prompt"],
        submission["output_schema"]
      )
    end

    def submit_frozen_turn(client, sid, key, revision, submission, nil, []) do
      prompt = Jason.decode!(submission["prompt"])
      [input] = prompt["inputs"]
      state = Fake.state(client)

      old =
        if input["source_input_id"] not in Map.get(state, :eval_distinct_input_ids, []),
          do: List.first(prompt["knowledge"])

      body = constructed_body(input, old, prompt["knowledge"])

      body =
        if input["source_input_id"] in Map.get(state, :eval_no_change_input_ids, []) or
             (state[:eval_no_change_when_offered] && old != nil) do
          Jason.encode!(%{"updates" => [], "reason" => "Constructed host no-change output."})
        else
          get_in(state, [:eval_bodies, input["source_input_id"]]) || state[:eval_body] ||
            body
        end

      Agent.update(client, &%{&1 | candidates: [body], turn: nil})

      Fake.submit_turn(
        client,
        sid,
        key,
        revision,
        submission["prompt"],
        submission["output_schema"]
      )
    end

    defp constructed_body(input, old, knowledge) do
      summary =
        case input["content"]["text"] do
          text when is_binary(text) and text != "" -> text
          _ -> input["content"]["attachments"] |> hd() |> Map.fetch!("fallback")
        end

      Jason.encode!(%{
        "reason" => "Constructed host contract output.",
        "updates" => [
          %{
            "action" => if(old, do: "update", else: "create"),
            "topic_key" => constructed_topic_key(input, old, knowledge),
            "title" => source_title(input["content"], summary),
            "summary" => summary,
            "topics" => [],
            "anchors" => [],
            "target_ref" => old && old["source_ref"],
            "expected_version" => if(old, do: old["version"], else: 0),
            "source_input_ids" => [input["source_input_id"]]
          }
        ]
      })
    end

    # Work selects topics by subject. Give the offline learner a title from the
    # recorded alert or reply, without access to the held-out question.
    defp source_title(content, summary) do
      subject =
        case content["attachments"] do
          [%{"text" => detail} | _] -> "#{summary} #{detail}"
          _ -> summary |> String.split("\n\n", trim: true) |> List.last()
        end

      subject |> String.split() |> Enum.join(" ") |> Ryker.Text.characters(160)
    end

    defp constructed_topic_key(input, old, knowledge) do
      cond do
        old -> old["topic_key"]
        knowledge == [] -> "host-plumbing-topic"
        true -> "host-plumbing-occurrence-#{input["source_input_id"]}"
      end
    end

    def fence_frozen_turn(client, sid, key, revision, submission, nil, []),
      do: Fake.fence_frozen_turn(client, sid, key, revision, submission, nil, [])

    def validate_frozen_candidate(client, sid, tid, key, _attempt, sha, :accept) do
      in_session(client, sid, fn ->
        Fake.validate_candidate(client, sid, tid, key, sha, :accept)
      end)
    end

    def close_session(client, sid, key, revision) do
      {:ok, response} =
        in_session(client, sid, fn -> Fake.close_session(client, sid, key, revision) end)

      {:ok,
       Map.put(response, "operation", %{
         "id" => "close:#{key}",
         "method" => "CloseSession",
         "resource_id" => sid,
         "resource_type" => "session",
         "state" => "succeeded"
       })}
    end

    # The shared fake models one session. Preserve isolated historical snapshots
    # here so a rejected generation is cleaned using its own identity and proof.
    defp in_session(client, sid, call) do
      current = Fake.state(client)

      if current.session["id"] == sid do
        call.()
      else
        historical = Map.fetch!(current.eval_sessions, sid)
        Agent.update(client, fn _ -> historical end)

        try do
          call.()
        after
          changed = Fake.state(client)
          Agent.update(client, fn _ -> put_in(current.eval_sessions[sid], changed) end)
        end
      end
    end
  end

  # Deploy receipts occupied more than half of the observed topic exposures.
  test "the evaluator ingests the captured whole-second apply receipt and records no topic or model start",
       %{options: options} do
    assert [%{expectation: :no_change, input: input} = step] =
             LearningRunner.recorded_sequence("routine-apply")

    assert List.last(input["content"]["attachments"])["title"] == "Run Applied"
    assert {:ok, report} = LearningRunner.run([step], options)
    assert report.passed
    assert report.runs == []
    assert report.revisions == []
    assert [%{batch: %{"status" => "no_change", "start_count" => 0}}] = report.steps
  end

  @tag isolation: "REPEATABLE READ"
  test "a completed memory replay fails qualification when the source-grounded judge rejects its answer",
       %{
         options: options
       } do
    options =
      Map.merge(options, %{probe: LearningQuality.probe("haproxy"), judge: judge_options([false])})

    assert {:ok, report} = LearningRunner.run(LearningRunner.recorded_sequence(), options)
    assert report.execution_passed
    assert report.work_probe.execution_passed
    assert report.work_probe.answer_quality.status == :failed
    assert report.qualification == :memory_answer_quality
    refute report.passed
  end

  for {scenario, answer, criteria} <- [
        {"draft-keep",
         "On 2 September 2026 the team decided to keep draft-ai-suggestions for future prototyping.",
         1},
        {"exact-values",
         "Resident memory plus swap exceed 95% of the limit, excluding reclaimable file cache. On 2026-09-02, the first occurrence started 06:54:40 UTC and resolved 07:13:40 UTC. The later occurrence started 07:52:40 UTC; its recovery is unverified.",
         3}
      ] do
    @tag isolation: "REPEATABLE READ"
    test "#{scenario} reaches ordinary Work and requires both execution and answer checks", %{
      options: options
    } do
      # Constructed provider output exercises the evaluator. Fresh model runs
      # separately establish whether the original inputs are understood.
      Agent.update(options.client, &Map.put(&1, :eval_probe_message, unquote(answer)))

      options =
        Map.merge(options, %{
          probe: LearningQuality.probe(unquote(scenario)),
          judge: judge_options(List.duplicate(true, unquote(criteria)))
        })

      sequence = LearningRunner.recorded_sequence(unquote(scenario))

      if hd(sequence).expectation == :no_change do
        Agent.update(
          options.client,
          &Map.put(&1, :eval_no_change_input_ids, [hd(sequence).input["id"]])
        )
      end

      assert {:ok, report} = LearningRunner.run(sequence, options)
      assert report.execution_passed, inspect(report.steps)
      assert report.work_probe.answer_quality.status == :passed
      assert report.passed

      assert Enum.map(report.steps, & &1.occurred_at) ==
               Enum.map(sequence, &String.replace(&1.input["occurred_at"], ~r/Z?$/, "Z"))
    end
  end

  @tag isolation: "REPEATABLE READ"
  test "a delivered answer with recalled knowledge is not an answer-quality pass", %{
    options: options
  } do
    # The probe used to pass its unrelated host-fixture reply merely because
    # some knowledge reached Work. That can qualify a completely wrong answer.
    options =
      Map.put(options, :probe, %{
        question: "What happened to the Host OOM kills alert?",
        subject: ~r/haproxy|host oom kills/i
      })

    assert {:ok, report} = LearningRunner.run(LearningRunner.recorded_sequence(), options)

    refute report.passed
    assert report.execution_passed
    assert report.work_probe.execution_passed
    assert report.work_probe.answer_quality.status == :unassessed
  end

  @tag isolation: "REPEATABLE READ"
  test "the comparison question keeps the same sources while withholding automatic topics",
       %{options: options} do
    options =
      Map.merge(options, %{
        without_topics: true,
        probe: %{
          question: "What happened to the Host OOM kills alert?",
          subject: ~r/haproxy|host oom kills/i
        }
      })

    assert {:ok, report} = LearningRunner.run(LearningRunner.recorded_sequence(), options)
    assert report.work_probe.execution_passed
    assert report.work_probe.condition == :without_topics
    assert %{hits: 0, opportunities: 1, shown: 0} = report.work_probe.retrieval
    assert report.work_probe.knowledge_exposures == []
    assert length(report.revisions) == 2
  end

  defp judge_options(values) do
    criteria =
      Enum.with_index(values, fn passed, index ->
        %{"index" => index, "passed" => passed, "reason" => "Constructed evaluator verdict."}
      end)

    {:ok, fake} =
      Fake.start_link([
        Jason.encode!(%{"criteria" => criteria, "overall_pass" => Enum.all?(values)})
      ])

    %{
      api: Fake,
      client: fake,
      job: elem(Job.new(:judge, "codex:fixture/low@eval"), 1),
      max_polls: 2,
      poll_interval_ms: 0,
      sleep: fn _milliseconds -> :ok end
    }
  end

  @tag isolation: "REPEATABLE READ"
  test "held-out Work receives learned topics through the ordinary briefing, never as training",
       %{options: options} do
    options =
      Map.put(options, :probe, %{
        question: "What happened to the Host OOM kills alert?",
        subject: ~r/haproxy|host oom kills/i
      })

    assert {:ok, report} = LearningRunner.run(LearningRunner.recorded_sequence(), options)
    probe = report.work_probe
    assert report.execution_passed, inspect(probe, pretty: true, limit: :infinity)
    assert probe.provenance =~ "authored"
    assert probe.proof =~ "automatic recall"
    assert "explicit search_memory invocation" in probe.not_qualified
    assert length(report.runs) == 2
    assert probe.turn["state_tools_endpoint"] == nil
    assert probe.turn["validation_receipt"] != nil
    assert probe.turn["external_receipt"]["transport"] == "slack"
    assert probe.session["cleanup_status"] == "discarded"
    assert probe.session["repository_ref"] == nil
    assert probe.session["worker_job_document"]["source"] == nil

    assert [%{"knowledge_id" => id, "version" => 2}] =
             Enum.map(probe.knowledge_exposures, &Map.take(&1, ~w(knowledge_id version)))

    assert [%{"id" => ^id}] = Enum.map(report.topics, &Map.take(&1, ["id"]))

    assert [%{"source_ref" => "knowledge:" <> ^id}] =
             get_in(probe.turn, [
               "submission",
               "context",
               "operator_context",
               "continuity",
               "knowledge"
             ])

    assert %{opportunities: 1, hits: 1, relevant_shown: 1, shown: 1} = probe.retrieval
    assert probe.answer_quality.status == :unassessed
    refute probe.passed
  end

  setup do
    {:ok, fake} = Fake.start_link([])
    {:ok, job} = Job.new(:learning, "codex:fixture/high@eval")
    # Actual Coop empty-workspace baseline, not a host checkout. The Work
    # recall probe still validates primary freshness before submitting a turn.
    head = "6b883aa2202644da23f8cae15f2d8a71404566a7"

    Agent.update(fake, fn state ->
      put_in(
        state.session,
        Map.merge(state.session, %{
          "base_commit" => head,
          "companions" => [],
          "repository_freshness_status" => "recorded",
          "repository_freshness" => [
            %{
              "fetched_at" => "2026-09-08T08:00:00Z",
              "name" => "primary",
              "remote_identity" => "local",
              "requested_revision" => "HEAD",
              "resolved_revision" => head,
              "workspace_base_revision" => head,
              "stale_base_status" => "not_applicable",
              "version" => 2
            }
          ]
        })
      )
    end)

    %{rows: [[database]]} = Repo.query!("SELECT current_database()")

    %{
      options: %{
        database: database,
        api: HostAPI,
        client: fake,
        job: job,
        max_polls: 400,
        # The recorded provider answers at once: waiting like a live run cost
        # this suite 97 s of every gate. Polls return as soon as a batch ends.
        poll_interval_ms: 10,
        step_delay_seconds: 0
      }
    }
  end

  test "separate source batches reuse the first applied topic without seeing the future", %{
    options: options
  } do
    assert {:ok, report} = LearningRunner.run(LearningRunner.recorded_sequence(), options)

    assert report.passed,
           inspect(
             %{
               steps: report.steps,
               sessions: report.sessions,
               runs:
                 Enum.map(
                   report.runs,
                   &Map.take(&1, ~w(status error_code result))
                 )
             },
             pretty: true
           )

    assert report.execution == "host_plumbing"
    assert Jason.decode!(Jason.encode!(report))["semantic_review"] =~ "required"
    assert [first, second] = report.steps
    assert [%{id: id, version: 1}] = first.after
    assert [%{id: ^id, version: 2}] = second.after
    assert first.cleanup == :discarded and second.cleanup == :discarded
    assert [first_run, second_run] = report.runs
    assert Jason.decode!(first_run["prompt"])["knowledge"] == []

    assert [%{"source_ref" => "knowledge:" <> ^id}] =
             Jason.decode!(second_run["prompt"])["knowledge"]

    assert Enum.all?(
             report.runs,
             &(&1["remote_stopped_at"] && &1["validation_receipt"] && &1["producer"])
           )

    assert Enum.all?(
             report.sessions,
             &(&1["cleanup_status"] == "discarded" && &1["cleanup_receipt"])
           )

    assert Enum.map(report.steps, & &1.occurred_at) == [
             "2026-09-05T17:19:24.248029Z",
             "2026-09-05T17:29:24.235999Z"
           ]

    assert Repo.aggregate(Ryker.Episodes.Episode, :count) == 0
  end

  test "a harvested acknowledgement settles without a topic or a model call", %{options: options} do
    # Since ad018588 a batch of only greetings and thanks ends without asking
    # the learning model: nothing in it can be worth keeping, and each call
    # cost a model request. The recorded chatter settles with no change.
    assert {:ok, report} =
             LearningRunner.run(LearningRunner.recorded_sequence("chatter"), options)

    assert report.passed
    assert report.topics == [] and report.revisions == []

    assert [%{expectation: :no_change, check: true, cleanup: :discarded}] =
             Enum.map(report.steps, &Map.take(&1, [:expectation, :check, :cleanup]))

    assert report.runs == []
  end

  test "an explicit database mismatch prevents any imported source or remote call", %{
    options: options
  } do
    assert LearningRunner.run(LearningRunner.recorded_sequence(), %{
             options
             | database: "ryker"
           }) == {:error, :learning_eval_database_mismatch}

    assert Fake.state(options.client).create_keys == []
  end

  test "the later keep decision enters only its own batch and advances the same topic", %{
    options: options
  } do
    [opening | _] = sequence = LearningRunner.recorded_sequence("draft-keep")
    Agent.update(options.client, &Map.put(&1, :eval_no_change_input_ids, [opening.input["id"]]))
    assert {:ok, report} = LearningRunner.run(sequence, options)

    assert report.passed, inspect(report.steps)
    assert [first, second, third] = report.steps
    assert first.after == []
    assert [%{id: id, version: 1}] = second.after
    assert [%{id: ^id, version: 2}] = third.after

    assert [first_run, second_run, third_run] =
             Enum.filter(report.runs, &(&1["status"] == "applied"))

    refute first_run["prompt"] =~ "let’s keep it"
    refute second_run["prompt"] =~ "let’s keep it"
    assert third_run["prompt"] =~ "let’s keep it"
    assert third.original_execution_mode == "live"
    assert third.replay_execution_mode == "shadow"
    assert Repo.aggregate(Ryker.Episodes.Episode, :count) == 0
  end

  test "unfinished work keeps custody and stops before exposing the next input", %{
    options: options
  } do
    Agent.update(options.client, &%{&1 | turn_wait_polls: 100})

    assert {:ok, report} =
             LearningRunner.run(LearningRunner.recorded_sequence(), %{options | max_polls: 1})

    refute report.passed
    assert [step] = report.steps
    assert step.batch["error_code"] == "evaluation_poll_budget_exhausted"
    assert step.cleanup == :unfinished
    assert [%{"remote_stopped_at" => nil, "prompt" => prompt}] = report.runs
    assert is_binary(prompt)
    assert Repo.aggregate(Ryker.Ingress.Inbox.Entry, :count) == 1
    assert Fake.state(options.client).discard_keys == []
    assert LearningRunner.preflight(options) == {:error, :learning_eval_database_not_empty}
  end

  @tag :correction
  test "the release receipt and temporary concern stay in history; the human correction teaches the release procedure",
       %{options: options} do
    sequence = LearningRunner.recorded_sequence("starfall-correction")
    [release, concern, correction] = sequence

    Agent.update(
      options.client,
      &Map.put(&1, :eval_no_change_input_ids, [release.input["id"], concern.input["id"]])
    )

    assert {:ok, report} = LearningRunner.run(sequence, options)
    assert report.passed
    assert [first, second, third] = report.steps
    assert first.after == [] and second.after == []
    assert [%{version: 1}] = third.after

    assert [first_run, second_run, third_run] = report.runs
    refute first_run["prompt"] =~ "Nothing is stuck, this is done manually"
    refute second_run["prompt"] =~ "Nothing is stuck, this is done manually"
    assert third_run["prompt"] =~ "Nothing is stuck, this is done manually"
    inputs = Enum.flat_map(report.runs, &Jason.decode!(&1["prompt"])["inputs"])
    assert Enum.map(inputs, & &1["source_input_id"]) == Enum.map(sequence, & &1.input["id"])

    assert Enum.map(inputs, & &1["content"]) ==
             Enum.map(sequence, &%{"text" => RecallText.prose(&1.input["content"])})

    assert Enum.map(inputs, & &1["actor"]) == [
             %{"kind" => "app", "ref" => "A0TENANTAP1"},
             %{"kind" => "user", "ref" => "U0TENANTUS9"},
             %{"kind" => "user", "ref" => "U0TENANTUS5"}
           ]

    assert correction.expectation == :new_topic
    refute Jason.encode!(report.runs) =~ "Updated assets, had to update the asset scraper"
    assert Repo.aggregate(Ryker.Episodes.Episode, :count) == 0
  end

  @tag :correction
  test "the host filters the bot release and the evaluator catches an unsupported human concern",
       %{options: options} do
    sequence = LearningRunner.recorded_sequence("starfall-correction")
    assert {:ok, report} = LearningRunner.run(sequence, options)
    refute report.passed
    assert [release, concern] = report.steps
    assert release.passed
    assert release.after == []
    refute concern.check
    assert concern.expectation == :no_change
    assert concern.cleanup == :discarded
    assert report.unrun_inputs == [List.last(sequence).input["id"]]
  end

  for memory_shape <- [:service_topic, :occurrence_topic] do
    @tag :recurrence
    test "a later recorded occurrence can use a #{memory_shape} without future resolution input",
         %{options: options} do
      # Exact recorded input chronology; both output shapes are constructed host
      # contracts, not evidence that a real model distinguished the occurrences.
      sequence = LearningRunner.recorded_sequence("auth-memory-recurrence")
      [firing, resolved, recurrence] = sequence

      if unquote(memory_shape) == :occurrence_topic do
        Agent.update(
          options.client,
          &Map.put(&1, :eval_distinct_input_ids, [recurrence.input["id"]])
        )
      end

      assert {:ok, report} = LearningRunner.run(sequence, options)
      assert report.passed, inspect(report.steps)
      assert [first, second, third] = report.steps
      assert [%{id: id, version: 1}] = first.after
      assert [%{id: ^id, version: 2}] = second.after
      assert third.expectation == :later_occurrence
      assert third.semantic_review =~ "earlier resolution"

      if unquote(memory_shape) == :service_topic do
        assert third.after == [%{id: id, version: 3}]
      else
        assert length(third.after) == 2
        assert %{id: id, version: 2} in third.after
        assert Enum.any?(third.after, &(&1.id != id and &1.version == 1))
      end

      assert [first_run, second_run, third_run] = report.runs
      refute first_run["prompt"] =~ "07:13:40 UTC"
      refute second_run["prompt"] =~ "07:52:40 UTC"
      assert third_run["prompt"] =~ "07:52:40 UTC"
      refute third_run["prompt"] =~ "4fb4ec47-c3bd-4528-b3d5-3f809b8d80f9"

      inputs = Enum.flat_map(report.runs, &Jason.decode!(&1["prompt"])["inputs"])

      assert Enum.map(inputs, & &1["content"]) ==
               Enum.map(
                 [firing, resolved, recurrence],
                 &%{"text" => RecallText.prose(&1.input["content"])}
               )

      assert Enum.all?(report.steps, &(&1.cleanup == :discarded))
      assert Enum.map(report.steps, & &1.batch["start_count"]) == [1, 1, 1]
    end
  end

  @tag :recurrence
  test "later occurrence learning cannot silently retain the earlier resolved topic unchanged", %{
    options: options
  } do
    sequence = LearningRunner.recorded_sequence("auth-memory-recurrence")
    recurrence = List.last(sequence).input["id"]
    Agent.update(options.client, &Map.put(&1, :eval_no_change_input_ids, [recurrence]))
    assert {:ok, report} = LearningRunner.run(sequence, options)
    refute report.passed
    assert [_, _, third] = report.steps
    refute third.check
    assert third.cleanup == :discarded
  end

  test "a crossed job refuses source submission and leaves receipts intact", %{
    options: options
  } do
    Agent.update(options.client, &Map.put(&1, :eval_cross_job, true))

    assert {:ok, report} =
             LearningRunner.run(LearningRunner.recorded_sequence(), %{options | max_polls: 1})

    refute report.passed
    assert Fake.state(options.client).submit_count == 0
    assert [%{"prompt" => prompt}] = report.runs
    assert is_binary(prompt)
  end

  for response <- [:update, :no_change] do
    @tag :match_race
    test "an unoffered concurrent topic gets a fresh real-contract #{response} attempt", %{
      options: options
    } do
      # Controlled concurrency over exact retained input and captured creation.
      # HostAPI outputs are structural contracts; the live lane uses real model
      # results for both the rejected first attempt and the replacement judgment.
      if unquote(response) == :no_change,
        do: Agent.update(options.client, &Map.put(&1, :eval_no_change_when_offered, true))

      sequence = LearningRunner.recorded_sequence("unoffered-draft-match")
      assert {:ok, report} = LearningRunner.run(sequence, options)
      assert report.passed, inspect(report.steps)
      assert [step] = report.steps
      assert step.matching_check
      assert step.controlled_race.provenance =~ "structural concurrent writer"

      assert step.controlled_race.fixture ==
               "testdata/learning/recorded-draft-retention-create.json"

      assert [first, second] = report.runs
      assert first["knowledge"] == []
      assert first["error_code"] == "learning_match_required"
      assert first["match_refs"] == [step.controlled_race.source_ref]
      assert first["result"] != nil
      assert [offered] = second["knowledge"]
      assert offered["source_ref"] == step.controlled_race.source_ref
      assert offered["version"] == 1
      assert second["generation"] == 2
      assert second["result"] != nil
      assert step.batch["start_count"] == 2
      assert step.batch["start_limit"] == 3
      assert step.cleanup == :discarded
      assert Enum.all?(report.sessions, &(&1["cleanup_status"] == "discarded"))
      assert [topic] = report.topics
      assert topic["version"] == if(unquote(response) == :update, do: 2, else: 1)
    end
  end

  test "changing a harvested source invalidates provenance before import", %{options: options} do
    [first | rest] = LearningRunner.recorded_sequence()
    first = put_in(first.input["content"]["text"], "invented later decision")

    assert LearningRunner.run([first | rest], options) ==
             {:error, :learning_eval_invalid_sequence}

    assert Repo.aggregate(Ryker.Ingress.Inbox.Entry, :count) == 0
  end

  test "failed public candidates and producer identity survive evaluation failure", %{
    options: options
  } do
    body = "{\"updates\": ["
    Agent.update(options.client, &Map.put(&1, :eval_body, body))

    assert {:ok, report} =
             LearningRunner.run(LearningRunner.recorded_sequence(), %{options | max_polls: 6})

    refute report.passed

    assert [
             %{
               "result" => ^body,
               "error_code" => "invalid_learning_result",
               "producer" => producer
             }
             | _
           ] = report.runs

    assert producer["session_id"] != nil
    assert length(report.unrun_inputs) == 1
    assert report.topics == []
  end

  test "a job granting project access is refused before imports", %{options: options} do
    options = put_in(options, [:job, :document, "project_env"], true)
    assert LearningRunner.preflight(options) == {:error, :invalid_model_eval_job}
    assert Fake.state(options.client).create_keys == []
  end

  test "a configured background runtime is refused before imports", %{options: options} do
    Config.put_override(:delivery, %{worker_ref: "must-not-start"})

    assert LearningRunner.preflight(options) ==
             {:error, :learning_eval_background_runtime_configured}

    assert Fake.state(options.client).create_keys == []
  end

  test "the command rejects repeated authority flags and unknown scenarios before any start" do
    flags = [
      "--database",
      "ryker_learning_eval_command",
      "--target",
      "codex:fixture/high@eval",
      "--results",
      "/fixture/result.json"
    ]

    assert_raise Mix.Error, ~r/each required flag once/, fn ->
      LearningEval.run(flags ++ ["--target", "another"])
    end

    assert_raise Mix.Error, "unknown learning scenario", fn ->
      LearningEval.run(flags ++ ["--scenario", "invented"])
    end
  end

  test "an expired monitoring promise is retained as source history without a learned topic", %{
    options: options
  } do
    [step] = LearningRunner.recorded_sequence("relative-dates")
    assert {:ok, report} = LearningRunner.run([step], options)
    assert report.passed
    assert report.topics == []
    [source] = Repo.all(Ryker.Ingress.Inbox.Entry)
    assert source.content == step.input["content"]

    assert DateTime.to_naive(source.occurred_at) ==
             NaiveDateTime.from_iso8601!(step.input["occurred_at"])
  end

  test "the command refuses a meaningless chatter recall probe before any start" do
    assert_raise Mix.Error, ~r/chatter has no learned topic/, fn ->
      LearningEval.run([
        "--database",
        "ryker_learning_eval_chatter",
        "--target",
        "codex:fixture/high@eval",
        "--results",
        "/not-created.json",
        "--scenario",
        "chatter",
        "--probe"
      ])
    end
  end

  test "one-off request qualification catches the captured unnecessary topic", %{options: options} do
    # The first recovered live batch stored a routine acceptance check as an
    # unresolved topic. Repeating that for ordinary requests recreates a memory
    # per message. This tests the evaluator; only a fresh model run can prove
    # that improved learning instructions avoid the captured behavior.
    [step] = LearningRunner.recorded_sequence("one-off-request")
    fixture = step.fixture |> File.read!() |> Jason.decode!()
    failure = fixture["recorded_failure"]
    assert Ryker.CanonicalJSON.digest(failure["prompt"]) == failure["prompt_sha256"]
    assert Ryker.CanonicalJSON.digest(failure["result"]) == failure["result_sha256"]
    assert step.expectation == :no_change
    assert [submitted] = Jason.decode!(failure["prompt"])["inputs"]
    assert submitted["content"] == step.input["content"]
    assert submitted["source_input_id"] == step.input["id"]

    Agent.update(options.client, &Map.put(&1, :eval_body, failure["result"]))
    assert {:ok, report} = LearningRunner.run([step], options)
    refute report.passed
    assert [observed] = report.steps
    refute observed.check
    refute observed.passed
    assert observed.batch["status"] == "applied"
    assert length(report.topics) == 1
    assert hd(report.runs)["result"] == failure["result"]
  end

  # Andrew's People test case, 2026-09-30: a birthday, a favourite show and how he likes to be
  # written to. Live learning kept a fact per message and made no topic. Each step here gets that
  # answer's share for its own message, which proves the harness reads what People kept.
  test "what an author says about themselves is kept step by step, and no topic is made", %{
    options: options
  } do
    sequence = LearningRunner.recorded_sequence("people")

    recorded =
      hd(sequence).fixture |> File.read!() |> Jason.decode!() |> Map.fetch!("recorded_result")

    assert Ryker.CanonicalJSON.digest(recorded["result"]) == recorded["result_sha256"]
    live = Jason.decode!(recorded["result"])

    bodies =
      Map.new(sequence, fn step ->
        id = step.input["id"]

        {id,
         Jason.encode!(%{
           live
           | "people" => Enum.filter(live["people"], &(&1["source_input_id"] == id))
         })}
      end)

    Agent.update(options.client, &Map.put(&1, :eval_bodies, bodies))
    assert {:ok, report} = LearningRunner.run(sequence, options)

    assert report.passed
    assert report.topics == []
    assert Enum.map(report.steps, & &1.people.missing) == [[], [], []]
    assert length(List.last(report.steps).people.facts) == 4
  end

  test "a step whose author's fact was not kept fails and names the fact", %{options: options} do
    [birthday | _] = LearningRunner.recorded_sequence("people")
    nothing = %{"updates" => [], "reason" => "Constructed host output.", "people" => []}
    Agent.update(options.client, &Map.put(&1, :eval_body, Jason.encode!(nothing)))

    assert {:ok, report} = LearningRunner.run([birthday], options)
    refute report.passed
    assert [%{check: true, people: %{facts: [], missing: ["birthday on 4 May"]}}] = report.steps
  end

  # The People eval checked only the facts that should be kept, so a model that read a fact
  # into every message passed it. A request about work says nothing about the person who sent
  # it, and a fact learned from it is recalled into each later turn of theirs, with no approval.
  test "an ordinary request teaches nothing about its author", %{options: options} do
    [request] = LearningRunner.recorded_sequence("one-off-request")

    learned = %{
      "updates" => [],
      "reason" => "Constructed host output.",
      "people" => [
        %{
          "source_input_id" => request.input["id"],
          "key" => "role",
          "fact" => "Runs acceptance checks."
        }
      ]
    }

    Agent.update(options.client, &Map.put(&1, :eval_body, Jason.encode!(learned)))

    assert {:ok, report} = LearningRunner.run([request], options)
    refute report.passed
    assert [%{check: true, people: %{unexpected: ["Runs acceptance checks."]}}] = report.steps
  end

  test "the command rejects a one-off request recall probe before any start" do
    assert_raise Mix.Error, ~r/one-off-request has no learned topic/, fn ->
      LearningEval.run([
        "--database",
        "ryker_learning_eval_one_off",
        "--target",
        "codex:fixture/high@eval",
        "--results",
        "/not-created.json",
        "--scenario",
        "one-off-request",
        "--probe"
      ])
    end
  end

  test "a runner exception produces a public failure report instead of an empty file" do
    {:ok, io} = StringIO.open("")

    assert {:error, %{kind: "runner_exception", detail: "host fixture crash"}} =
             LearningEval.write_result(io, "haproxy", fn ->
               raise "host fixture crash"
             end)

    {_input, bytes} = StringIO.contents(io)
    report = Jason.decode!(bytes)
    assert report["result"]["passed"] == false
    assert report["result"]["error"]["detail"] == "host fixture crash"
    assert report["result"]["runs"] == []
    assert report["result"]["notice"] =~ "reconciled"
    StringIO.close(io)
  end

  test "asynchronous create and submit receipts resume the same budgeted run", %{options: options} do
    Agent.update(
      options.client,
      &%{&1 | async_create: true, async_submit: true, async_operations_running: true}
    )

    assert {:ok, report} = LearningRunner.run(LearningRunner.recorded_sequence(), options)
    assert report.passed, inspect(report.steps)
    assert length(report.runs) == 2
    assert Fake.state(options.client).submit_count == 2
    assert Enum.all?(report.steps, &(&1.batch["start_count"] == 1))
  end
end
