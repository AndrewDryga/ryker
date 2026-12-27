defmodule Ryker.Operator.API.Fleet do
  @moduledoc "Current preflight and recorded placement history are deliberately separate observations."
  alias Ryker.CoopFleet
  alias Ryker.Defaults
  alias Ryker.Operator.API.Page
  alias Ryker.{Repo, Settings}
  alias Ryker.Work

  @placement ~w(id session_id episode_id worker_id generation state lease_expires_at last_acked_event_sequence inserted_at updated_at)a
  @command ~w(id worker_id session_id placement_generation kind status inserted_at delivered_at acknowledged_at completed_at)a
  @session ~w(id episode_id admission_input_id execution_kind coop_session_id generation ready_state cleanup_status cleanup_last_error_code closed_at inserted_at updated_at)a

  def sessions(query, page), do: Page.recent(query, page, @session)

  def workers(page) do
    now = Repo.now!()
    {:ok, %{observed_at: now, workers: worker_page(page, &worker_status(&1, now))}}
  end

  defp worker_page(page, project) do
    CoopFleet.Worker.Query.all()
    |> CoopFleet.Worker.Query.ordered_by_id()
    |> Page.read(page, project)
  end

  def worker(id, page) do
    with {:ok, worker} <- Repo.fetch(CoopFleet.Worker.Query.by_id(id)) do
      now = Repo.now!()

      placements =
        CoopFleet.Placement.Query.by_worker_id(id) |> CoopFleet.Placement.Query.current()

      commands = CoopFleet.Command.Query.all() |> CoopFleet.Command.Query.by_worker_id(id)

      {:ok,
       %{
         observed_at: now,
         worker: worker_status(worker, now),
         placements: Page.recent(placements, page, @placement),
         commands: Page.recent(commands, page, @command),
         capabilities: Enum.take(worker.capabilities, 32),
         omitted_capabilities: max(length(worker.capabilities) - 32, 0)
       }}
    end
  end

  def explain(session_id, page) do
    with {:ok, session} <- Repo.fetch(Work.Session.Query.by_id(session_id)),
         {:ok, settings} <- Settings.fetch() do
      now = Repo.now!()

      {:ok,
       %{
         session: Map.take(session, @session),
         recorded: %{
           placements:
             Page.recent(CoopFleet.Placement.Query.by_session_id(session_id), page, @placement),
           commands:
             Page.recent(CoopFleet.Command.Query.by_session_id(session_id), page, @command),
           evidence:
             Page.read(
               CoopFleet.SessionEvidence.Query.by_session_id(session_id),
               page,
               &evidence/1
             ),
           last_portable_checkpoint: checkpoint(session)
         },
         current_preflight: preflight(session, settings.work.workspace_ref, now, page)
       }}
    end
  end

  defp checkpoint(%{episode_id: episode_id, repository_ref: ref} = session)
       when is_binary(episode_id) and is_binary(ref),
       do: CoopFleet.Checkpoints.last_saved(session)

  defp checkpoint(_session), do: nil

  defp preflight(session, workspace, now, page) do
    options = [
      workspace_ref: workspace,
      capability_names: Defaults.fetch!(:work).capability_names,
      capability_versions: CoopFleet.Client.capability_versions()
    ]

    case CoopFleet.Bridge.placement_requirements(session, options) do
      {:ok, requirements} ->
        %{
          observed_at: now,
          workspace_ref: workspace,
          requires_fork: is_binary(session.repository_ref),
          bound_session: is_binary(session.coop_session_id),
          candidates: worker_page(page, &candidate(&1, session, requirements, now))
        }

      {:error, _unavailable} ->
        %{observed_at: now, unavailable: :workspace_not_configured}
    end
  end

  defp candidate(worker, session, requirements, now) do
    blocker =
      CoopFleet.ControlPlane.Placements.placement_blocker(worker, session, requirements, now)

    available = Map.new(worker.capabilities, &{&1["name"], &1["version"]})
    missing = requirements.capability_names -- Map.keys(available)

    mismatched =
      Map.reject(requirements.capability_versions, fn {name, version} ->
        available[name] == version
      end)

    Map.merge(worker_status(worker, now), %{
      blocker: blocker,
      eligible_for_new_placement: is_nil(blocker),
      missing_capabilities: missing,
      required_versions_missing: mismatched
    })
  end

  defp worker_status(worker, now) do
    age = if worker.last_seen_at, do: DateTime.diff(now, worker.last_seen_at, :second)

    worker
    |> Map.take(~w(id workspace_ref state build_version protocol_version last_seen_at
      admission_stopped_at drain_requested_at revoked_at clock_at)a)
    |> Map.merge(%{
      heartbeat_age_seconds: age,
      heartbeat_current: CoopFleet.ControlPlane.Placements.heartbeat_current?(worker, now),
      capacity:
        Map.take(
          worker.capacity,
          ~w(state session_slots_free turn_slots_free workspace_slots_free)
        ),
      machine:
        if(machine = worker.capacity["machine"],
          do: Map.take(machine, ~w(cpu_millis memory_bytes free_cpu_millis free_memory_bytes))
        ),
      storage:
        if storage = worker.storage do
          Map.take(
            storage,
            ~w(measured_at allocation refusal_reason free_bytes reserve_bytes disposable_bytes protected_bytes)
          )
        end
    })
  end

  defp evidence(row) do
    summary = Map.take(row, ~w(session_id worker_id coop_session_id placement_generation
      session_revision session_state network_mode task_status last_captured_at)a)

    case CoopFleet.SessionEvidences.document(row) do
      {:ok, doc} ->
        task = Map.take(doc["task"] || %{}, ~w(status reason queue_id task_id id))
        snapshot = get_in(doc, ["task", "snapshot"]) || %{}
        summary |> Map.put(:task, task) |> Map.put(:task_state, snapshot["state"])

      {:error, _invalid} ->
        Map.put(summary, :unavailable, :unreadable_evidence)
    end
  end
end
