defmodule Ryker.Retention.DispatcherTest do
  use Ryker.DataCase, async: true
  import Ryker.TestHelpers, only: [digest: 1]
  import Ecto.Query
  alias Ryker.Admission.ReadySessions
  alias Ryker.CanonicalJSON
  alias Ryker.CoopFleet.Placement
  alias Ryker.Episodes
  alias Ryker.FakeRetentionCoopAPI, as: FakeAPI
  alias Ryker.Fixtures.CoopWorkers
  alias Ryker.Fixtures.Episodes, as: EpisodeFixtures
  alias Ryker.Fixtures.Publication, as: PublicationFixture
  alias Ryker.Fixtures.WorkerJob
  alias Ryker.Fixtures.WorkSessions
  alias Ryker.Retention.{Dispatcher, Executor}
  alias Ryker.Work.Session

  @now ~U[2026-08-29 10:00:00.000000Z]

  # Two never-claimed routing sessions stayed in Failures after Coop quarantined them.
  # The worker still held their files. Lose the retirement response once to verify custody.
  test "an unused quarantined routing session retires its record even after a lost reply" do
    assert {:ok, session} =
             ReadySessions.reserve(%{name: "routing", digest: digest("routing")}, 1)

    session = WorkerJob.pin!(session)
    assert {:ok, session} = ReadySessions.retire(session, "remote:#{session.id}")

    remote =
      Map.merge(remote_session(session), %{
        "activity" => "parked",
        "queued_turn_count" => 0,
        "queued_prompt_bytes" => 0
      })

    {:ok, api} =
      FakeAPI.start_link(
        sessions: [remote],
        quarantined_sessions: [session.coop_session_id],
        lose_every: 3
      )

    assert {:ok, {:executed, %{phase: :closed}}} = run(api, "cleanup:quarantine:close")
    assert {:ok, {:deferred, _}} = run(api, "cleanup:quarantine:plan")
    assert FakeAPI.remote_session(api, session.coop_session_id)["state"] == "discarded"
    make_due!(session.id)

    assert {:ok, {:executed, %{phase: :retained, session: saved}}} =
             run(api, "cleanup:quarantine:resume")

    assert saved.retained_reason == "quarantined_copy"
    assert saved.cleanup_receipt["kind"] == "quarantined_copy_retained"
    assert is_nil(saved.discarded_at)
    assert [first, second] = Enum.filter(FakeAPI.calls(api), &match?({:retire, _, _}, &1))
    assert first == second
    refute Enum.any?(FakeAPI.calls(api), &match?({:discard, _, _}, &1))
    assert run(api, "cleanup:quarantine:done") == {:ok, :idle}
  end

  test "a quarantined session with a request stays available for operator recovery" do
    session = terminal_session!("quarantined-request")

    remote =
      Map.merge(remote_session(session), %{
        "activity" => "parked",
        "queued_turn_count" => 0,
        "queued_prompt_bytes" => 0
      })

    {:ok, api} =
      FakeAPI.start_link(sessions: [remote], quarantined_sessions: [session.coop_session_id])

    assert {:ok, {:executed, %{phase: :closed}}} = run(api, "cleanup:owned:close")

    assert {:ok, {:blocked, {:coop_error, 409, "invalid_session_state", _}}} =
             run(api, "cleanup:owned:plan")

    refute Enum.any?(FakeAPI.calls(api), &match?({:retire, _, _}, &1))
  end

  test "clean terminal work closes, plans, and discards one exact Coop session" do
    session = terminal_session!("clean")
    {:ok, api} = FakeAPI.start_link(sessions: [remote_session(session)])

    assert {:ok, {:executed, %{phase: :closed}}} = run(api, "cleanup:close")
    assert Repo.get!(Session, session.id).cleanup_status == :plan_pending

    assert {:ok, {:executed, %{phase: :planned}}} = run(api, "cleanup:plan")
    assert Repo.get!(Session, session.id).cleanup_status == :discard_pending

    assert {:ok, {:executed, %{phase: :discarded}}} = run(api, "cleanup:discard")
    stored = Repo.get!(Session, session.id)
    assert stored.cleanup_status == :discarded
    assert stored.cleanup_receipt["remote_session_id"] == session.coop_session_id
    assert run(api, "cleanup:idle") == {:ok, :idle}

    calls = FakeAPI.calls(api)
    assert Enum.count(calls, &match?({:close, _, _}, &1)) == 1
    assert Enum.count(calls, &match?({:plan, _, _}, &1)) == 1
    assert Enum.count(calls, &match?({:discard, _, _}, &1)) == 1

    assert Enum.all?(Enum.filter(calls, &match?({:plan, _, _}, &1)), fn
             {:plan, _key, body} -> body["accept_dirty"] == false
           end)
  end

  # Two untouched review copies were labelled as unmerged work an hour after their
  # source PR merged (2026-11-19), following 86 copies already cleaned by an operator.
  # Harvested native workspace and source binding; repository identities are pseudonyms.
  test "an untouched review is reclaimed even when its source commits are ahead of main" do
    {session, workspace} = untouched_review!("unchanged-review")
    {:ok, api} = FakeAPI.start_link(sessions: [remote_session(session)], workspace: workspace)

    assert {:ok, {:executed, %{phase: :closed}}} = run(api, "cleanup:review:close")
    assert {:ok, {:executed, %{phase: :planned}}} = run(api, "cleanup:review:plan")
    assert {:ok, {:executed, %{phase: :discarded}}} = run(api, "cleanup:review:discard")
    assert Repo.get!(Session, session.id).cleanup_status == :discarded
    assert Repo.get!(Episodes.Episode, session.episode_id)
  end

  test "automatic review cleanup keeps edited files and commits added after checkout" do
    for {suffix, changes, reason} <- [
          {"review-edits", %{"dirty" => true}, "dirty"},
          {"review-commits", %{"head" => String.duplicate("e", 40)}, "unpublished_unmerged"}
        ] do
      {session, workspace} = untouched_review!(suffix)
      workspace = Map.merge(workspace, changes)
      {:ok, api} = FakeAPI.start_link(sessions: [remote_session(session)], workspace: workspace)

      assert {:ok, {:executed, %{phase: :closed}}} = run(api, "cleanup:#{suffix}:close")
      assert {:ok, {:executed, %{phase: :retained}}} = run(api, "cleanup:#{suffix}:plan")
      stored = Repo.get!(Session, session.id)
      assert stored.retained_reason == reason
      refute stored.discard_plan_accept_dirty
      assert run(api, "cleanup:#{suffix}:idle") == {:ok, :idle}
      refute Enum.any?(FakeAPI.calls(api), &match?({:discard, _, _}, &1))
    end
  end

  test "a fresh review plan cannot accept newer commits using an expired source approval" do
    {session, workspace} = untouched_review!("review-expired")
    {:ok, api} = FakeAPI.start_link(sessions: [remote_session(session)], workspace: workspace)
    assert {:ok, {:executed, %{phase: :closed}}} = run(api, "cleanup:expired-review:close")
    assert {:ok, {:executed, %{phase: :planned}}} = run(api, "cleanup:expired-review:plan")
    FakeAPI.invalidate_plans(api, session.coop_session_id)

    FakeAPI.set_workspace(
      api,
      session.coop_session_id,
      Map.put(workspace, "head", String.duplicate("e", 40))
    )

    assert {:ok, {:executed, %{phase: :replan}}} = run(api, "cleanup:expired-review:discard")
    assert {:ok, {:executed, %{phase: :retained}}} = run(api, "cleanup:expired-review:replan")
    retained = Repo.get!(Session, session.id)
    assert retained.discard_plan_unchanged_head == workspace["head"]
    assert retained.retained_reason == "unpublished_unmerged"
    assert run(api, "cleanup:expired-review:idle") == {:ok, :idle}

    # A person's exact current confirmation can authorize those actual new commits.
    assert {:ok, %{outcome: :discard_requested}} =
             Ryker.Operator.Retention.discard_unmerged(
               retained.external_ref,
               retained.discard_plan_fingerprint,
               "operator:review",
               "discard-review:" <> session.id
             )

    assert Repo.get!(Session, session.id).discard_plan_unchanged_head == String.duplicate("e", 40)

    assert {:ok, {:executed, %{phase: :planned}}} =
             run(api, "cleanup:expired-review:confirmed-plan")

    assert {:ok, {:executed, %{phase: :discarded}}} =
             run(api, "cleanup:expired-review:confirmed-discard")
  end

  test "the source fence does not retain commits the worker confirms are already merged" do
    {session, workspace} = untouched_review!("review-merged")
    workspace = Map.merge(workspace, %{"head" => String.duplicate("e", 40), "unmerged" => false})
    {:ok, api} = FakeAPI.start_link(sessions: [remote_session(session)], workspace: workspace)

    assert {:ok, {:executed, %{phase: :closed}}} = run(api, "cleanup:merged-review:close")
    assert {:ok, {:executed, %{phase: :planned}}} = run(api, "cleanup:merged-review:plan")
    assert {:ok, {:executed, %{phase: :discarded}}} = run(api, "cleanup:merged-review:discard")
  end

  test "previously retained untouched reviews are reconsidered with fresh worker evidence" do
    {session, workspace} = untouched_review!("review-old")
    {:ok, api} = FakeAPI.start_link(sessions: [remote_session(session)], workspace: workspace)
    assert {:ok, {:executed, %{phase: :closed}}} = run(api, "cleanup:old-review:close")
    session = Repo.get!(Session, session.id)
    # Persist the harvested pre-fix decision, without an automatic source approval.
    plan = %{
      "session_id" => session.coop_session_id,
      "revision" => 8,
      "operation_id" => "op_old_review",
      "workspace" => workspace
    }

    session
    |> Ecto.Changeset.change(
      cleanup_status: :retained,
      retained_reason: "unpublished_unmerged",
      discard_plan: plan,
      discard_plan_fingerprint: CanonicalJSON.digest(plan),
      discard_plan_operation_id: plan["operation_id"],
      discard_plan_expected_revision: 8
    )
    |> Repo.update!()

    assert {:ok, {:executed, %{phase: :planned}}} = run(api, "cleanup:old-review:replan")
    assert {:ok, {:executed, %{phase: :discarded}}} = run(api, "cleanup:old-review:discard")
  end

  test "a changed read-only job digest grants no automatic cleanup authority" do
    {session, workspace} = untouched_review!("review-tampered")

    session =
      session
      |> Ecto.Changeset.change(worker_job_digest: String.duplicate("0", 64))
      |> Repo.update!()

    {:ok, api} = FakeAPI.start_link(sessions: [remote_session(session)], workspace: workspace)

    assert run(api, "cleanup:tampered-review") ==
             {:ok, {:blocked, {:coop_protocol_error, :session_authority}}}

    assert Repo.get!(Session, session.id).discard_plan_unchanged_head == nil
    refute Enum.any?(FakeAPI.calls(api), &match?({:discard, _, _}, &1))
  end

  # The 2026-10-11 world campaign left clean work blocked on discard_plan_stale;
  # rearming replayed the same expired plan and key, so no retry could release it.
  test "a stale discard plan is replaced before cleanup retries with fresh keys" do
    session = terminal_session!("stale-plan")
    {:ok, api} = FakeAPI.start_link(sessions: [remote_session(session)])
    assert {:ok, {:executed, %{phase: :closed}}} = run(api, "cleanup:stale-plan:close")
    assert {:ok, {:executed, %{phase: :planned}}} = run(api, "cleanup:stale-plan:plan")
    before = Repo.get!(Session, session.id)
    FakeAPI.invalidate_plans(api, session.coop_session_id)

    assert {:ok, {:executed, %{phase: :replan}}} = run(api, "cleanup:stale-plan:discard")
    invalidated = Repo.get!(Session, session.id)
    assert invalidated.cleanup_status == :plan_pending
    assert invalidated.discard_plan_operation_id == nil
    assert invalidated.discard_plan_generation == before.discard_plan_generation + 1
    assert invalidated.discard_generation == before.discard_generation + 1
    assert {:ok, {:executed, %{phase: :planned}}} = run(api, "cleanup:stale-plan:replan")
    assert {:ok, {:executed, %{phase: :discarded}}} = run(api, "cleanup:stale-plan:retry")

    for phase <- [:plan, :discard] do
      keys = for {^phase, key, _body} <- FakeAPI.calls(api), do: key
      assert length(keys) == 2
      assert length(Enum.uniq(keys)) == 2
    end
  end

  test "a fresh plan retains changes discovered after the old plan expired" do
    session = terminal_session!("stale-plan-dirty")
    {:ok, api} = FakeAPI.start_link(sessions: [remote_session(session)])
    assert {:ok, {:executed, %{phase: :closed}}} = run(api, "cleanup:stale-dirty:close")
    assert {:ok, {:executed, %{phase: :planned}}} = run(api, "cleanup:stale-dirty:plan")
    FakeAPI.invalidate_plans(api, session.coop_session_id)
    FakeAPI.set_workspace(api, session.coop_session_id, workspace(%{"dirty" => true}))

    assert {:ok, {:executed, %{phase: :replan}}} = run(api, "cleanup:stale-dirty:discard")
    assert {:ok, {:executed, %{phase: :retained}}} = run(api, "cleanup:stale-dirty:replan")
    assert Repo.get!(Session, session.id).retained_reason == "dirty"
    assert FakeAPI.remote_session(api, session.coop_session_id)["state"] == "closed"
    assert Enum.count(FakeAPI.calls(api), &match?({:discard, _, _}, &1)) == 1

    assert Enum.all?(Enum.filter(FakeAPI.calls(api), &match?({:plan, _, _}, &1)), fn
             {:plan, _key, body} -> body["accept_dirty"] == false
           end)
  end

  test "completed writable task sessions release their worker capacity" do
    # Two finished task sessions held both worker reservations and blocked every new Slack turn.
    session = terminal_session!("writable-task-capacity")
    offer_ref = "record:task_offer:#{Ecto.UUID.generate()}"

    session =
      session
      |> Ecto.Changeset.change(workspace_task: %{"offer_ref" => offer_ref})
      |> Repo.update!()

    remote = session |> remote_session() |> Map.put("external_ref", offer_ref)
    {:ok, api} = FakeAPI.start_link(sessions: [remote])

    assert {:ok, {:executed, %{phase: :closed}}} =
             run(api, "cleanup:writable-task-capacity")

    assert Repo.get!(Session, session.id).cleanup_status == :plan_pending
    assert Enum.any?(FakeAPI.calls(api), &match?({:close, _, _}, &1))
  end

  test "lost mutation responses reconcile exact keys and bodies without duplicate cleanup" do
    session = terminal_session!("response-loss")

    {:ok, api} =
      FakeAPI.start_link(
        sessions: [remote_session(session)],
        fail_first: [:close, :plan, :discard]
      )

    assert run(api, "cleanup:close:first") ==
             {:ok, {:deferred, {:coop_unavailable, :response_lost}}}

    make_due!(session.id)
    assert {:ok, {:executed, %{phase: :closed}}} = run(api, "cleanup:close:reconcile")

    assert run(api, "cleanup:plan:first") ==
             {:ok, {:deferred, {:coop_unavailable, :response_lost}}}

    make_due!(session.id)
    assert {:ok, {:executed, %{phase: :planned}}} = run(api, "cleanup:plan:reconcile")

    assert run(api, "cleanup:discard:first") ==
             {:ok, {:deferred, {:coop_unavailable, :response_lost}}}

    make_due!(session.id)

    assert {:ok, {:executed, %{phase: :discarded}}} =
             run(api, "cleanup:discard:reconcile")

    calls = FakeAPI.calls(api)
    plan_calls = Enum.filter(calls, &match?({:plan, _, _}, &1))
    assert length(plan_calls) == 2

    assert plan_calls
           |> Enum.map(fn {:plan, key, body} -> {key, body} end)
           |> Enum.uniq()
           |> length() == 1

    assert Enum.count(calls, &match?({:discard, _, _}, &1)) == 1
  end

  # Coop answered a ready routing session's close with a 500 (2026-10-10). The fleet keeps a
  # worker's answer under its key, so every retry, and a person's from Failures, read the same
  # 500 back without asking the worker again: the session stayed open on the worker and its
  # cleanup sat on Failures with a retry that could never work.
  test "a close or plan the worker failed is asked again under a new key" do
    session = terminal_session!("stored-failure")

    {:ok, api} =
      FakeAPI.start_link(sessions: [remote_session(session)], stored_failures: [:close, :plan])

    assert {:ok, {:deferred, {:coop_error, 500, "internal_error", _}}} =
             run(api, "cleanup:close:failed")

    make_due!(session.id)
    assert {:ok, {:executed, %{phase: :closed}}} = run(api, "cleanup:close:again")

    assert {:ok, {:deferred, {:coop_error, 500, "internal_error", _}}} =
             run(api, "cleanup:plan:failed")

    make_due!(session.id)
    assert {:ok, {:executed, %{phase: :planned}}} = run(api, "cleanup:plan:again")

    calls = FakeAPI.calls(api)

    for phase <- [:close, :plan] do
      keys = for {^phase, key, _body} <- calls, do: key
      assert length(keys) == 2 and length(Enum.uniq(keys)) == 2
    end
  end

  # One VA1 worker returned this internal error for all eight plan requests,
  # leaving a closed session stranded after the worker was taking work again.
  test "a failed inspection retries slowly without discarding on an error" do
    session = terminal_session!("inspection-backoff")
    place!(session, "worker-inspection")

    {:ok, api} =
      FakeAPI.start_link(sessions: [remote_session(session)], stored_failures: [:plan])

    assert {:ok, %{executed: 1}} = run_pass(api, "cleanup:inspection:grace")
    assert {:ok, %{executed: 1}} = run_pass(api, "cleanup:inspection:close")

    assert {:ok, %{deferred: 1}} =
             run_pass(api, "cleanup:inspection:error", max_attempts: 1)

    waiting = Repo.get!(Session, session.id)
    assert waiting.cleanup_status == :plan_pending
    assert DateTime.diff(waiting.cleanup_next_attempt_at, Repo.now!(), :second) in 21_595..21_600
    refute Enum.any?(FakeAPI.calls(api), &match?({:discard, _, _}, &1))

    heartbeat!("worker-inspection")
    assert {:ok, %{attempted: 0}} = run_pass(api, "cleanup:inspection:heartbeat")
    make_due!(session.id)
    assert {:ok, %{executed: 1}} = run_pass(api, "cleanup:inspection:recheck")
    assert Repo.get!(Session, session.id).cleanup_status == :discard_pending
    assert {:ok, %{executed: 1}} = run_pass(api, "cleanup:inspection:remove")
    assert Repo.get!(Session, session.id).cleanup_status == :discarded
  end

  # A routing turn was still running on its session when cleanup closed it (2026-10-11). The
  # worker refused ("session must have no active or queued turns"), cleanup stopped after that
  # one try and listed the session for a person, and the fleet kept the refusal under the
  # close's key, so "Try cleanup again" read it back without asking the worker again. Nobody
  # owns the turn any more: cleanup stops it, then closes the session.
  test "a turn still running on a finished session is stopped before the session is closed" do
    session = terminal_session!("running-turn")
    remote = session |> remote_session() |> Map.put("active_turn_id", "turn_left_running")
    {:ok, api} = FakeAPI.start_link(sessions: [remote])

    assert run(api, "cleanup:running-turn:stop") ==
             {:ok, {:deferred, {:retention_turn_running, "turn_left_running"}}}

    make_due!(session.id)
    assert {:ok, {:executed, %{phase: :closed}}} = run(api, "cleanup:running-turn:close")

    calls = FakeAPI.calls(api)
    assert [%{"turn_id" => "turn_left_running"}] = for({:cancel, _key, body} <- calls, do: body)
    assert [%{"expected_revision" => 8}] = for({:close, _key, body} <- calls, do: body)
  end

  # The same refusal when the turn started after cleanup read the session: it is asked again,
  # under a new key, once the turn is stopped.
  test "a close refused for a turn that started meanwhile is asked again under a new key" do
    session = terminal_session!("late-turn")

    {:ok, api} =
      FakeAPI.start_link(sessions: [remote_session(session)], turn_starts_on_close: "turn_late")

    assert {:ok, {:deferred, {:retention_generation_spent, :close, _refused}}} =
             run(api, "cleanup:late-turn:refused")

    make_due!(session.id)

    assert run(api, "cleanup:late-turn:stop") ==
             {:ok, {:deferred, {:retention_turn_running, "turn_late"}}}

    make_due!(session.id)
    assert {:ok, {:executed, %{phase: :closed}}} = run(api, "cleanup:late-turn:close")

    keys = for {:close, key, _body} <- FakeAPI.calls(api), do: key
    assert length(keys) == 2 and length(Enum.uniq(keys)) == 2
    refute Repo.get!(Session, session.id).cleanup_status == :blocked
  end

  test "dirty and unpublished unmerged work is retained instead of destroyed" do
    for {suffix, workspace, reason} <- [
          {"dirty", %{"dirty" => true, "unmerged" => false}, "dirty"},
          {"unmerged", %{"dirty" => false, "unmerged" => true}, "unpublished_unmerged"}
        ] do
      session = terminal_session!(suffix)

      {:ok, api} =
        FakeAPI.start_link(sessions: [remote_session(session)], workspace: workspace(workspace))

      assert {:ok, {:executed, %{phase: :closed}}} = run(api, "cleanup:#{suffix}:close")
      assert {:ok, {:executed, %{phase: :retained}}} = run(api, "cleanup:#{suffix}:plan")

      retained = Repo.get!(Session, session.id)
      assert retained.cleanup_status == :retained
      assert retained.retained_reason == reason
      refute Enum.any?(FakeAPI.calls(api), &match?({:discard, _, _}, &1))
    end
  end

  # VA1 still had copies marked unmerged the day after their PR was merged.
  # A fresh worker plan must be able to reclaim a copy on updated Git evidence.
  test "retained commits are checked again before being reclaimed" do
    session = terminal_session!("merged-after-close")
    paths = workspace(%{"dirty" => false, "unmerged" => true})
    {:ok, api} = FakeAPI.start_link(sessions: [remote_session(session)], workspace: paths)

    assert {:ok, {:executed, %{phase: :closed}}} = run(api, "cleanup:merged-later:close")
    assert {:ok, {:executed, %{phase: :retained}}} = run(api, "cleanup:merged-later:plan")
    retained = Repo.get!(Session, session.id)
    assert %DateTime{} = retained.cleanup_next_attempt_at
    assert run(api, "cleanup:merged-later:wait") == {:ok, :idle}

    make_recheck_due!(session.id)

    assert {:ok, {:executed, %{phase: :retained}}} =
             run(api, "cleanup:merged-later:still-unmerged")

    refute Enum.any?(FakeAPI.calls(api), &match?({:discard, _, _}, &1))

    FakeAPI.set_workspace(api, session.coop_session_id, Map.put(paths, "unmerged", false))
    make_recheck_due!(session.id)
    assert {:ok, {:executed, %{phase: :planned}}} = run(api, "cleanup:merged-later:merged")
    assert {:ok, {:executed, %{phase: :discarded}}} = run(api, "cleanup:merged-later:discard")
  end

  # A copy with uncommitted changes was kept and checked again forever, and the page offered no
  # way to let it go: two sat since late September (manual test, 2026-10-09). A person can now
  # discard the changes, after which Coop plans and removes the copy.
  test "a copy kept for uncommitted changes is removed once a person discards them" do
    session = terminal_session!("discard-changes")

    {:ok, api} =
      FakeAPI.start_link(
        sessions: [remote_session(session)],
        workspace: workspace(%{"dirty" => true, "unmerged" => false})
      )

    assert {:ok, {:executed, %{phase: :closed}}} = run(api, "cleanup:changes:close")
    assert {:ok, {:executed, %{phase: :retained}}} = run(api, "cleanup:changes:plan")
    retained = Repo.get!(Session, session.id)
    assert retained.retained_reason == "dirty"

    assert {:ok, %{outcome: :discard_requested, session: requested}} =
             Ryker.Operator.Retention.discard_changes(
               session.external_ref,
               retained.discard_plan_fingerprint,
               "operator:local",
               "retention-action:discard-changes:one"
             )

    assert requested.cleanup_status == :plan_pending
    assert requested.discard_plan_accept_dirty == true

    make_due!(session.id)
    assert {:ok, {:executed, %{phase: :planned}}} = run(api, "cleanup:changes:plan-again")
    assert {:ok, {:executed, %{phase: :discarded}}} = run(api, "cleanup:changes:discard")
    assert Repo.get!(Session, session.id).cleanup_status == :discarded

    assert [
             {:plan, _first, %{"accept_dirty" => false}},
             {:plan, _second, %{"accept_dirty" => true}}
           ] =
             Enum.filter(FakeAPI.calls(api), &match?({:plan, _, _}, &1))
  end

  # A persisted unconditional approval must not survive an upgrade into a
  # later plan or the removal of a head no one approved.
  test "headless pending approvals are replanned before removal" do
    for phase <- [:plan_pending, :discard_pending] do
      session = terminal_session!("old-approval-#{phase}")
      files = workspace(%{"dirty" => false, "unmerged" => true})
      {:ok, api} = FakeAPI.start_link(sessions: [remote_session(session)], workspace: files)
      assert {:ok, {:executed, %{phase: :closed}}} = run(api, "cleanup:old-approval:close")

      session = Repo.get!(Session, session.id)

      {operation, plan} =
        if phase == :discard_pending do
          {:ok, response} =
            FakeAPI.plan_discard(api, session.coop_session_id, "old-acceptance", 8, false, true)

          {:ok, plan} = Ryker.Retention.Plan.prepare(response, session.coop_session_id, 8, true)
          {plan["operation_id"], plan}
        else
          {nil, nil}
        end

      session
      |> Ecto.Changeset.change(
        cleanup_status: phase,
        discard_plan_accept_unmerged: true,
        discard_plan_expected_revision: 8,
        discard_plan_operation_id: operation,
        discard_plan_fingerprint: if(plan, do: CanonicalJSON.digest(plan)),
        discard_plan: plan
      )
      |> Repo.update!()

      assert {:ok, {:executed, %{phase: :retained}}} = run(api, "cleanup:old-approval:replan")
      refute Enum.any?(FakeAPI.calls(api), &match?({:discard, _, _}, &1))
    end
  end

  # Session-wide publication authority would let a scheduled recheck discard
  # commits added after the published review. Only the reviewed head is safe.
  test "a publication releases its reviewed copy while keeping later unmerged commits" do
    %{episode: episode, publication: publication} =
      PublicationFixture.published!("retention-published")

    {_count, nil} =
      Repo.update_all(
        from(record in Ryker.Records.Record,
          where: record.episode_id == ^episode.id and record.status == :open
        ),
        set: [status: :dismissed]
      )

    session =
      Repo.one!(
        from(session in Session,
          where: session.episode_id == ^episode.id,
          order_by: [desc: session.generation],
          limit: 1
        )
      )

    {:ok, api} =
      FakeAPI.start_link(
        sessions: [remote_session(session)],
        workspace: workspace(%{"dirty" => false, "unmerged" => true})
      )

    assert {:ok, {:executed, %{phase: :closed}}} = run(api, "cleanup:published:close")

    assert {:ok, {:executed, %{phase: :retained}}} = run(api, "cleanup:published:changed")
    refute Enum.any?(FakeAPI.calls(api), &match?({:discard, _, _}, &1))

    FakeAPI.set_workspace(
      api,
      session.coop_session_id,
      workspace(%{
        "dirty" => false,
        "unmerged" => true,
        "head" => publication.review_document["source_head"]
      })
    )

    make_recheck_due!(session.id)
    assert {:ok, {:executed, %{phase: :planned}}} = run(api, "cleanup:published:plan")

    planned = Repo.get!(Session, session.id)
    assert planned.discard_plan_accept_unmerged
    assert planned.discard_plan["workspace"]["accepted_unmerged"]

    assert {:ok, {:executed, %{phase: :discarded}}} = run(api, "cleanup:published:discard")
  end

  test "restored copies of an already published head are eligible before the next scheduled check" do
    # Three copies from two requests stayed on workers after Ryker removed the
    # sibling sessions that published their exact clean heads.
    %{episode: episode, publication: publication} =
      PublicationFixture.published!("published-sibling")

    {_count, nil} =
      Repo.update_all(
        from(record in Ryker.Records.Record,
          where: record.episode_id == ^episode.id and record.status == :open
        ),
        set: [status: :dismissed]
      )

    original = Repo.get!(Session, publication.session_id)
    head = publication.review_document["source_head"]
    files = workspace(%{"head" => head, "dirty" => false, "unmerged" => true})

    {:ok, original_api} =
      FakeAPI.start_link(sessions: [remote_session(original)], workspace: files)

    assert {:ok, {:executed, %{phase: :closed}}} = run(original_api, "cleanup:original:close")
    assert {:ok, {:executed, %{phase: :planned}}} = run(original_api, "cleanup:original:plan")

    assert {:ok, {:executed, %{phase: :discarded}}} =
             run(original_api, "cleanup:original:discard")

    sibling =
      original
      |> Map.take([:episode_id, :repository_ref, :repository_source, :policy, :policy_digest])
      |> Map.merge(%{
        id: Ecto.UUID.generate(),
        external_ref: original.external_ref <> ":restored",
        generation: original.generation + 1
      })
      |> Session.Changeset.insert()
      |> Repo.insert!()
      |> WorkerJob.pin!()
      |> Ecto.Changeset.change(coop_session_id: original.coop_session_id <> ":restored")
      |> Repo.update!()

    {:ok, sibling_api} = FakeAPI.start_link(sessions: [remote_session(sibling)], workspace: files)
    assert {:ok, {:executed, %{phase: :closed}}} = run(sibling_api, "cleanup:sibling:close")
    assert {:ok, {:executed, %{phase: :retained}}} = run(sibling_api, "cleanup:sibling:inspect")
    retained = Repo.get!(Session, sibling.id)
    assert DateTime.after?(retained.cleanup_next_attempt_at, Repo.now!())

    assert retained.updated_at == cleanup_eligible_at(sibling.id)

    Repo.update_all(from(s in Session, where: s.id == ^sibling.id),
      set: [updated_at: DateTime.add(publication.published_at, -3_600, :second)]
    )

    assert publication.published_at == cleanup_eligible_at(sibling.id)

    # A commit that appeared after the inspection does not inherit the original's proof.
    FakeAPI.set_workspace(
      sibling_api,
      sibling.coop_session_id,
      Map.put(files, "head", String.duplicate("e", 40))
    )

    assert {:ok, {:executed, %{phase: :retained}}} = run(sibling_api, "cleanup:sibling:changed")
    refute Enum.any?(FakeAPI.calls(sibling_api), &match?({:discard, _, _}, &1))
    assert run(sibling_api, "cleanup:sibling:preserved") == {:ok, :idle}

    FakeAPI.set_workspace(sibling_api, sibling.coop_session_id, files)
    make_recheck_due!(sibling.id)

    assert {:ok, {:executed, %{phase: :retained}}} =
             run(sibling_api, "cleanup:sibling:inspect-again")

    assert {:ok, {:executed, %{phase: :planned}}} = run(sibling_api, "cleanup:sibling:replan")
    assert Repo.get!(Session, sibling.id).discard_plan_unchanged_head == head
    assert {:ok, {:executed, %{phase: :discarded}}} = run(sibling_api, "cleanup:sibling:discard")
  end

  test "crossed remote authority blocks without deleting another session" do
    session = terminal_session!("crossed")

    crossed =
      session
      |> remote_session()
      |> Map.put("job_digest", String.duplicate("f", 64))

    {:ok, api} = FakeAPI.start_link(sessions: [crossed])

    assert run(api, "cleanup:crossed") ==
             {:ok, {:blocked, {:coop_protocol_error, :session_authority}}}

    assert Repo.get!(Session, session.id).cleanup_status == :blocked

    refute Enum.any?(
             FakeAPI.calls(api),
             &match?({phase, _, _} when phase in [:close, :plan, :discard], &1)
           )
  end

  test "malformed remote cleanup state and revision fail closed" do
    invalid_state = terminal_session!("invalid-state")

    {:ok, invalid_state_api} =
      FakeAPI.start_link(
        sessions: [remote_session(invalid_state) |> Map.put("state", "starting")]
      )

    assert run(invalid_state_api, "cleanup:invalid-state") ==
             {:ok, {:blocked, {:coop_protocol_error, :session_state}}}

    missing_revision = terminal_session!("missing-revision")

    {:ok, missing_revision_api} =
      FakeAPI.start_link(sessions: [remote_session(missing_revision) |> Map.delete("revision")])

    assert run(missing_revision_api, "cleanup:missing-revision") ==
             {:ok, {:blocked, {:coop_protocol_error, :session_revision}}}

    malformed_resource = terminal_session!("malformed-resource")

    {:ok, malformed_resource_api} =
      FakeAPI.start_link(sessions: [%{"id" => malformed_resource.coop_session_id}])

    assert run(malformed_resource_api, "cleanup:malformed-resource") ==
             {:ok, {:blocked, {:coop_protocol_error, :session_resource}}}

    refute Enum.any?(FakeAPI.calls(invalid_state_api), &match?({:close, _, _}, &1))
    refute Enum.any?(FakeAPI.calls(missing_revision_api), &match?({:close, _, _}, &1))
    refute Enum.any?(FakeAPI.calls(malformed_resource_api), &match?({:close, _, _}, &1))
  end

  test "already terminal, exhausted, and never-bound sessions reconcile without unsafe deletion" do
    discarded = terminal_session!("already-discarded")

    {:ok, discarded_api} =
      FakeAPI.start_link(sessions: [remote_session(discarded) |> Map.put("state", "discarded")])

    assert {:ok, {:executed, %{phase: :discarded}}} =
             run(discarded_api, "cleanup:already-discarded")

    assert Repo.get!(Session, discarded.id).cleanup_receipt["kind"] == "already_discarded"

    closed = terminal_session!("already-closed")

    {:ok, closed_api} =
      FakeAPI.start_link(sessions: [remote_session(closed) |> Map.put("state", "closed")])

    assert {:ok, {:executed, %{phase: :closed}}} = run(closed_api, "cleanup:already-closed")
    stop_cleanup!(closed.id)

    exhausted = terminal_session!("exhausted")

    {:ok, exhausted_api} =
      FakeAPI.start_link(sessions: [remote_session(exhausted) |> Map.put("state", "exhausted")])

    assert {:ok, {:executed, %{phase: :closed}}} = run(exhausted_api, "cleanup:exhausted")
    stop_cleanup!(exhausted.id)

    never_bound = terminal_session!("never-bound")
    never_bound |> Ecto.Changeset.change(coop_session_id: nil) |> Repo.update!()
    {:ok, unused_api} = FakeAPI.start_link(sessions: [remote_session(never_bound)])

    assert {:ok, {:executed, %{phase: :discarded}}} =
             run(unused_api, "cleanup:never-bound")

    assert FakeAPI.calls(unused_api) == []
  end

  # Any exception in a Coop client call read as an outage and was retried
  # forever, a bug included, while a database error anywhere else in cleanup
  # blocked the session for good (2026-10-04 review). A database outage waits
  # like any outage; a client that raises for another reason stops the
  # cleanup for a person, naming the exception.
  test "a raising client blocks cleanup, and a database outage only delays it" do
    buggy = terminal_session!("raising-client")

    assert {:ok, {:blocked, {:coop_client_exception, ArgumentError}}} =
             run_raising(%ArgumentError{message: "bad response shape"}, "cleanup:raising")

    assert Repo.get!(Session, buggy.id).cleanup_status == :blocked

    offline = terminal_session!("database-offline")

    assert {:ok, {:deferred, {:retention_database_unavailable, DBConnection.ConnectionError}}} =
             run_raising(
               %DBConnection.ConnectionError{message: "connection closed"},
               "cleanup:database-offline"
             )

    assert Repo.get!(Session, offline.id).cleanup_status == :close_pending
  end

  test "typed transient failures defer while permanent failures block with bounded diagnostics" do
    # A cleanup that raced two fresh placements was permanently blocked even though the next
    # worker poll reported both slots free, leaving terminal session custody stuck.
    transient_reasons = [
      {:retention_generation_spent, :close, :revision_conflict},
      {:coop_mutation_response_unresolved, :plan, :lost_response},
      {:coop_transport_error, :closed},
      {:coop_worker_capacity_unavailable, "session-capacity"},
      # On 2026-09-18 two learning cleanups were blocked for an operator after
      # one attempt because the only worker stopped polling for ninety seconds.
      {:coop_worker_command_timeout, "3b0c6f7e-8f1e-4d53-9c1f-2f4f0d7f9a11"},
      {:coop_error, 429, "rate_limited", "later"},
      {:coop_error, 503, "unavailable", "later"},
      # A worker handing its session over for up to a lease, or away from Ryker
      # altogether, is waited for; both used to block cleanup for a person.
      {:coop_session_replacement_pending, "5e0fdbcd-1e9f-4815-9b1f-feead902cdc9", 1,
       ~U[2026-09-25 10:00:00.000000Z]},
      {:retention_worker_unavailable, "ryker-compose"}
    ]

    # Each case must reach only the session it created. A deferred session is
    # due again after its one-second retry and, being older, sorts ahead of a
    # new one; on 2026-09-26 the gate ran this loop past that second under load
    # and the permanent case blocked an earlier session while its own stayed
    # active. Retiring each checked session keeps every later case to its own.
    for {reason, index} <- Enum.with_index(transient_reasons, 1) do
      session = terminal_session!("typed-transient-#{index}")

      assert {:ok, {:deferred, ^reason}} =
               run_returning(reason, "cleanup:typed-transient:#{index}")

      assert_claimed!(session)
      stored = Repo.get!(Session, session.id)
      assert stored.cleanup_status == :close_pending
      assert %DateTime{} = stored.cleanup_next_attempt_at
      stop_cleanup!(session.id)
    end

    session = terminal_session!("bounded-permanent")
    reason = {:unsafe_cleanup, String.duplicate("é", 3_000)}

    assert {:ok, {:blocked, ^reason}} = run_returning(reason, "cleanup:bounded-permanent")
    assert_claimed!(session)

    blocked = Repo.get!(Session, session.id)
    assert blocked.cleanup_status == :blocked
    assert byte_size(blocked.cleanup_last_error_detail) <= 4_096
    assert String.valid?(blocked.cleanup_last_error_detail)
  end

  test "one cleanup pass drains a completion burst instead of a single phase" do
    # Six sessions finished inside one minute. Advancing one phase per sixty-second
    # poll meant the last one waited eighteen polls, and readiness reported that
    # perfectly healthy backlog as a stall long before cleanup could reach it.
    sessions = for index <- 1..6, do: terminal_session!("burst-#{index}")
    {:ok, api} = FakeAPI.start_link(sessions: Enum.map(sessions, &remote_session/1))

    assert {:ok, closed} = run_pass(api, "cleanup:burst:close")
    assert closed.executed == 6
    assert closed.attempted == 6
    assert closed.stopped == :idle

    assert Enum.all?(sessions, &(Repo.get!(Session, &1.id).cleanup_status == :grace))

    assert {:ok, closed_remote} = run_pass(api, "cleanup:burst:close-remote")
    assert closed_remote.executed == 6

    assert {:ok, planned} = run_pass(api, "cleanup:burst:plan")
    assert planned.executed == 6

    assert {:ok, discarded} = run_pass(api, "cleanup:burst:discard")
    assert discarded.executed == 6

    assert Enum.all?(sessions, &(Repo.get!(Session, &1.id).cleanup_status == :discarded))
    assert {:ok, %{attempted: 0, idle: true}} = run_pass(api, "cleanup:burst:idle")
  end

  test "one pass advances a session once so no single item can spend the budget" do
    sessions = for index <- 1..4, do: terminal_session!("share-#{index}")
    {:ok, api} = FakeAPI.start_link(sessions: Enum.map(sessions, &remote_session/1))

    assert {:ok, pass} = run_pass(api, "cleanup:share", batch_limit: 2)
    assert pass.attempted == 2
    assert pass.executed == 2
    assert pass.stopped == :batch_limit

    advanced = Enum.count(sessions, &(Repo.get!(Session, &1.id).cleanup_status == :grace))
    assert advanced == 2
  end

  test "a finite worker outage never exhausts cleanup into permanently blocked" do
    # A worker offline for a weekend spent every retry attempt and then blocked
    # cleanup permanently, so an operator had to rearm each session by hand even
    # though nothing about the session was wrong.
    session = terminal_session!("outage")
    {:ok, api} = FakeAPI.start_link(sessions: [remote_session(session)], offline: true)

    assert {:ok, %{executed: 1}} = run_pass(api, "cleanup:outage:grace")

    for attempt <- 1..12 do
      assert {:ok, %{deferred: 1}} = run_pass(api, "cleanup:outage:#{attempt}")
      make_due!(session.id)
    end

    deferred = Repo.get!(Session, session.id)
    assert deferred.cleanup_status == :close_pending
    assert deferred.cleanup_last_error_code == "coop_transport_error"
    assert deferred.cleanup_attempt_count >= 12

    FakeAPI.set_offline(api, false)
    assert {:ok, %{executed: 1}} = run_pass(api, "cleanup:outage:recovered")
    recovered = Repo.get!(Session, session.id)
    assert recovered.cleanup_status == :plan_pending
    assert recovered.cleanup_attempt_count == 0
  end

  test "an unreachable worker cannot spend the pass budget owed to a healthy one" do
    offline_sessions = for index <- 1..3, do: terminal_session!("offline-#{index}")
    healthy = terminal_session!("healthy")

    Enum.each(offline_sessions, &place!(&1, "worker-offline"))
    place!(healthy, "worker-healthy")

    {:ok, api} =
      FakeAPI.start_link(
        sessions: Enum.map([healthy | offline_sessions], &remote_session/1),
        offline_sessions: Enum.map(offline_sessions, & &1.coop_session_id)
      )

    assert {:ok, %{executed: 4}} = run_pass(api, "cleanup:fairness:grace", batch_limit: 4)

    assert {:ok, pass} = run_pass(api, "cleanup:fairness", batch_limit: 4)

    assert pass.deferred == 1, "only the first call to an unreachable worker is worth making"
    assert pass.executed == 1
    assert pass.attempted == 2
    assert Repo.get!(Session, healthy.id).cleanup_status == :plan_pending

    assert Enum.all?(
             offline_sessions,
             &(Repo.get!(Session, &1.id).cleanup_status in [:active, :grace, :close_pending])
           )
  end

  # One session whose discard Coop failed with a 500 read as its worker being
  # away, so every pass stopped at it and skipped the rest of that worker's
  # cleanup: ten retired routing sessions piled up behind it overnight, and a
  # worker restart then held all of them (live, 2026-09-28). A worker that
  # answers is there.
  test "a session its worker fails on does not hold up that worker's other cleanup" do
    broken = terminal_session!("broken")
    siblings = for index <- 1..2, do: terminal_session!("sibling-#{index}")
    Enum.each([broken | siblings], &place!(&1, "worker-shared"))

    {:ok, api} =
      FakeAPI.start_link(
        sessions: Enum.map([broken | siblings], &remote_session/1),
        broken_sessions: [broken.coop_session_id]
      )

    assert {:ok, %{executed: 3}} = run_pass(api, "cleanup:broken:grace", batch_limit: 6)

    assert {:ok, pass} = run_pass(api, "cleanup:broken", batch_limit: 6)
    assert {pass.deferred, pass.executed} == {1, 2}
    assert Enum.all?(siblings, &(Repo.get!(Session, &1.id).cleanup_status == :plan_pending))

    # Its own cleanup is tried again later, not given up at once.
    assert Repo.get!(Session, broken.id).cleanup_last_error_code == "coop_error"
    refute Repo.get!(Session, broken.id).cleanup_status == :blocked
  end

  # A live worker heartbeats throughout a session failure or a rate limit.
  # Treating every HTTP error as an outage erased the backoff at each beat,
  # spending a session's retries early and hammering an overloaded worker.
  test "a heartbeat only expedites a failed HTTP cleanup when the worker was unreachable" do
    for {status, expected} <- [{503, 1}, {500, 0}, {429, 0}] do
      session = terminal_session!("heartbeat-#{status}")
      worker = "worker-http-#{status}"
      place!(session, worker)

      options = [
        executor: __MODULE__.ReturningExecutor,
        retry_base_seconds: 300,
        retry_max_seconds: 300
      ]

      error = {:error, {:coop_error, status, "failure", "retry later"}}
      assert {:ok, %{deferred: 1}} = run_pass(error, "cleanup:http", options)
      heartbeat!(worker)
      assert {:ok, pass} = run_pass(error, "cleanup:heartbeat", options)
      assert {status, pass.attempted} == {status, expected}
      stop_cleanup!(session.id)
    end
  end

  test "a reconnected worker makes its own deferred cleanup due before the backoff" do
    session = terminal_session!("reconnect")
    place!(session, "worker-reconnect")

    {:ok, api} =
      FakeAPI.start_link(
        sessions: [remote_session(session)],
        offline_sessions: [session.coop_session_id]
      )

    long_backoff = [retry_base_seconds: 300, retry_max_seconds: 300]

    assert {:ok, %{executed: 1}} =
             run_pass(api, "cleanup:reconnect:grace", long_backoff)

    assert {:ok, %{deferred: 1}} = run_pass(api, "cleanup:reconnect:outage", long_backoff)
    deferred = Repo.get!(Session, session.id)
    assert %DateTime{} = deferred.cleanup_next_attempt_at
    assert {:ok, %{attempted: 0}} = run_pass(api, "cleanup:reconnect:waiting", long_backoff)

    FakeAPI.set_offline(api, false)

    {:ok, api2} = FakeAPI.start_link(sessions: [remote_session(session)])
    heartbeat!("worker-reconnect")

    assert {:ok, %{executed: 1}} = run_pass(api2, "cleanup:reconnect:resumed")
    assert Repo.get!(Session, session.id).cleanup_status == :plan_pending
  end

  test "a dirty workspace that later becomes clean is reclaimed without a manual edit" do
    # Dirty retention had no way back: the row stayed pinned even after the user
    # committed the change, so the fork survived every sweep until someone
    # edited the database by hand.
    session = terminal_session!("dirty-recheck")

    {:ok, api} =
      FakeAPI.start_link(
        sessions: [remote_session(session)],
        workspaces: %{session.coop_session_id => workspace(%{"dirty" => true})}
      )

    assert {:ok, %{executed: 1}} = run_pass(api, "cleanup:dirty:grace")
    assert {:ok, %{executed: 1}} = run_pass(api, "cleanup:dirty:close")
    assert {:ok, %{executed: 1}} = run_pass(api, "cleanup:dirty:plan")

    retained = Repo.get!(Session, session.id)
    assert retained.cleanup_status == :retained
    assert retained.retained_reason == "dirty"
    assert %DateTime{} = retained.cleanup_next_attempt_at
    assert {:ok, %{attempted: 0}} = run_pass(api, "cleanup:dirty:pinned")

    FakeAPI.set_workspace(api, session.coop_session_id, workspace(%{"dirty" => false}))
    make_recheck_due!(session.id)

    assert {:ok, %{executed: 1}} = run_pass(api, "cleanup:dirty:replan")
    assert Repo.get!(Session, session.id).cleanup_status == :discard_pending

    assert {:ok, %{executed: 1}} = run_pass(api, "cleanup:dirty:discard")
    assert Repo.get!(Session, session.id).cleanup_status == :discarded
  end

  test "invalid dispatcher and executor options fail before claiming custody" do
    assert Dispatcher.settings(:invalid) == {:error, {:invalid_retention_dispatcher, :options}}

    assert Dispatcher.settings(client: :a, client: :b) ==
             {:error, {:invalid_retention_dispatcher, :options}}

    assert Dispatcher.settings(%{unknown: true}) ==
             {:error, {:invalid_retention_dispatcher, :options}}

    assert Executor.run(:invalid, []) == {:error, {:invalid_retention_executor, :claim}}

    assert Executor.run(
             %{lease_ref: "lease", session: %Session{cleanup_status: :active}},
             :invalid
           ) == {:error, {:invalid_retention_executor, :options}}

    assert Executor.run(
             %{lease_ref: "lease", session: %Session{cleanup_status: :active}},
             api: FakeAPI,
             client: :unused
           ) == {:error, {:invalid_retention_executor, :status}}
  end

  test "cleanup without an explicit Coop adapter is refused before it claims custody" do
    # A missing adapter used to fall back to the local Unix-socket client, which
    # is eval-only and left the release: cleanup must refuse to run rather than
    # claim a session and fail at its first Coop call.
    assert Dispatcher.settings(client: :client, worker_ref: "cleanup:no-adapter") ==
             {:error, {:invalid_retention_dispatcher, :options}}

    assert Dispatcher.settings(api: nil, client: :client, worker_ref: "cleanup:no-adapter") ==
             {:error, {:invalid_retention_dispatcher, :options}}

    assert Dispatcher.settings(
             api: FakeAPI,
             client: :client,
             learning_api: nil,
             worker_ref: "cleanup:no-adapter"
           ) == {:error, {:invalid_retention_dispatcher, :options}}

    assert {:ok, %{api: FakeAPI, learning_api: FakeAPI}} =
             Dispatcher.settings(api: FakeAPI, client: :client, worker_ref: "cleanup:adapter")

    claim = %{lease_ref: "lease", session: %Session{cleanup_status: :active}}

    assert Executor.run(claim, client: :unused) ==
             {:error, {:invalid_retention_executor, :options}}

    assert Executor.run(claim, api: nil, client: :unused) ==
             {:error, {:invalid_retention_executor, :options}}
  end

  defp run(api, worker_ref) do
    options =
      [
        api: FakeAPI,
        client: api,
        closed_session_grace_seconds: 0,
        lease_seconds: 60,
        max_attempts: 8,
        retry_base_seconds: 1,
        retry_max_seconds: 60,
        worker_ref: worker_ref
      ]

    case Dispatcher.run_once(options) do
      {:ok, {:executed, %{phase: :grace}}} ->
        Dispatcher.run_once(Keyword.put(options, :worker_ref, worker_ref <> ":after-grace"))

      outcome ->
        outcome
    end
  end

  defp run_pass(api, worker_ref, overrides \\ []) do
    Dispatcher.run_pass(
      Keyword.merge(
        [
          api: FakeAPI,
          batch_limit: 25,
          batch_seconds: 30,
          client: api,
          closed_session_grace_seconds: 0,
          lease_seconds: 60,
          max_attempts: 8,
          retained_recheck_seconds: 21_600,
          retry_base_seconds: 1,
          retry_max_seconds: 60,
          worker_ref: worker_ref
        ],
        overrides
      )
    )
  end

  defp place!(session, worker_id) do
    assert {:ok, _worker} =
             CoopWorkers.authorize(
               worker_id,
               "workspace-retention",
               digest(worker_id)
             )

    now = DateTime.utc_now()
    requirements = %{"workspace_ref" => "workspace-retention"}

    # Structural fixture: the durable record of which worker still owns the fork.
    Repo.insert!(%Placement{
      episode_id: session.episode_id,
      generation: 1,
      id: Ecto.UUID.generate(),
      inserted_at: now,
      lease_expires_at: DateTime.add(now, 3_600, :second),
      lease_ref: "placement-lease:#{session.id}",
      requirements: requirements,
      requirements_fingerprint: CanonicalJSON.digest(requirements),
      session_id: session.id,
      state: :retired,
      updated_at: now,
      worker_id: worker_id
    })
  end

  defp run_raising(exception, worker_ref) do
    options = [
      api: __MODULE__.RaisingAPI,
      client: exception,
      closed_session_grace_seconds: 0,
      lease_seconds: 60,
      max_attempts: 8,
      retry_base_seconds: 1,
      retry_max_seconds: 60,
      worker_ref: worker_ref
    ]

    case Dispatcher.run_once(options) do
      {:ok, {:executed, %{phase: :grace}}} ->
        Dispatcher.run_once(Keyword.put(options, :worker_ref, worker_ref <> ":after-grace"))

      outcome ->
        outcome
    end
  end

  defp run_returning(reason, worker_ref) do
    Dispatcher.run_once(
      api: FakeAPI,
      client: {:error, reason},
      closed_session_grace_seconds: 0,
      executor: __MODULE__.ReturningExecutor,
      lease_seconds: 60,
      max_attempts: 8,
      retry_base_seconds: 1,
      retry_max_seconds: 60,
      worker_ref: worker_ref
    )
  end

  # A Coop client that raises `client`, as a client with a bug, or one whose
  # database is down, would.
  defmodule RaisingAPI do
    @moduledoc false
    def get_session(exception, _session_id), do: raise(exception)
    def close_session(exception, _session_id, _key, _revision), do: raise(exception)
    def plan_discard(exception, _id, _key, _revision, _dirty, _unmerged), do: raise(exception)
    def discard_session(exception, _session_id, _key, _plan), do: raise(exception)
  end

  defmodule ReturningExecutor do
    @moduledoc false

    # The dispatcher runs the executor in the calling test process, so the test
    # can check which session a case actually reached before it reads any row.
    def run(claim, options) do
      send(self(), {:cleanup_claimed, claim.session.id})
      Keyword.fetch!(options, :client)
    end
  end

  defp assert_claimed!(session) do
    assert_received {:cleanup_claimed, claimed_id}

    assert claimed_id == session.id,
           "the dispatcher reached session #{claimed_id}, not #{session.id} created by this case"
  end

  defp cleanup_eligible_at(session_id) do
    Repo.now!()
    |> Ryker.Retention.Cleanup.Query.eligible()
    |> Session.Query.by_id(session_id)
    |> Ryker.Retention.Cleanup.Query.select_eligible_summary()
    |> Repo.one()
    |> Map.fetch!(:oldest)
    |> Ryker.UTCDateTime.to_utc()
  end

  defp terminal_session!(suffix) do
    id = Ecto.UUID.generate()
    key = "retention-dispatch:#{suffix}:#{id}"
    turn_ref = "turn:#{suffix}:#{id}"

    assert {:ok, _transition} =
             Episodes.apply(
               EpisodeFixtures.admit_input(%{
                 episode_id: id,
                 episode_key: key,
                 native_input_id: "source:#{suffix}:#{id}",
                 occurred_at: @now,
                 turn_ref: turn_ref
               })
             )

    assert {:ok, session} =
             WorkSessions.pin_episode(id, "work-read-only", String.duplicate("a", 64),
               repository_ref: "ryker"
             )

    session =
      session
      |> WorkerJob.pin!()
      |> Ecto.Changeset.change(coop_session_id: "remote:#{suffix}:#{id}")
      |> Repo.update!()

    assert {:ok, _transition} =
             Episodes.apply(
               EpisodeFixtures.cancel_episode(%{
                 cancel_ref: "cancel:#{suffix}:#{id}",
                 episode_key: key,
                 expected_owner: %{kind: :turn, ref: turn_ref},
                 occurred_at: DateTime.add(@now, 1, :second)
               })
             )

    session
  end

  defp untouched_review!(suffix) do
    fixture = File.read!("test/fixtures/retention/unchanged_review.json") |> Jason.decode!()
    session = terminal_session!(suffix)

    job =
      session.worker_job_document
      |> Map.put("repository_read_only", true)
      |> put_in(["source", "binding"], fixture["source_binding"])

    session =
      session
      |> Ecto.Changeset.change(
        repository_source: fixture["source_binding"]["requested"],
        worker_job_document: job,
        worker_job_digest: CanonicalJSON.worker_digest(job)
      )
      |> Repo.update!()

    {session, fixture["workspace"]}
  end

  defp remote_session(session) do
    %{
      "external_ref" => Session.coop_task_ref(session),
      "id" => session.coop_session_id,
      "job_ref" => session.external_ref,
      "job_digest" => session.worker_job_digest,
      "revision" => 7,
      "state" => "open"
    }
  end

  defp workspace(overrides) do
    Map.merge(
      %{
        "branch" => "coop/session",
        "dirty" => false,
        "head" => String.duplicate("a", 40),
        "running" => false,
        "status_digest" => String.duplicate("b", 64),
        "unmerged" => false
      },
      overrides
    )
  end

  defp make_due!(session_id) do
    {1, nil} =
      Repo.update_all(
        from(session in Session, where: session.id == ^session_id),
        set: [
          cleanup_lease_expires_at: ~U[2000-01-01 00:00:00.000000Z],
          cleanup_next_attempt_at: ~U[2000-01-01 00:00:00.000000Z]
        ]
      )
  end

  defp heartbeat!(worker_id) do
    # Structural fixture: the durable heartbeat that proves the worker is back.
    {1, nil} =
      Repo.update_all(
        from(worker in Ryker.CoopFleet.Worker, where: worker.id == ^worker_id),
        # A worker's report is stamped by the database clock, as the fleet
        # control plane stamps it; the host clock ran ~5 ms behind it here
        # and made the report look older than the deferral it answers.
        set: [last_seen_at: Repo.now!()]
      )
  end

  defp make_recheck_due!(session_id) do
    {1, nil} =
      Repo.update_all(
        from(session in Session, where: session.id == ^session_id),
        set: [cleanup_next_attempt_at: ~U[2000-01-01 00:00:00.000000Z]]
      )
  end

  defp stop_cleanup!(session_id) do
    session = Repo.get!(Session, session_id)
    session |> Ecto.Changeset.change(cleanup_status: :blocked) |> Repo.update!()
  end
end
