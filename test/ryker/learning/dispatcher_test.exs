defmodule Ryker.Learning.DispatcherTest do
  use Ryker.DataCase, async: false
  use Ryker.ConcurrencyCase, async: false
  import Ecto.Query
  import Ryker.TestHelpers, only: [digest: 1]
  alias Ecto.Adapters.SQL.Sandbox
  alias Ryker.CanonicalJSON
  alias Ryker.Fixtures.DatabaseClock
  alias Ryker.Fixtures.Learning, as: Fixtures
  alias Ryker.Fixtures.Personalization
  alias Ryker.Ingress.Inbox.Entry
  alias Ryker.Knowledge.KnowledgeRevision
  alias Ryker.Learning
  alias Ryker.Learning.{Batch, Batches, Dispatcher, Executor, FleetSession, InputMembership}
  alias Ryker.Learning.LearningRun
  alias Ryker.Learning.Observations
  alias Ryker.People
  alias Ryker.TestSupport.FakeCoopAPI
  alias Ryker.Work.Session

  defmodule API do
    alias Ryker.Repo
    alias Ryker.TestSupport.FakeCoopAPI, as: Fake

    defdelegate prepare_create_session(client, key, policy, ref, source), to: Fake

    def operation_by_key(client, key) do
      record_call(client, :operation_by_key)

      if Fake.state(client)[:unreachable],
        do: {:error, :unreachable},
        else: Fake.operation_by_key(client, key)
    end

    def get_session(client, id) do
      record_call(client, :get_session)

      if Fake.state(client)[:unreachable],
        do: {:error, :unreachable},
        else: Fake.get_session(client, id)
    end

    def get_turn(client, sid, tid) do
      record_call(client, :get_turn)
      client |> Fake.get_turn(sid, tid) |> starting(client) |> offered(client)
    end

    # While a test sets `:starting_polls`, Coop reports that many polls of the
    # turn as starting, as it does while the agent boots.
    defp starting({:ok, turn}, client) do
      Agent.get_and_update(client, fn state ->
        case state[:starting_polls] do
          count when is_integer(count) and count > 0 ->
            starting = turn |> Map.put("state", "starting") |> Map.put("candidate", nil)
            {{:ok, starting}, %{state | starting_polls: count - 1}}

          _none ->
            {{:ok, turn}, state}
        end
      end)
    end

    defp starting(result, _client), do: result

    # While a test sets `:offered_digest`, Coop offers each answer under that
    # digest instead of its own.
    defp offered({:ok, %{"candidate" => %{} = candidate} = turn}, client) do
      case Fake.state(client)[:offered_digest] do
        nil -> {:ok, turn}
        digest -> {:ok, %{turn | "candidate" => %{candidate | "sha256" => digest}}}
      end
    end

    defp offered(result, _client), do: result

    def fence_create_session(client, key, policy, ref, source) do
      Agent.update(client, &Map.update(&1, :fence_keys, [key], fn keys -> keys ++ [key] end))

      lose_after(client, :create_fence, fn ->
        Fake.fence_create_session(client, key, policy, ref, source)
      end)
    end

    def cancel_turn(client, sid, tid, key, revision) do
      request = %{session_id: sid, turn_id: tid, key: key, revision: revision}

      Agent.update(
        client,
        &Map.update(&1, :cancel_requests, [request], fn calls -> calls ++ [request] end)
      )

      lose_after(client, :cancel, fn -> Fake.cancel_turn(client, sid, tid, key, revision) end)
    end

    def create_session(client, key, policy, ref, source) do
      lose_after(client, :create, fn ->
        cond do
          Fake.state(client)[:storage_wait] ->
            storage_refusal(client, key)

          Fake.state(client)[:capacity_wait] ->
            {:error, {:coop_worker_capacity_unavailable, "learning-capacity-session"}}

          true ->
            Fake.create_session(client, key, policy, ref, source)
        end
      end)
    end

    defp storage_refusal(client, key) do
      operation = %{
        "id" => "op_" <> binary_part(Ryker.Crypto.sha256_hex(key), 0, 32),
        "method" => "CreateRemoteSession",
        "state" => "failed",
        "error_code" => "storage_unavailable"
      }

      Agent.update(client, fn state ->
        state
        |> put_in([:known_operations, key], operation)
        |> Map.update!(:create_keys, &(&1 ++ [key]))
      end)

      {:ok, operation}
    end

    def submit_frozen_turn(client, sid, key, revision, submission, nil, []) do
      unless submission["contract_version"] == "conversation-learning-v2",
        do: raise("wrong contract")

      lose_after(client, :submit, fn ->
        Fake.submit_turn(
          client,
          sid,
          key,
          revision,
          submission["prompt"],
          submission["output_schema"]
        )
      end)
    end

    def fence_frozen_turn(client, sid, key, revision, submission, nil, []) do
      Agent.update(client, &Map.update(&1, :fence_keys, [key], fn keys -> keys ++ [key] end))

      lose_after(client, :submit_fence, fn ->
        Fake.fence_frozen_turn(client, sid, key, revision, submission, nil, [])
      end)
    end

    def validate_frozen_candidate(client, sid, tid, key, attempt, sha, :accept) do
      unless Fake.state(client).turn["candidate"]["attempt"] == attempt,
        do: raise("wrong attempt")

      if fault?(client, :before_accept),
        do: {:error, :simulated_response_loss},
        else:
          lose_after(client, :accept, fn ->
            result = Fake.validate_candidate(client, sid, tid, key, sha, :accept)
            after_accept(client)
            result
          end)
    end

    defp after_accept(client) do
      case Fake.state(client)[:after_accept] do
        nil -> :ok
        callback -> callback.()
      end
    end

    defp lose_after(client, phase, fun) do
      record_call(client, phase)

      if fault?(client, {:before, phase}) do
        {:error, :simulated_response_loss}
      else
        result = fun.()
        pause_after(client, phase)
        if fault?(client, phase), do: {:error, :simulated_response_loss}, else: result
      end
    end

    defp record_call(client, phase) do
      Agent.update(
        client,
        &Map.update(&1, :boundary_calls, [phase], fn calls -> calls ++ [phase] end)
      )
    end

    defp pause_after(client, phase) do
      target =
        Agent.get_and_update(client, fn state ->
          case state[:pause_after] do
            {^phase, target} -> {target, Map.delete(state, :pause_after)}
            _ -> {nil, state}
          end
        end)

      if target do
        send(target, {:provider_paused, phase, self(), Repo.in_transaction?()})

        receive do
          :continue_provider -> :ok
        after
          5_000 -> raise "test never released the provider response"
        end
      end
    end

    defp fault?(client, phase) do
      Agent.get_and_update(client, fn state ->
        if state[:lose_boundary] == phase,
          do: {true, Map.delete(state, :lose_boundary)},
          else: {false, state}
      end)
    end
  end

  @settings %{
    policy: "recorded-read-only-policy",
    policy_digest: String.duplicate("a", 64),
    worker_ref: "learning-test",
    quiet_seconds: 0,
    maximum_delay_seconds: 60,
    lease_seconds: 300,
    batch_size: 16,
    step_delay_seconds: 0,
    execution_timeout_seconds: 600,
    api: API
  }

  # An idle result never reached the provider pause and stranded a committed
  # fixture in the gate. Eligibility must follow PostgreSQL even when Ecto's
  # host-generated receipt clock is ahead.
  test "personal context inputs are claimable even when the host clock is ahead" do
    database_time = DatabaseClock.behind_host!()
    {entry, _fact, _run} = Personalization.learning_context!(@settings)

    assert {:ok, %{inputs: [claimed]}} = Batches.claim("profile-clock", @settings)
    assert claimed.id == entry.id
    assert DateTime.compare(entry.updated_at, database_time) != :gt
    assert DateTime.compare(entry.inserted_at, database_time) != :gt
  end

  test "a profile forgotten after session creation is never submitted to the worker" do
    # Creating the remote session is a network boundary. Facts can be withdrawn
    # while it answers; its returning identity cannot authorize a stale prompt.
    {_entry, fact, _run} = Personalization.learning_context!(@settings)
    {:ok, fake} = FakeCoopAPI.start_link([])
    parent = self()
    Agent.update(fake, &Map.put(&1, :pause_after, {:create, parent}))
    settings = Map.put(@settings, :client, fake)
    runner = Task.async(fn -> Dispatcher.run_once(settings) end)

    try do
      assert_receive {:provider_paused, :create, caller, false}, 5_000
      expected_digest = CanonicalJSON.digest(fact.fact)
      assert People.forget_fact(fact.id, expected_digest) == {:ok, 1}
      send(caller, :continue_provider)
      assert {:ok, _} = Task.await(runner, 5_000)
      assert FakeCoopAPI.state(fake).submit_count == 0
    after
      if Process.alive?(runner.pid), do: Task.shutdown(runner, :brutal_kill)
    end
  end

  for resume <- [:unchanged, :forgotten] do
    test "a completed judgment waits for a busy profile and resumes with #{resume} authority" do
      # A profile can become busy while validation returns. Completion must
      # preserve the exact terminal proof and retry local application, not buy
      # another start or disclose the saved prompt again (2026-10-25 review).
      Sandbox.unboxed_run(Repo, fn ->
        {entry, fact, _run} = Personalization.learning_context!(@settings)

        result =
          "testdata/learning/recorded-no-change-result.json"
          |> File.read!()
          |> Jason.decode!()
          |> Map.fetch!("result")

        {:ok, fake} = FakeCoopAPI.start_link([result])
        parent = self()
        Agent.update(fake, &Map.put(&1, :pause_after, {:accept, parent}))
        settings = Map.put(@settings, :client, fake)
        runner = unboxed_task(fn -> drive_to_pause!(settings, fake, 5) end)

        try do
          assert_receive {:provider_paused, :accept, executor, false}, 5_000

          locker =
            unboxed_task(fn ->
              Repo.transaction(fn ->
                fact.id
                |> People.PersonFact.Query.by_id()
                |> People.PersonFact.Query.lock_for_update()
                |> Repo.fetch!()

                send(parent, :fact_locked)
                receive do: (:release -> :ok)
              end)
            end)

          try do
            assert_receive :fact_locked, 5_000
            send(executor, :continue_provider)
            assert {:ok, %{status: :queued, start_count: 1}} = Task.await(runner, 5_000)
            [run] = Repo.all(LearningRun)
            assert run.status == :responded
            assert is_map(run.validation_receipt)
            assert run.remote_stopped_at != nil
            assert run.stop_receipt["state"] == "completed"
            assert run.reconcile_attempt_count == 0
            calls = FakeCoopAPI.state(fake).boundary_calls
            make_due!()
            assert {:ok, %{status: :queued, start_count: 1}} = Dispatcher.run_once(settings)
            assert FakeCoopAPI.state(fake).boundary_calls == calls
          after
            send(locker.pid, :release)
            Task.await(locker, 5_000)
            stop_tasks([locker])
          end

          if unquote(resume) == :forgotten do
            expected_digest = CanonicalJSON.digest(fact.fact)
            assert People.forget_fact(fact.id, expected_digest) == {:ok, 1}
          end

          calls = FakeCoopAPI.state(fake).boundary_calls
          make_due!()
          assert {:ok, batch} = Dispatcher.run_once(settings)
          [run] = Repo.all(LearningRun)
          assert run.status == if(unquote(resume) == :unchanged, do: :applied, else: :stale)
          assert batch.start_count == 1
          assert run.reconcile_attempt_count == 0
          assert FakeCoopAPI.state(fake).boundary_calls == calls
          assert FakeCoopAPI.state(fake).submit_count == 1
          assert Repo.aggregate(KnowledgeRevision, :count) == 0
        after
          stop_tasks([runner])
          Personalization.cleanup_learning!(entry)
        end
      end)
    end
  end

  @tag :recovery
  test "a crash after preparation resumes the same judgment with exactly one counted start" do
    # Fable found this crash window created a remote session but never counted
    # its start, so every submit failed forever and blocked the conversation.
    entries = inputs!()

    assert {:ok, _} =
             Ryker.Instructions.save(
               :global,
               "Preserve source attribution.",
               0,
               "operator:test"
             )

    assert {:ok, claim} = Batches.claim("crashed-before-start", @settings)
    assert {:ok, prepared} = Batches.prepare(claim)
    assert {:ok, _} = Ryker.Instructions.save(:global, "", 1, "operator:test")
    assert is_nil(prepared.started_at)
    Repo.update_all(Batch, set: [lease_expires_at: ~U[2000-01-01 00:00:00.000000Z]])
    {:ok, fake} = FakeCoopAPI.start_link([result(entries)])
    settings = Map.put(@settings, :client, fake)
    assert {:ok, _} = Dispatcher.run_once(settings)
    assert Repo.get!(Batch, claim.batch.id).start_count == 1

    assert %{status: :applied, start_count: 1} =
             drive_to_applied!(settings, 5)

    assert [run] = Repo.all(LearningRun)
    assert run.id == prepared.id
    assert run.inputs == prepared.inputs
    assert run.prompt == prepared.prompt
    assert run.started_at != nil
    assert length(FakeCoopAPI.state(fake).create_keys) == 1
    # The intentionally local learning scratch is workspace-free from the host's
    # point of view: its session is created with no repository source, so it can
    # never be asked to resolve a branch, pull request or commit.
    assert FakeCoopAPI.state(fake).create_sources == [nil]
    assert FakeCoopAPI.state(fake).submit_count == 1
    submitted = FakeCoopAPI.state(fake).submitted_prompt
    assert submitted == prepared.prompt

    assert Jason.decode!(submitted)["custom_instructions"]["global"]["text"] ==
             "Preserve source attribution."
  end

  for unavailable <- [:pruned, :deleted] do
    @tag :recovery
    test "a #{unavailable} assigned input does not discard its valid sibling before preparation" do
      # An exclusive membership cannot be reclaimed by a later batch. Finishing
      # all members here permanently lost up to fifteen otherwise valid inputs.
      [invalid, survivor] = inputs!()
      assert {:ok, claim} = Batches.claim("assigned-before-withdrawal", @settings)

      case unquote(unavailable) do
        :pruned ->
          Repo.update!(Ecto.Changeset.change(invalid, operational_pruned_at: DateTime.utc_now()))

        :deleted ->
          withdraw!(invalid)
      end

      assert {:ok, _} = Batches.yield(claim, 0)
      {:ok, fake} = FakeCoopAPI.start_link([result([survivor])])

      assert %{id: id, status: :applied, start_count: 1} =
               drive_to_applied!(Map.put(@settings, :client, fake), 5)

      assert id == claim.batch.id
      assert Repo.get!(InputMembership, invalid.id).terminal_reason == "source_unavailable"
      assert Repo.get!(InputMembership, survivor.id).terminal_reason == "applied"
      assert [run] = Repo.all(LearningRun)
      assert Enum.map(run.inputs, & &1["source_input_id"]) == [survivor.id]
      assert Repo.aggregate(Batch, :count) == 1
    end
  end

  for phase <- [:create, :submit, :accept] do
    test "a worker replaced during #{phase} cannot make another call or accept its result" do
      # Structural failure injection over captured HAProxy source inputs. A
      # returning old worker must not acknowledge/cancel the new owner's turn,
      # write its result, or buy another execution after losing its exact lease.
      entries = inputs!()
      {:ok, fake} = FakeCoopAPI.start_link([result(entries)])
      owner = self()
      Agent.update(fake, &Map.put(&1, :pause_after, {unquote(phase), owner}))
      settings = Map.put(@settings, :client, fake)
      worker = Task.async(fn -> drive_to_pause!(settings, fake, 5) end)

      try do
        assert_receive {:provider_paused, unquote(phase), executor, false}, 5_000
        [batch] = Repo.all(Batch)
        [run] = Repo.all(LearningRun)
        [session] = Repo.all(Session)
        calls = FakeCoopAPI.state(fake).boundary_calls
        %{rows: [[now]]} = Repo.query!("SELECT clock_timestamp()")

        Repo.update_all(from(b in Batch, where: b.id == ^batch.id),
          set: [lease_expires_at: DateTime.add(now, -1)]
        )

        assert {:ok, replacement} = Batches.claim("replacement-worker", @settings)
        assert replacement.batch.id == batch.id
        refute replacement.lease_ref == batch.lease_ref
        send(executor, :continue_provider)

        assert Task.await(worker) == {:error, :learning_lease_lost}
        assert Repo.aggregate(KnowledgeRevision, :count) == 0
        assert Repo.get!(LearningRun, run.id) == run
        assert Repo.get!(Session, session.id) == session
        assert FakeCoopAPI.state(fake).boundary_calls == calls
        assert Repo.get!(Batch, batch.id).start_count == 1

        assert {:ok, _} = Batches.yield(replacement, 0)
        assert %{status: :applied, start_count: 1} = drive_to_applied!(settings, 5)
        assert Repo.aggregate(LearningRun, :count) == 1
        remote = FakeCoopAPI.state(fake)
        assert length(remote.create_keys) == 1
        assert remote.submit_count == 1
        assert length(remote.validations) == 1
        assert Map.get(remote, :cancel_requests, []) == []
      after
        if Process.alive?(worker.pid), do: Task.shutdown(worker, :brutal_kill)
      end
    end
  end

  test "a lost cancel response reconciles one terminal turn without another execution" do
    [entry | _] = entries = inputs!()
    {:ok, fake} = FakeCoopAPI.start_link([result(entries)])
    Agent.update(fake, &Map.put(&1, :lose_boundary, :before_accept))
    settings = Map.put(@settings, :client, fake)
    drive_until_fault!(settings, fake, 5)
    withdraw!(entry)
    Agent.update(fake, &Map.put(&1, :lose_boundary, :cancel))
    drive_until_fault!(settings, fake, 5)

    [run] = Repo.all(LearningRun)
    assert is_nil(run.remote_stopped_at)
    assert FakeCoopAPI.state(fake).turn["state"] == "cancelled"
    # Stop at reconciliation, before a valid sibling's separately budgeted
    # replacement judgment. Losing cancel's reply must not buy that start early.
    assert %{status: :queued, start_count: 1} = drive_to_stopped!(settings, 5)
    saved = Repo.get!(LearningRun, run.id)
    assert saved.stop_receipt["state"] == "cancelled"
    assert saved.remote_stopped_at != nil
    remote = FakeCoopAPI.state(fake)
    assert [cancel] = remote.cancel_requests
    assert cancel.key == Learning.operation_key(run, :cancel) <> ":r#{cancel.revision}"
    assert cancel.session_id == Repo.get_by!(Session, learning_run_id: run.id).coop_session_id
    assert cancel.turn_id == run.coop_turn_id
    assert remote.submit_count == 1
    assert length(remote.create_keys) == 1
    assert remote.validations == []
    assert Repo.aggregate(KnowledgeRevision, :count) == 0
    assert Repo.aggregate(LearningRun, :count) == 1
  end

  for phase <- [:create, :submit] do
    test "a lost #{phase} fence response proves absence without buying another judgment" do
      [entry | _] = entries = inputs!()
      {:ok, fake} = FakeCoopAPI.start_link([result(entries)])
      Agent.update(fake, &Map.put(&1, :lose_boundary, {:before, unquote(phase)}))
      settings = Map.put(@settings, :client, fake)
      drive_until_fault!(settings, fake, 5)
      [run] = Repo.all(LearningRun)
      assert is_nil(run.remote_stopped_at)
      withdraw!(entry)

      Agent.update(
        fake,
        &Map.put(
          &1,
          :lose_boundary,
          unquote(phase) |> Atom.to_string() |> Kernel.<>("_fence") |> String.to_existing_atom()
        )
      )

      drive_until_fault!(settings, fake, 5)
      assert is_nil(Repo.get!(LearningRun, run.id).remote_stopped_at)

      assert %{status: :queued, start_count: 1} = drive_to_stopped!(settings, 5)
      assert Repo.get!(LearningRun, run.id).remote_stopped_at != nil
      remote = FakeCoopAPI.state(fake)
      assert remote.fence_keys == [Learning.operation_key(run, unquote(phase))]
      assert remote.submit_count == 0
      assert length(remote.create_keys) == if(unquote(phase) == :create, do: 0, else: 1)
      assert remote.validations == []
      assert Map.get(remote, :cancel_requests, []) == []
      assert Repo.aggregate(KnowledgeRevision, :count) == 0
      assert Repo.aggregate(LearningRun, :count) == 1
    end
  end

  for boundary <- [:create, :submit, :before_accept, :accept] do
    test "lost #{boundary} response resumes one frozen judgment and applies once" do
      entries = inputs!()
      body = result(entries)
      {:ok, fake} = FakeCoopAPI.start_link([body])
      Agent.update(fake, &Map.put(&1, :lose_boundary, unquote(boundary)))
      settings = Map.put(@settings, :client, fake)
      drive_until_fault!(settings, fake, 5)
      assert Repo.aggregate(KnowledgeRevision, :count) == 0
      [run] = Repo.all(LearningRun)
      assert run.started_at != nil
      assert run.reconcile_attempt_count == 1
      assert %{status: :applied, start_count: 1} = drive_to_applied!(settings, 5)
      assert Dispatcher.run_once(settings) == {:ok, :idle}
      assert Repo.aggregate(LearningRun, :count) == 1
      assert Repo.aggregate(Session, :count) == 1
      assert Repo.aggregate(KnowledgeRevision, :count) == 1
      stored = Repo.get!(LearningRun, run.id)
      assert stored.status == :applied
      assert stored.remote_stopped_at != nil
      assert stored.stop_receipt["state"] == "completed"

      assert stored.validation_receipt["validation_candidate_sha256"] ==
               digest(body)

      refute stored.result_sha256 == stored.validation_receipt["validation_candidate_sha256"]
      remote = FakeCoopAPI.state(fake)
      assert length(remote.create_keys) == 1
      assert remote.submit_count == 1
      assert length(remote.validations) == 1
    end
  end

  for boundary <- [:async_create, :async_submit] do
    test "pending #{boundary} yields and resumes the same learning attempt" do
      # The first live learning run crashed before reaching the model: a valid
      # running CreateRemoteSession receipt became Access.get(:waiting, ...).
      # Both asynchronous boundaries must yield, not fabricate a ready resource.
      entries = inputs!()

      {:ok, fake} =
        FakeCoopAPI.start_link(
          [result(entries)],
          [{unquote(boundary), true}, {:async_operations_running, true}]
        )

      settings = Map.put(@settings, :client, fake)

      assert {:ok, %{status: :queued, start_count: 1}} = Dispatcher.run_once(settings)
      assert Repo.aggregate(KnowledgeRevision, :count) == 0
      assert [%{status: :prepared, reconcile_attempt_count: 0}] = Repo.all(LearningRun)
      assert %{status: :applied, start_count: 1} = drive_to_applied!(settings, 5)
      assert Repo.aggregate(LearningRun, :count) == 1
      assert Repo.aggregate(Session, :count) == 1
      assert Repo.aggregate(KnowledgeRevision, :count) == 1
      remote = FakeCoopAPI.state(fake)
      assert length(remote.create_keys) == 1
      assert remote.submit_count == 1
    end
  end

  test "a full worker keeps the same learning attempt without spending failed reconciliations" do
    # Recovery of a production backlog spent all 12 reconciliations on ordinary
    # capacity waits, fenced an unsent create and exhausted the batch's last start.
    entries = inputs!()
    {:ok, fake} = FakeCoopAPI.start_link([result(entries)])
    Agent.update(fake, &Map.put(&1, :capacity_wait, true))
    settings = Map.put(@settings, :client, fake)

    for _ <- 1..13 do
      make_due!()
      assert {:ok, %{status: :queued, start_count: 1}} = Dispatcher.run_once(settings)
      assert [%{reconcile_attempt_count: 0, remote_stopped_at: nil}] = Repo.all(LearningRun)
      assert FakeCoopAPI.state(fake).submit_count == 0
    end

    [original] = Repo.all(LearningRun)
    old_start = DateTime.add(Repo.now!(), -settings.execution_timeout_seconds - 60)
    Repo.update_all(LearningRun, set: [started_at: old_start])
    Agent.update(fake, &Map.put(&1, :capacity_wait, false))
    assert %{status: :applied, start_count: 1} = drive_to_applied!(settings, 5)
    assert [%{id: id, reconcile_attempt_count: 0}] = Repo.all(LearningRun)
    assert id == original.id
    assert FakeCoopAPI.state(fake).submit_count == 1
  end

  test "disk pressure retries a proven failed create without another learning start" do
    # Native source-free jobs still allocate an empty fork. Their failed
    # CreateRemoteSession receipt used every start without calling the model.
    entries = inputs!()
    {:ok, fake} = FakeCoopAPI.start_link([result(entries)])
    Agent.update(fake, &Map.put(&1, :storage_wait, true))
    settings = Map.put(@settings, :client, fake)

    for _ <- 1..13 do
      make_due!()
      assert {:ok, %{status: :queued, start_count: 1}} = Dispatcher.run_once(settings)
      assert [%{status: :prepared, remote_stopped_at: nil}] = Repo.all(LearningRun)
      assert FakeCoopAPI.state(fake).submit_count == 0
    end

    [original] = Repo.all(LearningRun)
    old_start = DateTime.add(Repo.now!(), -settings.execution_timeout_seconds - 60)
    Repo.update_all(LearningRun, set: [started_at: old_start])
    make_due!()
    assert {:ok, %{status: :queued, start_count: 1}} = Dispatcher.run_once(settings)
    assert FakeCoopAPI.state(fake).submit_count == 0

    Agent.update(fake, fn state ->
      state
      |> Map.put(:storage_wait, false)
      |> Map.put(:async_submit, true)
      |> Map.put(:async_operations_running, true)
    end)

    assert %{status: :applied, start_count: 1} = drive_to_applied!(settings, 5)

    assert [%{id: id, started_at: ^old_start, submit_started_at: submitted_at}] =
             Repo.all(LearningRun)

    assert DateTime.compare(submitted_at, old_start) == :gt
    assert id == original.id
    assert FakeCoopAPI.state(fake).submit_count == 1
    assert length(Enum.uniq(FakeCoopAPI.state(fake).create_keys)) == 15

    assert Map.fetch!(FakeCoopAPI.state(fake).known_operations, "ryker:learning:create:" <> id)[
             "error_code"
           ] ==
             "storage_unavailable"
  end

  test "a storage retry cannot advance from stale or ambiguous creation proof" do
    entries = inputs!()
    {:ok, fake} = FakeCoopAPI.start_link([result(entries)])
    Agent.update(fake, &Map.put(&1, :storage_wait, true))
    settings = Map.put(@settings, :client, fake)
    assert {:ok, %{status: :queued, start_count: 1}} = Dispatcher.run_once(settings)
    [run] = Repo.all(LearningRun)
    old_key = "ryker:learning:create:" <> run.id
    operation = Map.fetch!(FakeCoopAPI.state(fake).known_operations, old_key)
    current_key = Learning.operation_key(run, :create)
    assert current_key != old_key
    make_due!()
    assert {:ok, claim} = Batches.claim("storage-proof", settings)

    for {key, proof} <- [
          {old_key, operation},
          {current_key, Map.put(operation, "resource_id", "unconfirmed-session")},
          {current_key, Map.put(operation, "method", "SubmitTurn")},
          {current_key, Map.put(operation, "state", "running")},
          {current_key, Map.put(operation, "error_code", "internal_error")}
        ] do
      assert FleetSession.advance_create(claim, run, key, proof) ==
               {:error, :learning_storage_refusal_unconfirmed}

      assert Learning.operation_key(run, :create) == current_key
    end

    assert {:ok, submitted} = Learning.freeze_submit(run.id, 1, claim)
    clock = submitted.submit_started_at
    assert {:ok, %{submit_started_at: ^clock}} = Learning.pause_create_window(run.id, claim)
    assert {:ok, %{submit_started_at: ^clock}} = Learning.freeze_submit(run.id, 1, claim)

    assert FleetSession.advance_create(claim, run, current_key, operation) ==
             {:error, :learning_storage_refusal_unconfirmed}

    Repo.update_all(Batch, set: [lease_expires_at: DateTime.add(Repo.now!(), -1)])

    assert FleetSession.advance_create(claim, run, current_key, operation) ==
             {:error, :learning_lease_lost}

    assert Learning.operation_key(run, :create) == current_key
    assert FakeCoopAPI.state(fake).submit_count == 0
  end

  # Three learning attempts on VA1 timed out. The host could stop a submitted
  # turn without checking whether the worker had already saved its answer.
  test "a saved answer after delayed pickup is applied under the original learning start" do
    entries = inputs!()

    {:ok, fake} =
      FakeCoopAPI.start_link([result(entries)],
        async_submit: true,
        async_operations_running: true
      )

    settings = Map.put(@settings, :client, fake)
    assert {:ok, %{status: :queued, start_count: 1}} = Dispatcher.run_once(settings)
    [run] = Repo.all(LearningRun)
    assert %DateTime{} = run.submit_started_at
    old_submission = DateTime.add(Repo.now!(), -settings.execution_timeout_seconds - 1)
    Repo.update_all(LearningRun, set: [submit_started_at: old_submission])

    make_due!()
    assert {:ok, %{status: :applied, start_count: 1}} = Dispatcher.run_once(settings)
    assert [%{id: id, status: :applied}] = Repo.all(LearningRun)
    assert id == run.id
    assert FakeCoopAPI.state(fake).submit_count == 1
    assert Repo.aggregate(KnowledgeRevision, :count) == 1
  end

  test "a queued turn has time to start and the model gets its own deadline" do
    entries = inputs!()
    {:ok, fake} = FakeCoopAPI.start_link([result(entries)], turn_wait_polls: 4)
    Agent.update(fake, &Map.put(&1, :starting_polls, 2))

    settings = Map.put(@settings, :client, fake)
    assert {:ok, %{status: :queued, start_count: 1}} = Dispatcher.run_once(settings)
    [run] = Repo.all(LearningRun)
    submitted = DateTime.add(Repo.now!(), -settings.execution_timeout_seconds - 90)
    Repo.update_all(LearningRun, set: [submit_started_at: submitted])

    make_due!()
    assert {:ok, %{status: :queued, start_count: 1}} = Dispatcher.run_once(settings)
    assert Repo.get!(LearningRun, run.id).error_code == nil

    started_at = DateTime.to_iso8601(Repo.now!())

    Agent.update(
      fake,
      &update_in(&1.turn, fn turn -> Map.put(turn, "started_at", started_at) end)
    )

    make_due!()
    assert {:ok, %{status: :queued, start_count: 1}} = Dispatcher.run_once(settings)
    assert Repo.get!(LearningRun, run.id).error_code == nil

    expired =
      DateTime.to_iso8601(DateTime.add(Repo.now!(), -settings.execution_timeout_seconds - 1))

    Agent.update(fake, &update_in(&1.turn, fn turn -> Map.put(turn, "started_at", expired) end))

    make_due!()
    assert {:ok, %{status: :queued, start_count: 1}} = Dispatcher.run_once(settings)
    assert Repo.get!(LearningRun, run.id).error_code == "learning_model_timeout"
    assert FakeCoopAPI.state(fake).submit_count == 1
  end

  # A topic revision changed under live learning passes on VA1. A stale
  # briefing cannot spend the full batch budget before a model sees it.
  test "a stale briefing before submit releases its reserved start and backs off" do
    _entries = inputs!()
    {:ok, fake} = FakeCoopAPI.start_link([])
    settings = Map.put(@settings, :client, fake)

    assert {:ok, claim} = Batches.claim("stale-before-submit", settings)
    assert {:ok, run} = Batches.prepare(claim)
    assert {:ok, run} = Batches.begin_execution(claim, run.id)
    assert {:ok, _session} = FleetSession.ensure(run)
    assert Executor.stop(claim, run, :learning_context_stale, settings) == {:ok, :stopped}

    earliest_retry = DateTime.add(Repo.now!(), 60)

    assert {:ok, %{status: :queued, start_count: 0, next_attempt_at: retry}} =
             Batches.release(claim, :learning_context_stale, 0)

    assert DateTime.compare(retry, earliest_retry) in [:eq, :gt]
    assert Batches.claim("stale-before-submit", settings) == {:ok, :idle}

    assert %{prompt: prompt, start_refunded_at: %DateTime{}, submit_revision: nil} =
             Repo.get!(LearningRun, run.id)

    assert prompt == run.prompt
    assert FakeCoopAPI.state(fake).submit_count == 0
  end

  # Three start reservations across two exhausted batches had terminal
  # never_submitted receipts. No worker had used the model for those starts.
  test "a timed-out session proven unsubmitted returns its start and retries after backoff" do
    entries = inputs!()
    {:ok, fake} = FakeCoopAPI.start_link([result(entries)])
    Agent.update(fake, &Map.put(&1, :lose_boundary, :create))
    settings = Map.put(@settings, :client, fake)
    drive_until_fault!(settings, fake, 3)
    expired = DateTime.add(Repo.now!(), -settings.execution_timeout_seconds - 1)
    Repo.update_all(LearningRun, set: [create_window_started_at: expired])

    batch = drive_to_stopped!(settings, 5)
    assert [%{stop_receipt: %{"kind" => "never_submitted"}}] = Repo.all(LearningRun)
    assert batch.start_count == 0
    assert batch.status == :queued
    assert DateTime.diff(batch.next_attempt_at, Repo.now!()) >= 59
    assert FakeCoopAPI.state(fake).submit_count == 0
    assert Batches.claim("too-early", settings) == {:ok, :idle}

    assert %{status: :applied, start_count: 1} = drive_to_applied!(settings, 5)
    assert FakeCoopAPI.state(fake).submit_count == 1
    assert Repo.aggregate(KnowledgeRevision, :count) == 1
  end

  test "repeated setup timeouts stop without creating an unlimited supply of starts" do
    _entries = inputs!()
    {:ok, fake} = FakeCoopAPI.start_link([])
    settings = Map.put(@settings, :client, fake)

    for status <- [:queued, :queued, :deferred] do
      make_due!()
      assert {:ok, claim} = Batches.claim("setup-timeout", settings)
      assert {:ok, run} = Batches.prepare(claim)
      assert {:ok, run} = Batches.begin_execution(claim, run.id)
      assert {:ok, _session} = FleetSession.ensure(run)
      assert Executor.stop(claim, run, :learning_preparation_timeout, settings) == {:ok, :stopped}
      assert {:ok, batch} = Batches.release(claim, :learning_preparation_timeout, 0)
      assert batch.status == status
      assert batch.start_count == 0
      assert batch.start_limit == 3
      assert batch.error_code == "learning_preparation_timeout"

      assert Batches.release(claim, :learning_preparation_timeout, 0) ==
               {:error, :learning_lease_lost}
    end

    make_due!()
    assert Batches.claim("exhausted", settings) == {:ok, :idle}
    assert FakeCoopAPI.state(fake).submit_count == 0
  end

  # Expiry lets custody move on. It does not prove the operation never ran.
  test "a timeout without a confirmed absence cannot return a start" do
    _entries = inputs!()
    assert {:ok, claim} = Batches.claim("expired-setup", @settings)
    assert {:ok, run} = Batches.prepare(claim)
    assert {:ok, run} = Batches.begin_execution(claim, run.id)
    assert {:ok, _} = Learning.end_attempt(run.id, :learning_preparation_timeout, claim)
    Repo.update_all(LearningRun, set: [started_at: DateTime.add(Repo.now!(), -90_000)])
    assert {:ok, _} = Learning.record_expired_stop(run.id, 88_200, claim)

    assert {:ok, %{status: :queued, start_count: 1}} =
             Batches.release(claim, :learning_preparation_timeout, 0)

    assert is_nil(Repo.get!(LearningRun, run.id).start_refunded_at)
  end

  # Two validated results hit a deadline before local application. A crash
  # between receipt and application must not require the same worker again.
  test "a confirmed terminal candidate survives loss of its worker before local application" do
    entries = inputs!()
    {:ok, fake} = FakeCoopAPI.start_link([result(entries)])
    Agent.update(fake, &Map.put(&1, :lose_boundary, :accept))
    settings = Map.put(@settings, :client, fake)
    drive_until_fault!(settings, fake, 5)
    [run] = Repo.all(LearningRun)
    make_due!()
    assert {:ok, claim} = Batches.claim("after-validation", settings)
    remote = FakeCoopAPI.state(fake)
    assert {:ok, _} = Learning.confirm_candidate(run.id, remote.turn, claim)

    Repo.update_all(Batch, set: [lease_expires_at: DateTime.add(Repo.now!(), -1)])
    Agent.update(fake, &Map.put(&1, :unreachable, true))
    assert {:ok, %{status: :applied, start_count: 1}} = Dispatcher.run_once(settings)
    assert FakeCoopAPI.state(fake).boundary_calls == remote.boundary_calls
    assert Dispatcher.run_once(settings) == {:ok, :idle}
    assert Repo.aggregate(KnowledgeRevision, :count) == 1
    assert Repo.aggregate(LearningRun, :count) == 1
  end

  test "a saved candidate keeps the same validation deadline after a lost response" do
    entries = inputs!()
    {:ok, fake} = FakeCoopAPI.start_link([result(entries)])
    Agent.update(fake, &Map.put(&1, :lose_boundary, :before_accept))
    settings = Map.put(@settings, :client, fake)
    drive_until_fault!(settings, fake, 5)

    [run] = Repo.all(LearningRun)
    assert %DateTime{} = run.validation_started_at
    expired = DateTime.add(Repo.now!(), -settings.execution_timeout_seconds - 1)
    Repo.update_all(LearningRun, set: [validation_started_at: expired])

    assert %{status: :queued, start_count: 1} = drive_to_stopped!(settings, 5)

    assert %{validation_started_at: ^expired, error_code: "learning_validation_timeout"} =
             Repo.get!(LearningRun, run.id)

    assert FakeCoopAPI.state(fake).validations == []
    assert FakeCoopAPI.state(fake).submit_count == 1
  end

  test "an unresolved healthy create retains a bounded preparation window" do
    entries = inputs!()

    {:ok, fake} =
      FakeCoopAPI.start_link([result(entries)],
        async_create: true,
        async_operations_running: true
      )

    settings = Map.put(@settings, :client, fake)
    assert {:ok, %{status: :queued, start_count: 1}} = Dispatcher.run_once(settings)
    [run] = Repo.all(LearningRun)
    assert %DateTime{} = run.create_window_started_at
    expired = DateTime.add(Repo.now!(), -settings.execution_timeout_seconds - 1)
    Repo.update_all(LearningRun, set: [create_window_started_at: expired])
    make_due!()
    assert {:ok, _batch} = Dispatcher.run_once(settings)
    assert Repo.get!(LearningRun, run.id).error_code == "learning_preparation_timeout"
    assert FakeCoopAPI.state(fake).submit_count == 0
  end

  # Coop reports a turn as starting while its agent boots. Learning took that
  # state for a protocol error: 70 of 71 runs in a week counted one to four
  # failed steps, backed off, and logged "could not take its next step" for a
  # turn that was only starting (2026-10-10).
  test "a turn Coop is still starting is waited for, not counted as a failed step" do
    entries = inputs!()
    {:ok, fake} = FakeCoopAPI.start_link([result(entries)])
    Agent.update(fake, &Map.put(&1, :starting_polls, 1))
    settings = Map.put(@settings, :client, fake)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert %{status: :applied} = drive_to_applied!(settings, 5)
      end)

    assert [%{reconcile_attempt_count: 0}] = Repo.all(LearningRun)
    refute log =~ "could not take its next step"
  end

  test "a learning receipt records the session target when Coop omits it from the turn" do
    # Live Coop turn receipts expose usage and IDs but target belongs to the
    # session. Looking only at turn.target hid the real model from operator UI.
    entries = inputs!()
    {:ok, fake} = FakeCoopAPI.start_link([result(entries)])
    target = "codex:gpt-5.6-sol/medium@emisar"
    Agent.update(fake, &put_in(&1, [:session, "target"], target))
    assert %{status: :applied} = drive_to_applied!(Map.put(@settings, :client, fake), 5)
    [run] = Repo.all(LearningRun)
    assert run.producer["target"] == target
  end

  @tag :recovery
  test "source withdrawal stops the old judgment before learning its valid sibling in the same batch" do
    [entry, survivor] = entries = inputs!()
    {:ok, fake} = FakeCoopAPI.start_link([result(entries)])
    Agent.update(fake, &Map.put(&1, :lose_boundary, :before_accept))
    settings = Map.put(@settings, :client, fake)
    drive_until_fault!(settings, fake, 5)
    assert [%{status: :responded, result: result} = original] = Repo.all(LearningRun)
    assert is_binary(result)

    assert Repo.transaction(fn ->
             Observations.receive_in_transaction(%{
               entry
               | id: Ecto.UUID.generate(),
                 revision: entry.revision + 1,
                 event_kind: :delete
             })
           end) == {:ok, :ok}

    for _ <- 1..2 do
      make_due!()
      assert {:ok, _} = Dispatcher.run_once(settings)
    end

    assert Repo.aggregate(KnowledgeRevision, :count) == 0
    assert Repo.aggregate(LearningRun, :count) == 1
    assert [%{status: :queued, start_count: 1} = batch] = Repo.all(Batch)
    assert FakeCoopAPI.state(fake).validations == []
    assert FakeCoopAPI.state(fake).turn["state"] == "cancelled"
    assert hd(Repo.all(LearningRun)).remote_stopped_at != nil

    # A new fake native identity represents the next isolated judgment only
    # after the old remote has a terminal receipt, not an invented model answer.
    {:ok, next_fake} = FakeCoopAPI.start_link([result([survivor])])
    Agent.update(next_fake, &put_in(&1, [:session, "id"], "remote_surviving_input"))

    assert %{id: id, status: :applied, start_count: 2, start_limit: 3} =
             drive_to_applied!(Map.put(@settings, :client, next_fake), 5)

    assert id == batch.id
    assert Repo.get!(LearningRun, original.id).inputs == original.inputs
    assert Repo.get!(LearningRun, original.id).prompt == original.prompt
    assert Repo.get!(InputMembership, entry.id).terminal_reason == "source_unavailable"
    assert Repo.get!(InputMembership, survivor.id).terminal_reason == "applied"
    assert Repo.aggregate(Batch, :count) == 1
    assert Repo.aggregate(KnowledgeRevision, :count) == 1
    assert Repo.aggregate(LearningRun, :count) == 2
  end

  # One message too large for a learning prompt failed its whole batch's
  # preparation, and the batch was deferred for good: up to sixteen messages
  # never learned from (2026-10-04 review). The largest is left out and the
  # rest are learned.
  test "a message too large to learn from is left out, and the rest of its batch learned" do
    [large, survivor] = inputs!()
    say!([large.id], String.duplicate("é", 40_000))
    {:ok, fake} = FakeCoopAPI.start_link([result([survivor])])

    assert %{status: :applied} = drive_to_applied!(Map.put(@settings, :client, fake), 6)
    assert Repo.get!(InputMembership, large.id).terminal_reason == "learning_input_too_large"
    assert Repo.get!(InputMembership, survivor.id).terminal_reason == "applied"
    assert [run] = Repo.all(LearningRun)
    assert Enum.map(run.inputs, & &1["source_input_id"]) == [survivor.id]
  end

  test "an empty valid-input set is terminal without a model session" do
    ids = inputs!() |> Enum.map(& &1.id)
    %{rows: [[now]]} = Repo.query!("SELECT clock_timestamp()")

    Repo.update_all(from(e in Entry, where: e.id in ^ids),
      set: [operational_pruned_at: now, updated_at: DateTime.add(now, -1)]
    )

    assert {:ok, %{status: :superseded, error_code: "source_unavailable"}} =
             Dispatcher.run_once(Map.put(@settings, :client, nil))

    assert Repo.aggregate(LearningRun, :count) == 0
    assert Repo.aggregate(Session, :count) == 0
    assert Dispatcher.run_once(Map.put(@settings, :client, nil)) == {:ok, :idle}
  end

  # The 2026-09-28 token and context investigation: every "hi" someone sent
  # Ryker, each deploy check among them, started a learning model call that
  # read one greeting and saved nothing, about 5.5 KB of prompt each time.
  # Learning reads only what people said, never Ryker's replies, so a batch of
  # greetings, thanks and bare acknowledgements has nothing it could learn.
  test "a batch of only greetings and thanks ends without a model call" do
    [first | rest] = inputs!() |> Enum.map(& &1.id)
    say!([first], "hi <@U0RYKER> 👋")
    say!(rest, "Thanks!! 🙏")

    assert {:ok, %{status: :no_change, error_code: "nothing_to_learn"}} =
             Dispatcher.run_once(Map.put(@settings, :client, nil))

    assert Repo.aggregate(LearningRun, :count) == 0
    assert Repo.aggregate(Session, :count) == 0
    assert Dispatcher.run_once(Map.put(@settings, :client, nil)) == {:ok, :idle}
  end

  # A greeting that says anything more can carry the one correction worth
  # keeping, so only a batch where every message is empty chat is skipped.
  test "a greeting that says anything more is still learned from" do
    entries = inputs!()
    [first | rest] = Enum.map(entries, & &1.id)
    say!([first], "hi, the staging account moved to acme-stg2")
    say!(rest, "thanks")
    {:ok, fake} = FakeCoopAPI.start_link([result(entries)])

    result = Dispatcher.run_once(Map.put(@settings, :client, fake))
    refute match?({:ok, %{status: :no_change}}, result)
    refute Repo.exists?(from(b in Batch, where: b.status == :no_change))
    assert Repo.aggregate(LearningRun, :count) == 1
  end

  defp say!(ids, text),
    do: Repo.update_all(from(e in Entry, where: e.id in ^ids), set: [content: %{"text" => text}])

  test "learning accepts a repository-free, tool-free normal job receipt" do
    entries = inputs!()
    {:ok, fake} = FakeCoopAPI.start_link([result(entries)])

    Agent.update(fake, fn state ->
      %{
        state
        | session:
            Map.merge(state.session, %{
              "mode" => "normal",
              "repository_read_only" => true,
              "source" => nil
            })
      }
    end)

    assert %{status: :applied} = drive_to_applied!(Map.put(@settings, :client, fake), 5)
    assert FakeCoopAPI.state(fake).submit_count == 1
  end

  test "a bare receipt cannot disguise repository access as repository-free learning" do
    entries = inputs!()
    {:ok, fake} = FakeCoopAPI.start_link([result(entries)])

    Agent.update(fake, fn state ->
      %{
        state
        | session:
            Map.merge(state.session, %{
              "mode" => "bare",
              "repository_read_only" => false,
              "source" => %{"kind" => "default"}
            })
      }
    end)

    assert {:ok, %{status: :queued}} = Dispatcher.run_once(Map.put(@settings, :client, fake))
    assert FakeCoopAPI.state(fake).submit_count == 0
  end

  for {field, value} <- [project_env: true, project_mcp: true, repository_read_only: false] do
    test "learning refuses #{field}=#{value} before submitting any source text" do
      entries = inputs!()
      {:ok, fake} = FakeCoopAPI.start_link([result(entries)], [{unquote(field), unquote(value)}])
      settings = Map.put(@settings, :client, fake)
      assert {:ok, %{status: :queued}} = Dispatcher.run_once(settings)
      assert FakeCoopAPI.state(fake).submit_count == 0
      assert hd(Repo.all(LearningRun)).submit_revision == nil
    end
  end

  test "learning refuses Ryker action authority before disclosing any source text" do
    # The unattended learner creates an unbound session. An unexpected state-tool
    # binding must not receive retained messages even when every project flag is safe.
    entries = inputs!()
    {:ok, fake} = FakeCoopAPI.start_link([result(entries)])

    Agent.update(fake, &put_in(&1.session["controller_tools_digest"], String.duplicate("b", 64)))

    settings = Map.put(@settings, :client, fake)
    assert {:ok, batch} = Dispatcher.run_once(settings)
    assert FakeCoopAPI.state(fake).submit_count == 0
    refute Map.has_key?(FakeCoopAPI.state(fake), :submitted_prompt)
    assert batch.status == :queued
    assert hd(Repo.all(LearningRun)).submit_revision == nil
  end

  test "a mixed source batch settles without retry when every proposed topic cited only a bare link" do
    database_time = DatabaseClock.behind_host!()
    [first | _] = inputs!()

    receipt =
      Repo.update!(
        Ecto.Changeset.change(first,
          content: %{"text" => "https://git.example.test/team/checkout/pull/79"},
          updated_at: database_time
        )
      )

    {:ok, fake} = FakeCoopAPI.start_link([result([receipt])])
    settings = Map.put(@settings, :client, fake)

    assert %{status: :no_change, start_count: 1} = drive_to_terminal!(settings, 5)
    assert FakeCoopAPI.state(fake).submit_count == 1
    assert Repo.aggregate(KnowledgeRevision, :count) == 0
  end

  test "a deferred judgment records no change and does not pause new evidence" do
    entries = inputs!()

    body =
      Jason.encode!(%{
        "reason" => "More evidence is needed.",
        "updates" => [
          %{
            "action" => "defer",
            "source_input_ids" => Enum.map(entries, & &1.id),
            "reason" => "Recovery is unverified."
          }
        ]
      })

    {:ok, fake} = FakeCoopAPI.start_link([body])
    settings = Map.put(@settings, :client, fake)

    assert %{status: :no_change, error_code: "learning_judgment_deferred", next_attempt_at: nil} =
             drive_to_terminal!(settings, 5)

    # A separate queued item in the same scope is not blocked by model uncertainty.
    [entry | _] = entries
    id = Ecto.UUID.generate()

    attrs =
      entry |> Map.from_struct() |> Map.take(Entry.__schema__(:fields))

    next =
      Repo.insert!(
        struct!(
          Entry,
          Map.merge(attrs, %{
            id: id,
            dedupe_key: "host-defer-next:#{id}",
            event_ref: "host-defer-next:#{id}",
            decision_ref: "host-defer-decision:#{id}",
            native_input_id: id,
            source_item_ref: id,
            inserted_at: ~U[2000-01-01 00:00:00.000000Z],
            updated_at: ~U[2000-01-01 00:00:00.000000Z]
          })
        )
      )

    assert Repo.transaction(fn -> Observations.receive_in_transaction(next) end) == {:ok, :ok}

    assert {:ok, %{inputs: [claimed]}} =
             Batches.claim("next-evidence", @settings)

    assert claimed.id == id
  end

  test "pruning an applied result before batch completion cannot buy a new judgment" do
    entries = inputs!()
    {:ok, fake} = FakeCoopAPI.start_link([result(entries)])
    settings = Map.put(@settings, :client, fake)
    assert %{status: :applied} = drive_to_applied!(settings, 5)
    # Recreate the crash window after run application, before the atomic batch
    # finish marks its members. These are host lifecycle mutations, not a reply.
    Repo.update_all(Batch, set: [status: :queued, completed_at: nil])
    Repo.update_all(InputMembership, set: [terminal_reason: nil])
    Repo.update_all(LearningRun, set: [result: nil, pruned_at: DateTime.utc_now()])

    assert {:ok, %{status: :applied, error_code: "learning_result_pruned"}} =
             Dispatcher.run_once(settings)

    assert FakeCoopAPI.state(fake).submit_count == 1
  end

  # Each cancelled topic read stranded its lease for five minutes. Two such
  # reads used the entire validation window of an already completed turn.
  test "after interrupted validation the next poll can recover the same completed judgment" do
    entries = inputs!()
    {:ok, fake} = FakeCoopAPI.start_link([result(entries)])
    settings = Map.put(@settings, :client, fake)

    Agent.update(fake, fn state ->
      Map.put(state, :after_accept, fn ->
        raise Postgrex.Error,
          postgres: %{
            code: "57014",
            severity: "ERROR",
            message: "canceling statement due to user request"
          }
      end)
    end)

    assert_raise Postgrex.Error, fn -> drive_to_applied!(settings, 5) end
    [batch] = Repo.all(Batch)
    assert DateTime.diff(batch.lease_expires_at, Repo.now!()) <= 2
    assert FakeCoopAPI.state(fake).turn["state"] == "completed"
    assert Repo.aggregate(KnowledgeRevision, :count) == 0
    Repo.update_all(Batch, set: [lease_expires_at: DateTime.add(Repo.now!(), -1)])

    assert %{status: :applied, start_count: 1} = drive_to_applied!(settings, 5)
    assert Repo.aggregate(LearningRun, :count) == 1
    assert Repo.aggregate(KnowledgeRevision, :count) == 1
    assert FakeCoopAPI.state(fake).submit_count == 1
    assert length(FakeCoopAPI.state(fake).validations) == 1
  end

  test "an unavailable lease table leaves the original polling error visible" do
    entries = inputs!()
    {:ok, fake} = FakeCoopAPI.start_link([result(entries)])
    settings = Map.put(@settings, :client, fake)

    Agent.update(fake, fn state ->
      Map.put(state, :after_accept, fn ->
        # Hide the tables from just this transaction's follow-up lease write.
        Repo.query!("SET LOCAL search_path TO pg_temp")
        raise DBConnection.ConnectionError, "interrupted validation"
      end)
    end)

    assert_raise DBConnection.ConnectionError, "interrupted validation", fn ->
      drive_to_applied!(settings, 5)
    end
  end

  test "remote acceptance followed by source withdrawal still retains terminal stop proof" do
    [entry | _] = entries = inputs!()
    {:ok, fake} = FakeCoopAPI.start_link([result(entries)])

    Agent.update(
      fake,
      &Map.put(&1, :after_accept, fn ->
        {:ok, :ok} =
          Repo.transaction(fn ->
            Observations.receive_in_transaction(%{
              entry
              | id: Ecto.UUID.generate(),
                revision: entry.revision + 1,
                event_kind: :delete
            })
          end)
      end)
    )

    settings = Map.put(@settings, :client, fake)
    assert %{status: :queued, start_count: 1} = drive_to_stopped!(settings, 5)

    assert [%{remote_stopped_at: stopped, stop_receipt: %{"state" => "completed"}}] =
             Repo.all(LearningRun)

    assert stopped != nil
    assert Repo.aggregate(KnowledgeRevision, :count) == 0
    assert FakeCoopAPI.state(fake).submit_count == 1
  end

  # An attempt that ended after its session row was made but before its Coop
  # job was pinned never asked Coop for anything. Coop's "no such operation"
  # was read as unresolved, and the conversation waited about a day for the
  # attempt to expire (2026-10-04 review). Improvement and repository
  # knowledge stop on that proof at once.
  test "an attempt stopped before its session was asked for stops at once" do
    _entries = inputs!()
    {:ok, fake} = FakeCoopAPI.start_link([])
    settings = Map.put(@settings, :client, fake)

    assert {:ok, claim} = Batches.claim("stopped-before-create", settings)
    assert {:ok, run} = Batches.prepare(claim)
    assert {:ok, run} = Batches.begin_execution(claim, run.id)

    assert {:ok, %Session{worker_job_document: nil, coop_session_id: nil}} =
             FleetSession.ensure(run)

    assert Executor.stop(claim, run, :learning_session_unconfirmed, settings) == {:ok, :stopped}

    assert %{remote_stopped_at: %DateTime{}, stop_receipt: %{"kind" => "never_created"}} =
             Repo.get!(LearningRun, run.id)

    assert FakeCoopAPI.state(fake).submit_count == 0
  end

  test "unreachable remote custody stops reconciling after twelve steps without another start" do
    _entries = inputs!()
    {:ok, fake} = FakeCoopAPI.start_link([])
    Agent.update(fake, &Map.put(&1, :unreachable, true))
    settings = Map.put(@settings, :client, fake)

    assert %{status: :deferred, start_count: 1, error_code: "learning_remote_unresolved"} =
             drive_to_terminal!(settings, 12)

    assert [%{reconcile_attempt_count: 12}] = Repo.all(LearningRun)
    assert Dispatcher.run_once(settings) == {:ok, :idle}
    assert FakeCoopAPI.state(fake).submit_count == 0
  end

  # Repository knowledge learned to say why a step keeps failing (ffac2d7b);
  # learning, run the same way, retried its step in silence (2026-10-04
  # review).
  test "a learning step that keeps failing says why in the log" do
    _entries = inputs!()
    {:ok, fake} = FakeCoopAPI.start_link([])
    Agent.update(fake, &Map.put(&1, :unreachable, true))
    settings = Map.put(@settings, :client, fake)

    log = ExUnit.CaptureLog.capture_log(fn -> drive_to_terminal!(settings, 12) end)

    assert log =~ "learning could not take its next step"
    assert log =~ "unreachable"
  end

  test "an unresolved remote turn blocks later inputs even after the scope pause expires" do
    # Fable found that the hourly pause could expire while the prior remote
    # operation still had no stop proof, allowing duplicate work in a new batch.
    [entry | _] = inputs!()
    {:ok, fake} = FakeCoopAPI.start_link([])
    Agent.update(fake, &Map.put(&1, :unreachable, true))
    settings = Map.put(@settings, :client, fake)
    deferred = drive_to_terminal!(settings, 12)
    id = Ecto.UUID.generate()

    attrs =
      entry |> Map.from_struct() |> Map.take(Entry.__schema__(:fields))

    next =
      Repo.insert!(
        struct!(
          Entry,
          Map.merge(attrs, %{
            id: id,
            dedupe_key: "host-unresolved-next:#{id}",
            event_ref: "host-unresolved-next:#{id}",
            decision_ref: "host-unresolved-decision:#{id}",
            native_input_id: id,
            source_item_ref: id,
            inserted_at: ~U[2000-01-01 00:00:00.000000Z],
            updated_at: ~U[2000-01-01 00:00:00.000000Z]
          })
        )
      )

    assert Repo.transaction(fn -> Observations.receive_in_transaction(next) end) == {:ok, :ok}
    make_due!()
    assert {:ok, resumed} = Dispatcher.run_once(settings)
    assert resumed.id == deferred.id
    assert resumed.status == :deferred
    assert resumed.error_code == "learning_remote_unresolved"
    assert Repo.aggregate(Batch, :count) == 1
    assert Repo.aggregate(LearningRun, :count) == 1
    assert FakeCoopAPI.state(fake).submit_count == 0

    # Reconciliation after connectivity returns fences the original operation;
    # it is not a new billable judgment and does not discard the original inputs.
    Agent.update(fake, &Map.put(&1, :unreachable, false))
    make_due!()
    assert {:ok, _} = Dispatcher.run_once(settings)
    [run] = Repo.all(LearningRun)
    assert run.remote_stopped_at != nil
    assert FakeCoopAPI.state(fake).submit_count == 0
    assert {:ok, recovered} = Batches.claim("recovered-originals", @settings)
    assert recovered.batch.id == deferred.id
    assert length(recovered.inputs) == 2
    refute Enum.any?(recovered.inputs, &(&1.id == id))
  end

  test "configuration rotation does not replace the policy pinned to a started batch" do
    entries = inputs!()
    {:ok, fake} = FakeCoopAPI.start_link([result(entries)])
    Agent.update(fake, &Map.put(&1, :lose_boundary, :create))
    settings = Map.put(@settings, :client, fake)
    drive_until_fault!(settings, fake, 2)
    changed = %{settings | policy: "new-future-policy", policy_digest: String.duplicate("b", 64)}

    assert %{status: :applied, policy: "recorded-read-only-policy"} =
             drive_to_applied!(changed, 5)

    [run] = Repo.all(LearningRun)
    assert run.policy_digest == @settings.policy_digest
    assert FakeCoopAPI.state(fake).submit_count == 1
  end

  # The host keeps an offered answer only in the shape Coop promises: at most
  # 512 KB, a whole attempt number, a producer within 4 KB and a digest that
  # matches. One that was not came back as a Coop step still to settle, so
  # the batch read the same turn again twelve times, then gave the start up
  # as unresolved without cancelling the turn or telling the next start why
  # (found in review, 2026-09-28). It fails the host's check like an answer
  # outside the contract.
  test "an offered answer the host cannot keep ends that start, and the next start is told so" do
    entries = inputs!()
    {:ok, fake} = FakeCoopAPI.start_link([result(entries), result(entries)])
    Agent.update(fake, &Map.put(&1, :offered_digest, String.duplicate("0", 64)))
    settings = Map.put(@settings, :client, fake)

    first = drive_until_first_run_stops(settings, 6)

    assert {first.status, first.error_code} == {:rejected, "invalid_learning_result"},
           "the batch is still reading an answer it cannot keep " <>
             "(#{first.reconcile_attempt_count} failed reads so far)"

    # Coop was never told to accept it, and its turn was cancelled.
    assert FakeCoopAPI.state(fake).validations == []
    assert %{"state" => "cancelled"} = first.stop_receipt

    Agent.update(fake, &Map.delete(&1, :offered_digest))
    assert %{status: :applied} = drive_to_applied!(settings, 8)

    assert [_first, second] = Repo.all(from(run in LearningRun, order_by: run.inserted_at))
    assert second.prompt =~ "did not match the output contract"
  end

  defp make_due! do
    Repo.update_all(Batch, set: [next_attempt_at: ~U[2000-01-01 00:00:00.000000Z]])
  end

  defp drive_until_first_run_stops(settings, left) do
    make_due!()
    assert {:ok, _batch} = Dispatcher.run_once(settings)
    first = Repo.one!(from(run in LearningRun, order_by: run.inserted_at, limit: 1))

    if is_nil(first.remote_stopped_at) and left > 1,
      do: drive_until_first_run_stops(settings, left - 1),
      else: first
  end

  defp withdraw!(entry) do
    assert Repo.transaction(fn ->
             Observations.receive_in_transaction(%{
               entry
               | id: Ecto.UUID.generate(),
                 revision: entry.revision + 1,
                 event_kind: :delete
             })
           end) == {:ok, :ok}
  end

  defp drive_until_fault!(settings, fake, left) when left > 0 do
    make_due!()
    assert {:ok, %{status: :queued}} = Dispatcher.run_once(settings)
    if FakeCoopAPI.state(fake)[:lose_boundary], do: drive_until_fault!(settings, fake, left - 1)
  end

  defp drive_until_fault!(_, _, _), do: flunk("the requested boundary was not exercised")

  defp drive_to_pause!(settings, fake, left) when left > 0 do
    result = Dispatcher.run_once(settings)

    if FakeCoopAPI.state(fake)[:pause_after] do
      assert {:ok, %{status: :queued}} = result
      make_due!()
      drive_to_pause!(settings, fake, left - 1)
    else
      result
    end
  end

  defp drive_to_pause!(_, _, _), do: flunk("the requested provider pause was not reached")

  defp drive_to_applied!(settings, left) when left > 0 do
    make_due!()
    assert {:ok, %Batch{} = batch} = Dispatcher.run_once(settings)
    assert batch.status in [:queued, :running, :applied]
    if batch.status == :applied, do: batch, else: drive_to_applied!(settings, left - 1)
  end

  defp drive_to_applied!(_, _), do: flunk("the frozen execution did not resume")

  defp drive_to_terminal!(settings, left) when left > 0 do
    make_due!()
    assert {:ok, batch} = Dispatcher.run_once(settings)

    if batch.status in [:queued, :running],
      do: drive_to_terminal!(settings, left - 1),
      else: batch
  end

  defp drive_to_terminal!(_, _), do: flunk("the execution did not reach its terminal budget")

  defp drive_to_stopped!(settings, left) when left > 0 do
    make_due!()
    assert {:ok, %Batch{} = batch} = Dispatcher.run_once(settings)

    {:ok, latest} = Batches.fetch_latest(batch.id)

    if latest.remote_stopped_at,
      do: batch,
      else: drive_to_stopped!(settings, left - 1)
  end

  defp drive_to_stopped!(_, _), do: flunk("the original remote execution has no terminal proof")

  defp inputs! do
    entries = Fixtures.inputs!()
    %{rows: [[now]]} = Repo.query!("SELECT clock_timestamp()")

    Repo.update_all(
      from(e in Entry, where: e.id in ^Enum.map(entries, & &1.id)),
      set: [inserted_at: DateTime.add(now, -1), updated_at: DateTime.add(now, -1)]
    )

    entries
  end

  defp result(entries) do
    # Constructed host-contract result over the harvested HAProxy inputs. This
    # tests restart custody, not whether a model would make the right judgment.
    Jason.encode!(%{
      "reason" => "Maintain the reported condition with uncertainty.",
      "updates" => [
        %{
          "action" => "create",
          "source_input_ids" => Enum.map(entries, & &1.id),
          "topic_key" => "website-haproxy-oom",
          "title" => "Website HAProxy memory limit",
          "summary" => "Grafana reported the OOM warning resolved; recovery remains unverified.",
          "topics" => ["website", "OOM"],
          "anchors" => [],
          "target_ref" => nil,
          "expected_version" => 0
        }
      ]
    })
  end
end
