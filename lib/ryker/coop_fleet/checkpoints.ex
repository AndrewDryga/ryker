defmodule Ryker.CoopFleet.Checkpoints do
  @moduledoc false
  alias Ryker.Coop
  alias Ryker.CoopFleet.{Bodies, Bridge, Command, ControlPlane, Placement, Worker}
  alias Ryker.CoopFleet.{WorkspaceCheckpoint, WorkspaceCheckpointBundle}
  alias Ryker.CoopFleet.WorkspaceCheckpointTransfer
  alias Ryker.{Credentials, Repo, Secret}
  alias Ryker.Crypto
  alias Ryker.Work

  defp fetch_producer_command(key, session_id) do
    producer =
      key |> Command.Query.by_idempotency_key() |> Command.Query.by_session_id(session_id)

    with {:error, :not_found} <- Repo.fetch(producer), do: {:error, :checkpoint_not_available}
  end

  def capture(session_id, key, response, options) do
    with {:ok, producer} <- fetch_producer_command(key, session_id),
         %{"checkpoint" => checkpoint, "operation" => %{"id" => operation_id}} <- response,
         :ok <- producer_authority(producer, checkpoint, operation_id),
         bundle_key = "ryker:checkpoint:bundle:#{producer.id}:#{operation_id}",
         {:ok, placement_id, read_key} <- bundle_placement(producer, bundle_key, options),
         {:ok, command} <-
           ControlPlane.enqueue_command(
             placement_id,
             "get_checkpoint_bundle",
             %{"operation_id" => operation_id},
             read_key
           ),
         {:ok, result} <- Bridge.await_command(command.id, options),
         {:ok, transfer} <- store(producer, command, checkpoint, result, options) do
      {:ok,
       %{
         "transfer_id" => transfer.id,
         "checkpoint_ref" => transfer.checkpoint_ref,
         "sha256" => transfer.bundle_sha256,
         "bytes" => transfer.bundle_byte_size,
         "state" => "stored"
       }}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :checkpoint_not_available}
    end
  end

  # The bundle stays in the worker's session after the placement that saved it
  # ends. A finished answer's save, retried after the Mac slept and the worker's
  # placements were replaced, asked for it on the replaced placement and
  # stopped (2026-10-12). It is asked for on the placement that saved it while
  # that lasts, then on the session's current placement on the same worker; a
  # placement on any other worker has no bundle to give.
  defp bundle_placement(producer, bundle_key, options) do
    command = Repo.peek(Command.Query.latest_bundle_read(producer, bundle_key))

    cond do
      is_nil(command) ->
        with {:ok, id} <- fresh_bundle_placement(producer, options), do: {:ok, id, bundle_key}

      # Only a GET retired before delivery can be issued again on the same holder.
      ControlPlane.Commands.never_sent?(command) ->
        with {:ok, id} <- holder_placement(producer, options),
             do: {:ok, id, "#{bundle_key}:#{id}"}

      true ->
        {:ok, command.placement_id, command.idempotency_key}
    end
  end

  defp fresh_bundle_placement(producer, options) do
    placement = Repo.peek(Placement.Query.by_id(producer.placement_id))

    if placement && ControlPlane.Placements.current?(placement, Repo.now!()),
      do: {:ok, producer.placement_id},
      else: holder_placement(producer, options)
  end

  defp holder_placement(%Command{worker_id: worker_id} = producer, options) do
    with {:ok, session} <- Repo.fetch(Work.Session.Query.by_id(producer.session_id)),
         {:ok, %Placement{worker_id: ^worker_id} = placement} <- Bridge.place(session, options) do
      {:ok, placement.id}
    else
      {:ok, %Placement{}} ->
        {:error,
         {:coop_session_replacement_required, producer.session_id, producer.placement_generation}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp producer_authority(command, checkpoint, operation_id) do
    with {:ok, checkpoint} <- WorkspaceCheckpoint.validate(checkpoint),
         %{
           "status" => status,
           "body" => %{
             "checkpoint" => ^checkpoint,
             "operation" => %{
               "id" => ^operation_id,
               "method" => "CheckpointWorkspace",
               "state" => "succeeded"
             }
           }
         } <- command.result,
         true <-
           status in 200..299 and command.status == :succeeded and
             command.kind == "checkpoint_workspace",
         true <-
           checkpoint["session_ref"] == command.session_id and
             checkpoint["placement_generation"] == command.placement_generation and
             checkpoint["repository_ref"] == command.payload["repository_ref"] and
             command.payload["session_ref"] == command.session_id do
      :ok
    else
      _ -> {:error, :checkpoint_not_authorized}
    end
  end

  defp store(
         producer,
         command,
         checkpoint,
         %{stored_body: body, body_ref: reference, headers: headers},
         options
       ) do
    key = options[:checkpoint_key]

    with true <- reference == Map.take(checkpoint["bundle"], ~w(sha256 byte_size)),
         true <- body.command_id == command.id and body.direction == :response,
         true <- headers["Content-Type"] == checkpoint["bundle"]["media_type"],
         true <- headers["Etag"] == ~s("#{reference["sha256"]}"),
         {:ok, _manifest} <-
           Bodies.with_stream(
             body,
             key,
             &WorkspaceCheckpointBundle.validate_stream(checkpoint, &1.(), credential_values())
           ) do
      prepared = %{
        id: Repo.generate_id(),
        command_id: producer.id,
        body_command_id: command.id,
        worker_id: producer.worker_id,
        session_ref: producer.session_id,
        placement_generation: producer.placement_generation,
        repository_ref: checkpoint["repository_ref"],
        checkpoint_ref: checkpoint["checkpoint_ref"],
        descriptor: checkpoint,
        bundle_sha256: reference["sha256"],
        bundle_byte_size: reference["byte_size"],
        encryption_key_sha256: Crypto.sha256_hex(Ryker.Secret.reveal(key))
      }

      persist_transfer(prepared)
    else
      false -> {:error, :checkpoint_identity_mismatch}
      error -> error
    end
  end

  defp store(_, _, _, _, _), do: {:error, :checkpoint_not_available}

  defp persist_transfer(prepared) do
    changeset = WorkspaceCheckpointTransfer.Changeset.insert(prepared)

    # The data and receipt have already been fsynced before the result was
    # acknowledged. Only metadata belongs in this short transaction.
    Repo.transaction(fn ->
      Repo.insert!(changeset,
        on_conflict: :nothing,
        conflict_target: [:command_id, :checkpoint_ref]
      )

      saved =
        prepared.command_id
        |> WorkspaceCheckpointTransfer.Query.by_command_checkpoint(prepared.checkpoint_ref)
        |> Repo.fetch!()

      if Map.take(saved, Map.keys(prepared) -- [:id]) != Map.delete(prepared, :id),
        do: Repo.rollback(:checkpoint_conflict)

      saved
    end)
  end

  # Use the same selection as restore. CheckpointWorkspace requires a parked
  # session at the requested revision and does not advance that revision.
  # A successful save from an earlier turn can already be out of date.
  def current_for_restore?(session, remote, options) do
    next = %{session | generation: session.generation + 1}
    restore = WorkspaceCheckpointTransfer.Query.latest_for_replacement(next)

    with {:ok, revision} <- Coop.Documents.revision(remote, :resource_revision),
         {:ok, {transfer, source}} <- Repo.fetch(restore),
         true <- source.id == session.id and transfer.descriptor["version"] == 2,
         true <- transfer.descriptor["base_revision"] == remote["base_commit"],
         {:ok, command} <- Repo.fetch(Command.Query.by_id(transfer.command_id)),
         true <- command.payload["expected_revision"] == revision,
         true <- command.payload["coop_session_id"] == session.coop_session_id,
         %Secret{} = key <- options[:checkpoint_key],
         true <- Crypto.sha256_hex(Secret.reveal(key)) == transfer.encryption_key_sha256,
         {:ok, _, _} <-
           Bodies.fetch(
             options[:body_root],
             transfer.body_command_id,
             :response,
             reference(transfer)
           ) do
      true
    else
      _not_current -> false
    end
  end

  @doc "Read and verify the latest retained workspace for this exact session source."
  def last_saved(session) do
    case latest_portable_checkpoint(session) do
      {:ok, checkpoint} ->
        Map.take(
          checkpoint.descriptor,
          ~w(checkpoint_ref placement_generation committed_revision created_at)
        )

      _missing ->
        nil
    end
  end

  defp latest_portable_checkpoint(session) do
    saved = session |> WorkspaceCheckpointTransfer.Query.latest_portable() |> Repo.peek()

    with {checkpoint, source} <- saved,
         true <- Work.RepositorySource.same?(source, session.repository_source) do
      {:ok, checkpoint}
    else
      _missing -> {:error, :checkpoint_not_available}
    end
  end

  def export(session, options, consume) do
    with {:ok, checkpoint} <- latest_portable_checkpoint(session),
         {:ok, body, _} <-
           Bodies.fetch(options[:body_root], checkpoint.body_command_id, :response, %{
             "sha256" => checkpoint.sha256,
             "byte_size" => checkpoint.byte_size
           }) do
      Bodies.with_stream(
        body,
        options[:checkpoint_key],
        &export_verified(checkpoint.descriptor, &1, consume)
      )
    else
      _missing -> {:error, :checkpoint_not_available}
    end
  end

  defp export_verified(descriptor, stream, consume) do
    with {:ok, _manifest} <-
           WorkspaceCheckpointBundle.validate_stream(descriptor, stream.(), credential_values()) do
      consume.(descriptor, stream.())
    end
  end

  # Run outside the heartbeat transaction. A restart retries the same immutable
  # command; polling defers it until this request body has durable custody.
  def prepare_restore(
        %Command{kind: "ensure_workspace", payload: %{"checkpoint" => saved}} = command,
        options
      ) do
    with {:ok, transfer} <- fetch_saved_transfer(saved),
         :ok <- restore_authority(command, transfer) do
      with_checkpoint(
        transfer,
        options,
        &copy_checkpoint_to_request(command, transfer, &1, options)
      )
    end
  end

  def prepare_restore(_command, _options), do: :ok

  defp fetch_saved_transfer(saved) do
    with {:error, :not_found} <-
           Repo.fetch(WorkspaceCheckpointTransfer.Query.by_id(saved["transfer_id"])),
         do: {:error, :checkpoint_not_available}
  end

  defp copy_checkpoint_to_request(command, transfer, stream, options) do
    with {:ok, manifest} <-
           WorkspaceCheckpointBundle.validate_stream(
             transfer.descriptor,
             stream.(),
             credential_values()
           ),
         :ok <- restorable_on_worker(manifest, command.worker_id) do
      Bodies.put(
        options[:body_root],
        command.id,
        :request,
        reference(transfer),
        stream.(),
        options[:checkpoint_key]
      )
    end
  end

  # A bundle rebased onto a newer default-branch commit names it as
  # `upstream_revision`, and a worker without `checkpoint-upstream:1` (Coop
  # 15.0.0 and older) answers such a restore 500 on every attempt. The session
  # was placed when it was created, before its bundle was read, so the restore
  # is refused here, before the worker can take its body, and says which
  # worker needs upgrading.
  defp restorable_on_worker(manifest, worker_id) do
    worker = Repo.peek(Worker.Query.by_id(worker_id))

    cond do
      not WorkspaceCheckpoint.upstream?(manifest) -> :ok
      worker && Worker.advertises?(worker, "checkpoint-upstream", "1") -> :ok
      true -> {:error, {:coop_upgrade_required, :checkpoint_upstream, worker_id}}
    end
  end

  # A checkpoint is scanned for the value of every saved credential, read when
  # the checkpoint is checked; a value shorter than 8 bytes is too common a
  # string to scan for.
  defp credential_values,
    do: Credentials.redaction_values() |> Enum.filter(&(byte_size(&1) >= 8)) |> Secret.new()

  defp restore_authority(command, transfer) do
    source_command = Repo.peek(Command.Query.by_id(transfer.command_id))
    source = source_command && Repo.peek(Work.Session.Query.by_id(source_command.session_id))
    target = Repo.peek(Work.Session.Query.by_id(command.session_id))
    placement = Repo.peek(Placement.Query.by_id(command.placement_id))

    if leased_placement?(placement, command) and same_source_sessions?(source, target) and
         command.payload["checkpoint"] == saved_checkpoint(transfer) do
      :ok
    else
      {:error, :checkpoint_not_authorized}
    end
  end

  defp leased_placement?(%Placement{state: :active} = placement, command) do
    placement.worker_id == command.worker_id and
      placement.generation == command.placement_generation and
      DateTime.compare(placement.lease_expires_at, Repo.now!()) == :gt
  end

  defp leased_placement?(_placement, _command), do: false

  defp same_source_sessions?(%Work.Session{} = source_session, %Work.Session{} = target_session) do
    source_session.episode_id == target_session.episode_id and
      source_session.repository_ref == target_session.repository_ref and
      Work.RepositorySource.same?(
        source_session.repository_source,
        target_session.repository_source
      )
  end

  defp same_source_sessions?(_source, _target), do: false

  defp saved_checkpoint(transfer),
    do: %{
      "transfer_id" => transfer.id,
      "checkpoint_ref" => transfer.checkpoint_ref,
      "sha256" => transfer.bundle_sha256,
      "byte_size" => transfer.bundle_byte_size,
      "source_session_ref" => transfer.session_ref,
      "source_placement_generation" => transfer.placement_generation
    }

  # Only a version 2 checkpoint is restored, and every one is stored as an
  # encrypted file.
  defp with_checkpoint(transfer, options, consume) do
    with {:ok, body, _} <-
           Bodies.fetch(
             options[:body_root],
             transfer.body_command_id,
             :response,
             reference(transfer)
           ) do
      Bodies.with_stream(body, options[:checkpoint_key], consume)
    end
  end

  defp reference(transfer),
    do: %{"sha256" => transfer.bundle_sha256, "byte_size" => transfer.bundle_byte_size}
end
