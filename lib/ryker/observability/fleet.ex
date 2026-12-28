defmodule Ryker.Observability.Fleet do
  @moduledoc """
  The Coop worker fleet as readiness and metrics see it.

  A fresh compatible worker can be temporarily occupied. Count it as
  eligible only with a free session, turn and workspace slot and, when
  reported, enough CPU and memory for a default job. Storage is each worker's own
  measurement: a worker that reported nothing is unknown and a stale heartbeat
  is a stale measurement, and neither is folded into the live totals as zero.
  """
  alias Ryker.Config
  alias Ryker.CoopFleet
  alias Ryker.Defaults
  alias Ryker.Observability.Reads
  alias Ryker.UTCDateTime

  @slot_kinds ~w(session turn workspace)a

  # The unique index orders each placement's two streams by sequence.
  # Read the last event of each, even if one stream has no events yet.
  @event_cursor_lag """
  SELECT COALESCE(SUM(GREATEST(0, (
    SELECT sequence FROM coop_worker_events
    WHERE placement_id = placement.id AND (kind = 'session_event') = stream.session_event
    ORDER BY sequence DESC LIMIT 1
  ) - CASE WHEN stream.session_event THEN placement.last_acked_session_event_sequence
           ELSE placement.last_acked_event_sequence END)), 0)::bigint
  FROM coop_session_placements AS placement
  CROSS JOIN (VALUES (false), (true)) AS stream(session_event)
  WHERE placement.state IN ('active', 'revoking')
  """

  @doc "The fleet at the database clock reading `now`."
  @spec snapshot(DateTime.t()) :: {:ok, map()} | {:error, Reads.failure()}
  def snapshot(now) do
    settings = settings()
    cutoff = DateTime.add(now, -CoopFleet.Worker.heartbeat_seconds(), :second)

    current_placements = CoopFleet.Placement.Query.current()
    expired_placements = CoopFleet.Placement.Query.lease_expired_at(current_placements, now)
    transfers = CoopFleet.WorkspaceCheckpointTransfer.Query.all()

    with {:ok, workers} <- Reads.all(CoopFleet.Worker.Query.all()),
         {:ok, oldest_queued_command} <-
           Reads.one(
             CoopFleet.Command.Query.queued()
             |> CoopFleet.Command.Query.still_awaited(now)
             |> CoopFleet.Command.Query.select_oldest_insert()
           ),
         {:ok, {checkpoints, latest_checkpoint}} <-
           Reads.one(CoopFleet.WorkspaceCheckpointTransfer.Query.select_summary(transfers)),
         # Readiness and every Activity redraw ask this, so it counts the
         # commands and placements still in play, never every one kept: those
         # counts read the whole history on each probe (2026-11-03).
         {:ok, commands} <- Reads.counts(CoopFleet.Command.Query.in_flight(), :status),
         {:ok, event_cursor_lag} <- event_cursor_lag(),
         {:ok, expired} <- Reads.count(expired_placements),
         {:ok, placements} <- Reads.counts(current_placements, :state) do
      fresh = Enum.filter(workers, &fresh?(&1, cutoff))
      compatible = Enum.filter(fresh, &compatible?(&1, settings))
      eligible = Enum.filter(compatible, &available?/1)
      receiving = if eligible == [], do: compatible, else: eligible
      admission_storage = storage(receiving, cutoff, now)

      {:ok,
       %{
         admission_storage: admission_storage,
         capacity: capacity(compatible),
         saturated: compatible != [] and eligible == [] and not refused?(admission_storage),
         checkpoints: %{
           latest_age_seconds: UTCDateTime.age_seconds(now, latest_checkpoint),
           total: checkpoints
         },
         commands: commands,
         current_placements: Enum.sum(Map.values(placements)),
         eligible_workers: length(eligible),
         event_cursor_lag: event_cursor_lag,
         expired_current_placements: expired,
         fresh_workers: length(fresh),
         oldest_queued_command_age_seconds: UTCDateTime.age_seconds(now, oldest_queued_command),
         placements: placements,
         provider_states: Enum.frequencies_by(fresh, &provider_state/1),
         required: settings.required,
         required_capabilities: length(settings.capabilities),
         stale_workers: length(workers) - length(fresh),
         storage: storage(workers, cutoff, now),
         workers: Enum.frequencies_by(workers, & &1.state)
       }}
    end
  end

  @doc """
  Faults on a required fleet, in a fixed order. Temporary saturation is
  reported separately. A stalled queue or lease still fails readiness.
  """
  @spec issues(map(), pos_integer()) :: [atom()]
  def issues(%{required: false}, _stall_after_seconds), do: []

  def issues(fleet, stall_after_seconds) do
    checks = [
      {not fleet.saturated and fleet.eligible_workers == 0, :no_eligible_workers},
      {not fleet.saturated and fleet.capacity.session.free == 0, :no_session_capacity},
      {not fleet.saturated and fleet.capacity.turn.free == 0, :no_turn_capacity},
      {not fleet.saturated and fleet.capacity.workspace.free == 0, :no_workspace_capacity},
      # Slot capacity and storage are separate refusals. On 2026-09-13 every
      # Slack message stopped being processed while workers still advertised
      # free session slots, because Coop refused every workspace on the volume
      # watermark — and readiness said "ready" throughout. A fleet that cannot
      # allocate a workspace cannot start work, whatever its slot counts say.
      {refused?(fleet.admission_storage), :no_workspace_storage},
      {fleet.expired_current_placements > 0, :expired_current_placements},
      {fleet.event_cursor_lag > 0, :event_cursor_lag},
      {fleet.oldest_queued_command_age_seconds > stall_after_seconds, :stalled_queued_commands}
    ]

    for {true, issue} <- checks, do: issue
  end

  defp refused?(storage), do: storage.reporting > 0 and storage.refused >= storage.reporting

  defp storage(workers, cutoff, now) do
    {reported, unreported} = Enum.split_with(workers, &is_map(&1.storage))
    {fresh, stale} = Enum.split_with(reported, &fresh?(&1, cutoff))

    measured_at =
      fresh
      |> Enum.map(&parse_measured_at(&1.storage["measured_at"]))
      |> Enum.reject(&is_nil/1)

    %{
      bytes:
        Map.new(
          ~w(capacity_bytes free_bytes reserve_bytes disposable_bytes protected_bytes),
          &{&1, Enum.sum(Enum.map(fresh, fn worker -> worker.storage[&1] || 0 end))}
        ),
      oldest_measurement_age_seconds:
        if(measured_at == [],
          do: 0,
          else: UTCDateTime.age_seconds(now, Enum.min(measured_at, DateTime))
        ),
      reclaimed_bytes: Enum.sum(Enum.map(workers, & &1.storage_reclaimed_bytes)),
      refused: Enum.count(fresh, &(&1.storage["allocation"] == "refused")),
      reporting: length(fresh),
      stale: length(stale),
      unattributed_bytes: sum_or_unknown(fresh, "unattributed_bytes"),
      unknown: length(unreported)
    }
  end

  defp sum_or_unknown(workers, field) do
    if Enum.any?(workers, &is_nil(&1.storage[field])),
      do: nil,
      else: Enum.sum(Enum.map(workers, & &1.storage[field]))
  end

  defp parse_measured_at(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, %DateTime{} = measured_at, _offset} -> measured_at
      _invalid -> nil
    end
  end

  defp parse_measured_at(_value), do: nil

  defp settings do
    case Config.get_env(:work) do
      %{
        api: Ryker.CoopFleet.Client,
        client: %Ryker.CoopFleet.Client{bridge_options: options}
      }
      when is_list(options) ->
        %{
          capabilities:
            Keyword.get(options, :capability_names, Defaults.fetch!(:work).capability_names),
          required: true,
          workspace_ref: Keyword.get(options, :workspace_ref)
        }

      _direct_or_disabled ->
        %{capabilities: [], required: false, workspace_ref: nil}
    end
  end

  defp fresh?(%CoopFleet.Worker{last_seen_at: %DateTime{} = last_seen_at}, cutoff) do
    DateTime.compare(last_seen_at, cutoff) != :lt
  end

  defp fresh?(_worker, _cutoff), do: false

  defp compatible?(worker, settings) do
    worker.protocol_version == "2" and worker.workspace_ref == settings.workspace_ref and
      accepting?(worker) and capabilities?(worker, settings.capabilities) and
      CoopFleet.Machine.available?(worker) and resources?(worker, :total)
  end

  defp accepting?(worker) do
    worker.state in [:eligible, :busy] and provider_state(worker) in ["eligible", "busy"] and
      is_nil(worker.drain_requested_at) and is_nil(worker.admission_stopped_at) and
      is_nil(worker.revoked_at)
  end

  defp available?(worker) do
    worker.state == :eligible and provider_state(worker) == "eligible" and
      resources?(worker, :free)
  end

  # The heartbeat measures the default job. Placement still checks each
  # exact job and unbound reservation under the worker lock.
  defp resources?(worker, bound) do
    Enum.all?(@slot_kinds, &(slot(worker, &1, bound) > 0)) and
      machine_fits?(worker.capacity["machine"], bound)
  end

  defp machine_fits?(nil, _bound), do: true

  defp machine_fits?(machine, bound) do
    job = CoopFleet.JobTemplates.resources()
    prefix = if bound == :free, do: "free_", else: ""

    machine[prefix <> "cpu_millis"] >= job["cpu_millis"] and
      machine[prefix <> "memory_bytes"] >= job["memory_bytes"]
  end

  defp capabilities?(worker, required) do
    available = MapSet.new(worker.capabilities, & &1["name"])
    Enum.all?(required, &MapSet.member?(available, &1))
  end

  defp provider_state(worker) do
    case worker.capacity["state"] do
      state when state in ~w(eligible busy cooldown needs_auth) -> state
      _unknown -> "unknown"
    end
  end

  defp capacity(workers) do
    Map.new(@slot_kinds, fn kind ->
      {kind,
       %{
         free: Enum.sum(Enum.map(workers, &slot(&1, kind, :free))),
         total: Enum.sum(Enum.map(workers, &slot(&1, kind, :total)))
       }}
    end)
  end

  defp slot(worker, kind, bound) do
    case worker.capacity["#{kind}_slots_#{bound}"] do
      value when is_integer(value) and value >= 0 -> value
      _invalid -> 0
    end
  end

  defp event_cursor_lag do
    case Reads.rows(@event_cursor_lag) do
      {:ok, [[lag]]} when is_integer(lag) ->
        {:ok, lag}

      {:ok, _unexpected} ->
        {:error, {:observability_query_failed, "event cursor lag returned no count"}}

      {:error, reason} ->
        {:error, reason}
    end
  end
end
