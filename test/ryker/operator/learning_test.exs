defmodule Ryker.Operator.LearningTest do
  use Ryker.DataCase, async: false
  alias Ryker.Config
  alias Ryker.Fixtures.Learning, as: Fixtures
  alias Ryker.Inspectors
  alias Ryker.Learning
  alias Ryker.Learning.{Batch, Batches, InputMembership}
  alias Ryker.Learning.LearningRun
  alias Ryker.Operator.Learning, as: LearningOperator

  @settings %{
    policy: "recorded-read-only-policy",
    policy_digest: String.duplicate("a", 64),
    quiet_seconds: 0,
    maximum_delay_seconds: 60,
    lease_seconds: 300,
    batch_size: 16
  }

  setup do
    configure_policy(@settings)

    :ok
  end

  @tag :policy_recovery
  test "explicit retry uses the current policy without rewriting old attempts or replenishing their budget" do
    # Three deployed batches exhausted nine starts on an unavailable account;
    # changing the configured account could not recover any of them with Retry.
    inputs!()

    for _ <- 1..3 do
      assert {:ok, claim} = Batches.claim("operator-test", @settings)
      assert {:ok, run} = Batches.prepare(claim)
      assert {:ok, _} = Batches.begin_execution(claim, run.id)
      reject_and_stop(run, claim)
      assert {:ok, _} = Batches.release(claim, :invalid_learning_result, 0)
    end

    [before] = Repo.all(Batch)
    attempts = Repo.all(LearningRun)

    selected = %{
      @settings
      | policy: "available-account",
        policy_digest: String.duplicate("b", 64)
    }

    configure_policy(selected)

    assert {:ok, receipt} =
             LearningOperator.retry(before.id, 0, "operator:andrew", "retry:current-policy")

    after_retry = Repo.get!(Batch, before.id)
    assert after_retry.policy == selected.policy
    assert after_retry.policy_digest == selected.policy_digest

    assert {after_retry.start_count, after_retry.start_limit, after_retry.budget_version} ==
             {3, 4, 1}

    assert Repo.all(LearningRun) == attempts
    assert Batches.fetch_latest(before.id) == {:error, :not_found}
    assert receipt.outcome["policy"] == selected.policy
    assert receipt.outcome["policy_digest"] == selected.policy_digest
    assert audit = Inspectors.operator_action("retry:current-policy")
    assert audit.previous["policy"] == @settings.policy
    assert audit.previous["policy_digest"] == @settings.policy_digest

    # A lost-response replay returns the first grant even after another config change.
    configure_policy(%{
      selected
      | policy: "later-account",
        policy_digest: String.duplicate("c", 64)
    })

    assert {:ok, duplicate} =
             LearningOperator.retry(before.id, 0, "operator:andrew", "retry:current-policy")

    assert duplicate.status == :duplicate
    assert duplicate.outcome == receipt.outcome
    assert Repo.get!(Batch, before.id) == after_retry

    assert {:ok, claim} = Batches.claim("operator-test", selected)
    assert {:ok, next} = Batches.prepare(claim)
    assert next.policy == selected.policy
    assert next.policy_digest == selected.policy_digest
    refute next.id in Enum.map(attempts, & &1.id)
    assert {:ok, _} = Batches.begin_execution(claim, next.id)
    assert Repo.get!(Batch, before.id).start_count == 4
  end

  for {configuration, error} <- [
        {nil, :learning_disabled},
        {%{}, :learning_configuration_invalid}
      ] do
    @tag :policy_recovery
    test "retry cannot grant work under unavailable current configuration: #{error}" do
      inputs!()
      assert {:ok, claim} = Batches.claim("operator-test", @settings)
      assert {:ok, before} = Batches.finish(claim, :deferred, "learning_capacity_exceeded")
      members = Repo.all(InputMembership)
      Config.put_override(:learning, unquote(Macro.escape(configuration)))

      assert {:error, unquote(error)} =
               LearningOperator.retry(before.id, 0, "operator:andrew", "retry:unconfigured")

      assert Repo.get!(Batch, before.id) == before
      assert Repo.all(InputMembership) == members
      assert Repo.aggregate(Ryker.Operator.Action, :count) == 0
    end
  end

  # A legacy batch's generic error hid two rate-limited starts, including a manual retry.
  test "granting another start honors the cooldown proven by the previous worker receipt" do
    inputs!()
    assert {:ok, claim} = Batches.claim("operator-quota", @settings)
    assert {:ok, run} = Batches.prepare(claim)
    assert {:ok, _} = Batches.begin_execution(claim, run.id)
    stopped = Repo.now!()

    receipt = %{
      "kind" => "terminal_turn",
      "state" => "failed",
      "failure" => %{"state" => "failed", "error_code" => "rate_limited"}
    }

    Repo.update!(
      Ecto.Changeset.change(run,
        status: :rejected,
        error_code: "learning_provider_failed",
        remote_stopped_at: stopped,
        stop_receipt: receipt
      )
    )

    assert {:ok, _} = Batches.release(claim, :learning_provider_failed, 0)
    batch = Repo.get!(Batch, claim.batch.id)

    Repo.update!(
      Ecto.Changeset.change(batch,
        status: :deferred,
        error_code: "learning_retry_exhausted",
        start_limit: 1
      )
    )

    assert {:ok, _receipt} =
             LearningOperator.retry(batch.id, 0, "operator:local", "learning-retry:quota")

    queued = Repo.get!(Batch, batch.id)
    assert queued.next_attempt_at == DateTime.add(stopped, 10, :minute)
    assert {queued.start_count, queued.start_limit} == {1, 2}
    assert Batches.claim("operator-quota", @settings) == {:ok, :idle}
  end

  test "audited retry grants one extra start without resetting spent starts or duplicating the grant" do
    inputs!()

    for _ <- 1..3 do
      assert {:ok, claim} = Batches.claim("operator-test", @settings)
      assert {:ok, run} = Batches.prepare(claim)
      assert {:ok, _} = Batches.begin_execution(claim, run.id)
      reject_and_stop(run, claim)
      assert {:ok, _} = Batches.release(claim, :invalid_learning_result, 0)
    end

    [batch] = Repo.all(Batch)
    assert batch.status == :deferred
    assert batch.start_count == 3

    assert {:ok, receipt} =
             LearningOperator.retry(batch.id, 0, "operator:andrew", "learning-retry:first")

    assert receipt.outcome["start_count"] == 3
    assert receipt.outcome["start_limit"] == 4

    assert {:ok, duplicate} =
             LearningOperator.retry(batch.id, 0, "operator:andrew", "learning-retry:first")

    assert duplicate.status == :duplicate
    assert duplicate.outcome == receipt.outcome

    assert LearningOperator.retry(batch.id, 0, "operator:andrew", "learning-retry:stale-form") ==
             {:error, :learning_retry_conflict}

    assert Repo.aggregate(Ryker.Operator.Action, :count) == 1

    assert {:ok, claim} = Batches.claim("operator-test", @settings)
    assert {:ok, run} = Batches.prepare(claim)
    assert run.generation == 4
    assert {:ok, _} = Batches.begin_execution(claim, run.id)
    assert Repo.get!(Batch, batch.id).start_count == 4
    reject_and_stop(run, claim)
    assert {:ok, terminal} = Batches.release(claim, :invalid_learning_result, 0)
    assert terminal.status == :deferred
    assert terminal.error_code == "learning_retry_exhausted"
    assert Batches.claim("operator-test", @settings) == {:ok, :idle}
  end

  test "operator retry cannot buy a second turn while remote custody is unresolved" do
    inputs!()
    assert {:ok, claim} = Batches.claim("operator-test", @settings)
    assert {:ok, run} = Batches.prepare(claim)
    assert {:ok, _} = Batches.begin_execution(claim, run.id)
    assert {:ok, _} = Batches.release(claim, :learning_remote_unresolved, 0)

    assert LearningOperator.retry(claim.batch.id, 0, "operator:andrew", "learning-retry:unsafe") ==
             {:error, :learning_remote_outstanding}

    assert Repo.aggregate(Ryker.Operator.Action, :count) == 0
    assert Repo.get!(Batch, claim.batch.id).start_limit == 3
  end

  @tag :recovery
  test "withdrawal of every source rejects a grant before changing membership or recording success" do
    entries = inputs!()
    assert {:ok, claim} = Batches.claim("operator-test", @settings)
    assert {:ok, _} = Batches.finish(claim, :deferred, "learning_capacity_exceeded")

    Enum.each(entries, fn entry ->
      Repo.update!(
        Ecto.Changeset.change(entry,
          content: %{"retention" => "pruned"},
          operational_pruned_at: DateTime.utc_now()
        )
      )
    end)

    assert LearningOperator.retry(
             claim.batch.id,
             0,
             "operator:andrew",
             "learning-retry:withdrawn"
           ) == {:error, :learning_source_stale}

    assert Repo.aggregate(Ryker.Operator.Action, :count) == 0
    assert Repo.get!(Batch, claim.batch.id).status == :deferred
    assert Repo.get!(Batch, claim.batch.id).start_limit == 3
  end

  for retired_before_retry <- [true, false] do
    @tag :recovery
    test "retry reopens only learnable siblings when invalid membership was already retired: #{retired_before_retry}" do
      # A source-unavailable member must neither block the surviving input's
      # explicit grant nor be resurrected by resetting every terminal reason.
      [invalid, survivor] = inputs!()
      assert {:ok, claim} = Batches.claim("mixed-source-retry", @settings)
      assert {:ok, _} = Batches.finish(claim, :deferred, "learning_capacity_exceeded")
      Repo.update!(Ecto.Changeset.change(invalid, operational_pruned_at: DateTime.utc_now()))

      if unquote(retired_before_retry) do
        invalid.id
        |> then(&Repo.get!(InputMembership, &1))
        |> Ecto.Changeset.change(terminal_reason: "source_unavailable")
        |> Repo.update!()
      end

      assert {:ok, receipt} =
               LearningOperator.retry(
                 claim.batch.id,
                 0,
                 "operator:andrew",
                 "learning-retry:survivor"
               )

      assert receipt.outcome["start_count"] == 0
      assert receipt.outcome["start_limit"] == 1
      assert Repo.get!(InputMembership, invalid.id).terminal_reason == "source_unavailable"
      assert Repo.get!(InputMembership, survivor.id).terminal_reason == nil
      assert {:ok, reopened} = Batches.claim("retry-survivor", @settings)
      assert Enum.map(reopened.inputs, & &1.id) == [survivor.id]
      assert reopened.batch.id == claim.batch.id
      assert {:ok, run} = Batches.prepare(reopened)
      assert {:ok, _} = Batches.begin_execution(reopened, run.id)
      assert Repo.get!(Batch, claim.batch.id).start_count == 1
    end
  end

  test "retrying an early deferral permits one start, not the old unused allowance plus another" do
    inputs!()
    assert {:ok, claim} = Batches.claim("operator-test", @settings)
    assert {:ok, run} = Batches.prepare(claim)
    assert {:ok, _} = Batches.begin_execution(claim, run.id)
    reject_and_stop(run, claim)
    assert {:ok, _} = Batches.release(claim, :knowledge_target_unavailable, 0)

    assert {:ok, receipt} =
             LearningOperator.retry(claim.batch.id, 0, "operator:andrew", "learning-retry:early")

    assert receipt.outcome["start_count"] == 1
    assert receipt.outcome["start_limit"] == 2
    assert receipt.outcome["budget_version"] == 1
    assert {:ok, claim} = Batches.claim("operator-test", @settings)
    assert {:ok, run} = Batches.prepare(claim)
    assert {:ok, _} = Batches.begin_execution(claim, run.id)
    reject_and_stop(run, claim)

    assert {:ok, %{status: :deferred, start_count: 2}} =
             Batches.release(claim, :invalid_learning_result, 0)
  end

  defp reject_and_stop(run, claim) do
    # Reuse the harvested invalid public response; this is transport custody
    # coverage, not an invented answer presented as model evaluation evidence.
    body =
      "testdata/learning/retained-output-contract-failure.json"
      |> File.read!()
      |> Jason.decode!()
      |> Map.fetch!("public_responses")
      |> hd()
      |> Map.fetch!("text")

    assert Fixtures.accept(run.id, body, %{}) == {:error, :invalid_learning_result}

    assert {:ok, _} =
             Learning.record_stop(
               run.id,
               %{
                 "id" => "host-contract-turn:#{run.id}",
                 "session_id" => "host-contract-session:#{run.id}",
                 "state" => "cancelled"
               },
               claim
             )
  end

  defp inputs! do
    entries = Fixtures.inputs!()
    %{rows: [[now]]} = Repo.query!("SELECT clock_timestamp()")
    Repo.update_all(Ryker.Ingress.Inbox.Entry, set: [inserted_at: now, updated_at: now])
    entries
  end

  defp configure_policy(settings) do
    Config.put_override(:learning, %{
      api: __MODULE__,
      client: %{},
      worker_ref: "operator-test",
      policy: settings.policy,
      policy_digest: settings.policy_digest
    })
  end
end
