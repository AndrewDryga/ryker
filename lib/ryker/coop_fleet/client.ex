defmodule Ryker.CoopFleet.Client do
  @moduledoc """
  Coop API adapter backed by the durable outbound worker command plane.

  It preserves the existing Work executor contract while replacing direct
  Unix-socket calls with placed, leased, idempotent worker commands.
  """
  @behaviour Ryker.Coop.API
  alias Ryker.{Artifacts, CanonicalJSON}
  alias Ryker.CoopFleet.{Bodies, Bridge, Checkpoints, Command, ControlPlane}
  alias Ryker.CoopFleet.ControlPlane.Commands
  alias Ryker.CoopFleet.{JobAuthority, Placement, Requests, Worker}
  alias Ryker.CoopFleet.WorkspaceCheckpointTransfer
  alias Ryker.Crypto
  alias Ryker.Reference
  alias Ryker.Repo
  alias Ryker.Retention
  alias Ryker.Work
  require Logger

  @fields [:bridge, :bridge_options, :source_root]
  @option_keys [
    :body_root,
    :checkpoint_key,
    :bridge,
    :capability_names,
    :capability_versions,
    :lease_seconds,
    :max_waits,
    :poll_interval_ms,
    :source_root,
    :wait,
    :workspace_ref
  ]
  @enforce_keys [:bridge, :bridge_options]
  @cleanup_operations %{
    "api_request" => {"Discard", "session"},
    "close_session" => {"CloseSession", "session"},
    "discard_session" => {"Discard", "session"},
    "plan_discard" => {"PlanDiscard", "discard_plan"}
  }
  # Crash reports print a struct with inspect; the bridge options carry the
  # checkpoint key and the value of every saved credential.
  @derive {Inspect, except: [:bridge_options]}
  defstruct @fields

  @type t :: %__MODULE__{bridge: module(), bridge_options: keyword()}

  @repository_freshness_capability "repository-freshness"
  @review_commit_message_capability %{"name" => "review-commit-message", "version" => "1"}
  @commit_title_bytes 80
  @conventional_subject ~r/\A(?<type>build|chore|ci|docs|feat|fix|perf|refactor|revert|style|test)(?<scope>\([^()]+\))?(?<breaking>!)?: (?<subject>\S.*)\z/

  @doc """
  The capability versions a worker must advertise to be given a session:
  version-2 source freshness receipts, and Coop's `job-setup:2`, because every
  job Ryker freezes is a version-2 JobSpec that an older worker refuses
  (Coop 33ea84fe).
  """
  @spec capability_versions() :: %{String.t() => String.t()}
  def capability_versions, do: %{"job-setup" => "2", "repository-freshness" => "2"}

  @spec new(keyword() | map()) :: {:ok, t()} | {:error, term()}
  def new(options) do
    with {:ok, options} <- normalize_options(options),
         true <- valid_workspace_ref?(options[:workspace_ref]),
         true <- is_atom(Map.get(options, :bridge, Bridge)) do
      bridge = Map.get(options, :bridge, Bridge)

      {:ok,
       %__MODULE__{
         bridge: bridge,
         source_root: Map.get(options, :source_root),
         bridge_options:
           options
           |> Map.drop([:bridge, :source_root])
           |> Map.put_new(:capability_names, ["controller-tools"])
           |> Map.put_new(:capability_versions, %{})
           |> Enum.to_list()
       }}
    else
      false ->
        {:error, {:invalid_coop_fleet_client, :options}}

      {:error, {:invalid_coop_fleet_client, :options}} ->
        {:error, {:invalid_coop_fleet_client, :options}}
    end
  end

  @doc "Fences only command enqueue; the worker receipt is awaited after the fence commits."
  def with_enqueue_guard(%__MODULE__{} = client, guard) when is_function(guard, 2),
    do: %{client | bridge_options: Keyword.put(client.bridge_options, :enqueue_guard, guard)}

  @impl true
  def prepare_create_session(client, key, policy, task, source) do
    with {:ok, session} <- create_session_identity(key, task),
         :ok <- exact_authority(session, policy, source),
         {:ok, _session} <- JobAuthority.ensure_pinned(session, client.source_root),
         do: :ok
  end

  @impl true
  def create_session(client, key, policy, task, source) do
    with {:ok, session} <- create_session_identity(key, task),
         :ok <- exact_authority(session, policy, source),
         {:ok, payload} <- create_payload_for_authority(session, task),
         {:ok, remote} <- execute(client, session, "create_session", payload, key) do
      ensure_workspace(client, session, remote, key, :attempt)
    end
  end

  # The fleet forwards only the authority Work custody persisted: a worker never
  # receives a policy or repository source other than the one pinned on the
  # session it is being asked to create.
  defp exact_authority(%Work.Session{} = session, policy, source) do
    with {:ok, source} <- repository_source(source) do
      cond do
        session.policy != policy ->
          {:error, {:coop_fleet_authority_mismatch, :policy}}

        not Work.RepositorySource.same?(session.repository_source, source) ->
          {:error, {:coop_fleet_authority_mismatch, :repository_source}}

        true ->
          :ok
      end
    end
  end

  defp repository_source(source) do
    case Work.RepositorySource.parse_optional(source) do
      {:ok, source} -> {:ok, source}
      {:error, _reason} -> {:error, {:invalid_coop_request, :repository_source}}
    end
  end

  # `mode` is `:attempt` when Work sends the create, or polls the operation it
  # answered, and `:fence` when a stop asks what that create did.
  defp ensure_workspace(_client, %Work.Session{workspace_task: nil}, remote, _create_key, _mode),
    do: {:ok, remote}

  defp ensure_workspace(
         client,
         %Work.Session{workspace_task: task} = session,
         %{"session" => remote},
         create_key,
         mode
       )
       when is_map(task) do
    with coop_session_id when is_binary(coop_session_id) <- remote["id"],
         revision when is_integer(revision) and revision > 0 <- remote["revision"],
         {:ok, checkpoint} <- restore_checkpoint(session) do
      identity = %{
        "create_key" => create_key,
        "checkpoint" => checkpoint,
        "session_id" => session.id,
        "task" => task
      }

      payload =
        %{
          "coop_session_id" => coop_session_id,
          "expected_revision" => revision,
          "task" => task
        }
        |> maybe_put_checkpoint(checkpoint)

      {payload, key} = workspace_request(session, coop_session_id, identity, payload, mode)
      ensure_workspace_command(client, session, payload, key)
    else
      {:error, reason} -> {:error, reason}
      _invalid -> {:error, {:coop_protocol_error, :create_session_response}}
    end
  end

  defp ensure_workspace(_client, _session, %{"operation" => operation} = response, _key, _mode)
       when is_map(operation), do: {:ok, response}

  defp ensure_workspace(_client, _session, _response, _key, _mode),
    do: {:error, {:coop_protocol_error, :create_session_response}}

  defp ensure_workspace_command(client, session, %{"checkpoint" => _checkpoint} = payload, key) do
    case Repo.fetch(Command.Query.by_idempotency_key(key)) do
      {:ok, %Command{kind: "ensure_workspace", status: :uncertain} = command} ->
        reconcile_workspace_restore(client, session, payload, key, command)

      {:ok,
       %Command{
         kind: "ensure_workspace",
         status: :succeeded,
         result: %{"status" => 500, "body" => %{"error" => %{"code" => "internal_error"}}}
       } = command} ->
        reconcile_workspace_restore(client, session, payload, key, command)

      _not_an_interrupted_restore ->
        execute(client, session, "ensure_workspace", payload, key)
    end
  end

  defp ensure_workspace_command(client, session, payload, key),
    do: execute(client, session, "ensure_workspace", payload, key)

  # A lost restore response is kept by the fleet under its original key.
  # Replaying it cannot answer whether Coop restored the bundle. Read the
  # operation on the same placement before using that session.
  defp reconcile_workspace_restore(client, session, payload, key, command) do
    exact =
      command.session_id == session.id and command.operation_key == key and
        Map.delete(command.payload, "expected_revision") ==
          Map.delete(payload, "expected_revision")

    with true <- exact,
         :ok <- Bridge.current_command_placement(command),
         {:ok, operation} <-
           execute_read(client, session, "reconcile_operation", %{"operation_key" => key}) do
      restore_operation(client, session, command.payload, operation)
    else
      false -> {:error, {:coop_worker_command_conflict, key}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp restore_operation(
         client,
         session,
         %{
           "coop_session_id" => coop_session_id,
           "expected_revision" => before_restore,
           "task" => %{"offer_ref" => offer_ref}
         },
         %{
           "id" => id,
           "method" => "RestoreWorkspaceCheckpoint",
           "resource_id" => coop_session_id,
           "resource_type" => "session",
           "state" => "succeeded"
         } = operation
       )
       when is_binary(id) and id != "" do
    with {:ok, remote} <-
           execute_read(client, session, "get_session", %{"coop_session_id" => coop_session_id}),
         %{
           "id" => ^coop_session_id,
           "revision" => revision,
           "state" => "open",
           "workspace_task" => %{"offer_ref" => ^offer_ref}
         }
         when is_integer(revision) and revision > before_restore <- remote do
      {:ok, %{"operation" => operation, "session" => remote}}
    else
      {:error, reason} -> {:error, reason}
      _changed -> {:error, {:coop_protocol_error, :workspace_restore_session}}
    end
  end

  defp restore_operation(
         _client,
         _session,
         %{"coop_session_id" => coop_session_id},
         %{
           "id" => id,
           "method" => "RestoreWorkspaceCheckpoint",
           "state" => "failed"
         } = operation
       )
       when is_binary(id) and id != "" do
    if operation["resource_id"] in [nil, "", coop_session_id] and
         operation["resource_type"] in [nil, "", "session"] do
      failed_workspace_restore(operation)
    else
      {:error, {:coop_protocol_error, :workspace_restore_identity}}
    end
  end

  defp restore_operation(
         _client,
         _session,
         %{"coop_session_id" => coop_session_id},
         %{
           "method" => "RestoreWorkspaceCheckpoint",
           "resource_id" => resource_id,
           "state" => state
         }
       )
       when resource_id in [nil, "", coop_session_id] and state in ["reserved", "running"],
       do: {:error, {:work_poll_window_elapsed, :operation}}

  defp restore_operation(_client, _session, _payload, _operation),
    do: {:error, {:coop_protocol_error, :workspace_restore_identity}}

  defp failed_workspace_restore(operation) do
    code = operation["error_code"] || "failed"
    reason = {:coop_operation_failed, code, operation["error_detail"] || "Coop operation failed"}

    # Coop only records these as failed before restoring files. After that
    # point a failure stays uncertain and must reconcile under the same key.
    if code in ["internal_error", "repository_unavailable"],
      do: {:error, {:work_generation_spent, :workspace_restore, reason}},
      else: {:error, reason}
  end

  # Coop keeps a restore's 503 repository_unavailable (a default branch it could
  # not refresh) under the restore's key, and takes the restore again only under
  # a new key into the same unused session. Under one key every automatic attempt
  # replayed the saved 503 until the task stopped for a person (2026-11-20). So an
  # attempt counts this session's refused restores into the key. A restore never
  # refused keeps the key it always had, which a restore already sent is found by.
  # A stop's fence reads what the newest restore answered and never sends another.
  defp workspace_request(session, coop_session_id, identity, payload, mode) do
    refused = Repo.all(Command.Query.refused_checkpoint_restores(session.id, coop_session_id))
    key = workspace_key(identity, length(refused))

    case {mode, refused} do
      {:fence, [_ | _]} ->
        if Repo.exists?(Command.Query.by_idempotency_key(key)),
          do: {payload, key},
          else: refused |> List.last() |> then(&{&1.payload, &1.idempotency_key})

      _attempt_or_never_refused ->
        {payload, key}
    end
  end

  defp workspace_key(identity, 0), do: "ryker:workspace:" <> CanonicalJSON.digest(identity)

  defp workspace_key(identity, retry),
    do: "ryker:workspace:" <> CanonicalJSON.digest(Map.put(identity, "retry", retry))

  @impl true
  def checkpoint_workspace(client, coop_session_id, key, expected_revision) do
    with {:ok, session} <- fetch_session_by_coop_id(coop_session_id),
         repository_ref when is_binary(repository_ref) <- session.repository_ref,
         {:ok, response} <-
           execute(
             client,
             session,
             "checkpoint_workspace",
             %{
               "coop_session_id" => coop_session_id,
               "expected_revision" => expected_revision,
               "repository_ref" => repository_ref,
               "session_ref" => session.id
             },
             key
           ) do
      Checkpoints.capture(session.id, key, response, client.bridge_options)
    else
      {:error, reason} -> {:error, reason}
      _invalid -> {:error, {:coop_workspace_checkpoint_unavailable, coop_session_id}}
    end
  end

  @impl true
  def accepts_session?(client, %Work.Session{} = session),
    do: client.bridge.accepts?(session, client.bridge_options)

  @impl true
  def fence_create_session(client, key, policy, task, source) do
    with {:ok, session} <- create_session_identity(key, task),
         :ok <- exact_authority(session, policy, source) do
      fence_create_authority(client, session, key, task)
    end
  end

  defp fence_create_authority(client, session, key, task) do
    with {:ok, payload} <- fence_create_payload(session, task),
         {:ok, command} <-
           ControlPlane.fence_command(
             session,
             "create_session",
             Commands.create_intent(session, task),
             key
           ) do
      fence_create_on_holder(client, session, command, key, payload)
    end
  end

  defp fence_create_on_holder(client, session, command, key, payload) do
    if is_struct(command.delivered_at, DateTime) and
         Retention.Creation.lookup_on_holder?(session, command.worker_id, key) do
      original_create_outcome(client, session, command, key)
    else
      fenced_command(client, command, key, payload)
    end
  end

  defp original_create_outcome(client, session, command, key) do
    case Retention.Creation.resolve(session) do
      {:ok, :absent} ->
        {:ok,
         failed_operation(
           command.kind,
           "fleet-command:#{command.id}",
           "create_proved_absent",
           "The fleet recorded terminal evidence that no Coop session was created."
         )}

      {:ok, {:created, ^command, id}} ->
        {:ok,
         %{
           "id" => "fleet-command:#{command.id}",
           "method" => "CreateRemoteSession",
           "state" => "succeeded",
           "resource_type" => "session",
           "resource_id" => id
         }}

      {:pending, ^command} ->
        with {:ok, result} <- reconcile_original_create(client, session, command, key),
             {:ok, operation} <- operation_result(result),
             :ok <- confirm_create_resolution(session, command, operation) do
          {:ok, operation}
        end

      {:error, reason} ->
        {:error, reason}

      _changed ->
        {:error, {:coop_worker_command_conflict, key}}
    end
  end

  defp confirm_create_resolution(session, _command, %{"state" => "failed"}) do
    case Retention.Creation.resolve(session) do
      {:ok, :absent} -> :ok
      _unresolved -> {:error, :work_cancellation_create_unresolved}
    end
  end

  defp confirm_create_resolution(session, command, %{"state" => "succeeded", "resource_id" => id}) do
    case Retention.Creation.resolve(session) do
      {:ok, {:created, %{id: command_id}, ^id}} when command_id == command.id -> :ok
      _unresolved -> {:error, :work_cancellation_create_unresolved}
    end
  end

  defp confirm_create_resolution(_session, _command, _operation), do: :ok

  defp fence_create_payload(
         %Work.Session{worker_job_document: nil, worker_job_digest: nil},
         _task
       ),
       do: {:ok, nil}

  defp fence_create_payload(session, task), do: create_payload_for_authority(session, task)

  @impl true
  def get_session(client, coop_session_id) do
    with {:ok, session} <- fetch_session_by_coop_id(coop_session_id) do
      case durable_prebinding_session(session, coop_session_id) do
        {:ok, remote_session} ->
          {:ok, remote_session}

        :not_found ->
          execute_read(client, session, "get_session", %{"coop_session_id" => coop_session_id})
      end
    end
  end

  @impl true
  def prepare_session(client, coop_session_id, key) do
    with {:ok, session} <- fetch_session_by_coop_id(coop_session_id) do
      case Repo.fetch(Command.Query.by_idempotency_key(key)) do
        {:error, :not_found} ->
          prepare_on_idle_worker(client, session, coop_session_id, key)

        {:ok, %Command{kind: "prepare_session", session_id: id, payload: payload}}
        when id == session.id ->
          execute(client, session, "prepare_session", payload, key)

        {:ok, _other} ->
          {:error, {:coop_worker_command_conflict, key}}
      end
    end
  end

  # Coop starts the agent before it answers a prepare, after waiting for a
  # free runtime slot, and the worker runs one command at a time: sent to a
  # worker with anything else to do, a prepare would hold all of it until the
  # agent runs. Nothing is sent to a busy worker; the caller asks again.
  defp prepare_on_idle_worker(client, session, coop_session_id, key) do
    if ControlPlane.worker_idle?(session.id) do
      with {:ok, remote} <-
             execute_read(client, session, "get_session", %{"coop_session_id" => coop_session_id}),
           {:ok, revision} <- open_revision(remote) do
        execute(
          client,
          session,
          "prepare_session",
          %{"coop_session_id" => coop_session_id, "expected_revision" => revision},
          key
        )
      end
    else
      {:error, :coop_worker_busy}
    end
  end

  defp open_revision(%{"state" => "open", "revision" => revision})
       when is_integer(revision) and revision > 0,
       do: {:ok, revision}

  defp open_revision(%{"state" => state}) when is_binary(state) and state != "open",
    do: {:error, {:coop_session_not_open, state}}

  defp open_revision(_remote), do: {:error, {:coop_protocol_error, :session_revision}}

  @impl true
  def get_session_evidence(client, coop_session_id) do
    with {:ok, session} <- fetch_session_by_coop_id(coop_session_id) do
      execute_read(client, session, "get_session_evidence", %{
        "coop_session_id" => coop_session_id
      })
    end
  end

  @impl true
  def capabilities(%__MODULE__{} = client, %Work.Session{id: session_id} = session) do
    now = Repo.now!()

    current =
      session_id
      |> Placement.Query.by_session_id()
      |> Placement.Query.current()
      |> Placement.Query.with_joined_worker()
      |> Placement.Query.select_with_workers()
      |> Placement.Query.limit_to(1)

    case Repo.fetch(current) do
      {:ok, {%Placement{state: :active, lease_expires_at: expires_at}, %Worker{} = worker}}
      when not is_nil(expires_at) ->
        placed_freshness_capabilities(worker, expires_at, now)

      {:error, :not_found} when is_nil(session.coop_session_id) ->
        configured_freshness_capabilities(client)

      _unavailable ->
        {:error, {:coop_upgrade_required, :repository_freshness_v2}}
    end
  end

  defp placed_freshness_capabilities(worker, expires_at, now) do
    if DateTime.compare(expires_at, now) == :gt,
      do: {:ok, advertised_capability_document(worker.capabilities)},
      else: {:error, {:coop_upgrade_required, :repository_freshness_v2}}
  end

  # Before placement the configured fleet requirement is the only evidence; a
  # worker that has not advertised the capability is never eligible anyway.
  defp configured_freshness_capabilities(client) do
    versions = Keyword.get(client.bridge_options, :capability_versions, %{})

    {:ok,
     %{
       "repository_freshness_receipt_versions" =>
         capability_versions(versions[@repository_freshness_capability] == "2", 2)
     }}
  end

  defp advertised_capability_document(capabilities) do
    %{
      "repository_freshness_receipt_versions" =>
        capability_versions(advertised?(capabilities, @repository_freshness_capability, "2"), 2)
    }
  end

  defp advertised?(capabilities, name, version),
    do: Enum.any?(capabilities, &(&1["name"] == name and &1["version"] == version))

  defp capability_versions(true, version), do: [version]
  defp capability_versions(false, _version), do: []

  @impl true
  def get_changes(client, coop_session_id) do
    with {:ok, session} <- fetch_session_by_coop_id(coop_session_id) do
      execute_read(client, session, "get_changes", %{"coop_session_id" => coop_session_id})
    end
  end

  @impl true
  def checkpoint_preflight(client, coop_session_id, turn_id, candidate_sha256) do
    with {:ok, session} <- fetch_session_by_coop_id(coop_session_id) do
      execute_read(client, session, "get_changes", %{
        "coop_session_id" => coop_session_id,
        "checkpoint_turn" => turn_id,
        "candidate_sha256" => candidate_sha256
      })
    end
  end

  @impl true
  def get_verification_changes(client, coop_session_id, turn_id, candidate_sha256) do
    with {:ok, session} <- fetch_session_by_coop_id(coop_session_id) do
      execute_read(client, session, "get_changes", %{
        "coop_session_id" => coop_session_id,
        "verification_turn" => turn_id,
        "candidate_sha256" => candidate_sha256
      })
    end
  end

  @impl true
  def get_changes_page(client, coop_session_id, patch_offset, patch_limit) do
    with {:ok, session} <- fetch_session_by_coop_id(coop_session_id) do
      execute_read(client, session, "get_changes_page", %{
        "coop_session_id" => coop_session_id,
        "patch_limit" => patch_limit,
        "patch_offset" => patch_offset
      })
    end
  end

  @impl true
  def read_review_gate_output(client, coop_session_id, review_operation_id, cursor) do
    with {:ok, session} <- fetch_session_by_coop_id(coop_session_id) do
      execute_read(client, session, "get_review_gate_output", %{
        "coop_session_id" => coop_session_id,
        "cursor" => cursor,
        "operation_id" => review_operation_id
      })
    end
  end

  @impl true
  def run_review(client, coop_session_id, key, expected_revision) do
    with {:ok, session} <- fetch_session_by_coop_id(coop_session_id) do
      payload =
        %{"coop_session_id" => coop_session_id, "expected_revision" => expected_revision}
        |> with_review_parent(session)

      run_review_command(client, session, key, payload)
    end
  end

  defp run_review_command(client, %{id: session_id} = session, key, payload) do
    case Repo.fetch(Command.Query.by_idempotency_key(key)) do
      {:ok, %Command{session_id: ^session_id, kind: "run_review"} = command} ->
        if Map.delete(command.payload, "commit_message") == payload do
          resume_review_command(client, session, command, payload)
        else
          {:error, {:coop_worker_command_conflict, key}}
        end

      {:ok, %Command{}} ->
        {:error, {:coop_worker_command_conflict, key}}

      {:error, :not_found} ->
        execute(client, session, "run_review", with_commit_message(payload, session), key)
    end
  end

  defp resume_review_command(
         client,
         session,
         %Command{status: :uncertain} = command,
         %{"coop_session_id" => coop_session_id, "expected_revision" => expected_revision}
       ),
       do: reconcile_review(client, session, command, coop_session_id, expected_revision)

  defp resume_review_command(client, session, command, _payload),
    do: execute(client, session, "run_review", command.payload, command.idempotency_key)

  defp with_review_parent(payload, %Work.Session{publication_target: %{"head_commit" => head}}),
    do: Map.put(payload, "parent_head", head)

  defp with_review_parent(payload, _session), do: payload

  # Coop squashes the reviewed tree into a new commit. Use a conventional
  # subject as a default and keep the assignment in its original conversation.
  defp with_commit_message(
         payload,
         %Work.Session{workspace_task: %{"title" => title}} = session
       )
       when is_binary(title) do
    if worker_names_review_commits?(session.id),
      do: Map.put(payload, "commit_message", commit_message(title)),
      else: payload
  end

  defp with_commit_message(payload, _session), do: payload

  defp commit_message(title) do
    subject =
      title |> String.split() |> Enum.join(" ") |> String.trim_trailing(".") |> String.trim()

    case Regex.named_captures(@conventional_subject, subject) do
      %{"type" => type, "scope" => scope, "breaking" => breaking, "subject" => body} ->
        scope = if byte_size(scope) <= 32, do: scope, else: ""
        prefix = type <> scope <> breaking <> ": "
        prefix <> Ryker.Text.cut(body, @commit_title_bytes - byte_size(prefix))

      nil ->
        subject = if subject == "", do: "apply reviewed changes", else: subject
        "chore: " <> Ryker.Text.cut(subject, @commit_title_bytes - byte_size("chore: "))
    end
  end

  defp worker_names_review_commits?(session_id) do
    session_id
    |> Placement.Query.by_session_id()
    |> Placement.Query.active()
    |> Placement.Query.ordered_by_generation_desc()
    |> Placement.Query.limit_to(1)
    |> Repo.peek()
    |> case do
      %Placement{worker_id: worker_id} ->
        advertises?(worker_id, @review_commit_message_capability)

      nil ->
        false
    end
  end

  defp advertises?(worker_id, capability) do
    case Repo.peek(Worker.Query.by_id(worker_id)) do
      %Worker{capabilities: capabilities} when is_list(capabilities) -> capability in capabilities
      _unknown -> false
    end
  end

  defp reconcile_review(client, session, command, coop_session_id, revision) do
    # A review may finish after its HTTP request times out. Keep that receipt and read the
    # original operation where it runs: in the session service of the worker holding the
    # session, which keeps operations by key, through whichever placement addresses it now.
    # The placement that ran the review may have lapsed since (OrbStack crashed mid-review
    # on 30 Sep); another worker never holds it.
    with {:ok, placement} <- review_holder_placement(client, session, command),
         {:ok, reconciliation} <-
           ControlPlane.enqueue_command(
             placement.id,
             "reconcile_operation",
             %{"operation_key" => command.idempotency_key},
             Command.read_key("reconcile_operation")
           ),
         {:ok, response} <-
           client.bridge.await_command(reconciliation.id, client.bridge_options) do
      reconciled_review(client, placement, command, response, coop_session_id, revision)
    end
  end

  defp reconciled_review(
         client,
         placement,
         command,
         %{
           "id" => operation_id,
           "method" => "RunReview",
           "state" => "succeeded",
           "resource_type" => "review",
           "resource_id" => coop_session_id
         },
         coop_session_id,
         revision
       ) do
    with {:ok, lookup} <-
           ControlPlane.enqueue_command(
             placement.id,
             "get_review",
             %{"coop_session_id" => coop_session_id, "operation_id" => operation_id},
             "ryker:fleet:review:#{command.id}:#{operation_id}"
           ),
         {:ok, %{"operation" => %{"id" => ^operation_id}} = review} <-
           client.bridge.await_command(lookup.id, client.bridge_options) do
      review_resource(review, coop_session_id, revision)
    else
      {:ok, _other} -> {:error, {:coop_protocol_error, :review_resource}}
      error -> error
    end
  end

  defp reconciled_review(_client, _placement, _command, response, coop_session_id, revision),
    do: review_resource(response, coop_session_id, revision)

  defp review_resource(
         %{
           "operation" => %{
             "id" => operation_id,
             "method" => "RunReview",
             "state" => "succeeded",
             "resource_type" => "review",
             "resource_id" => session_id
           },
           "review" => %{
             "operation_id" => operation_id,
             "session_id" => session_id,
             "session_revision" => revision
           }
         } = response,
         session_id,
         revision
       )
       when is_binary(operation_id) and operation_id != "",
       do: {:ok, response}

  defp review_resource(%{"method" => "RunReview", "state" => state}, _session_id, _revision)
       when state in ["reserved", "running"],
       do: {:error, {:coop_unavailable, "Review operation has not completed."}}

  # Coop marks an operation uncertain when its service restarts under it, and that review
  # never finishes: waiting on it kept a publication pending forever. Its caller starts the
  # review again under a new key.
  defp review_resource(
         %{"method" => "RunReview", "state" => "uncertain"},
         _session_id,
         _revision
       ),
       do: {:error, {:coop_review_lost, "The review stopped when its worker restarted."}}

  defp review_resource(
         %{
           "method" => "RunReview",
           "state" => "failed",
           "error_code" => code,
           "error_detail" => detail
         },
         _session_id,
         _revision
       )
       when is_binary(code) and code != "" and is_binary(detail) do
    # The saved operation carries no HTTP status; 0 is the bridge's own convention
    # for that, and a revision conflict keeps its 409 so publication re-stages.
    status = if code == "revision_conflict", do: 409, else: 0
    {:error, {:coop_error, status, code, detail}}
  end

  defp review_resource(_response, _session_id, _revision),
    do: {:error, {:coop_protocol_error, :review_resource}}

  @impl true
  def publish_review(client, coop_session_id, review_key, review_id, key, body) do
    with {:ok, %Work.Session{id: session_id} = session} <-
           fetch_session_by_coop_id(coop_session_id),
         %Command{
           session_id: ^session_id,
           kind: "run_review",
           payload: %{"coop_session_id" => ^coop_session_id},
           placement_id: placement_id
         } = owner
         when not is_nil(placement_id) <- Repo.peek(Command.Query.by_idempotency_key(review_key)),
         path <- "/v1/sessions/#{coop_session_id}/reviews/#{review_id}/publish",
         {:ok, command} <- publication_command(client, session, owner, key, path, body),
         {:ok, response} <- publication_command_response(client, command) do
      publication_result(client, command, coop_session_id, response)
    else
      {:error, reason} -> {:error, reason}
      _unproven -> {:error, {:coop_protocol_error, :publication_owner}}
    end
  end

  defp publication_command(client, session, owner, key, path, body) do
    case Repo.fetch(Command.Query.by_idempotency_key(key)) do
      {:ok,
       %Command{
         kind: "api_request",
         payload: %{"method" => "POST", "path" => ^path, "body" => saved}
       } = command} ->
        # Destination and prose freeze in the first durable command. A settings
        # refresh cannot reroute its retry, but approval/candidate drift is refused.
        identity =
          ~w(mode authorization_ref candidate_head candidate_tree expected_head pull_request_number)

        identity =
          if saved["mode"] == "existing_pull_request",
            do: identity ++ ~w(branch base_branch check_override),
            else: identity

        if command.worker_id == owner.worker_id and command.session_id == owner.session_id and
             Map.take(saved, identity) == Map.take(body, identity),
           do: {:ok, command},
           else: {:error, {:coop_worker_command_conflict, key}}

      {:error, :not_found} ->
        with {:ok, placement} <- review_holder_placement(client, session, owner) do
          ControlPlane.enqueue_command(
            placement.id,
            "api_request",
            %{"method" => "POST", "path" => path, "body" => body},
            key
          )
        end

      {:ok, _other} ->
        {:error, {:coop_worker_command_conflict, key}}
    end
  end

  # The review lives in the worker's session, not in the placement that ran it, and a person
  # may approve the draft long after that placement's lease ran out. Placing the bound session
  # again returns it to the worker holding it, or fails closed when that worker cannot take it.
  # A placement on any other worker would have no review to publish.
  defp review_holder_placement(client, session, %Command{worker_id: worker_id} = owner_command) do
    case Bridge.place(session, client.bridge_options) do
      {:ok, %Placement{worker_id: ^worker_id} = placement} ->
        {:ok, placement}

      {:ok, %Placement{}} ->
        {:error,
         {:coop_session_replacement_required, owner_command.session_id,
          owner_command.placement_generation}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp publication_command_response(client, command) do
    # A completed result lookup is durable even if the original POST only
    # acknowledged a background operation and its placement has since expired.
    # The lookup runs on the worker holding the session, maybe on a newer placement.
    case Repo.fetch(Command.Query.by_idempotency_key(publication_result_key(command))) do
      {:ok,
       %Command{status: :succeeded, session_id: session_id, worker_id: worker_id} = result_command}
      when session_id == command.session_id and worker_id == command.worker_id ->
        Bridge.command_response(
          result_command,
          client.bridge_options[:body_root],
          client.bridge_options[:checkpoint_key]
        )

      _pending ->
        publication_post_response(client, command)
    end
  end

  defp publication_post_response(client, %Command{status: :succeeded} = command) do
    Bridge.command_response(
      command,
      client.bridge_options[:body_root],
      client.bridge_options[:checkpoint_key]
    )
  end

  defp publication_post_response(_client, %Command{status: :uncertain}), do: {:ok, :reconcile}

  defp publication_post_response(client, command),
    do: client.bridge.await_command(command.id, client.bridge_options)

  defp publication_result(_client, _command, session_id, %{
         "operation" => %{
           "method" => "PublishReview",
           "state" => "succeeded",
           "resource_type" => "publication",
           "resource_id" => session_id
         },
         "publication" => %{"status" => status, "receipt" => receipt}
       })
       when status in ~w(published published_target_changed published_target_unverified),
       do: {:ok, receipt}

  defp publication_result(_client, _command, session_id, %{
         "operation" => %{
           "method" => "PublishReview",
           "state" => "succeeded",
           "resource_type" => "publication",
           "resource_id" => session_id
         },
         "publication" => %{"status" => "conflict", "error_code" => code, "conflict" => receipt}
       })
       when is_map(receipt) and
              code in ~w(publication_branch_changed publication_branch_already_exists) do
    code =
      if code == "publication_branch_changed",
        do: :publication_branch_changed,
        else: :publication_branch_already_exists

    if is_integer(receipt["pull_request_number"]) and receipt["pull_request_number"] > 0 and
         receipt["observed_head_sha"] != "",
       do: {:error, {:publication_conflict, code, receipt}},
       else: {:error, code}
  end

  defp publication_result(_client, _command, session_id, %{
         "operation" => %{
           "method" => "PublishReview",
           "state" => "succeeded",
           "resource_type" => "publication",
           "resource_id" => session_id
         },
         "publication" => %{"status" => "refused", "error_code" => code} = publication
       }) do
    case code do
      "publication_branch_changed" ->
        {:error, :publication_branch_changed}

      "publication_branch_already_exists" ->
        {:error, :publication_branch_already_exists}

      "publication_existing_pull_request_changed" ->
        {:error, :publication_existing_pull_request_changed}

      "publication_pull_request_mismatch" ->
        {:error, :publication_pull_request_mismatch}

      "publication_authorization_revoked" ->
        {:error, :publication_authorization_revoked}

      "publication_push_outcome_unverified" ->
        {:error, :publication_push_outcome_unverified}

      "publication_branch_has_closed_pull_request" ->
        {:error, closed_pull_request(publication["closed_pull_request"])}

      # Coop's contract (MIGRATING.md, after 15.0.0): a refusal code the
      # controller does not know is final. It was read as a protocol error and
      # sent again three times, each replaying the same saved refusal.
      unknown ->
        Logger.warning(
          "Coop refused a publication with an unrecognized code: #{inspect(unknown, limit: 4, printable_limit: 120)}"
        )

        {:error, {:publication_refused, refusal_code(unknown)}}
    end
  end

  defp publication_result(_client, _command, _session_id, %{
         "operation" => %{"state" => "succeeded"}
       }),
       do: {:error, {:coop_protocol_error, :publication_resource}}

  # An accepted publish runs on the worker holding the session, whose session service keeps
  # the operation by key. The placement that asked for it may lapse before it finishes, as
  # when OrbStack crashed on 30 Sep; a newer placement on the same worker reads it.
  defp publication_result(client, command, session_id, response)
       when response == :reconcile or is_map_key(response, "operation") do
    with {:ok, session} <- fetch_command_session(command),
         {:ok, placement} <- review_holder_placement(client, session, command),
         {:ok, lookup} <-
           ControlPlane.enqueue_command(
             placement.id,
             "reconcile_operation",
             %{"operation_key" => command.idempotency_key},
             Command.read_key("publication")
           ),
         {:ok, operation} <- client.bridge.await_command(lookup.id, client.bridge_options) do
      publication_operation(client, placement, command, session_id, operation)
    end
  end

  defp publication_result(_client, _command, _session_id, _response),
    do: {:error, {:coop_protocol_error, :publication_resource}}

  # GitHub lists a pull request on the draft's branch that someone else opened
  # and closed; Coop never pushes to such a branch. The refusal is final either
  # way, and names the pull request when Coop's answer does.
  defp closed_pull_request(%{"number" => number, "url" => url})
       when is_integer(number) and number > 0 and is_binary(url) and byte_size(url) <= 1_024 do
    if Regex.match?(
         ~r{\Ahttps://[A-Za-z0-9.-]+/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+/pull/[0-9]+\z},
         url
       ),
       do: {:publication_branch_has_closed_pull_request, number, url},
       else: {:publication_branch_has_closed_pull_request, number, nil}
  end

  defp closed_pull_request(_closed), do: :publication_branch_has_closed_pull_request

  defp refusal_code(code) when is_binary(code) do
    if Regex.match?(~r/\A[a-z0-9_]{1,80}\z/, code), do: code, else: "unrecognized"
  end

  defp refusal_code(_code), do: "unrecognized"

  defp publication_operation(client, placement, command, session_id, %{
         "id" => operation_id,
         "method" => "PublishReview",
         "state" => "succeeded",
         "resource_type" => "publication",
         "resource_id" => session_id
       }) do
    with {:ok, lookup} <-
           ControlPlane.enqueue_command(
             placement.id,
             "api_request",
             %{
               "method" => "GET",
               "path" => "/v1/sessions/#{session_id}/publications/#{operation_id}"
             },
             publication_result_key(command)
           ),
         {:ok, %{"operation" => %{"id" => ^operation_id}} = response} <-
           client.bridge.await_command(lookup.id, client.bridge_options) do
      publication_result(client, command, session_id, response)
    else
      {:ok, _other} -> {:error, {:coop_protocol_error, :publication_resource}}
      error -> error
    end
  end

  defp publication_operation(_client, _placement, _command, _session_id, %{
         "method" => "PublishReview",
         "state" => "failed",
         "error_code" => code,
         "error_detail" => detail
       }),
       do: {:error, {:coop_error, 0, code, detail}}

  defp publication_operation(
         _client,
         _placement,
         _command,
         _session_id,
         %{
           "method" => "PublishReview",
           "state" => state
         } = operation
       )
       when state in ~w(reserved running uncertain) do
    reason =
      Ryker.PublicationRetry.reason(operation) ||
        {:coop_unavailable, "Publication has not completed on its owning worker."}

    {:error, reason}
  end

  defp publication_operation(_client, _placement, _command, _session_id, _response),
    do: {:error, {:coop_protocol_error, :publication_operation}}

  defp publication_result_key(command), do: "ryker:fleet:publication:#{command.id}"

  @impl true
  def submit_turn(client, session_id, key, revision, prompt, schema) do
    submission = %{
      "contract_version" => "work-final-live-v4",
      "context" => %{},
      "input_artifact_refs" => [],
      "output_schema" => schema,
      "prompt" => prompt
    }

    submit_frozen_turn(client, session_id, key, revision, submission, nil, [])
  end

  @impl true
  def submit_frozen_turn(
        client,
        coop_session_id,
        key,
        revision,
        submission,
        controller_tools,
        artifacts
      ) do
    with {:ok, _artifact_refs} <- exact_input_artifacts(submission, artifacts),
         :ok <- optional_controller_tools(controller_tools),
         {:ok, session} <- fetch_session_by_coop_id(coop_session_id) do
      execute(
        client,
        session,
        "submit_turn",
        submit_turn_payload(coop_session_id, revision, submission, controller_tools),
        key
      )
    end
  end

  @impl true
  def fence_frozen_turn(
        client,
        coop_session_id,
        key,
        revision,
        submission,
        controller_tools,
        artifacts
      ) do
    with {:ok, _artifact_refs} <- exact_input_artifacts(submission, artifacts),
         :ok <- optional_controller_tools(controller_tools),
         {:ok, session} <- fetch_session_by_coop_id(coop_session_id) do
      fence_durable_operation(
        client,
        session,
        key,
        "submit_turn",
        submit_turn_payload(coop_session_id, revision, submission, controller_tools)
      )
    end
  end

  @impl true
  def get_turn(client, coop_session_id, coop_turn_id) do
    with {:ok, session} <- fetch_session_by_coop_id(coop_session_id) do
      execute_read(client, session, "get_turn", %{
        "coop_session_id" => coop_session_id,
        "coop_turn_id" => coop_turn_id
      })
    end
  end

  @impl true
  def cancel_turn(client, coop_session_id, coop_turn_id, key, revision) do
    with {:ok, session} <- fetch_session_by_coop_id(coop_session_id) do
      execute(
        client,
        session,
        "cancel_turn",
        %{
          "coop_session_id" => coop_session_id,
          "coop_turn_id" => coop_turn_id,
          "expected_revision" => revision
        },
        key
      )
    end
  end

  @impl true
  def close_session(client, coop_session_id, key, revision) do
    with {:ok, session} <- fetch_session_by_coop_id(coop_session_id) do
      execute_cleanup(
        client,
        session,
        "close_session",
        %{
          "coop_session_id" => coop_session_id,
          "expected_revision" => revision
        },
        key
      )
    end
  end

  @impl true
  def plan_discard(
        client,
        coop_session_id,
        key,
        expected_revision,
        accept_dirty,
        accept_unmerged
      ) do
    with {:ok, session} <- fetch_session_by_coop_id(coop_session_id) do
      execute_cleanup(
        client,
        session,
        "plan_discard",
        %{
          "accept_dirty" => accept_dirty,
          "accept_unmerged" => accept_unmerged,
          "coop_session_id" => coop_session_id,
          "expected_revision" => expected_revision
        },
        key
      )
    end
  end

  @impl true
  def discard_session(client, coop_session_id, key, plan_operation_id) do
    with {:ok, session} <- fetch_session_by_coop_id(coop_session_id) do
      execute_cleanup(
        client,
        session,
        "discard_session",
        %{
          "coop_session_id" => coop_session_id,
          "plan_operation_id" => plan_operation_id
        },
        key
      )
    end
  end

  @doc "Retire the quarantined record at the inspected revision while leaving its files."
  def retire_quarantined_session(client, coop_session_id, key, revision) do
    with {:ok, session} <- fetch_session_by_coop_id(coop_session_id) do
      execute_cleanup(
        client,
        session,
        "api_request",
        Requests.retire_quarantined(coop_session_id, revision),
        key
      )
    end
  end

  @impl true
  def validate_candidate(client, session_id, turn_id, key, sha256, verdict),
    do: validate_frozen_candidate(client, session_id, turn_id, key, 1, sha256, verdict)

  @impl true
  def validate_frozen_candidate(
        client,
        coop_session_id,
        coop_turn_id,
        key,
        attempt,
        sha256,
        verdict
      ) do
    with {:ok, session} <- fetch_session_by_coop_id(coop_session_id),
         {:ok, verdict_name, violations} <- prepare_verdict(verdict) do
      execute(
        client,
        session,
        "validate_candidate",
        %{
          "candidate_attempt" => attempt,
          "candidate_sha256" => sha256,
          "coop_session_id" => coop_session_id,
          "coop_turn_id" => coop_turn_id,
          "verdict" => verdict_name,
          "violations" => violations
        },
        key
      )
    end
  end

  @impl true
  def operation_by_key(client, key),
    do: operation_by_key(client, key, &ensure_reconciled_workspace(&1, &2, &3, &4, :attempt))

  @doc "Reconcile an original create for cleanup without installing or restoring any workspace."
  @impl true
  def operation_by_key_for_cleanup(client, key) do
    with {:ok, %Command{kind: "create_session"} = command} <-
           Repo.fetch(Command.Query.by_idempotency_key(key)),
         {:ok, session} <- fetch_command_session(command),
         true <- Retention.Creation.lookup_on_holder?(session, command.worker_id, key),
         {:ok, result} <- reconcile_original_create(client, session, command, key) do
      operation_result(result)
    else
      {:error, :not_found} -> :not_found
      {:error, reason} -> {:error, reason}
      false -> cleanup_creation_changed(key)
      _ -> {:error, :retention_creation_provenance_mismatch}
    end
  end

  defp cleanup_creation_changed(key) do
    with {:ok, command} <- Repo.fetch(Command.Query.by_idempotency_key(key)),
         {:ok, session} <- fetch_command_session(command) do
      case Retention.Creation.resolve(session) do
        {:ok, _resolved} -> {:error, :retention_creation_resolved}
        _ -> {:error, :retention_creation_provenance_mismatch}
      end
    end
  end

  defp operation_by_key(client, key, ensure_workspace) do
    case Repo.fetch(Command.Query.by_idempotency_key(key)) do
      {:error, :not_found} ->
        :not_found

      {:ok, %Command{status: :succeeded} = command} ->
        with {:ok, body} <- saved_operation_response(client, command, key),
             {:ok, operation} <- operation_result(body),
             {:ok, operation} <- reconcile_waiting_operation(client, command, operation, key),
             :ok <- ensure_workspace.(client, command, operation, key) do
          {:ok, operation}
        end

      {:ok, %Command{status: status} = command}
      when status in [:queued, :delivered, :acknowledged] ->
        with {:ok, result} <- client.bridge.await_command(command.id, client.bridge_options),
             {:ok, operation} <- operation_result(result),
             :ok <- ensure_workspace.(client, command, operation, key) do
          {:ok, operation}
        end

      {:ok,
       %Command{status: :failed, kind: kind, error: %{"code" => "invalid_command"}} = command}
      when kind in ["create_session", "submit_turn"] ->
        {:ok, worker_rejected_operation(command)}

      # Never sent, so no worker has anything to reconcile: fenced before it was
      # enqueued, or failed undelivered when its placement ended.
      {:ok,
       %Command{status: :failed, delivered_at: nil, error: %{"code" => "operation_not_enqueued"}} =
           command} ->
        {:ok, worker_rejected_operation(command)}

      {:ok, %Command{} = command} ->
        with {:ok, session} <- fetch_command_session(command),
             {:ok, result} <- reconcile_command_operation(client, session, command, key),
             {:ok, operation} <- operation_result(result),
             :ok <- ensure_workspace.(client, command, operation, key) do
          {:ok, operation}
        end
    end
  end

  defp saved_operation_response(client, command, key) do
    case Bridge.command_response(
           command,
           client.bridge_options[:body_root],
           client.bridge_options[:checkpoint_key]
         ) do
      {:error, reason} -> reconcile_delivered_refusal(client, command, key, reason)
      result -> result
    end
  end

  # The generic worker reports completed HTTP transport, including a 409. A
  # saved HTTP refusal is not a native operation receipt: look up that exact
  # operation before deciding whether this mutation failed without one.
  #
  # An HTTP 500 may be recorded before Coop reserves the operation. Replaying
  # the saved response on the same key spends attempts without reaching Coop.
  # The exact operation lookup is what permits a safe next generation.
  defp reconcile_delivered_refusal(
         client,
         %Command{status: :succeeded, kind: kind} = command,
         key,
         {:coop_error, status, code, detail} = reason
       )
       when (status == 409 and
               kind in ["submit_turn", "cancel_turn", "close_session", "checkpoint_workspace"] and
               code in ["invalid_session_state", "revision_conflict"]) or
              (status in 500..599 and
                 kind in ["submit_turn", "validate_candidate", "checkpoint_workspace"]) do
    with {:ok, session} <- fetch_command_session(command),
         true <- exact_operation_owner?(command, session, key) do
      case execute_read(client, session, "reconcile_operation", %{"operation_key" => key}) do
        {:error, {:coop_error, 404, "operation_not_found", _detail}} ->
          {:ok, failed_operation(kind, "fleet-command:#{command.id}", code, detail)}

        result ->
          result
      end
    else
      false -> {:error, reason}
      {:error, failure_reason} -> {:error, failure_reason}
    end
  end

  defp reconcile_delivered_refusal(_client, _command, _key, reason), do: {:error, reason}

  defp reconcile_command_operation(client, session, command, key) do
    case execute_read(client, session, "reconcile_operation", %{"operation_key" => key}) do
      {:error, {:coop_error, 404, "operation_not_found", _detail}} = error ->
        missing_close_operation(command, session, key, error)

      result ->
        result
    end
  end

  # The GET can find a created resource even for a historical job. Absence
  # alone is not proof: the original POST could still reach Coop. Fence its
  # exact request in the worker's operation store before settling absence.
  defp reconcile_original_create(client, session, create, key) do
    case execute_read(client, session, "reconcile_operation", %{"operation_key" => key}) do
      {:error, {:coop_error, 404, "operation_not_found", _detail}}
      when is_struct(create.delivered_at, DateTime) ->
        fence_original_create(client, session, create, key)

      {:ok, %{"method" => "CreateRemoteSession", "state" => "reserved"}} ->
        fence_original_create(client, session, create, key)

      result ->
        result
    end
  end

  defp fence_original_create(client, session, create, key) do
    with {:ok, %{"body" => body}} <- Requests.encode(create.kind, create.payload, nil) do
      execute(
        client,
        session,
        "fence_create_operation",
        %{"method" => "CreateRemoteSession", "operation_key" => key, "request" => body},
        Command.read_key("fence_create_operation")
      )
    end
  end

  # Workspace/revision checks may refuse Close before its native operation is
  # journaled. The saved terminal worker refusal is still a failed attempt:
  # advance cleanup's generation instead of replaying that refusal forever.
  # This is no proof that the runtime stopped or that the session closed.
  defp missing_close_operation(
         %Command{
           status: :failed,
           kind: "close_session",
           error: %{"status" => 409, "code" => code}
         } =
           command,
         session,
         key,
         error
       )
       when code in ["invalid_session_state", "revision_conflict"] do
    if exact_operation_owner?(command, session, key),
      do: {:ok, worker_rejected_operation(command)},
      else: error
  end

  defp missing_close_operation(_command, _session, _key, error), do: error

  defp exact_operation_owner?(command, session, key) do
    is_binary(session.coop_session_id) and session.coop_session_id != "" and
      command.operation_key == key and command.idempotency_key == key and
      command.payload["coop_session_id"] == session.coop_session_id
  end

  @impl true
  def get_output_artifact(client, coop_session_id, coop_turn_id, artifact_id) do
    with {:ok, session} <- fetch_session_by_coop_id(coop_session_id),
         {:ok, %{stored_body: stored, body_ref: reference, headers: headers}} <-
           execute_read(client, session, "get_output_artifact", %{
             "artifact_ref" => artifact_id,
             "coop_session_id" => coop_session_id,
             "coop_turn_id" => coop_turn_id
           }),
         true <- reference["byte_size"] <= 8 * 1_024 * 1_024,
         true <- headers["Etag"] == ~s("#{reference["sha256"]}"),
         {:ok, bytes} <-
           Bodies.read(
             stored,
             client.bridge_options[:checkpoint_key],
             8 * 1_024 * 1_024
           ),
         true <-
           byte_size(bytes) == reference["byte_size"] and
             Crypto.sha256_hex(bytes) == reference["sha256"] do
      {:ok,
       %{
         "id" => artifact_id,
         "data" => bytes,
         "bytes" => reference["byte_size"],
         "sha256" => reference["sha256"],
         "media_type" => headers["Content-Type"]
       }}
    else
      false -> {:error, {:coop_protocol_error, :output_artifact_transfer}}
      {:ok, _invalid} -> {:error, {:coop_protocol_error, :output_artifact_transfer}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp execute(client, session, kind, payload, key) do
    result = client.bridge.execute(session, kind, payload, key, client.bridge_options)

    case result do
      {:error, {:coop_error, status, "internal_error", _detail}} when status >= 500 ->
        Logger.warning("Coop #{kind} returned HTTP #{status} on Work session #{session.id}")

      _other ->
        :ok
    end

    result
  end

  # A worker keeps a transport-uncertain receipt forever. Replaying that
  # receipt is not a fresh outage: reconcile its exact operation before cleanup
  # decides whether to wait or spend a new generation. Never rewrite the receipt.
  defp execute_cleanup(client, session, kind, payload, key) do
    case execute(client, session, kind, payload, key) do
      {:error, {:coop_unavailable, detail}} ->
        case Repo.fetch(Command.Query.by_idempotency_key(key)) do
          {:ok, %Command{status: :uncertain} = command} ->
            reconcile_cleanup_command(client, session, command, kind, payload, key)

          _ ->
            {:error, {:coop_unavailable, detail}}
        end

      result ->
        result
    end
  end

  defp reconcile_cleanup_command(client, session, command, kind, payload, key) do
    if command.session_id == session.id and command.kind == kind and
         command.payload == payload and command.operation_key == key do
      reconcile_cleanup(client, session, command)
    else
      {:error, {:coop_worker_command_conflict, key}}
    end
  end

  defp reconcile_cleanup(client, session, command) do
    case execute_read(client, session, "reconcile_operation", %{
           "operation_key" => command.operation_key
         }) do
      {:ok, operation} ->
        cleanup_operation(client, session, command, operation)

      {:error, {:coop_error, 404, "operation_not_found", _}} ->
        {:error, {:coop_cleanup_pending, command.id, "not_found"}}

      error ->
        error
    end
  end

  defp cleanup_operation(client, session, command, operation) do
    {method, resource_type} = Map.fetch!(@cleanup_operations, command.kind)

    valid =
      is_map(operation) and Reference.valid?(operation["id"]) and
        operation["method"] == method and
        operation["resource_id"] in [nil, "", session.coop_session_id] and
        operation["resource_type"] in [nil, "", resource_type]

    if valid,
      do: cleanup_operation_state(client, session, command, operation),
      else: {:error, {:coop_protocol_error, :cleanup_operation_identity}}
  end

  defp cleanup_operation_state(_client, _session, command, %{"state" => state} = operation)
       when state in ["reserved", "running"] do
    {:error, {:coop_cleanup_pending, command.id, operation["state"]}}
  end

  defp cleanup_operation_state(_client, _session, command, %{"state" => "uncertain"} = operation),
    do: {:error, {:coop_cleanup_interrupted, command.id, operation["id"]}}

  defp cleanup_operation_state(
         _client,
         _session,
         command,
         %{"state" => "failed", "error_code" => "operation_uncertain"} = operation
       ),
       do: {:error, {:coop_cleanup_interrupted, command.id, operation["id"]}}

  # The operation read carries no plan body. Re-plan under a fresh key and
  # revision rather than fabricate a deletion plan from the operation metadata.
  defp cleanup_operation_state(
         _client,
         _session,
         %Command{kind: "plan_discard"} = command,
         %{"state" => "succeeded"} = operation
       ),
       do: {:error, {:coop_cleanup_interrupted, command.id, operation["id"]}}

  defp cleanup_operation_state(client, session, _command, %{"state" => "succeeded"} = operation) do
    with {:ok, remote} <- get_session(client, session.coop_session_id) do
      {:ok, %{"operation" => operation, "session" => remote}}
    end
  end

  # Preserve refusals the retention owner already knows how to recover from.
  # A lost HTTP response must not turn a stale plan into a permanent block.
  defp cleanup_operation_state(
         _client,
         _session,
         _command,
         %{"state" => "failed", "error_code" => code} = operation
       )
       when code in ["revision_conflict", "invalid_session_state", "discard_plan_stale"],
       do: {:error, {:coop_error, 409, code, operation["error_detail"] || code}}

  # Coop replays a terminal failure for the same key. A confirmed planning
  # failure can use the same bounded replan as a direct server error.
  defp cleanup_operation_state(
         _client,
         _session,
         %Command{kind: "plan_discard"},
         %{"state" => "failed", "error_code" => "internal_error"} = operation
       ) do
    detail = operation["error_detail"] || "internal_error"
    {:error, {:coop_error, 500, "internal_error", detail}}
  end

  defp cleanup_operation_state(_client, _session, command, %{"state" => "failed"} = operation),
    do: {:error, {:coop_cleanup_operation_failed, command.id, operation["error_code"]}}

  defp cleanup_operation_state(_client, _session, _command, _operation),
    do: {:error, {:coop_protocol_error, :cleanup_operation_state}}

  defp execute_read(client, session, kind, payload),
    do: execute(client, session, kind, payload, Command.read_key(kind))

  defp fence_durable_operation(client, session, key, kind, payload) do
    with {:ok, command} <- ControlPlane.fence_command(session, kind, payload, key) do
      fenced_command(client, command, key, payload)
    end
  end

  # A command that never reached a worker says what Coop did, whatever the fence
  # carries now. A Chat watch's deadline turn queued its submit, the worker
  # missed its polls, and the submit failed undelivered when its placement
  # ended; the stop's fence then carried other controller tools and was refused
  # as a conflict on every attempt (2026-10-12).
  defp fenced_command(client, command, key, payload) do
    if Commands.never_sent?(command) or matching_fence?(command, payload),
      do: operation_by_key(client, key, &fenced_workspace/4),
      else: {:error, {:coop_worker_command_conflict, key}}
  end

  # A stop has no live state-tool binding. It reads the original command's
  # outcome; it never submits the incomplete fence payload or changes that
  # command. Every other frozen field must still identify the exact request.
  defp matching_fence?(%Command{kind: "submit_turn", payload: original}, payload) do
    original == payload or
      (not Map.has_key?(payload, "controller_tools") and
         Map.delete(original, "controller_tools") == payload)
  end

  defp matching_fence?(command, payload), do: command.payload == payload

  # A fence asks what a create did. A session Coop refused its workspace task
  # for good (a read-only session, 409 invalid_session_state) still exists and
  # takes no turn, so the fence names it for the stop to close: refusing the
  # fence too failed the stop on every attempt for eleven hours (2026-10-09).
  # So does one created without the checkpoint its workspace needed: its stop
  # asked for the checkpoint again on every attempt, and its card read
  # "Stopping" for good (2026-10-09). A restore Coop refused because it could not
  # check the default branch, and one Ryker kept from a worker that cannot restore
  # its checkpoint, leave the same unused session: under the same key each would
  # only answer the same way again.
  defp fenced_workspace(client, command, operation, key) do
    case ensure_reconciled_workspace(client, command, operation, key, :fence) do
      {:error, {:coop_error, 409, "invalid_session_state", _detail}} -> :ok
      {:error, {:coop_error, 503, "repository_unavailable", _detail}} -> :ok
      {:error, {:work_generation_spent, :workspace_restore, _reason}} -> :ok
      {:error, {:coop_operation_failed, _code, _detail}} -> :ok
      {:error, {:coop_upgrade_required, :checkpoint_upstream, _worker_id}} -> :ok
      {:error, {:coop_workspace_checkpoint_required, _session_id, _generation}} -> :ok
      result -> result
    end
  end

  defp normalize_options(options) when is_list(options) do
    if Keyword.keyword?(options) and Enum.uniq(Keyword.keys(options)) == Keyword.keys(options) do
      options |> Map.new() |> normalize_options()
    else
      {:error, {:invalid_coop_fleet_client, :options}}
    end
  end

  defp normalize_options(%{} = options) do
    keys = Map.keys(options)

    if keys -- @option_keys == [] and :workspace_ref in keys,
      do: {:ok, options},
      else: {:error, {:invalid_coop_fleet_client, :options}}
  end

  defp normalize_options(_options), do: {:error, {:invalid_coop_fleet_client, :options}}

  defp valid_workspace_ref?(workspace_ref) when is_binary(workspace_ref) do
    String.valid?(workspace_ref) and String.trim(workspace_ref) != "" and
      byte_size(workspace_ref) <= 1_024 and :binary.match(workspace_ref, <<0>>) == :nomatch
  end

  defp valid_workspace_ref?(_workspace_ref), do: false

  # Task offers can span execution generations. A durable key keeps its original
  # session; before enqueue the Work create key names that session and attempt.
  defp create_session_identity(key, task) do
    case Repo.fetch(Command.Query.by_idempotency_key(key)) do
      {:ok, %Command{kind: "create_session", session_id: id}} ->
        exact_create_task(Repo.peek(Work.Session.Query.by_id(id)), task)

      {:error, :not_found} ->
        new_create_identity(key, task)

      {:ok, _other_kind} ->
        {:error, {:coop_worker_command_conflict, key}}
    end
  end

  defp new_create_identity(key, task) do
    case Regex.run(~r/\Aryker:work:create:([0-9a-f-]{36}):g([1-9]\d*)\z/, key) do
      [_, id, generation] ->
        with {:ok, id} <- Ecto.UUID.cast(id),
             {:ok, %Work.Session{} = session} <- Repo.fetch(Work.Session.Query.by_id(id)),
             true <- Integer.to_string(session.create_generation) == generation do
          exact_create_task(session, task)
        else
          _stale -> {:error, {:coop_worker_command_conflict, key}}
        end

      nil ->
        session_by_task_ref(task)
    end
  end

  defp exact_create_task(%Work.Session{} = session, task) do
    if task in [session.external_ref, Work.Session.coop_task_ref(session)],
      do: {:ok, session},
      else: {:error, {:coop_session_not_found, task}}
  end

  defp exact_create_task(_missing, task), do: {:error, {:coop_session_not_found, task}}

  defp session_by_task_ref(task_ref) do
    case Repo.all(Work.Session.Query.by_task_ref(task_ref)) do
      [%Work.Session{} = session] -> {:ok, session}
      _missing_or_ambiguous -> {:error, {:coop_session_not_found, task_ref}}
    end
  end

  @doc "Whether workspace setup may start with the original input under the current recovery decision."
  def initial_workspace?(%Work.Session{} = session), do: restore_checkpoint(session) == {:ok, nil}

  @doc "Would a replacement have to stop because only this worker has the working copy?"
  def replacement_needs_checkpoint?(%Work.Session{workspace_task: task} = session)
      when is_map(task) do
    match?({:error, _}, missing_checkpoint(session)) and is_nil(Checkpoints.last_saved(session))
  end

  def replacement_needs_checkpoint?(%Work.Session{}), do: false

  defp restore_checkpoint(%Work.Session{generation: 1}), do: {:ok, nil}

  defp restore_checkpoint(%Work.Session{} = session) do
    previous = Repo.peek(Work.Session.Query.previous_generation(session))
    checkpoint = Repo.fetch(WorkspaceCheckpointTransfer.Query.latest_for_replacement(session))

    case checkpoint do
      {:error, :not_found} -> missing_checkpoint(previous)
      {:ok, {checkpoint, source}} -> checkpoint_document(checkpoint, source, session)
    end
  end

  # A checkpoint carries the exact tree of the source it was taken from, so it
  # may only seed a replacement pinned to the same repository source. Rotation
  # copies the selector verbatim; a mismatch is a custody violation, never a
  # reason to start from a different source.
  defp checkpoint_document(
         checkpoint,
         %Work.Session{} = source_session,
         %Work.Session{} = session
       ) do
    if Work.RepositorySource.same?(source_session.repository_source, session.repository_source) do
      {:ok,
       %{
         "byte_size" => checkpoint.bundle_byte_size,
         "checkpoint_ref" => checkpoint.checkpoint_ref,
         "sha256" => checkpoint.bundle_sha256,
         "source_placement_generation" => checkpoint.placement_generation,
         "source_session_ref" => checkpoint.session_ref,
         "transfer_id" => checkpoint.id
       }}
    else
      {:error, {:coop_workspace_checkpoint_source_mismatch, session.id, session.generation}}
    end
  end

  defp missing_checkpoint(nil), do: {:ok, nil}
  defp missing_checkpoint(%Work.Session{coop_session_id: nil}), do: {:ok, nil}

  # A session lost with a turn submitted may hold changes nobody chose to drop,
  # so its replacement needs the checkpoint. A stop, a person's or Ryker's own
  # block, cancels the turn and closes the session on purpose: the task runs
  # again as a new run, and changes the stopped run did not save may be lost,
  # as the Stop and Run again controls say. Its copy stays on the worker until
  # cleanup. Requiring a checkpoint there meant a stopped code task could never
  # run again (2026-10-09).
  defp missing_checkpoint(%Work.Session{} = previous_session) do
    if workspace_changes_possible?(previous_session.id) and
         not closed_by_stop?(previous_session) do
      {:error,
       {:coop_workspace_checkpoint_required, previous_session.id, previous_session.generation}}
    else
      {:ok, nil}
    end
  end

  defp workspace_changes_possible?(session_id),
    do: turn_submission_attempted?(session_id) or checkpoint_restore_attempted?(session_id)

  # The command's transport can succeed with an HTTP refusal. A lost
  # response can also leave a valid close proved later by cancellation.
  defp closed_by_stop?(%Work.Session{coop_session_id: remote} = session) do
    session
    |> Command.Query.select_stop_closes()
    |> Repo.all()
    |> Enum.any?(fn
      {_, %{"status" => status, "body" => %{"session" => %{"id" => ^remote, "state" => state}}},
       _}
      when status in 200..299 and state in ~w(closed discarded) ->
        true

      {key, _, %Work.Turn{cancellation_receipt: receipt} = turn} ->
        key == Work.OperationKeys.cancel_close(turn) and receipt["remote_session_id"] == remote and
          receipt["session_state"] in ~w(closed discarded) and
          Work.Cancellation.prepare_receipt(receipt) == {:ok, receipt} and
          Work.Cancellation.fingerprint(receipt) == turn.cancellation_receipt_fingerprint

      _ ->
        false
    end)
  end

  defp turn_submission_attempted?(session_id) do
    session_id
    |> Command.Query.by_session_id()
    |> Command.Query.by_kind("submit_turn")
    |> Repo.exists?()
  end

  defp checkpoint_restore_attempted?(session_id),
    do: Repo.exists?(Command.Query.checkpoint_restores(session_id))

  defp maybe_put_checkpoint(payload, nil), do: payload
  defp maybe_put_checkpoint(payload, checkpoint), do: Map.put(payload, "checkpoint", checkpoint)

  # The session a command was sent for, in Coop's words when it is gone.
  defp fetch_command_session(%Command{session_id: id}) do
    with {:error, :not_found} <- Repo.fetch(Work.Session.Query.by_id(id)),
         do: {:error, {:coop_session_not_found, id}}
  end

  defp fetch_session_by_coop_id(coop_session_id) do
    bound =
      Work.Session.Query.all()
      |> Work.Session.Query.by_coop_session_id(coop_session_id)
      |> Work.Session.Query.limit_to(1)

    with {:error, :not_found} <- Repo.fetch(bound),
         do: session_by_reconciled_coop_id(coop_session_id)
  end

  defp session_by_reconciled_coop_id(coop_session_id) do
    case reconciled_sessions(coop_session_id) do
      [%Work.Session{} = session] -> {:ok, session}
      [] -> {:error, {:coop_session_not_found, coop_session_id}}
      [_first, _second] -> {:error, {:coop_session_identity_ambiguous, coop_session_id}}
    end
  end

  defp reconciled_sessions(coop_session_id),
    do: Repo.all(Work.Session.Query.reconciled_into(coop_session_id))

  defp operation_result(%{"operation" => operation}) when is_map(operation), do: {:ok, operation}
  defp operation_result(%{"id" => _id} = operation), do: {:ok, operation}
  defp operation_result(_result), do: {:error, {:coop_protocol_error, :operation_resource}}

  defp reconcile_waiting_operation(
         client,
         command,
         %{"state" => state} = operation,
         operation_key
       )
       when state in ["reserved", "running"] do
    case durable_terminal_operation(command, operation, operation_key) do
      {:ok, terminal} ->
        {:ok, terminal}

      :not_found ->
        with :ok <- Bridge.current_command_placement(command),
             {:ok, session} <- fetch_command_session(command),
             {:ok, result} <-
               execute_read(client, session, "reconcile_operation", %{
                 "operation_key" => operation_key
               }) do
          operation_result(result)
        end
    end
  end

  defp reconcile_waiting_operation(_client, _command, operation, _operation_key),
    do: {:ok, operation}

  defp ensure_reconciled_workspace(
         client,
         %Command{kind: "create_session", session_id: session_id} = command,
         %{
           "method" => "CreateRemoteSession",
           "resource_id" => coop_session_id,
           "resource_type" => "session",
           "state" => "succeeded"
         },
         create_key,
         mode
       )
       when is_binary(coop_session_id) do
    case Repo.fetch(Work.Session.Query.by_id(session_id)) do
      {:error, :not_found} ->
        {:error, {:coop_session_not_found, session_id}}

      {:ok, %Work.Session{workspace_task: nil}} ->
        :ok

      {:ok, %Work.Session{} = session} ->
        if durable_workspace_bound?(command, session, coop_session_id) do
          :ok
        else
          ensure_reconciled_workspace_live(
            client,
            command,
            session,
            coop_session_id,
            create_key,
            mode
          )
        end
    end
  end

  defp ensure_reconciled_workspace(_client, _command, _operation, _create_key, _mode), do: :ok

  defp ensure_reconciled_workspace_live(
         client,
         command,
         session,
         coop_session_id,
         create_key,
         mode
       ) do
    with :ok <- Bridge.current_command_placement(command),
         {:ok, remote} <-
           execute_read(client, session, "get_session", %{
             "coop_session_id" => coop_session_id
           }),
         {:ok, _ensured} <-
           ensure_workspace(client, session, %{"session" => remote}, create_key, mode) do
      :ok
    end
  end

  defp durable_terminal_operation(command, operation, operation_key) do
    candidate = Repo.peek(Command.Query.terminal_reconciliation(command, operation_key))

    with %Command{result: result} <- candidate,
         {:ok, body} <- Bridge.response(result),
         {:ok, terminal} <- operation_result(body),
         true <- same_operation?(operation, terminal) do
      {:ok, terminal}
    else
      _missing_or_mismatch -> :not_found
    end
  end

  defp same_operation?(%{"id" => id, "method" => method}, %{
         "id" => id,
         "method" => method
       })
       when is_binary(id) and is_binary(method),
       do: true

  defp same_operation?(_operation, _terminal), do: false

  defp durable_workspace_bound?(
         %Command{session_id: session_id, placement_generation: placement_generation},
         %Work.Session{id: session_id} = session,
         coop_session_id
       ) do
    match?(
      {:ok, _remote_session},
      durable_ensured_session(session, coop_session_id, placement_generation)
    )
  end

  defp durable_workspace_bound?(_command, _session, _coop_session_id), do: false

  defp durable_prebinding_session(%Work.Session{coop_session_id: nil} = session, coop_session_id),
    do: durable_ensured_session(session, coop_session_id, nil)

  defp durable_prebinding_session(_session, _coop_session_id), do: :not_found

  defp durable_ensured_session(
         %Work.Session{
           id: session_id,
           workspace_task: %{"offer_ref" => offer_ref} = workspace_task
         },
         coop_session_id,
         placement_generation
       ) do
    query = Command.Query.ensured_workspaces(session_id, coop_session_id)

    query =
      if is_integer(placement_generation),
        do: Command.Query.by_placement_generation(query, placement_generation),
        else: query

    query
    |> Repo.all()
    |> Enum.find_value(:not_found, fn
      %Command{
        payload: %{"task" => ^workspace_task},
        result: %{
          "body" => %{
            "session" =>
              %{
                "id" => ^coop_session_id,
                "workspace_task" => %{"offer_ref" => ^offer_ref}
              } = remote_session
          }
        }
      } ->
        {:ok, remote_session}

      _other ->
        false
    end)
  end

  defp durable_ensured_session(_session, _coop_session_id, _placement_generation),
    do: :not_found

  defp prepare_verdict(:accept), do: {:ok, "accept", []}

  defp prepare_verdict({:reject, violations}) when is_list(violations),
    do: {:ok, "reject", violations}

  defp prepare_verdict(_verdict), do: {:error, {:invalid_coop_request, :verdict}}

  defp exact_input_artifacts(%{"input_artifact_refs" => refs}, artifacts)
       when is_list(refs) and is_list(artifacts) do
    with {:ok, expected} <- Artifacts.coop_inputs(refs),
         true <- expected == artifacts do
      {:ok, refs}
    else
      _mismatch -> {:error, :coop_fleet_input_artifact_mismatch}
    end
  end

  defp exact_input_artifacts(_submission, _artifacts),
    do: {:error, :coop_fleet_input_artifact_mismatch}

  defp optional_controller_tools(nil), do: :ok

  defp optional_controller_tools(%{"endpoint" => endpoint, "token" => token} = binding)
       when map_size(binding) == 2 and is_binary(endpoint) and is_binary(token) do
    case URI.parse(endpoint) do
      %URI{
        scheme: "https",
        host: host,
        path: "/v1/state-tools/mcp",
        userinfo: nil,
        query: nil,
        fragment: nil
      }
      when is_binary(host) and host != "" and byte_size(endpoint) <= 2_048 ->
        if Regex.match?(~r/\A[0-9a-f]{64}[A-Za-z0-9_-]{43}\z/, token),
          do: :ok,
          else: {:error, {:invalid_coop_controller_tools, :fields}}

      _invalid ->
        {:error, {:invalid_coop_controller_tools, :fields}}
    end
  end

  defp optional_controller_tools(_binding),
    do: {:error, {:invalid_coop_controller_tools, :fields}}

  defp maybe_put_controller_tools(document, nil), do: document

  defp maybe_put_controller_tools(document, binding),
    do: Map.put(document, "controller_tools", controller_tools_descriptor(binding))

  # Create and fence build the identical payload, so a fence request hashes the
  # exact selector create would have sent.
  defp create_payload_for_authority(
         %Work.Session{worker_job_document: %{} = job, worker_job_digest: digest} = session,
         task
       ) do
    with {:ok, _session} <- JobAuthority.validate(session) do
      {:ok, %{"external_ref" => task, "job" => job, "job_digest" => digest}}
    end
  end

  defp create_payload_for_authority(_session, _task),
    do: {:error, {:coop_fleet_authority_mismatch, :worker_job}}

  defp submit_turn_payload(coop_session_id, revision, submission, controller_tools) do
    %{
      "coop_session_id" => coop_session_id,
      "expected_revision" => revision,
      "submission" => submission,
      "submission_sha256" => CanonicalJSON.worker_digest(submission),
      "turn_ref" => submission["context"]["turn_ref"] || "logical-turn"
    }
    |> maybe_put_controller_tools(controller_tools)
  end

  defp worker_rejected_operation(command) do
    failed_operation(
      command.kind,
      "fleet-command:#{command.id}",
      command.error["code"],
      command.error["detail"]
    )
  end

  defp failed_operation(kind, id, code, detail) do
    %{
      "error_code" => code,
      "error_detail" => detail,
      "id" => id,
      "method" => operation_method(kind),
      "state" => "failed"
    }
  end

  defp operation_method("create_session"), do: "CreateRemoteSession"
  defp operation_method("submit_turn"), do: "SubmitTurn"
  defp operation_method("validate_candidate"), do: "ValidateTurnCandidate"
  defp operation_method("checkpoint_workspace"), do: "CheckpointWorkspace"
  defp operation_method("close_session"), do: "CloseSession"
  defp operation_method("cancel_turn"), do: "CancelTurn"

  defp controller_tools_descriptor(%{"endpoint" => endpoint, "token" => token}) do
    %{"endpoint" => endpoint, "token_sha256" => Crypto.sha256_hex(token)}
  end
end
