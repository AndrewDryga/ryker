defmodule Ryker.CoopFleet.ControlPlane.Events do
  @moduledoc """
  Ordered event custody for a placement.

  Records each event batch a worker reports under the placement's cursor
  before any runtime projection sees it, verifies a replayed batch against
  what was stored, and ingests session events into Work activity only once
  the placement's authority, or the proven pre-binding exception to it,
  allows.
  """
  alias Ryker.CanonicalJSON
  alias Ryker.CoopFleet.Command
  alias Ryker.CoopFleet.ControlPlane.{Placements, Shared}
  alias Ryker.CoopFleet.Event
  alias Ryker.CoopFleet.Placement
  alias Ryker.Crypto
  alias Ryker.Repo
  alias Ryker.Work
  require Logger

  # Each batch in a transaction of its own, which locks the worker first, as
  # each command result does. A refused batch is left unacknowledged, so the
  # worker sends it again.
  @doc false
  def apply_event_batches(worker_id, batches, now),
    do: Enum.flat_map(batches, &applied_batch(worker_id, &1, now))

  defp applied_batch(worker_id, batch, now) do
    applied =
      Repo.transaction(fn ->
        _locked = Shared.fetch_and_lock_worker(worker_id)
        apply_event_batch(worker_id, batch, now)
      end)

    case applied do
      {:ok, acknowledgement} ->
        [acknowledgement]

      {:error, reason} ->
        Logger.warning(
          "worker #{worker_id} events for session #{batch["session_ref"]} refused: " <>
            inspect(reason)
        )

        []
    end
  end

  defp apply_event_batch(worker_id, batch, now) do
    placement = placement_for_batch(worker_id, batch)

    session_events? = session_event_batch?(batch["events"])
    cursor = event_cursor(placement, session_events?)

    {after_sequence, events} =
      past_cursor(placement, batch["after_sequence"], batch["events"], cursor)

    last_sequence = last_event_sequence(events, after_sequence)

    case event_batch_disposition(placement, after_sequence, last_sequence, events, cursor, now) do
      :unauthorized ->
        Shared.rollback({:coop_worker_event_placement_not_authorized, placement.id})

      :terminal_cleanup ->
        apply_terminal_cleanup_event_batch(
          placement,
          events,
          cursor,
          last_sequence,
          session_events?
        )

      disposition when disposition in [:fresh, :late_session_activity] ->
        apply_fresh_event_batch(placement, events, cursor, last_sequence, session_events?)

      :replay ->
        apply_replayed_event_batch(placement, events, cursor, session_events?)

      :retired_replay ->
        verify_replayed_events!(placement, events)

      :conflict ->
        Shared.rollback({:coop_worker_event_cursor_conflict, cursor, after_sequence})
    end

    %{
      "placement_generation" => placement.generation,
      "sequence" => max(last_sequence, cursor),
      "session_ref" => placement.session_id
    }
  end

  defp placement_for_batch(worker_id, batch) do
    worker_id
    |> Placement.Query.by_worker_session(batch["session_ref"], batch["placement_generation"])
    |> Placement.Query.lock_for_update()
    |> Repo.peek() || Shared.rollback({:coop_session_placement_not_found, batch["session_ref"]})
  end

  # A worker moves past an event only once Ryker acknowledges it, so one that
  # never read an acknowledgement (its VM replaced mid-poll, or the poll failed
  # after this batch had committed) sends again what Ryker keeps, with whatever
  # came since behind it. What Ryker keeps must match what it stored; the rest
  # is a batch after the cursor. A batch Ryker keeps whole stays a replay.
  defp past_cursor(placement, after_sequence, events, cursor) when after_sequence < cursor do
    case Enum.split_while(events, &(&1["sequence"] <= cursor)) do
      {kept, [_ | _] = fresh} ->
        verify_replayed_events!(placement, kept)
        {cursor, fresh}

      {_kept, []} ->
        {after_sequence, events}
    end
  end

  defp past_cursor(_placement, after_sequence, events, _cursor), do: {after_sequence, events}

  defp last_event_sequence([], after_sequence), do: after_sequence
  defp last_event_sequence(events, _after_sequence), do: List.last(events)["sequence"]

  defp event_batch_disposition(_placement, cursor, _last_sequence, [], cursor, _now),
    do: :fresh

  # A placement retired with its discarded session still hears from its worker:
  # the discard's own events, or activity reported late. They are kept and
  # acknowledged without reaching the discarded session's activity. Refusing
  # them refused the worker's whole poll, and it re-sent the batch every second
  # (2026-09-27 09:14 UTC: no Coop command reached the worker until the fix).
  defp event_batch_disposition(%Placement{state: :retired}, cursor, _last, _events, cursor, _now),
    do: :terminal_cleanup

  defp event_batch_disposition(%Placement{state: :retired}, _after, last, _events, cursor, _now)
       when last <= cursor,
       do: :retired_replay

  defp event_batch_disposition(
         %Placement{state: :replaced} = placement,
         cursor,
         _last_sequence,
         events,
         cursor,
         _now
       ) do
    cond do
      terminal_workspace_discard?(placement, events) -> :terminal_cleanup
      bound_session_activity?(placement, events) -> :late_session_activity
      prebinding_session_activity?(placement, events, cursor) -> :late_session_activity
      true -> :unauthorized
    end
  end

  defp event_batch_disposition(placement, cursor, _last_sequence, events, cursor, now) do
    cond do
      Placements.current?(placement, now) -> :fresh
      prebinding_session_activity?(placement, events, cursor) -> :late_session_activity
      true -> :unauthorized
    end
  end

  defp event_batch_disposition(_placement, _after_sequence, last_sequence, _events, cursor, _now)
       when last_sequence <= cursor,
       do: :replay

  # Restoring the database from a backup forgets events the worker was already
  # told were kept. It never sends an acknowledged event again, so its next
  # batch starts past the host's cursor; refused, it came back every second for
  # good (after the 2026-11-02 19:46 UTC restore, two discarded sessions drew
  # 6,000 refusals an hour). Nothing reads a discarded session's events, so a
  # placement that no longer runs it keeps the batch and acknowledges it.
  defp event_batch_disposition(
         %Placement{state: state} = placement,
         after_sequence,
         _last_sequence,
         _events,
         cursor,
         _now
       )
       when state in [:retired, :replaced] and after_sequence > cursor do
    if discarded_session?(placement), do: :terminal_cleanup, else: :conflict
  end

  defp event_batch_disposition(
         _placement,
         _after_sequence,
         _last_sequence,
         _events,
         _cursor,
         _now
       ),
       do: :conflict

  defp apply_fresh_event_batch(placement, events, cursor, last_sequence, session_events?) do
    insert_events!(placement, events)
    ingest_session_events!(placement, events, cursor, session_events?)
    advance_event_cursor(placement, cursor, last_sequence, session_events?)
  end

  defp apply_terminal_cleanup_event_batch(
         placement,
         events,
         cursor,
         last_sequence,
         session_events?
       ) do
    insert_events!(placement, events)
    advance_event_cursor(placement, cursor, last_sequence, session_events?)
  end

  defp apply_replayed_event_batch(placement, events, cursor, session_events?) do
    verify_replayed_events!(placement, events)
    ingest_session_events!(placement, events, cursor, session_events?)
  end

  defp advance_event_cursor(_placement, cursor, cursor, _session_events?), do: :ok

  defp advance_event_cursor(placement, _cursor, last_sequence, session_events?) do
    placement
    |> Placement.Changeset.acknowledge_events(session_events?, last_sequence)
    |> Repo.update!()
  end

  defp session_event_batch?([%{"kind" => "session_event"} | _rest]), do: true
  defp session_event_batch?(_events), do: false

  defp event_cursor(placement, true), do: placement.last_acked_session_event_sequence
  defp event_cursor(placement, false), do: placement.last_acked_event_sequence

  defp ingest_session_events!(_placement, _events, _cursor, false), do: :ok

  defp ingest_session_events!(placement, events, cursor, true) do
    session_events =
      Enum.flat_map(events, fn
        %{"kind" => "session_event", "payload" => event} -> [event]
        _coarse_event -> []
      end)

    case session_events do
      [] ->
        :ok

      [%{"session_id" => remote_id} | _rest] = values ->
        ingest_bound_session_events!(placement, remote_id, values, cursor)
    end
  end

  defp ingest_bound_session_events!(placement, remote_id, values, cursor) do
    expected_cursor = List.last(values)["sequence"]

    case Repo.fetch(Work.Session.Query.by_id(placement.session_id)) do
      {:ok, %Work.Session{coop_session_id: nil} = session} ->
        if prebinding_session_events?(placement, session, values, cursor),
          do: :ok,
          else: Shared.rollback({:coop_activity_session_conflict, remote_id})

      {:ok, %Work.Session{}} ->
        case Work.Activity.ingest_fleet(placement.session_id, remote_id, cursor, values) do
          {:ok, %{cursor: ^expected_cursor}} -> :ok
          {:error, reason} -> Shared.rollback(reason)
          _invalid -> Shared.rollback({:invalid_coop_activity, :cursor})
        end

      {:error, :not_found} ->
        Shared.rollback(:work_session_not_found)
    end
  end

  defp prebinding_session_events?(_placement, _session, [created], 0),
    do: prebinding_session_created?(created)

  defp prebinding_session_events?(placement, session, [created, task_bound], 0) do
    prebinding_session_created?(created) and
      created["session_id"] == task_bound["session_id"] and
      prebinding_workspace_task_bound?(placement, session, task_bound)
  end

  defp prebinding_session_events?(placement, session, [task_bound], 1),
    do: prebinding_workspace_task_bound?(placement, session, task_bound)

  defp prebinding_session_events?(_placement, _session, _events, _cursor), do: false

  defp prebinding_session_created?(%{
         "sequence" => 1,
         "session_id" => remote_id,
         "type" => "session.created"
       })
       when is_binary(remote_id),
       do: true

  defp prebinding_session_created?(_event), do: false

  defp prebinding_workspace_task_bound?(
         placement,
         %Work.Session{workspace_task: %{"offer_ref" => offer_ref} = workspace_task},
         %{
           "sequence" => 2,
           "session_id" => remote_id,
           "type" => "workspace.task_bound"
         } = event
       )
       when is_binary(remote_id) and is_binary(offer_ref) do
    command =
      placement.session_id
      |> Command.Query.by_session_id()
      |> Command.Query.by_placement_generation(placement.generation)
      |> Command.Query.by_kind("ensure_workspace")
      |> Command.Query.succeeded_2xx()
      |> Command.Query.ordered_by_completed_at_desc()
      |> Command.Query.limit_to(1)
      |> Repo.peek()

    Map.get(event, "turn_id") in [nil, ""] and
      match?(
        %Command{
          payload: %{"coop_session_id" => ^remote_id, "task" => ^workspace_task},
          result: %{
            "body" => %{
              "session" => %{
                "id" => ^remote_id,
                "workspace_task" => %{"offer_ref" => ^offer_ref}
              }
            }
          }
        },
        command
      )
  end

  defp prebinding_workspace_task_bound?(_placement, _session, _event), do: false

  defp terminal_workspace_discard?(placement, [
         %{
           "kind" => "session_event",
           "payload" =>
             %{
               "session_id" => remote_id,
               "type" => "workspace.discarded"
             } = event
         }
       ]) do
    Map.get(event, "turn_id") in [nil, ""] and
      match?(
        %Work.Session{coop_session_id: ^remote_id},
        Repo.peek(Work.Session.Query.by_id(placement.session_id))
      )
  end

  defp terminal_workspace_discard?(_placement, _events), do: false

  defp bound_session_activity?(placement, [_event | _rest] = events) do
    case Repo.fetch(Work.Session.Query.by_id(placement.session_id)) do
      {:ok, %Work.Session{coop_session_id: remote_id}} when is_binary(remote_id) ->
        Enum.all?(events, fn
          %{"kind" => "session_event", "payload" => %{"session_id" => ^remote_id}} -> true
          _other -> false
        end)

      _unbound_or_missing ->
        false
    end
  end

  defp bound_session_activity?(_placement, _events), do: false

  defp discarded_session?(placement) do
    match?(
      %Work.Session{cleanup_status: :discarded},
      Repo.peek(Work.Session.Query.by_id(placement.session_id))
    )
  end

  defp prebinding_session_activity?(placement, events, cursor) do
    values =
      Enum.map(events, fn
        %{"kind" => "session_event", "payload" => event} -> event
        _other -> nil
      end)

    case Repo.fetch(Work.Session.Query.by_id(placement.session_id)) do
      {:ok, %Work.Session{coop_session_id: nil} = session} ->
        Enum.all?(values, &is_map/1) and
          prebinding_session_events?(placement, session, values, cursor)

      _bound_or_missing ->
        false
    end
  end

  # The poll protocol bounds a page to 100 events of one kind of stream.
  # The worker stays locked until both this page and its activity are durable.
  defp insert_events!(placement, events) do
    now = DateTime.utc_now()
    rows = Enum.map(events, &event_row(placement, &1, now))
    {inserted, _} = Repo.insert_all(Event, rows, on_conflict: :nothing)

    if inserted != length(rows), do: Shared.rollback({:coop_worker_store_error, :event_conflict})
  end

  defp event_row(placement, event, now) do
    stored_payload = if event["kind"] == "session_event", do: %{}, else: event["payload"]

    %{
      kind: event["kind"],
      payload: stored_payload,
      payload_fingerprint: event_fingerprint(event),
      placement_generation: placement.generation,
      placement_id: placement.id,
      sequence: event["sequence"],
      session_id: placement.session_id,
      worker_id: placement.worker_id
    }
    |> Event.Changeset.insert()
    |> case do
      %{valid?: true, changes: row} -> Map.put(row, :inserted_at, now)
      changeset -> Shared.rollback({:coop_worker_store_error, changeset})
    end
  end

  defp verify_replayed_events!(_placement, []), do: :ok

  defp verify_replayed_events!(placement, events) do
    sequences = Enum.map(events, & &1["sequence"])

    stored =
      placement.id
      |> Event.Query.replay_identities(sequences, session_event_batch?(events))
      |> Repo.all()
      |> Map.new()

    Enum.each(events, fn event ->
      if stored[event["sequence"]] != {event["kind"], event_fingerprint(event)},
        do: Shared.rollback({:coop_worker_event_replay_conflict, event["sequence"]})
    end)
  end

  defp event_fingerprint(event) do
    event |> Map.take(~w(kind payload)) |> CanonicalJSON.wire_encode!() |> Crypto.sha256_hex()
  end
end
