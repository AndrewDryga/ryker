defmodule Ryker.CoopFleet.Bridge do
  @moduledoc """
  Synchronous Ryker-side adapter over durable worker commands.

  Work remains the caller-facing state machine. This bridge places its exact
  immutable session, enqueues one idempotent API request, and waits only on
  the durable command row: woken when it settles, and reading it again each
  `poll_interval_ms` for an end nothing announces. Network delivery and worker
  retries happen through the outbound poll protocol.
  """
  alias Ryker.CoopFleet.{Bodies, Checkpoints, Command, ControlPlane, Placement}
  alias Ryker.CoopFleet.ControlPlane.Commands
  alias Ryker.Repo
  alias Ryker.Work

  @option_keys [
    :body_root,
    :checkpoint_key,
    :enqueue_guard,
    :capability_names,
    :capability_versions,
    :lease_seconds,
    :max_waits,
    :poll_interval_ms,
    :wait,
    :workspace_ref
  ]

  @spec execute(Work.Session.t(), String.t(), map(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def execute(%Work.Session{} = session, kind, payload, idempotency_key, options) do
    with {:ok, settings} <- settings(options),
         {:ok, command} <-
           guarded_enqueue(session, kind, payload, idempotency_key, settings),
         :ok <- Checkpoints.prepare_restore(command, options) do
      await_settled(command.id, settings)
    end
  end

  def execute(_session, _kind, _payload, _idempotency_key, _options),
    do: {:error, {:invalid_coop_worker_bridge, :session}}

  # Only durable enqueue is fenced. Waiting inside the guard's transaction
  # would hide the command from the worker until the caller timed out.
  defp guarded_enqueue(session, kind, payload, key, settings) do
    enqueue = fn -> enqueue(session, kind, payload, key, settings) end
    if settings.enqueue_guard, do: settings.enqueue_guard.(kind, enqueue), else: enqueue.()
  end

  defp enqueue(session, kind, payload, key, settings) do
    result =
      Commands.with_session_command(session.id, key, fn current, command ->
        enqueue_locked(command, current, session, kind, payload, key, settings)
      end)

    case result do
      {:ok, {:placement_ended, reason}} -> {:error, reason}
      result -> result
    end
  end

  defp enqueue_locked(%Command{} = command, current, _original, kind, payload, key, _settings) do
    expected =
      if Commands.local_fence?(command) and kind == "create_session",
        do: Commands.create_intent(current, payload["external_ref"]),
        else: payload

    if command.session_id == current.id and command.kind == kind and command.payload == expected,
      do: command,
      else: Repo.rollback({:coop_worker_command_conflict, key})
  end

  defp enqueue_locked(nil, current, original, kind, payload, key, settings) do
    validate_new_create(current, original, kind)

    with {:ok, placement} <- place_command(current, kind, key, settings),
         {:ok, command} <- ControlPlane.enqueue_command(placement.id, kind, payload, key) do
      command
    else
      # Retiring an expired placement must commit even when no command was
      # enqueued. Rolling it back makes every recovery retry retire it again.
      {:error, {:coop_session_replacement_required, _, _} = reason} ->
        {:placement_ended, reason}

      {:error, reason} ->
        Repo.rollback(reason)
    end
  end

  defp place_command(session, "create_session", key, settings) do
    ControlPlane.place_create_session(
      session.id,
      key,
      requirements(session, settings),
      settings.lease_seconds
    )
  end

  # Cleanup may have fenced the original work placement. The guarded
  # retained save can use only the latest live holder, never a new worker.
  defp place_command(
         %Work.Session{cleanup_status: :retained} = session,
         "checkpoint_workspace",
         "ryker:retained:" <> _,
         %{enqueue_guard: guard, workspace_ref: workspace} = settings
       )
       when is_function(guard, 2) do
    session.id
    |> Placement.Query.by_session_id()
    |> Placement.Query.ordered_by_generation_desc()
    |> Placement.Query.limit_to(1)
    |> Placement.Query.lock_for_update()
    |> Repo.fetch()
    |> case do
      {:ok,
       %Placement{
         state: :active,
         requirements: %{"workspace_ref" => ^workspace, "purpose" => "stop_or_cleanup"}
       } = placement} ->
        {:ok, placement}

      {:ok, %Placement{requirements: %{"workspace_ref" => ^workspace}}} ->
        # A bound work placement can still recover on its previous worker
        # through the normal job, capacity and authority checks.
        place_session(session, settings)

      _ ->
        {:error, :coop_cleanup_only_placement}
    end
  end

  defp place_command(session, _kind, _key, settings), do: place_session(session, settings)

  defp place_session(session, settings) do
    ControlPlane.place_session(
      session.id,
      requirements(session, settings),
      settings.lease_seconds
    )
  end

  defp validate_new_create(current, original, "create_session") do
    unless current.cleanup_status == :active and is_nil(current.coop_session_id) and
             current.create_generation == original.create_generation and
             Commands.create_intent(current) == Commands.create_intent(original) and
             current.worker_job_digest == original.worker_job_digest,
           do: Repo.rollback({:coop_fleet_authority_mismatch, :worker_job})
  end

  defp validate_new_create(_current, _original, _kind), do: :ok

  @doc "Whether a worker would take this session's placement now, without taking a slot."
  @spec accepts?(Work.Session.t(), keyword()) :: boolean()
  def accepts?(%Work.Session{} = session, options) do
    case settings(options) do
      {:ok, settings} -> ControlPlane.worker_available?(session, requirements(session, settings))
      {:error, _reason} -> false
    end
  end

  @doc """
  Places `session` as `execute/5` would, without enqueuing anything. A session bound to a
  worker session goes back to the worker holding it or nowhere.
  """
  @spec place(Work.Session.t(), keyword()) :: {:ok, Placement.t()} | {:error, term()}
  def place(%Work.Session{} = session, options) do
    with {:ok, settings} <- settings(options), do: place_session(session, settings)
  end

  @doc "The capabilities and workspace the bridge requires for this session, without placing it."
  def placement_requirements(session, options) do
    with {:ok, settings} <- settings(options), do: {:ok, requirements(session, settings)}
  end

  defp requirements(session, settings) do
    versions =
      Enum.reduce(
        [{"runtime", "project-runtime"}, {"preset", "job-preset"}],
        settings.capability_versions,
        fn
          {field, capability}, versions ->
            if get_in(session.worker_job_document, [field, "version"]) == 1,
              do: Map.put(versions, capability, "1"),
              else: versions
        end
      )

    %{
      capability_names: settings.capability_names,
      capability_versions:
        versions
        |> publication_capabilities(session.publication_target)
        |> fast_capability(session.worker_job_document)
        |> model_proxy_capability(session.worker_job_document)
        |> service_budget_capability(session.worker_job_document)
        |> input_capability(session.worker_job_document),
      repository_ref: session.repository_ref,
      workspace_ref: settings.workspace_ref
    }
  end

  # A model asking for its provider's fast mode (+fast) is a target an older worker refuses
  # whole, so such a job goes only to a worker that proves it accepts one.
  defp fast_capability(versions, %{} = job) do
    roles = get_in(job, ["preset", "roles"]) || []
    targets = List.wrap(job["targets"]) ++ Enum.flat_map(roles, &List.wrap(&1["targets"]))

    if Enum.any?(targets, &(is_binary(&1) and String.contains?(&1, "+fast@"))),
      do: Map.put(versions, "fast-target", "1"),
      else: versions
  end

  defp fast_capability(versions, _job), do: versions

  defp input_capability(versions, %{"workspace_input" => %{}}),
    do: Map.put(versions, "fleet-workspace-input", "1")

  defp input_capability(versions, _job), do: versions

  defp service_budget_capability(versions, %{"runtime" => %{"service_memory_bytes" => _}}) do
    Map.merge(versions, %{"project-service-budget" => "1", "project-service-memory" => "1"})
  end

  defp service_budget_capability(versions, %{"runtime" => %{"max_services" => count}})
       when count > 0,
       do: Map.put(versions, "project-service-budget", "1")

  defp service_budget_capability(versions, _job), do: versions

  defp model_proxy_capability(versions, %{"model_credentials" => "controller"}),
    do: Map.put(versions, "model-proxy", "1")

  defp model_proxy_capability(versions, _job), do: versions

  defp publication_capabilities(versions, nil), do: versions

  defp publication_capabilities(versions, %{"kind" => "existing_pull_request"}),
    do: Map.put(versions, "existing-pr-publication", "1")

  @spec await_command(Ecto.UUID.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def await_command(command_id, options) do
    with {:ok, settings} <- settings(options) do
      await_settled(command_id, settings)
    end
  end

  # Subscribed before the first read: a result that lands before it, that
  # read finds, and one after, its message wakes the wait.
  defp await_settled(command_id, settings) do
    alias = Commands.subscribe_settled(command_id)
    settings = %{settings | wait: settings.wait || settled_wait(command_id, settings)}

    try do
      await(command_id, settings, settings.max_waits)
    after
      Commands.unsubscribe_settled(command_id, alias)
      flush_settled(command_id)
    end
  end

  # A read can find the command settled before its message is taken, and a
  # GenServer that waited then got the message later as an unexpected one,
  # logged as an error (2026-10-09). The wait is over; its messages go with it.
  defp flush_settled(command_id) do
    receive do
      {:coop_command_settled, ^command_id} -> flush_settled(command_id)
    after
      0 -> :ok
    end
  end

  defp settled_wait(command_id, %{poll_interval_ms: interval}) do
    fn ->
      receive do
        {:coop_command_settled, ^command_id} -> :ok
      after
        interval -> :ok
      end
    end
  end

  # `left` is how many more waits the caller allows. The row is read after
  # each, the last too: the result that ended the last wait was never read,
  # and the caller timed out holding it.
  defp await(command_id, settings, left) do
    case Repo.fetch(Command.Query.by_id(command_id)) do
      {:ok,
       %Command{placement_id: nil, status: :failed, error: %{"code" => "operation_not_enqueued"}} =
           command} ->
        await_result(command, command_id, settings, left)

      # A result settles only while its placement is current
      # (`ControlPlane.Commands.apply_command_result/4`), so a succeeded command
      # answers after that placement ends. A finished answer's checkpoint was
      # refused as needing a new session hours after it succeeded, once the
      # worker's placements were replaced (2026-10-12).
      {:ok, %Command{status: :succeeded} = command} ->
        await_result(command, command_id, settings, left)

      {:ok, %Command{} = command} ->
        with :ok <- current_command_placement(command) do
          await_result(command, command_id, settings, left)
        end

      {:error, :not_found} ->
        await_result(nil, command_id, settings, left)
    end
  end

  defp await_result(%Command{status: :succeeded} = command, _id, settings, _left),
    do: command_response(command, settings.body_root, settings.checkpoint_key)

  defp await_result(%Command{status: :failed, error: error}, _id, _settings, _left)
       when is_map(error) do
    {:error,
     {:coop_error, Map.get(error, "status", 0), error["code"] || "worker_command_failed",
      error["detail"] || "worker command failed"}}
  end

  defp await_result(%Command{status: :uncertain, error: error}, _id, _settings, _left)
       when is_map(error),
       do: {:error, {:coop_unavailable, error["detail"] || "worker command outcome is uncertain"}}

  defp await_result(%Command{status: status}, command_id, settings, left)
       when status in [:queued, :delivered, :acknowledged] and left > 0 do
    case settings.wait.() do
      :ok -> await(command_id, settings, left - 1)
      {:error, reason} -> {:error, reason}
      other -> {:error, {:invalid_coop_worker_bridge_wait, other}}
    end
  end

  defp await_result(%Command{status: status}, command_id, _settings, 0)
       when status in [:queued, :delivered, :acknowledged],
       do: {:error, {:coop_worker_command_timeout, command_id}}

  defp await_result(nil, command_id, _settings, _left),
    do: {:error, {:coop_worker_command_not_found, command_id}}

  defp await_result(%Command{}, _command_id, _settings, _left),
    do: {:error, {:invalid_coop_worker_bridge, :command_state}}

  @doc false
  def command_response(%Command{id: id, result: %{"body_ref" => reference} = result}, root, key) do
    with {:ok, stored, ^reference} <- Bodies.fetch(root, id, :response, reference) do
      headers = Map.get(result, "headers", %{})
      streamed_response(result, stored, reference, key, headers)
    end
  end

  def command_response(%Command{result: result}, _root, _key), do: response(result)

  defp streamed_response(result, stored, reference, key, headers) do
    if json_body?(headers) do
      json_response(result, stored, key)
    else
      bodiless = Map.delete(result, "body_ref")

      with {:ok, nil} <- response(bodiless) do
        {:ok, %{stored_body: stored, body_ref: reference, headers: headers}}
      end
    end
  end

  defp json_response(result, stored, key) do
    with {:ok, bytes} <- Bodies.read(stored, key, 8 * 1_024 * 1_024),
         {:ok, body} <- Jason.decode(bytes) do
      response(result |> Map.delete("body_ref") |> Map.put("body", body))
    else
      _ -> {:error, {:coop_protocol_error, :response_body}}
    end
  end

  defp json_body?(headers) do
    Enum.any?(headers, fn {name, value} ->
      String.downcase(name) == "content-type" and
        value |> String.split(";", parts: 2) |> hd() |> String.trim() |> String.downcase() ==
          "application/json"
    end)
  end

  @doc false
  def response(%{"status" => status, "body" => body}) when status in 200..299,
    do: {:ok, body}

  def response(%{"status" => status} = result) when status in 400..599 do
    problem = result["body"] || %{}
    nested = if is_map(problem), do: problem["error"] || problem, else: %{}
    error = if is_map(nested), do: nested, else: %{}

    {:error,
     {:coop_error, status, error["code"] || "coop_request_failed",
      error["detail"] || "Coop API request failed"}}
  end

  def response(%{"status" => status} = result)
      when status in 200..299 and map_size(result) <= 2 and not is_map_key(result, "body_ref"),
      do: {:ok, nil}

  def response(_response), do: {:error, {:invalid_coop_worker_bridge, :response}}

  @doc """
  Whether the placement a command was sent on still carries it: `:ok` while
  it is active, a pending replacement while it is being revoked, and a
  required replacement once it is gone or its lease ran out.
  """
  @spec current_command_placement(Command.t()) :: :ok | {:error, term()}
  def current_command_placement(%Command{} = command) do
    placement = Repo.peek(Placement.Query.by_id(command.placement_id))
    now = Repo.now!()

    cond do
      placement && placement.state == :active &&
          DateTime.compare(placement.lease_expires_at, now) == :gt ->
        :ok

      placement && placement.state == :revoking &&
          DateTime.compare(placement.lease_expires_at, now) == :gt ->
        {:error,
         {:coop_session_replacement_pending, command.session_id, command.placement_generation,
          placement.lease_expires_at}}

      true ->
        {:error,
         {:coop_session_replacement_required, command.session_id, command.placement_generation}}
    end
  end

  defp settings(options) when is_list(options) do
    if valid_option_list?(options) do
      options |> prepare_settings() |> validate_settings()
    else
      invalid_options()
    end
  end

  defp settings(_options), do: {:error, {:invalid_coop_worker_bridge, :options}}

  defp valid_option_list?(options) do
    Keyword.keyword?(options) and Enum.uniq(Keyword.keys(options)) == Keyword.keys(options) and
      Keyword.keys(options) -- @option_keys == []
  end

  defp prepare_settings(options) do
    poll_interval_ms = Keyword.get(options, :poll_interval_ms, 100)

    %{
      body_root: Keyword.get(options, :body_root),
      enqueue_guard: Keyword.get(options, :enqueue_guard),
      checkpoint_key: Keyword.get(options, :checkpoint_key),
      capability_names: Keyword.get(options, :capability_names, []),
      capability_versions: Keyword.get(options, :capability_versions, %{}),
      lease_seconds: Keyword.get(options, :lease_seconds, 60),
      max_waits: Keyword.get(options, :max_waits, 3_000),
      poll_interval_ms: poll_interval_ms,
      wait: Keyword.get(options, :wait),
      workspace_ref: Keyword.get(options, :workspace_ref)
    }
  end

  defp validate_settings(settings) do
    if valid_settings?(settings) do
      {:ok, settings}
    else
      invalid_options()
    end
  end

  defp valid_settings?(settings) do
    Enum.all?([
      is_nil(settings.body_root) or
        (is_binary(settings.body_root) and Path.type(settings.body_root) == :absolute),
      valid_capability_names?(settings.capability_names),
      valid_capability_versions?(settings.capability_versions),
      is_integer(settings.lease_seconds),
      settings.lease_seconds in 1..3_600,
      is_integer(settings.max_waits),
      settings.max_waits in 1..100_000,
      is_integer(settings.poll_interval_ms),
      settings.poll_interval_ms in 1..60_000,
      is_binary(settings.workspace_ref),
      settings.workspace_ref != "",
      is_nil(settings.enqueue_guard) or is_function(settings.enqueue_guard, 2),
      is_nil(settings.wait) or is_function(settings.wait, 0)
    ])
  end

  defp valid_capability_names?(names) when is_list(names), do: Enum.all?(names, &is_binary/1)
  defp valid_capability_names?(_names), do: false

  defp valid_capability_versions?(versions)
       when is_map(versions) and map_size(versions) <= 100 do
    Enum.all?(versions, fn {name, version} ->
      is_binary(name) and name != "" and is_binary(version) and version != ""
    end)
  end

  defp valid_capability_versions?(_versions), do: false

  defp invalid_options, do: {:error, {:invalid_coop_worker_bridge, :options}}
end
