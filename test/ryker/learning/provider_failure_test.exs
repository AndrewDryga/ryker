defmodule Ryker.Learning.ProviderFailureTest do
  use Ryker.DataCase, async: false
  import Ecto.Query
  alias Ryker.Fixtures.Learning, as: Fixtures
  alias Ryker.Knowledge.KnowledgeRevision
  alias Ryker.Learning.{Batch, Dispatcher}
  alias Ryker.Learning.LearningRun
  alias Ryker.TestSupport.FakeCoopAPI

  defmodule API do
    alias Ryker.TestSupport.FakeCoopAPI, as: Fake

    defdelegate operation_by_key(client, key), to: Fake
    defdelegate get_session(client, id), to: Fake
    defdelegate get_turn(client, sid, tid), to: Fake

    def create_session(client, key, policy, ref, source) do
      Agent.update(client, fn state ->
        session = Map.put(state.session, "id", "host-contract-session:#{ref}")
        %{state | session: session}
      end)

      Fake.create_session(client, key, policy, ref, source)
    end

    def submit_frozen_turn(client, sid, key, revision, submission, nil, []) do
      Agent.update(client, &%{&1 | failed_turn_key: nil})

      {:ok, %{"turn" => identities}} =
        Fake.submit_turn(
          client,
          sid,
          key,
          revision,
          submission["prompt"],
          submission["output_schema"]
        )

      # Captured terminal failure, with only native identities remapped to the
      # current host custody. No candidate or successful model answer is invented.
      turn =
        Map.merge(Fake.state(client).terminal_fixture, Map.take(identities, ~w(id session_id)))

      Agent.update(client, &%{&1 | turn: turn})
      {:ok, %{"turn" => turn}}
    end
  end

  @settings %{
    policy: "recorded-read-only-policy",
    policy_digest: String.duplicate("a", 64),
    worker_ref: "learning-failure-test",
    quiet_seconds: 0,
    maximum_delay_seconds: 60,
    lease_seconds: 300,
    batch_size: 16,
    step_delay_seconds: 0,
    execution_timeout_seconds: 600,
    api: API
  }

  # The tenant install's learning batches spent all three starts within a minute on 2026-10-17:
  # each turn failed about twenty seconds in with the adapter's bare "Internal error" while the
  # host's network was failing, the batch started again two seconds later, and two batches then
  # waited for a person to press retry. The turn below is that failure as the worker recorded it.
  test "a batch whose turn failed on something that passes waits longer before each next start" do
    _entries = Fixtures.inputs!() |> Fixtures.normalize_queue_timestamps!()

    terminal = %{
      "id" => "turn_recorded",
      "session_id" => "remote_recorded",
      "state" => "failed",
      "stop_reason" => "error",
      "error_code" => "acp_protocol_error",
      "error_detail" => "ACP request was rejected: Internal error",
      "queued_at" => "2026-10-17T16:22:21.000000Z",
      "started_at" => "2026-10-17T16:22:21.000000Z",
      "finished_at" => "2026-10-17T16:22:43.683306Z"
    }

    {:ok, fake} = FakeCoopAPI.start_link([], fail_first_turn: true)

    Agent.update(fake, fn state ->
      state
      |> Map.put(:terminal_fixture, terminal)
      |> put_in([:session, "target"], "host-contract-test-provider")
    end)

    settings = Map.put(@settings, :client, fake)

    assert {:ok, %{status: :queued, start_count: 1} = waiting} = Dispatcher.run_once(settings)
    assert DateTime.diff(waiting.next_attempt_at, Repo.now!()) in 50..60
    assert Dispatcher.run_once(settings) == {:ok, :idle}

    Repo.update_all(Batch, set: [next_attempt_at: DateTime.add(Repo.now!(), -1, :second)])
    assert {:ok, %{status: :queued, start_count: 2} = waiting} = Dispatcher.run_once(settings)
    assert DateTime.diff(waiting.next_attempt_at, Repo.now!()) in 110..120

    Repo.update_all(Batch, set: [next_attempt_at: DateTime.add(Repo.now!(), -1, :second)])

    assert {:ok, %{status: :deferred, start_count: 3, start_limit: 3}} =
             Dispatcher.run_once(settings)

    assert FakeCoopAPI.state(fake).submit_count == 3
  end

  test "real dispatcher contract exhaustion corrects the next prompt without renewing its budget" do
    # Retained replay batch 371 exhausted three provider contract attempts. A
    # test-only failure recorder hid the live executor's generic error mapping,
    # buying identical blind retries despite the static correction being tested.
    _entries = Fixtures.inputs!() |> Fixtures.normalize_queue_timestamps!()

    terminal =
      "testdata/learning/retained-output-contract-failure.json"
      |> File.read!()
      |> Jason.decode!()
      |> Map.fetch!("remote_error")

    {:ok, fake} = FakeCoopAPI.start_link([], fail_first_turn: true)

    Agent.update(fake, fn state ->
      state
      |> Map.put(:terminal_fixture, terminal)
      |> put_in([:session, "target"], "host-contract-test-provider")
    end)

    settings = Map.put(@settings, :client, fake)
    assert {:ok, %{status: :queued, start_count: 1}} = Dispatcher.run_once(settings)
    assert {:ok, %{status: :queued, start_count: 2}} = Dispatcher.run_once(settings)

    [first, second] = Repo.all(from(r in LearningRun, order_by: [asc: r.generation]))
    feedback = Jason.decode!(second.prompt)["previous_attempt_error"]

    assert is_map(feedback),
           "the live retry must receive the retained contract-failure correction"

    assert feedback["code"] == "output_contract_failed"
    assert feedback["instruction"] =~ "one JSON object matching the attached schema"
    assert feedback["instruction"] =~ "exact offered IDs in source_input_ids"
    assert feedback["instruction"] =~ "empty updates list"
    assert first.error_code == "output_contract_failed"
    assert first.stop_receipt["state"] == "failed"
    assert first.stop_receipt["id"] == first.coop_turn_id
    assert first.remote_stopped_at != nil
    assert first.result == nil
    assert first.validation_receipt == nil

    assert {:ok, %{status: :deferred, start_count: 3, start_limit: 3}} =
             Dispatcher.run_once(settings)

    assert Dispatcher.run_once(settings) == {:ok, :idle}
    assert Repo.aggregate(Batch, :count) == 1
    assert Repo.aggregate(LearningRun, :count) == 3
    assert Repo.aggregate(KnowledgeRevision, :count) == 0
    assert FakeCoopAPI.state(fake).submit_count == 3
    assert FakeCoopAPI.state(fake).validations == []
  end
end
