defmodule Ryker.Evals.LearningRunner do
  @moduledoc """
  A sequential, disposable-database learning experiment, not an alternate runtime.

  Uses the production dispatcher, prompt, schema, budgets, application and cleanup
  custody. Source events stay unchanged; replay admission is explicitly silent
  shadow admission. Every batch settles before the next source becomes visible.
  Structural checks are not a substitute for reviewing the retained model results.
  """
  import Ecto.Query
  alias Ryker.Admission.Decision
  alias Ryker.CanonicalJSON
  alias Ryker.Config
  alias Ryker.Crypto
  alias Ryker.Evals.{Evidence, Job, LearningProbe, LearningQuality, SessionCleanup}
  alias Ryker.Ingress.Inbox.Entry
  alias Ryker.Knowledge
  alias Ryker.Knowledge.ConversationKnowledge
  alias Ryker.Knowledge.KnowledgeRevision
  alias Ryker.Learning.{Batch, Batches, Dispatcher, InputMembership, Runtime}
  alias Ryker.Learning.LearningRun
  alias Ryker.Learning.LearningSources
  alias Ryker.Learning.Observations
  alias Ryker.People
  alias Ryker.People.PersonFact
  alias Ryker.Repo
  alias Ryker.UTCDateTime
  alias Ryker.Work.Session

  @terminal [:applied, :no_change, :deferred, :superseded]
  @runtime_keys ~w(admission learning work retention delivery publication slack github webhooks
    schedules event_waits state_tools coop_worker_gateway)a

  @scenarios ~w(haproxy auth-memory-recurrence draft-keep unoffered-draft-match
    starfall-correction chatter routine-apply one-off-request people relative-dates exact-values)

  @doc "The recorded scenarios `recorded_sequence/1` reads, the first the default."
  @spec scenarios() :: [String.t()]
  def scenarios, do: @scenarios

  @doc "Loads original inputs or labelled captured promises, never expected learning results."
  def recorded_sequence(scenario \\ "haproxy")

  def recorded_sequence("haproxy"),
    do: sequence("retained-haproxy-lifecycle.json", [:new_topic, :same_topic])

  def recorded_sequence("auth-memory-recurrence") do
    sequence("retained-auth-memory-recurrence.json", [
      :new_topic,
      :same_topic,
      :later_occurrence
    ])
  end

  def recorded_sequence("exact-values"), do: recorded_sequence("auth-memory-recurrence")

  def recorded_sequence("relative-dates") do
    path = "testdata/slack/terraform-deployment-reply.json"
    bytes = File.read!(path)
    fixture = Jason.decode!(bytes)

    [
      %{
        input: retained_reply_input(fixture),
        expectation: :no_change,
        fixture: path,
        fixture_sha256: Crypto.sha256_hex(bytes),
        adapter: :retained_reply
      }
    ]
  end

  def recorded_sequence("routine-apply") do
    path = "testdata/slack/terraform-deployment-lifecycles.json"
    bytes = File.read!(path)

    [
      %{
        input: receipt_input(Jason.decode!(bytes)),
        expectation: :no_change,
        fixture: path,
        fixture_sha256: Crypto.sha256_hex(bytes),
        adapter: :provider_receipt
      }
    ]
  end

  def recorded_sequence("draft-keep"),
    do: sequence("retained-draft-keep-thread.json", [:no_change, :optional_topic, :decision])

  def recorded_sequence("unoffered-draft-match") do
    [first | _] = recorded_sequence("draft-keep")
    path = "testdata/learning/recorded-draft-retention-create.json"

    [
      Map.merge(first, %{
        expectation: :matched_topic,
        concurrent_fixture: path,
        concurrent_fixture_sha256: path |> File.read!() |> Crypto.sha256_hex()
      })
    ]
  end

  def recorded_sequence("starfall-correction") do
    sequence("retained-starfall-manual-correction.json", [
      :no_change,
      :no_change,
      :new_topic
    ])
  end

  # Neither says anything about the person who wrote it, so neither may teach a fact about them.
  def recorded_sequence("chatter"),
    do: "retained-great-thanks.json" |> sequence([:no_change]) |> nothing_about_authors()

  def recorded_sequence("one-off-request") do
    "retained-one-off-acceptance-request.json"
    |> sequence([:no_change])
    |> nothing_about_authors()
  end

  # Andrew wrote these in #test on 2026-09-30 as a People test case: his birthday, his favourite
  # show and how he likes to be written to. Each is about its author, so each is a fact about him
  # and no team topic, and a later step keeps what an earlier one learned.
  def recorded_sequence("people") do
    birthday = {"birthday on 4 May", ~r/\b(4(th)?\s+May|May\s+(the\s+)?(4(th)?|fourth))\b/i}
    show = {"favourite show Altered Carbon", ~r/Altered Carbon/i}

    texts =
      {"short texts in simple English",
       ~r/(?=.*\b(short|brief|concise)\b)(?=.*\b(simple|plain)\b)/is}

    "retained-people-about-themselves.json"
    |> sequence([:no_change, :no_change, :no_change])
    |> Enum.zip([[birthday], [birthday, show], [birthday, show, texts]])
    |> Enum.map(fn {step, people} -> Map.put(step, :people, people) end)
  end

  defp nothing_about_authors(steps), do: Enum.map(steps, &Map.put(&1, :people, :none))

  defp sequence(file, expectations) do
    path = Path.join("testdata/learning", file)
    bytes = File.read!(path)
    %{"inputs" => inputs} = Jason.decode!(bytes)

    unless length(inputs) == length(expectations),
      do: raise(ArgumentError, "harvested sequence size changed")

    Enum.zip(inputs, expectations)
    |> Enum.map(fn {input, expectation} ->
      %{
        input: input,
        expectation: expectation,
        fixture: path,
        fixture_sha256: Crypto.sha256_hex(bytes)
      }
    end)
  end

  @doc "Returns a public report even when a model or cleanup step fails; never deletes receipts."
  def run(sequence, options) when is_list(sequence) and is_map(options) do
    with :ok <- preflight(options), :ok <- valid_sequence(sequence) do
      settings =
        %{
          api: options.api,
          client: options.client,
          policy: options.job.name,
          policy_digest: options.job.digest,
          worker_ref: "learning-eval",
          quiet_seconds: 0,
          batch_size: 1
        }
        |> Runtime.options!()
        |> Map.put(:step_delay_seconds, step_delay(options))

      polls = %{budget: Map.get(options, :max_polls, 2200), pause_ms: poll_interval(options)}
      steps = execute(sequence, settings, polls, [])
      learned = length(steps) == length(sequence) and Enum.all?(steps, & &1.passed)

      probe = run_probe(learned, options, settings, sequence, steps)

      %{rows: [[database]]} = Repo.query!("SELECT current_database()")

      {:ok,
       Map.merge(retained_report(), %{
         database: database,
         job: options.job.document,
         job_digest: options.job.digest,
         execution: if(options.api == Ryker.Coop.Client, do: "live_model", else: "host_plumbing"),
         transformation:
           "Source bodies and event times retained. Each step identifies whether its envelope is original or a retained-reply transport adapter. Learning uses silent shadow admission, removed transport capabilities, an empty-workspace evaluation job and current ingestion receipts. Only the optional, separately labelled Work probe creates an episode with inert delivery.",
         semantic_review:
           "Factual review of intermediate learned summaries is required; their checks are structural only. The held-out answer's assessment, when requested, is work_probe.answer_quality.",
         qualification:
           if(options[:probe], do: :memory_answer_quality, else: :learning_execution),
         execution_passed: learned and (is_nil(probe) or probe.execution_passed),
         passed: learned and probe_passed?(options[:probe], probe),
         probe_condition: probe_condition(options),
         work_probe: probe,
         unrun_inputs:
           sequence
           |> Enum.drop(length(steps))
           |> Enum.map(&(&1.input["source_input_id"] || &1.input["id"])),
         steps: steps
       })}
    end
  end

  defp probe_condition(%{probe: %{}} = options) do
    if options[:without_topics], do: :without_topics, else: :with_topics
  end

  defp probe_condition(_options), do: nil

  defp run_probe(true, %{probe: %{question: _question}} = options, settings, sequence, steps) do
    sources = Enum.map(sequence, & &1.input)
    topics = Repo.all(ConversationKnowledge)

    expected =
      if subject = options.probe[:subject] do
        for topic <- topics,
            title = topic.state["title"],
            summary = topic.state["summary"],
            Regex.match?(subject, Enum.join([title, summary], " ")),
            do: {"knowledge:" <> topic.id, topic.version}
      end

    condition =
      if options[:without_topics] do
        for topic <- topics, do: :ok = Knowledge.keep_as_history(topic.id, topic.version)
        :without_topics
      else
        :with_topics
      end

    probe = Map.merge(options.probe, %{expected: expected, condition: condition})
    LearningProbe.run(probe, settings, hd(steps).input_id, sources, options[:judge])
  end

  defp run_probe(_learned, _options, _settings, _sequence, _steps), do: nil

  defp probe_passed?(nil, _probe), do: true
  defp probe_passed?(_requested, nil), do: false
  defp probe_passed?(_requested, probe), do: probe.passed

  @doc false
  def retained_report,
    do: %{
      runs: documents(LearningRun),
      sessions: documents(Session),
      work_turns: documents(Ryker.Work.Turn),
      topics: documents(ConversationKnowledge),
      revisions: documents(KnowledgeRevision),
      people: documents(PersonFact)
    }

  def preflight(options) do
    %{rows: [[database]]} = Repo.query!("SELECT current_database()")

    cond do
      options[:database] != database ->
        {:error, :learning_eval_database_mismatch}

      not Regex.match?(~r/\Aryker_(?:learning_eval|test)_[a-z0-9_]+\z/, database) ->
        {:error, :learning_eval_requires_disposable_database}

      Enum.any?(@runtime_keys, &Config.get_env(&1)) ->
        {:error, :learning_eval_background_runtime_configured}

      problem = option_problem(options) ->
        {:error, problem}

      true ->
        with :ok <- empty_database(),
             {:ok, _job, _digest} <- Job.bind(options[:job], "eval-preflight"),
             do: :ok
    end
  end

  defp option_problem(options) do
    cond do
      Map.get(options, :max_polls, 2200) not in 1..2200 ->
        :learning_eval_invalid_poll_budget

      poll_interval(options) not in 0..60_000 or step_delay(options) not in 0..60 ->
        :learning_eval_invalid_poll_interval

      options[:probe] != nil and not LearningQuality.valid?(options.probe) ->
        :learning_eval_invalid_probe

      true ->
        nil
    end
  end

  defp empty_database do
    %{rows: tables} =
      Repo.query!("""
      SELECT tablename
      FROM pg_tables
      WHERE schemaname = 'public'
        AND tablename NOT IN ('schema_migrations', 'pricing_rates')
      """)

    if Enum.any?(tables, &table_populated?/1),
      do: {:error, :learning_eval_database_not_empty},
      else: :ok
  end

  defp table_populated?([table]) do
    quoted = String.replace(table, "\"", "\"\"")

    %{rows: [[exists]]} =
      Repo.query!("SELECT EXISTS(SELECT 1 FROM public.\"#{quoted}\" LIMIT 1)")

    exists
  end

  defp valid_sequence(sequence) when length(sequence) in 1..8 do
    if Enum.all?(sequence, fn step ->
         is_map(step[:input]) and
           step[:expectation] in [
             :new_topic,
             :same_topic,
             :no_change,
             :optional_topic,
             :decision,
             :topic_progress,
             :later_occurrence,
             :matched_topic
           ] and
           is_binary(step[:fixture]) and is_binary(step[:fixture_sha256]) and harvested?(step) and
           concurrent_fixture_valid?(step) and valid_people?(step[:people])
       end), do: :ok, else: {:error, :learning_eval_invalid_sequence}
  end

  defp valid_sequence(_), do: {:error, :learning_eval_invalid_sequence}

  defp valid_people?(nil), do: true
  defp valid_people?(:none), do: true

  defp valid_people?(expected) when is_list(expected),
    do: Enum.all?(expected, &match?({label, %Regex{}} when is_binary(label), &1))

  defp valid_people?(_expected), do: false

  defp harvested?(step) do
    with {:ok, bytes} <- File.read(step.fixture),
         true <- Crypto.sha256_hex(bytes) == step.fixture_sha256,
         {:ok, fixture} <- Jason.decode(bytes) do
      matches_fixture?(step, fixture)
    else
      _ -> false
    end
  end

  defp matches_fixture?(%{adapter: :retained_reply} = step, fixture),
    do: step.input == retained_reply_input(fixture)

  defp matches_fixture?(%{adapter: :provider_receipt} = step, fixture),
    do: step.input == receipt_input(fixture)

  defp matches_fixture?(step, fixture),
    do: step.input in Map.get(fixture, "inputs", [fixture["input"]])

  # The capture retains the provider body and its timestamps. Supply only the
  # transport envelope the isolated replay needs to ingest it.
  defp receipt_input(fixture) do
    body = List.last(fixture["controls"])
    at = List.last(body["attachments"])["ts"] |> DateTime.from_unix!() |> DateTime.to_iso8601()
    ref = "learning-eval:terraform:#{at}"

    %{
      "id" => "66390e0b-d836-4ec7-93a3-931656cc175f",
      "dedupe_key" => ref,
      "event_ref" => ref,
      "event_fingerprint" => CanonicalJSON.digest(body),
      "source_kind" => "slack",
      "source_ref" => "T0TENANT001",
      "native_input_id" => ref,
      "source_item_ref" => ref,
      "actor_kind" => "bot",
      "actor_ref" => body["bot_id"],
      "event_kind" => "message",
      "revision" => 1,
      "content" => body,
      "destination_transport" => "slack",
      "destination_conversation_ref" => "slack:T0TENANT001:C0TENANTENG",
      "destination_thread_ref" => nil,
      "repository_ref" => nil,
      "occurred_at" => at,
      "execution_mode" => "live"
    }
  end

  # This is a captured accepted answer, not proof of publication or an original Slack envelope.
  # Only the transport identity is constructed for the isolated replay; the
  # message and acceptance time remain exactly those of the retained reply.
  defp retained_reply_input(fixture) do
    source = fixture["source"]
    ref = "learning-eval:retained-reply:#{source["turn_id"]}"

    %{
      "id" => source["turn_id"],
      "dedupe_key" => ref,
      "event_ref" => ref,
      "event_fingerprint" => Crypto.sha256_hex(ref),
      "source_kind" => "slack",
      "source_ref" => "T0TENANT001",
      "native_input_id" => ref,
      "source_item_ref" => nil,
      "actor_kind" => "bot",
      "actor_ref" => "B0TENANTBT1",
      "event_kind" => "message",
      "revision" => 1,
      "content" => %{"text" => fixture["candidate"]["message"]},
      "destination_transport" => "slack",
      "destination_conversation_ref" => "slack:T0TENANT001:C0TENANTENG",
      "destination_thread_ref" => ref,
      "repository_ref" => nil,
      "occurred_at" => source["accepted_at"],
      "execution_mode" => "live"
    }
  end

  defp concurrent_fixture_valid?(%{expectation: :matched_topic} = step) do
    with {:ok, bytes} <- File.read(step.concurrent_fixture),
         true <- Crypto.sha256_hex(bytes) == step.concurrent_fixture_sha256,
         {:ok, %{"result" => %{"updates" => [update]}}} <- Jason.decode(bytes) do
      update["action"] == "create" and
        update["source_input_ids"] == [step.input["source_input_id"] || step.input["id"]]
    else
      _ -> false
    end
  end

  defp concurrent_fixture_valid?(_step), do: true

  defp execute([], _settings, _polls, steps), do: Enum.reverse(steps)

  defp execute([step | rest], settings, polls, steps) do
    before = heads()
    started = System.monotonic_time(:millisecond)
    entry = persist!(step.input, settings)
    controlled_race = prepare_concurrent_topic(step, entry, settings)
    result = drive(entry.id, settings, polls.pause_ms, polls.budget)
    after_heads = heads()
    provider_receipts = provider_receipts(entry.id, settings)
    cleanup = cleanup(settings, 20)
    check = check(step.expectation, before, after_heads)
    matching_check = matching_check(controlled_race, result)
    people = people_check(step, entry)

    report = %{
      input_id: entry.id,
      fixture: step.fixture,
      fixture_sha256: step.fixture_sha256,
      adapter: Map.get(step, :adapter, :original_input),
      original_input_sha256: CanonicalJSON.digest(step.input),
      content_sha256: CanonicalJSON.digest(entry.content),
      occurred_at: DateTime.to_iso8601(entry.occurred_at),
      received_at: DateTime.to_iso8601(entry.inserted_at),
      original_execution_mode: step.input["execution_mode"],
      replay_execution_mode: "shadow",
      expectation: step.expectation,
      before: before,
      after: after_heads,
      check: check,
      controlled_race: controlled_race,
      matching_check: matching_check,
      people: people,
      semantic_review: semantic_review(step.expectation),
      elapsed_ms: System.monotonic_time(:millisecond) - started,
      provider_receipts: provider_receipts,
      batch: result,
      cleanup: cleanup,
      passed:
        result["status"] in ["applied", "no_change"] and check and matching_check and
          (is_nil(people) or (people.missing == [] and people.unexpected == [])) and
          cleanup == :discarded
    }

    if report.passed,
      do: execute(rest, settings, polls, [report | steps]),
      else: Enum.reverse([report | steps])
  end

  defp prepare_concurrent_topic(%{expectation: :matched_topic} = step, entry, settings) do
    {:ok, claim} = Batches.claim(settings.worker_ref, settings)
    {:ok, run} = Batches.prepare(claim)
    [] = run.knowledge
    {:ok, _} = Batches.begin_execution(claim, run.id)

    %{"result" => %{"updates" => [update]}, "run_id" => original_run_id} =
      step.concurrent_fixture |> File.read!() |> Jason.decode!()

    {:ok, topic} =
      Repo.transaction(fn ->
        :ok =
          Knowledge.record_sources_in_transaction(
            [entry],
            Map.drop(update, ~w(action source_input_ids)),
            [],
            %{
              result_ref: "learning-eval-recorded-writer:#{original_run_id}",
              source_dependencies: LearningSources.for_entry(entry),
              omissions: []
            }
          )

        Repo.one!(from(k in ConversationKnowledge, where: k.topic_key == ^update["topic_key"]))
      end)

    {:ok, _} = Batches.yield(claim, 0)

    %{
      provenance:
        "structural concurrent writer applies an exact captured creation after the real first request was frozen; no model candidate is injected into the evaluated provider calls",
      fixture: step.concurrent_fixture,
      fixture_sha256: step.concurrent_fixture_sha256,
      recorded_run_id: original_run_id,
      frozen_run_id: run.id,
      frozen_prompt_sha256: Crypto.sha256_hex(run.prompt),
      source_ref: "knowledge:" <> topic.id,
      version: topic.version
    }
  end

  defp prepare_concurrent_topic(_step, _entry, _settings), do: nil

  # What Ryker keeps about the step's author by now (`Ryker.People`), which of the facts the
  # step expects none of them states, and what it kept from a step that says nothing about them.
  defp people_check(%{people: expected}, entry) do
    facts =
      entry
      |> People.person_ref()
      |> People.facts()
      |> Enum.map(&%{key: &1.key, fact: &1.fact})

    case expected do
      :none ->
        %{facts: facts, missing: [], unexpected: Enum.map(facts, & &1.fact)}

      expected ->
        missing =
          for {label, pattern} <- expected,
              not Enum.any?(facts, &Regex.match?(pattern, &1.fact)),
              do: label

        %{facts: facts, missing: missing, unexpected: []}
    end
  end

  defp people_check(_step, _entry), do: nil

  defp matching_check(nil, _batch), do: true

  defp matching_check(race, batch) do
    first = Repo.get!(LearningRun, race.frozen_run_id)

    later =
      Repo.all(
        from(r in LearningRun,
          where:
            r.batch_id == ^first.batch_id and
              r.generation > ^first.generation,
          order_by: r.generation
        )
      )

    rejected_unoffered?(first, race) and batch["start_count"] in 2..3 and
      batch["start_limit"] == 3 and Enum.any?(later, &completed_offered_retry?(&1, race))
  end

  defp rejected_unoffered?(run, race) do
    run.knowledge == [] and run.error_code == "learning_match_required" and
      race.source_ref in run.match_refs and is_binary(run.result)
  end

  defp completed_offered_retry?(run, race) do
    run.status == :applied and is_binary(run.result) and
      Enum.any?(run.knowledge, &offered_match?(&1, race))
  end

  defp offered_match?(offered, race) do
    offered["source_ref"] == race.source_ref and offered["version"] == race.version and
      offered["can_update"] == true
  end

  # Not Inbox.record/2: the fixtures are recorded entries, not the provider inputs it
  # takes, and a silent learning replay must not be routed. Learning reads an entry and
  # its excerpt, which this writes as the inbox does; what else recording writes (rule
  # inventories, feedback on answers) serves routing and answers, never learning
  # (checked 2026-10-07 against Ryker.Learning.LearningSources).
  defp persist!(raw, settings) do
    # Import source fields only. Recorded routing, work authority and model results
    # are intentionally not accepted as authority by this silent learning replay.
    fields = ~w(dedupe_key event_ref event_fingerprint source_kind source_ref native_input_id
      source_item_ref actor_ref revision content destination_transport destination_conversation_ref
      destination_thread_ref repository_ref)a
    attrs = Map.new(fields, &{&1, raw[Atom.to_string(&1)]})

    {:ok, decision} =
      Decision.parse(%{
        "action" => "ignore",
        "episode_ref" => nil,
        "messages" => nil,
        "reactions" => nil,
        "relation" => "unrelated",
        "repository" => nil,
        "repository_source" => nil,
        "reason" => "Silent shadow learning evaluation.",
        "work_class" => nil
      })

    {:ok, entry} =
      Repo.transaction(fn ->
        entry =
          struct!(
            Entry,
            Map.merge(attrs, %{
              id: raw["source_input_id"] || raw["id"],
              status: :pending,
              actor_kind: enum!(raw["actor_kind"], [:user, :app, :bot, :system]),
              event_kind: enum!(raw["event_kind"], [:message, :edit, :delete, :event]),
              occurred_at: UTCDateTime.to_usec(source_time!(raw["occurred_at"])),
              occurred_at_source: :source,
              execution_mode: :shadow,
              source_capabilities: %{},
              work_policy: settings.policy,
              work_policy_digest: settings.policy_digest
            })
          )

        entry =
          entry
          |> Entry.Changeset.decide(decision, "learning-eval:#{entry.id}", nil)
          |> Repo.insert!()

        :ok = Observations.record_excerpt_in_transaction(entry)
        entry
      end)

    entry
  end

  defp enum!(value, allowed) do
    Enum.find(allowed, &(Atom.to_string(&1) == value)) ||
      raise(ArgumentError, "invalid recorded enum")
  end

  defp source_time!(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, 0} -> at
      _ -> value |> NaiveDateTime.from_iso8601!() |> DateTime.from_naive!("Etc/UTC")
    end
  end

  # A model takes seconds per step, so a live run waits between polls and
  # between learning steps; recorded runs answer at once and need neither.
  defp poll_interval(options), do: Map.get(options, :poll_interval_ms, 1_000)
  defp step_delay(options), do: Map.get(options, :step_delay_seconds, 2)

  defp drive(_id, _settings, _pause_ms, 0),
    do: %{"status" => "unfinished", "error_code" => "evaluation_poll_budget_exhausted"}

  defp drive(id, settings, pause_ms, left) do
    result = Dispatcher.run_once(settings)

    batch =
      Repo.one(
        from(b in Batch,
          join: m in InputMembership,
          on: m.batch_id == b.id,
          where: m.input_id == ^id,
          select: b
        )
      )

    cond do
      batch && batch.status in @terminal ->
        Evidence.record(batch)

      match?({:error, _}, result) ->
        %{"status" => "failed", "error_code" => inspect(result)}

      true ->
        Process.sleep(pause_ms)
        drive(id, settings, pause_ms, left - 1)
    end
  end

  defp cleanup(settings, passes) do
    options = [api: settings.api, client: settings.client, worker_ref: "learning-eval-cleanup"]

    case SessionCleanup.drain(options, passes) do
      :ok -> :discarded
      {:error, _reason} -> :unfinished
    end
  end

  defp provider_receipts(input_id, settings) do
    Repo.all(
      from(r in LearningRun,
        join: m in InputMembership,
        on: m.batch_id == r.batch_id,
        join: s in Session,
        on: s.learning_run_id == r.id,
        where: m.input_id == ^input_id,
        order_by: r.generation,
        select: {r.id, s.coop_session_id, r.coop_turn_id}
      )
    )
    |> Enum.map(&provider_receipt(&1, settings))
  end

  defp provider_receipt({run_id, session_id, turn_id}, settings) do
    receipt =
      if session_id && turn_id,
        do: inspect_turn(settings.api.get_turn(settings.client, session_id, turn_id)),
        else: %{"inspection_error" => "no_bound_remote_turn"}

    Map.put(receipt, "run_id", run_id)
  end

  defp inspect_turn({:ok, turn}) do
    Map.take(
      turn,
      ~w(id session_id state target usage queued_at started_at finished_at error_code error_detail validation_attempt)
    )
  end

  defp inspect_turn(error) do
    %{"inspection_error" => inspect(error, printable_limit: 2000)}
  end

  defp heads do
    Repo.all(
      from(k in ConversationKnowledge, order_by: k.id, select: %{id: k.id, version: k.version})
    )
  end

  defp check(:new_topic, before, after_heads), do: length(after_heads) == length(before) + 1
  defp check(:no_change, before, after_heads), do: before == after_heads

  # The historical purpose can already support one topic. The final human
  # decision must create it or update that same topic.
  defp check(:decision, [], after_heads), do: length(after_heads) == 1
  defp check(:decision, before, after_heads), do: check(:same_topic, before, after_heads)

  defp check(:optional_topic, before, after_heads),
    do: check(:no_change, before, after_heads) or check(:new_topic, before, after_heads)

  defp check(:topic_progress, before, after_heads),
    do: check(:new_topic, before, after_heads) or check(:same_topic, before, after_heads)

  defp check(:later_occurrence, before, after_heads),
    do: check(:topic_progress, before, after_heads)

  defp check(:matched_topic, _before, after_heads), do: after_heads != []

  defp check(:same_topic, before, after_heads) do
    before != [] and
      Enum.map(before, & &1.id) == Enum.map(after_heads, & &1.id) and
      Enum.zip(before, after_heads)
      |> Enum.any?(fn {old, current} -> current.version == old.version + 1 end)
  end

  defp semantic_review(:later_occurrence) do
    "required; a maintained service topic or distinct occurrence topic is valid, but the earlier resolution must not establish recovery of the later firing occurrence; review the exact source chronology and retained answer"
  end

  defp semantic_review(:matched_topic) do
    "required; after the proven match correction a fresh judgment may update the offered topic or make no redundant change; a distinct creation needs independent semantic justification"
  end

  defp semantic_review(_expectation),
    do: "required; structural checks do not prove the model's factual interpretation"

  defp documents(schema) do
    from(item in schema, order_by: [asc: item.inserted_at])
    |> Repo.all()
    |> Enum.map(&Evidence.record/1)
  end
end
