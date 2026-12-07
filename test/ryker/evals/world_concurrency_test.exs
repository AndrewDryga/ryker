defmodule Ryker.Evals.WorldConcurrencyTest do
  use Ryker.ConcurrencyCase, async: false
  alias Ecto.Adapters.SQL.Sandbox
  alias Ryker.Accounting.Execution
  alias Ryker.Delivery.Adapters
  alias Ryker.Delivery.Dispatcher, as: DeliveryDispatcher
  alias Ryker.Episodes
  alias Ryker.Episodes.{Command, Episode, Event}
  alias Ryker.Evals.{SlackDeliveryPublisher, WorldCase, WorldDriver}
  alias Ryker.Fixtures.WorkSessions
  alias Ryker.Repo
  alias Ryker.TestSupport.{FakeWorkCoopAPI, WorldHostReplay}
  alias Ryker.Work.{Custody, Session, Submission, Turn}
  alias Ryker.Work.Dispatcher, as: WorkDispatcher

  @policy_digest String.duplicate("a", 64)

  test "concurrent human feedback becomes one exact serialized continuation" do
    # Human replies often cross on a busy task. Both replies must survive the
    # write race and enter one next model turn, not create two sessions or let
    # either instruction leak into the already-running turn.
    Sandbox.unboxed_run(Repo, fn ->
      assert {:ok, scenario} = WorldCase.fetch("concurrent-human-feedback-serializes")
      [initial, feedback_a, feedback_b] = scenario.events
      episode_id = Ecto.UUID.generate()
      episode_key = "eval:concurrent-feedback:#{episode_id}"

      try do
        assert {:ok, first} =
                 Episodes.apply(input_command(initial, episode_id, episode_key, 1))

        assert {:ok, _session} =
                 WorkSessions.pin_episode(
                   first.episode.id,
                   "world-eval-read-only",
                   @policy_digest
                 )

        assert {:ok, first_claim} =
                 Custody.claim_next("world-worker:concurrent:first", 300, :work)

        queued_refs = concurrently_admit!([feedback_a, feedback_b], episode_id, episode_key)
        stored = Repo.get!(Episode, episode_id)

        assert stored.active_input_refs == [
                 Command.dedupe_key(input_command(initial, episode_id, episode_key, 1))
               ]

        assert MapSet.new(stored.queued_input_refs) == MapSet.new(queued_refs)

        {:ok, fake} = FakeWorkCoopAPI.start_link([])

        {:ok, deliveries} =
          Agent.start_link(fn ->
            %{deliveries: %{}, lose_next_response: 0, order: [], receipts: %{}}
          end)

        FakeWorkCoopAPI.update(
          fake,
          &put_in(&1, [:session, "id"], "remote_concurrent_#{episode_id}")
        )

        try do
          assert {:ok, before_execute} = WorldHostReplay.before_execute(scenario, fake)
          assert {:ok, adapters} = delivery_adapters(deliveries)

          # The MCP binding resolves current durable episode state at call time;
          # mirror that here even though the work claim itself is the frozen
          # first-turn snapshot.
          current_first_claim = %{first_claim | episode: Repo.get!(Episode, episode_id)}
          assert before_execute.(current_first_claim, scenario) == :ok

          assert {:ok, {:executed, first_execution}} =
                   WorkDispatcher.run_claim(
                     first_claim,
                     work_dispatcher_options(fake, "concurrent:first")
                   )

          assert first_execution.turn.status == :delivery_pending
          assert {:ok, {:delivered, :message, _ref}} = deliver_once(adapters, "first")

          assert {:ok, second_claim} =
                   Custody.claim_next("world-worker:concurrent:second", 300, :work)

          assert second_claim.episode.active_input_refs |> MapSet.new() == MapSet.new(queued_refs)
          assert second_claim.episode.queued_input_refs == []
          assert before_execute.(second_claim, scenario) == :ok

          assert {:ok, {:executed, second_execution}} =
                   WorkDispatcher.run_claim(
                     second_claim,
                     work_dispatcher_options(fake, "concurrent:second")
                   )

          assert second_execution.turn.status == :delivery_pending
          assert {:ok, {:delivered, :message, _ref}} = deliver_once(adapters, "second")
          assert Custody.claim_next("world-worker:concurrent:idle", 300, :work) == {:ok, nil}

          first_turn = Repo.get!(Turn, first_claim.turn.id)
          second_turn = Repo.get!(Turn, second_claim.turn.id)

          assert get_in(first_turn.submission, ["context", "mode"]) == "full"
          assert get_in(second_turn.submission, ["context", "mode"]) == "continuation"

          assert get_in(second_turn.submission, ["context", "parent_submission_ref"]) ==
                   Submission.fingerprint(first_turn.submission)

          feedback_texts =
            second_turn.submission
            |> get_in(["context", "current_inputs", "items"])
            |> Enum.map(&get_in(&1, ["content", "text"]))

          assert MapSet.new(feedback_texts) ==
                   MapSet.new([
                     feedback_a["payload"]["text"],
                     feedback_b["payload"]["text"]
                   ])

          assert FakeWorkCoopAPI.state(fake).create_count == 1
          assert FakeWorkCoopAPI.state(fake).submit_count == 2
          assert length(Agent.get(deliveries, & &1.order)) == 2
        after
          if Process.alive?(fake), do: Agent.stop(fake)
          if Process.alive?(deliveries), do: Agent.stop(deliveries)
        end
      after
        # Accounting deliberately survives operational deletion. Unboxed
        # fixtures must remove their own ledger or every later world replay
        # correctly refuses this no-longer-empty disposable database.
        Repo.delete_all(from(usage in Execution, where: usage.episode_id == ^episode_id))
        Repo.delete_all(from(turn in Turn, where: turn.episode_id == ^episode_id))
        Repo.delete_all(from(session in Session, where: session.episode_id == ^episode_id))
        Repo.delete_all(from(event in Event, where: event.episode_id == ^episode_id))
        Repo.delete_all(from(episode in Episode, where: episode.id == ^episode_id))
      end

      refute Repo.exists?(from(usage in Execution, where: usage.episode_id == ^episode_id))
    end)
  end

  test "a yielded model turn survives evidence holding its episode during the next claim" do
    Sandbox.unboxed_run(Repo, fn ->
      id = Ecto.UUID.generate()

      command =
        Ryker.Fixtures.Episodes.admit_input(%{episode_id: id, episode_key: "eval:reclaim:#{id}"})

      clean_up_on_exit(fn ->
        Repo.delete_all(from(t in Turn, where: t.episode_id == ^id))
        Repo.delete_all(from(s in Session, where: s.episode_id == ^id))
        Repo.delete_all(from(e in Event, where: e.episode_id == ^id))
        Repo.delete_all(from(e in Episode, where: e.id == ^id))
      end)

      assert {:ok, _} = Episodes.apply(command)
      assert {:ok, _} = WorkSessions.pin_episode(id, "world-eval-read-only", @policy_digest)
      assert {:ok, original} = Custody.claim_next("eval:reclaim:original", 300, :work)
      %{turn: %{turn_ref: ref}, lease_ref: lease} = original

      assert {:ok, submission} =
               Submission.new(
                 %{},
                 "Inspect the evidence.",
                 %{"type" => "object"},
                 "work-final-live-v3"
               )

      assert {:ok, _} =
               Custody.freeze_submission(id, ref, lease, submission,
                 selected_input_refs: original.episode.active_input_refs
               )

      assert {:ok, _} = Custody.bind_session(id, ref, lease, 1, 1, "coop:original-session")
      assert {:ok, _} = Custody.bind_turn(id, ref, lease, 1, 1, "coop:original-turn")
      assert {:ok, %{work_attempt_count: 0}} = Custody.yield_progress(id, ref, lease, 1)

      Repo.update_all(from(t in Turn, where: t.id == ^original.turn.id),
        set: [next_attempt_at: Repo.now!()]
      )

      parent = self()

      holder =
        unboxed_task(fn ->
          Repo.transaction(fn ->
            id |> Episode.Query.by_id() |> Episode.Query.lock_for_update() |> Repo.one!()
            send(parent, {:citation_locked, backend_pid()})
            receive do: (:release -> :ok)
          end)
        end)

      assert_receive {:citation_locked, holder_backend}, 5_000
      assert Custody.claim_next("eval:ordinary-poll", 300, :work) == {:ok, nil}

      timeout =
        assert_raise Postgrex.Error, fn ->
          WorldDriver.reclaim_owner(id, ref, "eval:reclaim:timeout")
        end

      assert timeout.postgres.code == :lock_not_available

      retrier =
        unboxed_task(fn ->
          send(parent, {:reclaiming, backend_pid()})
          WorldDriver.reclaim_owner(id, ref, "eval:reclaim:replacement")
        end)

      try do
        assert_receive {:reclaiming, retry_backend}, 5_000
        await_blocked_by_any(retry_backend, [holder_backend])
        send(holder.pid, :release)
        assert {:ok, resumed} = Task.await(retrier)
        assert resumed.turn.id == original.turn.id
        assert resumed.turn.coop_turn_id == "coop:original-turn"
        assert resumed.session.coop_session_id == "coop:original-session"
        assert resumed.lease_ref != lease

        assert {:ok, _} = Custody.yield_progress(id, ref, resumed.lease_ref, 1)

        Repo.update_all(from(t in Turn, where: t.id == ^original.turn.id),
          set: [next_attempt_at: Repo.now!()]
        )

        assert WorldDriver.reclaim_owner(id, "a-different-owner", "eval:wrong-owner") ==
                 {:error, :work_retry_not_claimable}

        assert Repo.get!(Turn, original.turn.id).lease_ref == nil
      after
        send(holder.pid, :release)
        stop_tasks([holder, retrier])
      end
    end)
  end

  defp concurrently_admit!(events, episode_id, episode_key) do
    parent = self()
    blocker = source_lock_task(episode_key, parent)
    assert_receive {:source_locked, blocker_backend}, 5_000

    commands =
      events
      |> Enum.with_index(2)
      |> Enum.map(fn {event, index} -> input_command(event, episode_id, episode_key, index) end)

    contenders = Enum.map(commands, &apply_task(&1, parent))

    contender_backends =
      Enum.map(contenders, fn contender ->
        contender_pid = contender.pid
        assert_receive {:contender_ready, ^contender_pid, backend}, 5_000
        backend
      end)

    try do
      Enum.each(contender_backends, fn contender_backend ->
        possible_blockers = [blocker_backend | List.delete(contender_backends, contender_backend)]
        await_blocked_by_any(contender_backend, possible_blockers)
      end)

      send(blocker.pid, :release)

      assert Enum.all?(Enum.map(contenders, &Task.await(&1, 5_000)), fn
               {:ok, %{status: :applied}} -> true
               _result -> false
             end)

      Enum.map(commands, &Command.dedupe_key/1)
    after
      send(blocker.pid, :release)
      stop_tasks([blocker | contenders])
    end
  end

  defp source_lock_task(episode_key, parent) do
    unboxed_task(fn ->
      Repo.transaction(fn ->
        Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [episode_key])
        send(parent, {:source_locked, backend_pid()})

        receive do
          :release -> :ok
        end
      end)
    end)
  end

  defp apply_task(command, parent) do
    unboxed_task(fn ->
      send(parent, {:contender_ready, self(), backend_pid()})
      Episodes.apply(command)
    end)
  end

  defp input_command(event, episode_id, episode_key, index) do
    {:ok, occurred_at, 0} = DateTime.from_iso8601(event["occurred_at"])

    %Command.AdmitInput{
      actor_ref: event["actor_ref"],
      destination: %{
        conversation_ref: event["destination"]["conversation_ref"],
        thread_ref: event["destination"]["thread_ref"],
        transport: event["destination"]["transport"]
      },
      episode_id: episode_id,
      episode_key: episode_key,
      execution_mode: :live,
      native_input_id: "eval-input:concurrent-feedback:#{index}",
      occurred_at: occurred_at,
      payload: event["payload"],
      revision: 1,
      turn_ref: "eval-turn:concurrent-feedback:#{index}"
    }
  end

  defp delivery_adapters(deliveries) do
    Adapters.new(%{
      "slack" => %{
        binding: deliveries,
        message_publisher: SlackDeliveryPublisher,
        reaction_publisher: SlackDeliveryPublisher
      }
    })
  end

  defp deliver_once(adapters, suffix) do
    DeliveryDispatcher.run_once(
      adapters: adapters,
      kind: :message,
      lease_seconds: 60,
      max_attempts: 1,
      retry_base_seconds: 1,
      retry_max_seconds: 1,
      worker_ref: "world-worker:concurrent:delivery:#{suffix}"
    )
  end

  defp work_dispatcher_options(fake, suffix) do
    [
      executor_options: [
        api: FakeWorkCoopAPI,
        client: fake,
        state_tools_endpoint: "https://eval.example/v1/state-tools/mcp",
        state_tools_secret: Ryker.Secret.new("world-eval-state-tools-secret")
      ],
      lease_seconds: 300,
      max_attempts: 4,
      retry_base_seconds: 1,
      retry_max_seconds: 1,
      worker_ref: "world-worker:#{suffix}"
    ]
  end
end
