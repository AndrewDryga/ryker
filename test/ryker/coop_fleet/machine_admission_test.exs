defmodule Ryker.CoopFleet.MachineAdmissionTest do
  use Ryker.DataCase, async: false
  import Ryker.TestHelpers, only: [digest: 1]
  alias Ryker.CoopFleet.{Command, ControlPlane, JobSpec, JobTemplates}
  alias Ryker.CoopFleet.{Machine, MachineResources, Worker}
  alias Ryker.Episodes
  alias Ryker.Fixtures.{CoopWorkers, ModelAccess, WorkerJob, WorkSessions}
  alias Ryker.Fixtures.Episodes, as: EpisodeFixtures
  alias Ryker.QueryWork

  setup do
    context = ModelAccess.create!()
    Repo.delete!(context.placement)
    context
  end

  test "negotiation and connector restart hold new placement without rejecting control polls", %{
    certificate: certificate
  } do
    poll = poll("model-worker")

    assert {:ok, _} =
             ControlPlane.handle_poll_certificate(certificate, poll, machine_report: true)

    worker = Repo.get!(Worker, "model-worker")
    assert worker.state == :busy
    assert worker.machine_report_required
    refute Machine.available?(worker)

    assert {:ok, _} =
             ControlPlane.handle_poll_certificate(certificate, report(poll, "a", 8_000, 32))

    assert Machine.available?(Repo.get!(Worker, "model-worker"))
    assert {:ok, _} = ControlPlane.handle_poll_certificate(certificate, poll)
    refute Machine.available?(Repo.get!(Worker, "model-worker"))
    assert Repo.get!(Worker, "model-worker").machine_daemon == String.duplicate("a", 64)
  end

  test "daemon identity cannot be changed or registered twice, even after revocation", %{
    certificate: certificate
  } do
    assert {:ok, _} =
             ControlPlane.handle_poll_certificate(
               certificate,
               report(poll("model-worker"), "a", 8_000, 32)
             )

    assert ControlPlane.handle_poll_certificate(
             certificate,
             report(poll("model-worker"), "b", 8_000, 32)
           ) == {:error, {:coop_worker_machine_changed, "model-worker"}}

    other = "other-machine-certificate"
    {:ok, _} = CoopWorkers.authorize("other-worker", "model-pool", digest(other))

    assert {:error, _} =
             ControlPlane.handle_poll_certificate(
               other,
               report(poll("other-worker"), "a", 8_000, 32)
             )

    {:ok, _} = Ryker.CoopFleet.WorkerLifecycle.revoke("model-worker", "test")

    assert {:error, _} =
             ControlPlane.handle_poll_certificate(
               other,
               report(poll("other-worker"), "a", 8_000, 32)
             )
  end

  test "ordinary work fits beside a warm session on a stock four-core VM", %{
    certificate: certificate,
    session: session
  } do
    poll = report(poll("model-worker"), "a", 3_000, 5)
    {:ok, _} = ControlPlane.handle_poll_certificate(certificate, poll)
    worker = Repo.get!(Worker, "model-worker")
    routing = JobTemplates.execution(%Ryker.Settings.Work{}, :admission, false)["resources"]
    work = %{"resources" => JobTemplates.resources(true)}
    machine = worker.capacity["machine"]

    free =
      machine
      |> Map.update!("free_cpu_millis", &(&1 - routing["cpu_millis"]))
      |> Map.update!("free_memory_bytes", &(&1 - routing["memory_bytes"]))

    worker = %{worker | capacity: Map.put(worker.capacity, "machine", free)}
    assert MachineResources.fits?(worker, %{session | worker_job_document: work}, Repo.now!())
  end

  test "a repository job with a Compose sidecar fits below the guest memory ceiling", %{
    certificate: certificate,
    session: session
  } do
    capacity = report(poll("model-worker"), "a", 3_000, 6)
    usable = 5_760 * 1_048_576

    capacity =
      capacity
      |> put_in(["worker", "capacity", "machine", "memory_bytes"], usable)
      |> put_in(["worker", "capacity", "machine", "free_memory_bytes"], usable)

    assert {:ok, _} = ControlPlane.handle_poll_certificate(certificate, capacity)
    worker = Repo.get!(Worker, "model-worker")
    resources = JobTemplates.resources(true)

    job = %{
      "resources" => resources,
      "runtime" => %{"compose" => "test.yml", "max_services" => 1}
    }

    assert MachineResources.fits?(worker, %{session | worker_job_document: job}, Repo.now!())
  end

  test "placement reserves the test box once and every service at its own cap", %{
    certificate: cert,
    session: session
  } do
    assert {:ok, _} =
             ControlPlane.handle_poll_certificate(
               cert,
               report(poll("model-worker"), "a", 3_000, 6)
             )

    worker = Repo.get!(Worker, "model-worker")
    resources = Map.put(JobTemplates.resources(true), "cpu_millis", 500)
    per_service = div(resources["memory_bytes"], 5)

    job = %{
      "resources" => resources,
      "runtime" => %{
        "compose" => "test.yml",
        "max_services" => 5,
        "service_memory_bytes" => per_service
      }
    }

    queued = %{session | worker_job_document: job}
    bytes = resources["memory_bytes"] + 5 * per_service

    available = fn n ->
      %{worker | capacity: put_in(worker.capacity, ["machine", "free_memory_bytes"], n)}
    end

    assert MachineResources.fits?(available.(bytes), queued, Repo.now!())
    refute MachineResources.fits?(available.(bytes - 1), queued, Repo.now!())
    old = update_in(job, ["runtime"], &Map.delete(&1, "service_memory_bytes"))

    refute MachineResources.fits?(
             available.(bytes),
             %{queued | worker_job_document: old},
             Repo.now!()
           )
  end

  # Learning repeatedly crashed before it could start when a reporting machine
  # checked capacity for a session that had no database ID or frozen job yet.
  test "background work can check available capacity before a session exists", %{
    certificate: certificate,
    session: session
  } do
    capacity = report(poll("model-worker"), "a", 6_000, 24)
    partial = put_in(capacity, ["worker", "capacity", "machine", "free_cpu_millis"], 5_000)
    {:ok, _} = ControlPlane.handle_poll_certificate(certificate, partial)

    prospective = %Ryker.Work.Session{execution_kind: :learning}
    assert ControlPlane.worker_available?(prospective, requirements())
    {:ok, _} = ControlPlane.place_session(session.id, requirements(), 60)
    refute ControlPlane.worker_available?(prospective, requirements())
  end

  # One background analysis could occupy the only place left to run a
  # queued investigation. It can borrow that place if nobody needs it.
  test "new background runs yield the last job to due work until they age", %{certificate: cert} do
    poll = report(poll("model-worker"), "a", 3_000, 8)
    {:ok, _} = ControlPlane.handle_poll_certificate(cert, poll)
    queued = %Ryker.Work.Session{execution_kind: :learning, inserted_at: Repo.now!()}
    assert ControlPlane.worker_available?(queued, requirements())

    last = put_in(poll, ["worker", "capacity", "machine", "free_cpu_millis"], 1_500)
    {:ok, _} = ControlPlane.handle_poll_certificate(cert, last)
    refute ControlPlane.worker_available?(queued, requirements())
    assert ControlPlane.worker_available?(%{queued | execution_kind: :admission}, requirements())
    aged = %{queued | inserted_at: DateTime.add(queued.inserted_at, -901)}
    assert ControlPlane.worker_available?(aged, requirements())

    {:ok, _} = Ryker.Work.Custody.claim_next("worker:foreground", 60, :work)
    assert ControlPlane.worker_available?(queued, requirements())
  end

  # Each unbound session added two trips to the command table per placement
  # check, even when the worker had no commands to reconcile.
  test "capacity checks read all pending placements and their create status together", %{
    certificate: certificate,
    session: session
  } do
    poll = report(poll("model-worker"), "a", 32_000, 64)
    {:ok, _} = ControlPlane.handle_poll_certificate(certificate, poll)

    for pending <- [session, next_session!(), next_session!()] do
      assert {:ok, _} = ControlPlane.place_session(pending.id, requirements(), 60)
    end

    worker = Repo.get!(Worker, "model-worker")
    prospective = %Ryker.Work.Session{execution_kind: :learning}
    since = MachineResources.creating_since(Repo.now!())

    {fits?, reads} =
      QueryWork.statements(fn -> MachineResources.fits?(worker, prospective, since) end)

    assert fits?
    assert QueryWork.rows_returned(reads, "coop_session_placements") == 3
    assert QueryWork.count(reads, "coop_worker_commands") == 1
  end

  test "placement skips an undersized worker and reserves unbound CPU and RAM", %{
    certificate: certificate,
    session: session
  } do
    {:ok, _} =
      ControlPlane.handle_poll_certificate(
        certificate,
        report(poll("model-worker"), "a", 2_000, 4)
      )

    large = "larger-machine-certificate"
    {:ok, _} = CoopWorkers.authorize("larger-worker", "model-pool", digest(large))

    {:ok, _} =
      ControlPlane.handle_poll_certificate(large, report(poll("larger-worker"), "b", 6_000, 24))

    assert {:ok, first} = ControlPlane.place_session(session.id, requirements(), 60)
    assert first.worker_id == "larger-worker"

    assert {:ok, _queued} = enqueue(first, session)

    # An uncertain create never loses its reservation simply by becoming old.
    first |> Ecto.Changeset.change(inserted_at: DateTime.add(Repo.now!(), -600)) |> Repo.update!()
    next = next_session!()
    assert {:error, _} = ControlPlane.place_session(next.id, requirements(), 60)
    session |> Ecto.Changeset.change(coop_session_id: "bound-session") |> Repo.update!()
    # Once bound, the worker report owns active/warm allocation accounting.
    assert {:ok, second} = ControlPlane.place_session(next.id, requirements(), 60)
    assert second.worker_id == "larger-worker"
  end

  test "an abandoned placement releases its capacity and a late submit must reacquire it", %{
    certificate: certificate,
    session: session
  } do
    {:ok, _} =
      ControlPlane.handle_poll_certificate(
        certificate,
        report(poll("model-worker"), "a", 6_000, 24)
      )

    {:ok, first} = ControlPlane.place_session(session.id, requirements(), 60)
    first |> Ecto.Changeset.change(inserted_at: DateTime.add(Repo.now!(), -600)) |> Repo.update!()
    next = next_session!()
    assert {:ok, second} = ControlPlane.place_session(next.id, requirements(), 60)
    assert enqueue(first, session) == {:error, {:coop_worker_capacity_unavailable, session.id}}
    refute Repo.exists?(Command.Query.by_placement_id(first.id))
    assert {:ok, refused} = enqueue(second, next)

    refused
    |> Command.Changeset.fail(
      Repo.now!(),
      %{"code" => "operation_not_enqueued"},
      digest("refused")
    )
    |> Repo.update!()

    assert {:ok, _command} = enqueue(first, session)
  end

  defp enqueue(placement, session) do
    ControlPlane.enqueue_command(
      placement.id,
      "create_session",
      %{
        "external_ref" => Ryker.Work.Session.coop_task_ref(session),
        "job" => session.worker_job_document,
        "job_digest" => session.worker_job_digest
      },
      "test-create:#{session.id}"
    )
  end

  test "machine reports reject missing, malformed, inconsistent and overflowing fields" do
    report = %{
      "daemon" => String.duplicate("c", 64),
      "cpu_millis" => 8_000,
      "memory_bytes" => 32 * 1_073_741_824,
      "free_cpu_millis" => 8_000,
      "free_memory_bytes" => 32 * 1_073_741_824
    }

    assert Machine.validate(report) == :ok

    for invalid <- [
          Map.delete(report, "daemon"),
          Map.put(report, "daemon", "bad"),
          Map.put(report, "extra", 1),
          Map.put(report, "cpu_millis", 0),
          Map.put(report, "memory_bytes", 9_223_372_036_854_775_808),
          Map.put(report, "free_cpu_millis", 8_001),
          Map.put(report, "free_memory_bytes", -1),
          Map.put(report, "cpu_millis", 1.5)
        ] do
      assert Machine.validate(invalid) == {:error, {:invalid_coop_worker_protocol, :machine}}
    end
  end

  defp next_session! do
    id = Ecto.UUID.generate()

    {:ok, _} =
      Episodes.apply(
        EpisodeFixtures.admit_input(%{
          episode_id: id,
          episode_key: "machine:#{id}",
          native_input_id: "machine:#{id}",
          occurred_at: Repo.now!(),
          turn_ref: "machine:#{id}"
        })
      )

    {:ok, session} =
      WorkSessions.pin_episode(id, "work-read-only", String.duplicate("b", 64),
        repository_ref: "ryker"
      )

    session = WorkerJob.pin!(session)
    {:ok, _} = JobSpec.digest(session.worker_job_document)
    session
  end

  defp requirements,
    do: %{capability_names: [], repository_ref: "ryker", workspace_ref: "model-pool"}

  defp poll(id) do
    path = Path.expand("../../../testdata/protocol/coop-worker-v2.json", __DIR__)
    poll = path |> File.read!() |> Jason.decode!() |> Map.fetch!("poll")

    %{
      poll
      | "poll_ref" => Ecto.UUID.generate(),
        "acknowledged_command_ids" => [],
        "command_results" => [],
        "event_batches" => [],
        "worker" => %{
          poll["worker"]
          | "id" => id,
            "workspace_ref" => "model-pool",
            "clock_at" => DateTime.to_iso8601(Repo.now!()),
            "state" => "eligible",
            "capacity" => %{
              "session_slots_free" => 8,
              "session_slots_total" => 8,
              "turn_slots_free" => 8,
              "turn_slots_total" => 8,
              "workspace_slots_free" => 8,
              "workspace_slots_total" => 8,
              "state" => "eligible",
              "cooldown_until" => nil
            }
        }
    }
  end

  defp report(poll, daemon, cpu, gib) do
    put_in(poll, ["worker", "capacity", "machine"], %{
      "daemon" => String.duplicate(daemon, 64),
      "cpu_millis" => cpu,
      "free_cpu_millis" => cpu,
      "memory_bytes" => gib * 1_073_741_824,
      "free_memory_bytes" => gib * 1_073_741_824
    })
  end
end
