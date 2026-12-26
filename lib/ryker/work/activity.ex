defmodule Ryker.Work.Activity do
  @moduledoc """
  Durable, replay-safe custody for Coop's bounded turn narration.

  Coop owns the event sequence. Ryker advances one cursor per bound session
  and stores only operator-useful activity events; lifecycle events still move
  the cursor so they cannot be fetched forever. Recording is independent from
  turn settlement, allowing the executor to treat narration as best effort.
  """
  alias Ryker.Admission
  alias Ryker.CanonicalJSON
  alias Ryker.Crypto
  alias Ryker.Episodes
  alias Ryker.Ingress
  alias Ryker.InspectionRedactor
  alias Ryker.Repo
  alias Ryker.UTCDateTime
  alias Ryker.Work.{ActivityEvent, ActivityPaths}
  alias Ryker.Work.ActivityRetention
  alias Ryker.Work.Session

  @activity_kinds ~w(
    tool.started
    tool.completed
    model.plan
    model.thought
    model.progress
    permission.decided
    activity.elided
    preset.peer
    provider.backoff
    provider.alive
    network
    prompt.sent
  )
  @event_fields ~w(id session_id sequence turn_id type version occurred_at payload)
  @required_event_fields ~w(id session_id sequence type version occurred_at)
  @maximum_payload_bytes 256 * 1_024
  @maximum_page 1_000
  # A whole fleet page, while bounding the encoded payloads of larger direct syncs.
  @insert_batch 100
  @sync_page_size 1_000
  @projection_limit 1_000
  # Loading older activity stays bounded: ten pages of retained events, not an
  # unbounded "expand everything" that hands the reader the whole table.
  @maximum_pages 10
  @prompt_part_kinds ~w(caller_prompt output_schema text omitted withheld)
  @prompt_record_items 16
  @prompt_record_text_bytes 32 * 1_024

  @doc "Capture routing activity without requiring or inventing a kernel episode."
  def sync_admission(entry, remote_id, settings) do
    if function_exported?(settings.api, :list_events, 4) do
      with {:ok, _} <-
             Admission.FleetSession.ensure(entry, %{
               name: settings.policy,
               digest: settings.policy_digest
             }),
           {:ok, session} <- Admission.FleetSession.bind(entry, remote_id) do
        sync(session, settings.api, settings.client)
      end
    else
      {:ok, %{cursor: 0, inserted: 0}}
    end
  end

  @doc false
  def close_admission(entry, remote_id) do
    if Repo.exists?(
         Session.Query.by_admission_input_id_and_generation(entry.id, entry.execution_generation)
       ),
       do: Admission.FleetSession.settle(entry, remote_id),
       else: :ok
  end

  @spec sync(Session.t(), module(), term()) ::
          {:ok, %{cursor: non_neg_integer(), inserted: non_neg_integer()}} | {:error, term()}
  def sync(%Session{coop_session_id: remote_id} = session, api, client)
      when is_binary(remote_id) and is_atom(api) do
    if function_exported?(api, :list_events, 4) do
      result = sync_pages(session.id, remote_id, session.activity_cursor, api, client, 0, 32)
      persist_sync_obligation(session.id, result)
      result
    else
      {:ok, %{cursor: session.activity_cursor, inserted: 0}}
    end
  end

  def sync(%Session{} = session, _api, _client),
    do: {:ok, %{cursor: session.activity_cursor, inserted: 0}}

  @spec ingest(Ecto.UUID.t(), [map()]) ::
          {:ok, %{cursor: non_neg_integer(), inserted: non_neg_integer()}} | {:error, term()}
  def ingest(session_id, events)
      when is_binary(session_id) and is_list(events) and length(events) <= @maximum_page do
    Repo.transaction(fn ->
      session = fetch_and_lock_ingest_session!(session_id)

      with {:ok, prepared} <- prepare_page(events, session),
           {:ok, result} <- apply_page(session, prepared) do
        result
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  def ingest(_session_id, _events), do: {:error, {:invalid_coop_activity, :page}}

  defp fetch_and_lock_ingest_session!(session_id) do
    identity =
      Repo.peek(Session.Query.by_id(session_id)) || Repo.rollback(:work_session_not_found)

    lock_activity_episode(identity.episode_id)

    session =
      session_id |> Session.Query.by_id() |> Session.Query.lock_for_update() |> Repo.peek() ||
        Repo.rollback(:work_session_not_found)

    if session.episode_id != identity.episode_id, do: Repo.rollback(:work_session_not_found)
    session
  end

  defp lock_activity_episode(nil), do: :ok

  defp lock_activity_episode(episode_id) do
    # The activity insert needs this FK lock anyway. Take it before Session so
    # narration cannot deadlock Work's Episode -> Session ownership/preflight.
    locked =
      episode_id |> Episodes.Episode.Query.by_id() |> Episodes.Episode.Query.lock_for_key_share()

    unless Repo.exists?(locked), do: Repo.rollback(:work_session_not_found)
    :ok
  end

  @doc false
  @spec ingest_fleet(Ecto.UUID.t(), String.t(), non_neg_integer(), [map()]) ::
          {:ok, %{cursor: non_neg_integer(), inserted: non_neg_integer()}} | {:error, term()}
  def ingest_fleet(session_id, remote_id, cursor, events)
      when is_binary(session_id) and is_binary(remote_id) and is_integer(cursor) and cursor >= 0 and
             is_list(events) and length(events) <= @maximum_page do
    Repo.transaction(fn ->
      session =
        Repo.peek(Session.Query.by_id(session_id)) || Repo.rollback(:work_session_not_found)

      if session.coop_session_id != remote_id,
        do: Repo.rollback({:coop_activity_session_conflict, remote_id})

      with {:ok, prepared} <- prepare_page(events, session),
           {:ok, result} <- apply_placement_page(session, prepared, cursor) do
        result
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  def ingest_fleet(_session_id, _remote_id, _cursor, _events),
    do: {:error, {:invalid_coop_activity, :page}}

  @doc false
  @spec retry_once(module(), term()) :: {:ok, :idle | {:synced, Ecto.UUID.t()}} | {:error, term()}
  def retry_once(api, client) when is_atom(api) do
    if function_exported?(api, :list_events, 4) do
      pending =
        Session.Query.awaiting_activity_sync()
        |> Session.Query.ordered_by_least_recently_updated()
        |> Session.Query.limit_to(1)

      case Repo.fetch(pending) do
        {:error, :not_found} -> {:ok, :idle}
        {:ok, session} -> retry_sync(session, api, client)
      end
    else
      {:ok, :idle}
    end
  end

  def retry_once(_api, _client), do: {:error, {:invalid_coop_activity, :api}}

  @doc """
  The `prompt.sent` records of Coop turns `coop_turn_ids` in sessions
  `session_ids`, by session, in the order each session sent them: a page of
  background runs reads them once for all its runs.
  """
  @spec prompts_sent([Ecto.UUID.t()], [String.t() | nil]) :: %{
          Ecto.UUID.t() => [ActivityEvent.t()]
        }
  def prompts_sent(session_ids, coop_turn_ids) do
    turns = Enum.filter(coop_turn_ids, &is_binary/1)

    if session_ids == [] or turns == [] do
      %{}
    else
      session_ids
      |> ActivityEvent.Query.by_session_ids()
      |> ActivityEvent.Query.prompts_sent(turns)
      |> Repo.all()
      |> Enum.group_by(& &1.session_id)
    end
  end

  @spec page_for_episode(Ecto.UUID.t(), pos_integer()) :: %{
          events: [ActivityEvent.t()],
          shown: non_neg_integer(),
          tool_calls: non_neg_integer(),
          total: non_neg_integer(),
          truncated: boolean()
        }
  def page_for_episode(episode_id, pages \\ 1)

  def page_for_episode(episode_id, pages) when is_binary(episode_id) do
    query =
      episode_id
      |> ActivityEvent.Query.by_episode_id()
      |> ActivityEvent.Query.visible()
      |> ActivityEvent.Query.narration()

    totals = query |> ActivityEvent.Query.select_totals() |> Repo.one!()

    events =
      query
      |> ActivityEvent.Query.ordered_by_occurred_at_desc()
      |> ActivityEvent.Query.limit_to(@projection_limit * min(max(pages, 1), @maximum_pages))
      |> Repo.all()
      |> Enum.reverse()
      |> Enum.map(&safe_tool_display/1)

    Map.merge(totals, %{
      events: events,
      shown: length(events),
      truncated: totals.total > length(events)
    })
  end

  def page_for_episode(_episode_id, _pages),
    do: %{events: [], shown: 0, tool_calls: 0, total: 0, truncated: false}

  defp safe_tool_display(%ActivityEvent{kind: "tool.completed"} = event),
    do: %{event | payload: InspectionRedactor.tool_display(event.payload)}

  defp safe_tool_display(event), do: event

  defp sync_pages(_session_id, _remote_id, _cursor, _api, _client, _inserted, 0),
    do: {:error, :coop_activity_more_pages}

  defp sync_pages(session_id, remote_id, cursor, api, client, inserted, pages_left) do
    with {:ok, events} <- fetch_events(api, client, remote_id, cursor),
         true <- is_list(events) and length(events) <= @sync_page_size,
         {:ok, page} <- ingest(session_id, events) do
      case {length(events), page.cursor > cursor} do
        {0, _} ->
          {:ok, %{cursor: page.cursor, inserted: inserted + page.inserted}}

        {_nonempty_page, true} ->
          sync_pages(
            session_id,
            remote_id,
            page.cursor,
            api,
            client,
            inserted + page.inserted,
            pages_left - 1
          )

        {_nonempty_page, false} ->
          {:error, {:invalid_coop_activity, :stalled_cursor}}
      end
    else
      false -> {:error, {:invalid_coop_activity, :page}}
      {:error, reason} -> {:error, reason}
    end
  end

  # Recording failure leaves retry custody; it must not turn an otherwise valid
  # admission or work result into an execution failure. A raise is logged: it
  # answered "unavailable" with nothing said, so a bug in Ryker read as Coop
  # being down (2026-10-04 review).
  defp fetch_events(api, client, remote_id, cursor) do
    api.list_events(client, remote_id, cursor, @sync_page_size)
  rescue
    error ->
      Ryker.Rescued.log("Coop activity read", error, __STACKTRACE__)
      {:error, :coop_activity_unavailable}
  catch
    :exit, _ -> {:error, :coop_activity_unavailable}
  end

  # Every evidence field of every event is redacted, and each read the
  # configured secrets again by walking the whole application environment. A
  # worker's page is prepared while its worker row is locked, so the row was
  # held for as long as that took.
  defp prepare_page(events, session) do
    InspectionRedactor.with_configured_secrets(fn -> prepare_events(events, session) end)
  end

  defp prepare_events(events, session) do
    retention = ActivityRetention.context(session)

    events
    |> Enum.reduce_while({:ok, []}, fn event, {:ok, prepared} ->
      case prepare_event(event, session) do
        {:ok, value} -> {:cont, {:ok, [ActivityRetention.mark(value, retention) | prepared]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, prepared} -> ordered_page(Enum.reverse(prepared))
      {:error, reason} -> {:error, reason}
    end
  end

  defp prepare_event(%{} = event, session) do
    payload = Map.get(event, "payload") || %{}

    with true <- Map.keys(event) -- @event_fields == [],
         true <- Enum.all?(@required_event_fields, &Map.has_key?(event, &1)),
         :ok <- reference(event["id"], 512, :event_id),
         true <- event["session_id"] == session.coop_session_id,
         :ok <- positive(event["sequence"], :sequence),
         :ok <- optional_reference(event["turn_id"], 512, :turn_id),
         :ok <- reference(event["type"], 128, :type),
         :ok <- positive(event["version"], :version),
         true <- event["version"] <= 65_535,
         {:ok, occurred_at} <- timestamp(event["occurred_at"]),
         true <- is_map(payload),
         {:ok, payload} <- public_payload(event["type"], payload),
         :ok <- CanonicalJSON.validate(payload, max_bytes: @maximum_payload_bytes) do
      {:ok,
       %{
         coop_turn_id: event["turn_id"],
         kind: event["type"],
         occurred_at: occurred_at,
         payload: payload,
         payload_fingerprint: CanonicalJSON.digest(payload),
         remote_payload_fingerprint:
           Crypto.sha256_hex(CanonicalJSON.wire_encode!(event["payload"] || %{})),
         remote_event_id: event["id"],
         remote_session_id: event["session_id"],
         sequence: event["sequence"],
         version: event["version"]
       }}
    else
      false -> {:error, {:invalid_coop_activity, :event}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp prepare_event(_event, _session), do: {:error, {:invalid_coop_activity, :event}}

  defp ordered_page([]), do: {:ok, []}

  defp ordered_page(events) do
    sequences = Enum.map(events, & &1.sequence)

    if sequences == Enum.sort(Enum.uniq(sequences)) do
      {:ok, events}
    else
      {:error, {:invalid_coop_activity, :sequence}}
    end
  end

  # The direct sync owns the session's `activity_cursor` and moves it with
  # every page it stores.
  defp apply_page(session, events) do
    cursor = session.activity_cursor

    with {:ok, result} <- apply_placement_page(session, events, cursor),
         :ok <- persist_cursor(session, cursor, result.cursor) do
      {:ok, result}
    end
  end

  # A fleet placement keeps its own cursor on the placement row; this stores
  # the page and reports where that cursor now stands without touching the
  # session's.
  defp apply_placement_page(session, events, cursor) do
    {replayed, fresh} = Enum.split_while(events, &(&1.sequence <= cursor))

    with :ok <- verify_replay(session, replayed),
         :ok <- exact_next(cursor, fresh),
         {:ok, inserted} <- insert_fresh(session, fresh) do
      {:ok, %{cursor: next_cursor(fresh, cursor), inserted: inserted}}
    end
  end

  # Only what the session kept can be compared: a learning session's replayed
  # narration was never stored, and refusing it would stop the worker's stream.
  defp verify_replay(session, events) do
    kinds = retained_kinds(session)

    events
    |> Enum.filter(&(&1.kind in kinds))
    |> verify_replayed_activity(session)
  end

  defp verify_replayed_activity([], _session), do: :ok

  defp verify_replayed_activity(events, session) do
    sequences = Enum.map(events, & &1.sequence)

    stored =
      session.id
      |> ActivityEvent.Query.replay_identities(session.coop_session_id, sequences)
      |> Repo.all()
      |> Map.new(&{&1.sequence, &1})

    case Enum.find(events, &(not replayed_activity?(stored[&1.sequence], &1))) do
      nil -> :ok
      event -> {:error, {:coop_activity_replay_conflict, event.sequence}}
    end
  end

  # A replayed event is the same event when its identity, its raw remote
  # payload and its time agree; the stored projection is never re-derived.
  defp replayed_activity?(nil, _event), do: false

  defp replayed_activity?(activity, event) do
    fields = [:remote_event_id, :coop_turn_id, :kind, :version]

    Map.take(activity, fields) == Map.take(event, fields) and
      activity.remote_payload_fingerprint == event.remote_payload_fingerprint and
      DateTime.compare(activity.occurred_at, event.occurred_at) == :eq
  end

  defp exact_next(_cursor, []), do: :ok

  defp exact_next(cursor, [first | rest]) do
    expected = Enum.to_list((cursor + 1)..(cursor + length(rest) + 1))
    received = Enum.map([first | rest], & &1.sequence)

    if received == expected,
      do: :ok,
      else: {:error, {:coop_activity_cursor_gap, cursor + 1, first.sequence}}
  end

  # Retained activity has exactly one owner, an episode or an admission input.
  # A learning, self-analysis or repository-reading session has neither, so
  # it keeps only the record of each prompt its worker sent, which its run's
  # card shows, and its narration is acknowledged and not kept. Refusing that
  # narration wedged the fleet: every worker sync of a learning session
  # answered 500 until the placement expired.
  defp retained_kinds(%Session{episode_id: nil, admission_input_id: nil}), do: ["prompt.sent"]
  defp retained_kinds(_session), do: @activity_kinds

  defp insert_fresh(session, events) do
    kinds = retained_kinds(session)
    now = DateTime.utc_now()

    rows = for event <- events, event.kind in kinds, do: activity_row(session, event, now)

    rows
    |> Enum.chunk_every(@insert_batch)
    |> Enum.each(fn batch ->
      {inserted, _} = Repo.insert_all(ActivityEvent, batch, on_conflict: :nothing)
      if inserted != length(batch), do: Repo.rollback({:coop_activity_store, :event_conflict})
    end)

    announce_inserted({:ok, length(rows)}, session)
  end

  defp activity_row(session, event, now) do
    event
    |> ActivityRetention.expire()
    |> Map.put(:episode_id, session.episode_id)
    |> Map.put(:admission_input_id, session.admission_input_id)
    |> Map.put(:session_id, session.id)
    |> ActivityEvent.Changeset.insert()
    |> case do
      %{valid?: true, changes: row} -> Map.merge(row, %{id: Repo.generate_id(), inserted_at: now})
      changeset -> Repo.rollback({:coop_activity_store, changeset.errors})
    end
  end

  # What a turn is doing shows on its request's page, and what routing is
  # doing on its message's.
  defp announce_inserted({:ok, inserted}, %Session{episode_id: nil, admission_input_id: nil}),
    do: {:ok, inserted}

  defp announce_inserted({:ok, inserted}, session) when inserted > 0 do
    Episodes.broadcast_episode_updated(session.episode_id)

    if session.admission_input_id,
      do: Ingress.Inbox.broadcast_input_updated(session.admission_input_id)

    {:ok, inserted}
  end

  defp announce_inserted(result, _session), do: result

  defp next_cursor([], cursor), do: cursor
  defp next_cursor(events, _cursor), do: List.last(events).sequence

  defp persist_cursor(_session, cursor, cursor), do: :ok

  defp persist_cursor(session, _previous, cursor) do
    changeset = Session.Changeset.advance_activity_cursor(session, cursor)

    case Repo.update(changeset) do
      {:ok, _session} -> :ok
      {:error, changeset} -> {:error, {:coop_activity_cursor, changeset.errors}}
    end
  end

  defp reference(value, maximum, _field)
       when is_binary(value) and byte_size(value) >= 1 and byte_size(value) <= maximum do
    if String.valid?(value) and not String.contains?(value, <<0>>),
      do: :ok,
      else: {:error, {:invalid_coop_activity, :text}}
  end

  defp reference(_value, _maximum, field), do: {:error, {:invalid_coop_activity, field}}

  defp optional_reference(nil, _maximum, _field), do: :ok
  defp optional_reference(value, maximum, field), do: reference(value, maximum, field)

  defp positive(value, _field) when is_integer(value) and value > 0, do: :ok
  defp positive(_value, field), do: {:error, {:invalid_coop_activity, field}}

  defp timestamp(value) when is_binary(value) do
    case UTCDateTime.parse(value) do
      {:ok, datetime} -> {:ok, datetime}
      :error -> {:error, {:invalid_coop_activity, :occurred_at}}
    end
  end

  defp timestamp(_value), do: {:error, {:invalid_coop_activity, :occurred_at}}

  defp persist_sync_obligation(session_id, {:ok, _receipt}) do
    _ = Repo.update_all(Session.Query.by_id(session_id), set: [activity_sync_pending: false])

    :ok
  end

  defp persist_sync_obligation(session_id, {:error, _reason}) do
    _ = Repo.update_all(Session.Query.by_id(session_id), set: [activity_sync_pending: true])

    :ok
  end

  defp retry_sync(session, api, client) do
    case sync(session, api, client) do
      {:ok, _receipt} -> {:ok, {:synced, session.id}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp public_payload(kind, _payload) when kind not in @activity_kinds, do: {:ok, %{}}

  defp public_payload("tool.started", payload) do
    with {:ok, tool_call_id} <- public_text(payload["tool_call_id"], 1_024, :tool_call_id) do
      visible = public_tool_input(payload["input"])

      {:ok,
       enrich_tool(compact_map(%{"tool_call_id" => tool_call_id, "input" => visible}), payload)}
    end
  end

  defp public_payload("tool.completed", payload) do
    with {:ok, tool_call_id} <- public_text(payload["tool_call_id"], 1_024, :tool_call_id),
         {:ok, status} <- public_enum(payload["status"], ~w(completed failed cancelled), :status) do
      {:ok, enrich_tool(%{"tool_call_id" => tool_call_id, "status" => status}, payload)}
    end
  end

  defp public_payload("model.plan", payload) do
    count =
      cond do
        is_integer(payload["step_count"]) -> payload["step_count"]
        is_list(payload["entries"]) -> length(payload["entries"])
        true -> 0
      end

    if count >= 0 and count <= 32 do
      entries =
        case payload["entries"] do
          entries when is_list(entries) ->
            Enum.filter(entries, &is_map/1)
            |> Enum.map(&Map.take(&1, ~w(content text status priority withheld)))

          _ ->
            []
        end

      {:ok,
       %{"step_count" => count, "entries" => sanitize_evidence(entries), "evidence_version" => 1}}
    else
      {:error, {:invalid_coop_activity, :step_count}}
    end
  end

  # A worker narrates the model's thoughts and progress in words; one older
  # than 2026-09-29 sent a thought's time only, and a field that scanned as
  # carrying a likely secret arrives as `withheld` instead of its text.
  defp public_payload(kind, payload) when kind in ["model.thought", "model.progress"] do
    base = withheld(%{"evidence_version" => 1}, payload)

    case payload["text"] do
      nil ->
        {:ok, base}

      text ->
        with {:ok, text} <- public_text(text, 65_536, :text) do
          artifact = InspectionRedactor.artifact(text, max_bytes: 16_384)
          {:ok, Map.merge(base, %{"text" => artifact.text, "truncated" => artifact.truncated})}
        end
    end
  end

  defp public_payload("permission.decided", payload) do
    with {:ok, outcome} <-
           public_enum(payload["outcome"], ~w(selected allowed denied cancelled), :outcome) do
      result =
        %{"outcome" => outcome}
        |> optional_public_text("tool_call_id", payload["tool_call_id"], 1_024)
        |> optional_public_text("option_kind", payload["option_kind"], 32)
        |> optional_public_text("title", payload["title"], 1_024)
        |> withheld(payload)

      {:ok, result}
    end
  end

  defp public_payload("activity.elided", payload) do
    case payload["dropped"] do
      dropped when is_integer(dropped) and dropped >= 0 -> {:ok, %{"dropped" => dropped}}
      _invalid -> {:error, {:invalid_coop_activity, :dropped}}
    end
  end

  defp public_payload("preset.peer", payload) do
    with true <- Ryker.CoopFleet.JobPreset.role_name?(payload["role"]),
         count when is_integer(count) and count >= 0 <- payload["failed_attempts"],
         {:ok, _mode} <- public_enum(payload["mode"], ~w(consult delegate native), :mode),
         {:ok, _status} <-
           public_enum(payload["status"], ~w(answered failed not_called unknown), :status) do
      {:ok, Map.take(payload, ~w(role mode status failed_attempts))}
    else
      _ -> {:error, {:invalid_coop_activity, :preset_peer}}
    end
  end

  defp public_payload("provider.backoff", payload) do
    result =
      %{}
      |> optional_public_integer("attempt", payload["attempt"])
      |> optional_public_integer("retry_after_seconds", payload["retry_after_seconds"])
      |> optional_public_text("target", payload["target"], 256)
      |> optional_public_text("next_target", payload["next_target"], 256)
      |> optional_public_timestamp("reset_at", payload["reset_at"])
      |> optional_public_timestamp("all_limited_until", payload["all_limited_until"])

    {:ok, result}
  end

  # One sealed filtered run's outcome, as the worker grouped it. The daemon
  # already applied its policy's destination projection, so a withheld name
  # arrives as the literal "name withheld"; this bounds and types the fields and
  # discloses nothing further. Counts stay counts: unknown is never zero.
  defp public_payload("network", payload) do
    denials =
      payload
      |> Map.get("denials", [])
      |> Enum.filter(&is_map/1)
      |> Enum.take(32)
      |> Enum.map(&Map.take(&1, ~w(destination basis count)))

    result =
      %{"evidence_version" => 1, "denials" => sanitize_evidence(denials)}
      |> optional_public_text("run_id", payload["run_id"], 256)
      |> optional_public_text("allowed_traffic", payload["allowed_traffic"], 512)
      |> optional_public_text("evidence_id", payload["evidence_id"], 256)
      |> optional_public_integer("omitted_destinations", payload["omitted_destinations"])

    result =
      case payload["alerts"] do
        alerts when is_list(alerts) ->
          Map.put(result, "alerts", alerts |> Enum.filter(&is_binary/1) |> Enum.take(16))

        _absent ->
          result
      end

    {:ok, Map.put(result, "detail_truncated", payload["detail_truncated"] == true)}
  end

  defp public_payload("provider.alive", payload) do
    {:ok,
     %{}
     |> optional_public_integer("frames", payload["frames"])
     |> optional_public_integer("bytes", payload["bytes"])}
  end

  # What one prompt carried, recorded by the worker at the send: Ryker's prompt
  # and output schema by digest, and the text Coop wrote around them as sent,
  # each part with its digest (`ControlPlane.SentPrompts` rebuilds the text).
  # A record this cannot read is kept as unreadable rather than refused: a
  # refused page stops the worker's whole event stream.
  defp public_payload("prompt.sent", payload) do
    case prompt_record(payload) do
      {:ok, record} -> {:ok, record}
      :error -> {:ok, %{"unreadable" => true}}
    end
  end

  defp prompt_record(%{"version" => 1} = payload) do
    with state when state in ~w(sent failed uncertain) <- payload["state"],
         digest when is_binary(digest) <- prompt_digest(payload["text_sha256"]),
         bytes when is_integer(bytes) and bytes >= 0 <- payload["text_bytes"],
         parts when is_list(parts) and length(parts) <= @prompt_record_items <- payload["parts"],
         {:ok, parts} <- prompt_parts(parts),
         blocks when is_list(blocks) and length(blocks) <= @prompt_record_items <-
           payload["blocks"] || [] do
      {:ok,
       %{
         "version" => 1,
         "state" => state,
         "text_sha256" => digest,
         "text_bytes" => bytes,
         "parts" => parts,
         "blocks" => Enum.flat_map(blocks, &prompt_block/1)
       }}
    else
      _unreadable -> :error
    end
  end

  defp prompt_record(_payload), do: :error

  # Every part readable, and the text they carry inside its bound.
  defp prompt_parts(parts) do
    kept = Enum.map(parts, &prompt_part/1)
    text_bytes = kept |> Enum.map(&prompt_text_bytes/1) |> Enum.sum()

    if Enum.all?(kept, &match?({:ok, _part}, &1)) and text_bytes <= @prompt_record_text_bytes,
      do: {:ok, Enum.map(kept, fn {:ok, part} -> part end)},
      else: :error
  end

  defp prompt_text_bytes({:ok, %{"text" => text}}), do: byte_size(text)
  defp prompt_text_bytes(_part), do: 0

  defp prompt_part(%{"kind" => kind, "bytes" => bytes} = part)
       when kind in @prompt_part_kinds and is_integer(bytes) and bytes >= 0 do
    case prompt_digest(part["sha256"]) do
      nil -> :error
      digest -> prompt_part(kind, %{"kind" => kind, "sha256" => digest, "bytes" => bytes}, part)
    end
  end

  defp prompt_part(_part), do: :error

  defp prompt_part("text", base, part), do: prompt_text(base, part["text"])

  defp prompt_part("withheld", base, part),
    do: {:ok, optional_public_text(base, "reason", part["reason"], 256)}

  defp prompt_part(_digest_only, base, _part), do: {:ok, base}

  # Kept as sent unless Ryker's redactor finds a secret in it; then kept
  # redacted and marked, so its model call says the copy is not exact.
  defp prompt_text(base, text) when is_binary(text) and byte_size(text) > 0 do
    if String.valid?(text) and Crypto.sha256_hex(text) == base["sha256"] do
      redacted = InspectionRedactor.redact(text, InspectionRedactor.configured_secrets())

      {:ok,
       base
       |> Map.put("text", redacted)
       |> then(&if(redacted == text, do: &1, else: Map.put(&1, "redacted", true)))}
    else
      :error
    end
  end

  defp prompt_text(_base, _text), do: :error

  defp prompt_block(%{} = block) do
    [
      %{}
      |> optional_public_text("type", block["type"], 32)
      |> optional_public_text("name", block["name"], 256)
      |> optional_public_text("media_type", block["media_type"], 256)
      |> optional_public_integer("bytes", block["bytes"])
      |> then(
        &if(digest = prompt_digest(block["sha256"]), do: Map.put(&1, "sha256", digest), else: &1)
      )
    ]
  end

  defp prompt_block(_block), do: []

  defp prompt_digest(value) when is_binary(value) do
    if value =~ ~r/\A[0-9a-f]{64}\z/, do: value
  end

  defp prompt_digest(_value), do: nil

  defp enrich_tool(base, payload) do
    evidence =
      payload
      |> InspectionRedactor.tool_display()
      |> Map.put("path_context", ActivityPaths.sanitize(payload["path_context"]))
      |> Map.take(~w(title kind input output content locations error path_context withheld))
      |> Map.reject(fn {_key, value} -> is_nil(value) end)
      |> Map.new(fn {key, value} -> {key, sanitize_evidence(value)} end)

    Map.merge(base, evidence) |> Map.put("evidence_version", 1)
  end

  # Which narrated fields the worker withheld and why ("likely GitHub token"):
  # names and short reasons only.
  defp withheld(result, %{"withheld" => %{} = withheld}) do
    reasons =
      for {field, reason} <- Enum.take(withheld, 16),
          is_binary(field) and byte_size(field) <= 64,
          is_binary(reason) and byte_size(reason) <= 256,
          into: %{},
          do: {field, reason}

    if reasons == %{}, do: result, else: Map.put(result, "withheld", sanitize_evidence(reasons))
  end

  defp withheld(result, _payload), do: result

  @doc """
  One retained evidence value: redacted, and cut to a marked preview when it
  exceeds the bound every retained tool body shares.
  """
  @spec sanitize_evidence(term()) :: term()
  def sanitize_evidence(value) do
    case InspectionRedactor.artifact(value, max_bytes: 16_384) do
      %{truncated: true, text: text} -> %{"preview" => text, "truncated" => true}
      %{text: nil} -> nil
      %{text: text} -> evidence_value(text)
    end
  end

  defp evidence_value(text) do
    case Jason.decode(text) do
      {:ok, decoded} when is_map(decoded) or is_list(decoded) ->
        # Keep redacted JSON text if decoding it would reintroduce NUL into
        # a stored key or value. Distinct keys remain distinct.
        if String.contains?(text, "\\u0000") and CanonicalJSON.validate(decoded) != :ok,
          do: text,
          else: decoded

      _ ->
        text
    end
  end

  defp public_tool_input(%{} = input) do
    arguments = public_tool_arguments(input["arguments"])

    %{}
    |> optional_public_text("server", input["server"], 128)
    |> optional_public_text("tool", input["tool"], 128)
    |> optional_public_text(
      "operation",
      arguments["action_id"] || input["action_id"] || input["operation"],
      128
    )
  end

  defp public_tool_input(_missing), do: %{}
  defp public_tool_arguments(%{} = arguments), do: arguments
  defp public_tool_arguments(_arguments), do: %{}

  defp public_text(value, maximum, _field)
       when is_binary(value) and byte_size(value) >= 1 and byte_size(value) <= maximum do
    if String.valid?(value) and not String.contains?(value, <<0>>),
      do: {:ok, value},
      else: {:error, {:invalid_coop_activity, :text}}
  end

  defp public_text(_value, _maximum, field), do: {:error, {:invalid_coop_activity, field}}

  defp public_enum(value, allowed, field) do
    if value in allowed,
      do: {:ok, value},
      else: {:error, {:invalid_coop_activity, field}}
  end

  defp optional_public_text(result, _key, nil, _maximum), do: result

  defp optional_public_text(result, key, value, maximum) do
    case public_text(value, maximum, key) do
      {:ok, visible} -> Map.put(result, key, visible)
      {:error, _reason} -> result
    end
  end

  defp optional_public_integer(result, key, value)
       when is_integer(value) and value >= 0,
       do: Map.put(result, key, value)

  defp optional_public_integer(result, _key, _value), do: result

  defp optional_public_timestamp(result, key, value) when is_binary(value) do
    case timestamp(value) do
      {:ok, datetime} -> Map.put(result, key, DateTime.to_iso8601(datetime))
      {:error, _reason} -> result
    end
  end

  defp optional_public_timestamp(result, _key, _value), do: result

  defp compact_map(value), do: Map.reject(value, fn {_key, nested} -> nested in [nil, %{}] end)
end
