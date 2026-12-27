defmodule Ryker.Learning.DeferredRecoveryTest do
  use Ryker.DataCase, async: false
  alias Ryker.CanonicalJSON
  alias Ryker.Crypto
  alias Ryker.Fixtures.Learning, as: Fixtures
  alias Ryker.Ingress.Inbox.Entry
  alias Ryker.Knowledge.KnowledgeRevision
  alias Ryker.Learning
  alias Ryker.Learning.{Batch, Batches, Dispatcher, FleetSession, InputMembership, LearningRun}
  alias Ryker.Repo

  @settings %{
    policy: "recorded-read-only-policy",
    policy_digest: String.duplicate("a", 64),
    worker_ref: "learning-recovery",
    lease_seconds: 300,
    quiet_seconds: 0,
    maximum_delay_seconds: 60,
    batch_size: 16,
    step_delay_seconds: 1
  }

  # Five batches spent fifteen starts on the same summary and JSON errors.
  # A new corrective instruction warrants one bounded try, never a reset.
  test "a changed correction gets one fresh start on the retained inputs after cooldown" do
    {batch, runs} = exhaust!([:contract, :contract, :contract])
    assert Batches.claim("before-cooldown", @settings) == {:ok, :idle}
    due!(batch)
    assert {:ok, %{batch: recovered} = claim} = Batches.claim("recovery", @settings)
    assert recovered.id == batch.id
    assert recovered.start_count == 3
    assert recovered.start_limit == 4
    assert recovered.budget_version == 1
    assert Batches.claim("duplicate", @settings) == {:ok, :idle}
    assert {:ok, fresh} = Batches.prepare(claim)
    assert fresh.inputs == hd(runs).inputs
    assert fresh.prompt =~ "one short sentence"
    assert {:ok, _} = Batches.begin_execution(claim, fresh.id)
    stop!(claim, fresh, :contract)
    due!(batch)
    assert Batches.claim("restart", @settings) == {:ok, :idle}
    assert Repo.get!(Batch, batch.id).start_count == 4
    assert Enum.map(runs, &Repo.get!(LearningRun, &1.id)) == runs
  end

  # Two completed validations timed out before application. Subsequent
  # unsubmitted starts and a cancelled turn obscured the earlier receipt.
  test "an earlier accepted judgment applies once locally after later attempts stopped" do
    {batch, [accepted | _] = runs} = exhaust!([:accepted, :unsubmitted, :cancelled])
    due!(batch)
    assert {:ok, %{status: :applied} = saved} = Dispatcher.run_once(@settings)
    assert saved.start_count == 3
    assert saved.start_limit == 3
    assert [revision] = Repo.all(KnowledgeRevision)
    assert revision.source_result_ref == "learning:#{accepted.id}:#{accepted.result_sha256}"
    assert Dispatcher.run_once(@settings) == {:ok, :idle}
    assert Repo.aggregate(LearningRun, :count) == 3
    assert Enum.map(runs, &Repo.get!(LearningRun, &1.id)) == runs
    assert Repo.aggregate(KnowledgeRevision, :count) == 1
  end

  # Two stale topic checks followed by one confirmed cancellation exhausted
  # a batch before phase clocks and shared topic reads shipped.
  test "only a confirmed stop permits a fresh judgment after the old execution clock expired" do
    {batch, runs} = exhaust!([:stale, :stale, :cancelled])
    due!(batch)
    assert {:ok, %{batch: recovered} = claim} = Batches.claim("recovery", @settings)
    assert recovered.start_count == 3
    assert recovered.start_limit == 4
    assert {:ok, fresh} = Batches.prepare(claim)
    refute fresh.id in Enum.map(runs, & &1.id)
    assert {:ok, _} = Batches.begin_execution(claim, fresh.id)
    assert Repo.get!(Batch, batch.id).start_count == 4
  end

  test "a missing terminal turn proof cannot buy another start" do
    {batch, [first | _]} = exhaust!([:stale, :stale, :cancelled])
    due!(batch)
    Repo.update!(Ecto.Changeset.change(first, stop_receipt: nil, remote_stopped_at: nil))
    # Unsettled work can only be claimed for existing reconciliation.
    assert {:ok, %{batch: held}} = Batches.claim("reconcile", @settings)
    assert held.start_limit == 3
    assert held.budget_version == 0
    assert {:ok, %{id: id}} = Batches.fetch_outstanding(batch.id)
    assert id == first.id
  end

  test "already corrected prompts never buy another host start" do
    {batch, _} = exhaust!([:corrected, :corrected, :corrected])
    due!(batch)
    assert Dispatcher.run_once(@settings) == {:ok, :idle}
    assert Repo.get!(Batch, batch.id).start_limit == 3
  end

  test "one scope cannot grant recovery while a newer batch still owns it" do
    {batch, _} = exhaust!([:contract, :contract, :contract])
    due!(batch)
    [_, reply | _] = fixture("retained-draft-keep-thread")["inputs"]
    entry = Fixtures.retained_input!(reply, @settings)
    Fixtures.normalize_queue_timestamps!([entry])
    assert {:ok, %{batch: current} = claim} = Batches.claim("new-message", @settings)
    refute current.id == batch.id
    assert Batches.claim("recovery", @settings) == {:ok, :idle}
    assert {:ok, _} = Batches.finish(claim, :no_change)
    assert {:ok, %{batch: recovered}} = Batches.claim("recovery", @settings)
    assert recovered.id == batch.id
  end

  test "changed topics force a fresh check before applying an old judgment" do
    {batch, [original | _]} = exhaust!([:accepted, :unsubmitted, :unsubmitted])
    [_, reply | _] = fixture("retained-draft-keep-thread")["inputs"]
    entry = Fixtures.retained_input!(reply, @settings)
    Fixtures.normalize_queue_timestamps!([entry])
    due!(batch)
    assert {:ok, %{batch: active} = claim} = Batches.claim("new-message", @settings)
    refute active.id == batch.id
    assert {:ok, newer} = Batches.prepare(claim)
    assert {:ok, _} = Batches.begin_execution(claim, newer.id)
    # Structural race on the recorded thread, rebind the topic to its reply.
    result = fixture("recorded-draft-retention-create")["result"]
    body = put_in(result, ["updates", Access.at(0), "source_input_ids"], [entry.id])
    assert {:ok, _} = Fixtures.accept(newer.id, Jason.encode!(body), %{})
    assert {:ok, _} = Batches.finish(claim, :applied)
    due!(batch)

    assert {:ok, %{status: :queued, start_limit: 4, start_count: 3}} =
             Dispatcher.run_once(@settings)

    assert Repo.aggregate(KnowledgeRevision, :count) == 1
    assert Repo.get!(LearningRun, original.id) == original
  end

  test "an operator drop is final even after the original cooldown" do
    {batch, _} = exhaust!([:contract, :contract, :contract])

    assert {:ok, {:ok, _}} =
             Repo.transaction(fn ->
               Batches.drop_in_transaction(batch.id, batch.budget_version)
             end)

    assert Dispatcher.run_once(@settings) == {:ok, :idle}
    assert Repo.get!(Batch, batch.id).status == :dropped
  end

  test "a forgotten input blocks a saved result without purchasing another start" do
    {batch, _} = exhaust!([:accepted, :unsubmitted, :unsubmitted])
    due!(batch)
    Repo.update_all(Entry, set: [operational_pruned_at: Repo.now!()])
    assert Dispatcher.run_once(@settings) == {:ok, :idle}
    assert Repo.get!(Batch, batch.id).start_limit == 3
    assert Repo.get!(Batch, batch.id).status == :deferred
    assert Repo.one(InputMembership).terminal_reason == "learning_retry_exhausted"
    assert Repo.aggregate(KnowledgeRevision, :count) == 0
  end

  test "a fourth paid start is refused for a missing or conflicting receipt" do
    {batch, [accepted | _]} = exhaust!([:accepted, :unsubmitted, :cancelled])
    due!(batch)
    invalid = Map.put(accepted.validation_receipt, "id", "another-turn")
    Repo.update!(Ecto.Changeset.change(accepted, validation_receipt: invalid))
    assert Dispatcher.run_once(@settings) == {:ok, :idle}
    assert Repo.get!(Batch, batch.id).start_limit == 3
    assert Repo.aggregate(KnowledgeRevision, :count) == 0
  end

  defp exhaust!(attempts) do
    [source | _] = fixture("retained-draft-keep-thread")["inputs"]
    entry = Fixtures.retained_input!(source, @settings)
    Fixtures.normalize_queue_timestamps!([entry])

    runs =
      for type <- attempts do
        assert {:ok, %{batch: _} = claim} = Batches.claim("previous-release", @settings)
        assert {:ok, run} = Batches.prepare(claim)
        assert {:ok, started} = Batches.begin_execution(claim, run.id)
        stop!(claim, started, type)
        Repo.get!(LearningRun, run.id)
      end

    assert [%{status: :deferred, error_code: "learning_retry_exhausted"} = batch] =
             Repo.all(Batch)

    {batch, runs}
  end

  defp stop!(claim, run, type) do
    session = "host-contract-session:#{run.id}"
    turn = "host-contract-turn:#{run.id}"
    assert {:ok, _} = FleetSession.ensure(run)
    assert {:ok, _} = FleetSession.bind(run, session)
    reason = if type == :stale, do: :learning_context_stale, else: :learning_execution_timeout

    if type == :unsubmitted do
      assert {:ok, _} = Learning.end_attempt(run.id, reason, claim)
      assert {:ok, _} = Learning.record_unsubmitted_stop(run.id, session, claim)
    else
      assert {:ok, _} = Learning.freeze_submit(run.id, 1, claim)
      assert {:ok, bound} = Learning.bind_turn(run.id, session, turn, claim)
      identity = %{"id" => turn, "session_id" => session}
      finish!(type, claim, bound, identity, reason)
    end

    code = if type in [:contract, :corrected], do: :output_contract_failed, else: reason
    assert {:ok, batch} = Batches.release(claim, code, 0)
    if batch.status == :queued, do: due!(batch)
  end

  defp finish!(type, claim, run, identity, _) when type in [:contract, :corrected] do
    fixture = fixture("retained-output-contract-failure")
    old = Jason.decode!(fixture["learning_run"]["prompt"])
    prompt = Jason.decode!(run.prompt) |> Map.put("instructions", old["instructions"])
    prompt = prompt |> Map.delete("previous_attempt_error") |> Jason.encode!()
    prompt = if type == :corrected, do: run.prompt, else: prompt
    hash = CanonicalJSON.digest(prompt)
    Repo.update!(Ecto.Changeset.change(run, prompt: prompt, prompt_sha256: hash))

    receipt =
      fixture["remote_error"]
      |> Map.take(~w(state error_code finished_at))
      |> Map.merge(%{
        "session_id" => identity["session_id"],
        "turn_id" => identity["id"],
        "target" => "host-contract-test-provider",
        "prompt_sha256" => hash
      })

    assert {:ok, _} = Learning.fail(run.id, :output_contract_failed, receipt, claim)
  end

  defp finish!(:accepted, claim, run, identity, reason) do
    body = Jason.encode!(fixture("recorded-draft-retention-create")["result"])
    sha = Crypto.sha256_hex(body)

    candidate =
      Map.put(identity, "candidate", %{"message" => body, "sha256" => sha, "attempt" => 1})

    completed =
      Map.merge(identity, %{
        "state" => "completed",
        "assistant_message" => body,
        "validation_attempt" => 1,
        "validation_candidate_sha256" => sha,
        "validation_receipt" => "host-contract-validation"
      })

    assert {:ok, _} = Learning.record_candidate(run.id, candidate, %{}, claim)
    assert {:ok, _} = Learning.check_candidate(run.id, claim)
    assert {:ok, _} = Learning.confirm_candidate(run.id, completed, claim)
    assert {:ok, _} = Learning.end_attempt(run.id, reason, claim)
  end

  defp finish!(_, claim, run, identity, reason) do
    assert {:ok, _} = Learning.end_attempt(run.id, reason, claim)
    assert {:ok, _} = Learning.record_stop(run.id, Map.put(identity, "state", "cancelled"), claim)
  end

  defp due!(batch) do
    Repo.update_all(Batch.Query.by_id(batch.id),
      set: [next_attempt_at: DateTime.add(Repo.now!(), -1)]
    )
  end

  defp fixture(name), do: "testdata/learning/#{name}.json" |> File.read!() |> Jason.decode!()
end
