defmodule Ryker.CoopFleet.MachineResources do
  @moduledoc false
  alias Ryker.CoopFleet.{JobTemplates, Placement, Worker}
  alias Ryker.Repo
  alias Ryker.Retention

  def creating_since(now), do: DateTime.add(now, -300, :second)

  def fits?(worker, session, since, jobs \\ 1)

  def fits?(%{capacity: %{"machine" => %{} = machine}} = worker, session, since, jobs) do
    allocations = worker.id |> Placement.Query.unbound_allocations(session.id) |> Repo.all()

    {slots, pending_cpu, pending_memory} =
      Enum.reduce(allocations, {0, 0, 0}, fn allocation, totals ->
        if held?(allocation, since) do
          reserve(allocation.session.worker_job_document, totals, machine)
        else
          totals
        end
      end)

    {cpu, memory} = session_request(session, machine)

    slots_cover?(worker, slots + jobs) and jobs * cpu <= machine["free_cpu_millis"] - pending_cpu and
      jobs * memory <= machine["free_memory_bytes"] - pending_memory
  end

  def fits?(worker, _session, since, jobs) do
    reserved =
      worker.id
      |> Placement.Query.unbound_since(since)
      |> Placement.Query.without_closed_session()
      |> Repo.aggregate(:count)

    Ryker.CoopFleet.Machine.available?(worker) and slots_cover?(worker, reserved + jobs)
  end

  defp slots_cover?(worker, needed) do
    Enum.all?(
      ~w(session turn workspace),
      &(Map.get(worker.capacity, "#{&1}_slots_free", 0) >= needed)
    )
  end

  # The worker lock serializes a late submit with capacity allocated since
  # its placement. Replays return their existing receipt before reaching here.
  def verify_enqueue!(placement, session, kind, payload) do
    if creates?(kind, payload), do: verify_create!(placement, session)
    :ok
  end

  defp verify_create!(placement, session) do
    worker = Repo.fetch!(Worker.Query.by_id(placement.worker_id))

    if worker.machine_report_required and
         not fits?(worker, session, creating_since(Repo.now!())) do
      Repo.rollback({:coop_worker_capacity_unavailable, session.id})
    end
  end

  defp held?(%{raw_create: true}, _since), do: true

  defp held?(%{canonical_create: true, session: session}, _since),
    do: Retention.Creation.resolve(session) != {:ok, :absent}

  defp held?(allocation, since), do: DateTime.after?(allocation.inserted_at, since)

  defp creates?("create_session", _payload), do: true
  defp creates?("api_request", %{"method" => "POST", "path" => "/v1/sessions"}), do: true
  defp creates?(_kind, _payload), do: false

  defp reserve(job, {slots, cpu, memory}, machine) do
    {next_cpu, next_memory} = request(job, machine)
    {slots + 1, cpu + next_cpu, memory + next_memory}
  end

  defp session_request(%{id: nil, worker_job_document: nil}, machine),
    do: request(%{"resources" => JobTemplates.resources()}, machine)

  defp session_request(session, machine), do: request(session.worker_job_document, machine)

  defp request(%{"resources" => %{"cpu_millis" => cpu, "memory_bytes" => memory}} = job, machine) do
    runtime = Map.get(job, "runtime", %{})
    services = runtime["max_services"]

    cond do
      runtime["compose"] not in [nil, ""] and services in [nil, 0] ->
        entire(machine)

      is_integer(services) and services in 0..64 ->
        {cpu * (1 + services),
         memory + services * Map.get(runtime, "service_memory_bytes", memory)}

      true ->
        {cpu, memory}
    end
  end

  defp request(_unknown, machine), do: entire(machine)
  defp entire(machine), do: {machine["cpu_millis"], machine["memory_bytes"]}
end
