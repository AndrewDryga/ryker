defmodule Ryker.Retention.Executor do
  @moduledoc """
  Reconciles one leased Work session against Coop's exact public resources.

  Every mutation key and body is reconstructed from the durable session row.
  A lost response therefore retries byte-for-byte, while crossed authority or
  an unsafe discard plan fails closed without touching another workspace.
  """
  alias Ryker.Coop
  alias Ryker.CoopFleet
  alias Ryker.Reference
  alias Ryker.Retention.{Custody, Plan}
  alias Ryker.Work

  @session_states ~w(open exhausted closed discarded)
  @quarantine_refusal "session is quarantined; retire its record with a retire_quarantined discard"
  # Statuses that say the worker was not reached (`Ryker.Retention.Dispatcher` waits them out).
  @unreached [429, 502, 503, 504]

  @spec run(map(), keyword() | map()) :: {:ok, map()} | {:error, term()}
  def run(%{lease_ref: lease_ref, session: %Work.Session{} = session}, options)
      when is_binary(lease_ref) do
    with {:ok, settings} <- settings(options) do
      case execute(session.cleanup_status, session, lease_ref, settings) do
        # The first call after a placement's lease ends retires that placement
        # and says so; the next one goes back to the worker holding the session.
        {:error, {:coop_session_replacement_required, _session_id, _generation}} ->
          session.cleanup_status
          |> execute(session, lease_ref, settings)
          |> unreachable(session, lease_ref)

        result ->
          unreachable(result, session, lease_ref)
      end
    end
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      {:error, {:retention_database_unavailable, error.__struct__}}

    error ->
      {:error, {:retention_executor_exception, Exception.message(error)}}
  catch
    kind, reason -> {:error, {:retention_executor_caught, kind, inspect(reason)}}
  end

  def run(_claim, _options), do: {:error, {:invalid_retention_executor, :claim}}

  # Placement sends cleanup to the worker holding the session whatever that
  # worker runs now, so it refuses only when the worker is away (waited for as
  # an outage) or was removed from Ryker (the cleanup ends with a receipt that
  # names it). Blocking here left two cleanups for a person on 2026-09-23 with
  # a retry that could never work. A session the worker's own Coop no longer
  # knows has nothing left to close or remove.
  defp unreachable(
         {:error, {:coop_session_replacement_required, _session_id, _generation}},
         session,
         lease_ref
       ) do
    with {:ok, settled} <- Custody.settle_worker_removed(session.id, lease_ref) do
      {:ok, %{phase: :discarded, session: settled}}
    end
  end

  defp unreachable(
         {:error, {:coop_error, 404, "session_not_found", _detail}},
         %Work.Session{coop_session_id: nil},
         _lease_ref
       ) do
    # A lookup of the create key did not query a remote session ID. Even if
    # another reply has since bound one, this 404 cannot prove it absent.
    {:error, :retention_creation_unresolved}
  end

  defp unreachable(
         {:error, {:coop_error, 404, "session_not_found", _detail}},
         session,
         lease_ref
       ) do
    with {:ok, settled} <-
           Custody.settle_remote_absent(session.id, lease_ref, session.coop_session_id) do
      {:ok, %{phase: :discarded, session: settled}}
    end
  end

  defp unreachable(result, _session, _lease_ref), do: result

  defp execute(
         :close_pending,
         %Work.Session{coop_session_id: nil} = session,
         lease_ref,
         settings
       ) do
    with {:ok, outcome} <- Custody.recover_creation(session.id, lease_ref) do
      recover_creation(outcome, lease_ref, settings)
    end
  end

  # A conversation's session waits out a grace period, so a follow-up can take it up again. A
  # session kept ready that no conversation claimed has nobody to come back for it.
  defp execute(
         :close_pending,
         %Work.Session{
           execution_kind: :work,
           episode_id: episode_id,
           close_expected_revision: nil,
           discard_after: nil
         } = session,
         lease_ref,
         settings
       )
       when not is_nil(episode_id) do
    with {:ok, stored} <-
           Custody.begin_grace(
             session.id,
             lease_ref,
             settings.closed_session_grace_seconds
           ) do
      {:ok, %{phase: :grace, session: stored}}
    end
  end

  defp execute(:close_pending, session, lease_ref, settings) do
    with {:ok, remote} <- fetch_session(session, settings) do
      close_from_state(remote["state"], session, lease_ref, remote, settings)
    end
  end

  defp execute(
         :plan_pending,
         %{retained_reason: "quarantine_recovery_pending"} = session,
         lease_ref,
         settings
       ),
       do: retire_quarantined(session, lease_ref, settings)

  defp execute(:plan_pending, session, lease_ref, settings) do
    with {:ok, remote} <- fetch_session(session, settings) do
      plan_from_state(remote["state"], session, lease_ref, remote, settings)
    end
  end

  defp execute(:discard_pending, session, lease_ref, settings) do
    with {:ok, remote} <- fetch_session(session, settings) do
      discard_from_state(remote["state"], session, lease_ref, settings)
    end
  end

  defp execute(_status, _session, _lease_ref, _settings),
    do: {:error, {:invalid_retention_executor, :status}}

  defp recover_creation({:absent, session}, lease_ref, _settings) do
    with {:ok, settled} <- Custody.settle_absent(session.id, lease_ref),
         do: {:ok, %{phase: :discarded, session: settled}}
  end

  defp recover_creation({:bound, session}, lease_ref, settings) do
    case execute(:close_pending, session, lease_ref, settings) do
      {:error, {:coop_error, 404, "session_not_found", _detail}} = result ->
        unreachable(result, session, lease_ref)

      result ->
        result
    end
  end

  defp recover_creation({:pending, session, key}, lease_ref, settings) do
    recover_pending_creation(
      function_exported?(settings.api, :operation_by_key_for_cleanup, 2),
      session,
      key,
      lease_ref,
      settings
    )
  end

  defp recover_pending_creation(false, _session, _key, _lease_ref, _settings),
    do: {:error, :retention_creation_unresolved}

  defp recover_pending_creation(true, session, key, lease_ref, settings) do
    with {:ok, _operation} <-
           api_call(fn -> settings.api.operation_by_key_for_cleanup(settings.client, key) end),
         {:ok, outcome} <- Custody.recover_creation(session.id, lease_ref) do
      recover_reconciled_creation(outcome, lease_ref, settings)
    else
      :not_found ->
        recover_lookup_failure(session, lease_ref, settings)

      {:error, {:coop_error, 404, "operation_not_found", _detail}} ->
        recover_lookup_failure(session, lease_ref, settings)

      {:error, :retention_creation_resolved} ->
        recover_lookup_failure(session, lease_ref, settings)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp recover_lookup_failure(session, lease_ref, settings) do
    # The lookup is not absence proof. A placed command may nevertheless have
    # become a definitive never-delivered host rejection while routing it.
    with {:ok, outcome} <- Custody.recover_creation(session.id, lease_ref) do
      recover_reconciled_creation(outcome, lease_ref, settings)
    end
  end

  defp recover_reconciled_creation({:pending, _session, _key}, _lease_ref, _settings),
    do: {:error, :retention_creation_unresolved}

  defp recover_reconciled_creation(resolved, lease_ref, settings),
    do: recover_creation(resolved, lease_ref, settings)

  defp close_from_state("discarded", session, lease_ref, _remote, _settings),
    do: settle_already_discarded(session, lease_ref)

  defp close_from_state("closed", session, lease_ref, _remote, _settings),
    do: mark_closed(session, lease_ref)

  defp close_from_state(state, session, lease_ref, remote, settings)
       when state in ["open", "exhausted"] do
    with {:ok, revision} <- Coop.Documents.revision(remote, :session_revision) do
      case running_turn(remote) do
        nil -> close_at(session, lease_ref, revision, settings)
        turn_id -> stop_turn(session, lease_ref, turn_id, revision, settings)
      end
    end
  end

  defp close_from_state(_state, _session, _lease_ref, _remote, _settings),
    do: {:error, {:coop_protocol_error, :session_state}}

  defp close_at(session, lease_ref, revision, settings) do
    with {:ok, frozen} <- Custody.freeze_close_revision(session.id, lease_ref, revision) do
      frozen
      |> close_remote(lease_ref, settings)
      |> ask_again_if_cut_off(fn -> close_again(frozen, lease_ref, revision, settings) end)
    end
  end

  defp running_turn(%{"active_turn_id" => turn_id}) when is_binary(turn_id), do: turn_id
  defp running_turn(_remote), do: nil

  # Cleanup claims a session only once its owner is finished, so a turn still running on it
  # is nobody's: a routing turn its message's later attempt replaced was one (2026-10-11). The
  # worker refuses to close a session while a turn runs, so the turn is stopped first and the
  # session closed on a later attempt, under a close of its own: stopping the turn moves the
  # session's revision past any close frozen before it, and the fleet keeps every answer under
  # its key, so each attempt asks under a key of its own.
  defp stop_turn(session, lease_ref, turn_id, revision, settings) do
    asked = ask_to_stop(session, turn_id, revision, settings)

    with {:ok, _advanced} <-
           Custody.advance_close(session.id, lease_ref, session.close_generation) do
      case asked do
        :answered -> {:error, {:retention_turn_running, turn_id}}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp ask_to_stop(session, turn_id, revision, settings) do
    if function_exported?(settings.api, :cancel_turn, 5) do
      key = "#{Custody.close_key(session)}:stop:#{turn_id}"

      api_call(fn ->
        settings.api.cancel_turn(settings.client, session.coop_session_id, turn_id, key, revision)
      end)
      |> stop_answer()
    else
      :answered
    end
  end

  # Whatever the worker answers, the turn is read again on the next attempt. A worker that
  # could not be reached gave no answer: that is an outage, waited for as one.
  defp stop_answer({:ok, _stopping}), do: :answered

  defp stop_answer({:error, {:coop_error, status, _code, _detail} = unreached})
       when status in @unreached,
       do: {:error, unreached}

  defp stop_answer({:error, {:coop_error, _status, _code, _detail}}), do: :answered
  defp stop_answer({:error, reason}), do: {:error, reason}

  defp close_again(frozen, lease_ref, revision, settings) do
    with {:ok, advanced} <- Custody.advance_close(frozen.id, lease_ref, frozen.close_generation),
         {:ok, refrozen} <- Custody.freeze_close_revision(advanced.id, lease_ref, revision) do
      close_remote(refrozen, lease_ref, settings)
    end
  end

  defp close_remote(session, lease_ref, settings) do
    key = Custody.close_key(session)

    case api_call(fn ->
           settings.api.close_session(
             settings.client,
             session.coop_session_id,
             key,
             session.close_expected_revision
           )
         end) do
      {:ok, response} -> handle_close_response(response, session, lease_ref)
      {:error, reason} -> handle_close_error(reason, session, lease_ref)
    end
  end

  defp handle_close_response(response, session, lease_ref) do
    case mutation_session(response, "CloseSession", session, ~w(closed discarded)) do
      {:ok, %{"state" => "discarded"}} -> settle_already_discarded(session, lease_ref)
      {:ok, %{"state" => "closed"}} -> mark_closed(session, lease_ref)
      {:error, reason} -> {:error, {:coop_mutation_response_unresolved, :close, reason}}
    end
  end

  # The session changed after it was read, or a turn started on it since: the worker refuses
  # the close and keeps that refusal under its key, so the next attempt reads the session
  # again and closes under a new one.
  defp handle_close_error(
         {:coop_error, 409, code, _detail} = reason,
         session,
         lease_ref
       )
       when code in ["revision_conflict", "invalid_session_state"] do
    with {:ok, _advanced} <-
           Custody.advance_close(session.id, lease_ref, session.close_generation) do
      {:error, {:retention_generation_spent, :close, reason}}
    end
  end

  defp handle_close_error(
         {:coop_error, status, "session_cleanup_error", _detail} = reason,
         session,
         lease_ref
       )
       when status >= 500 do
    with {:ok, _advanced} <-
           Custody.advance_close(session.id, lease_ref, session.close_generation) do
      {:error, {:retention_generation_spent, :close, reason}}
    end
  end

  # The fleet keeps the worker's answer under its key, so a close the worker failed reads that
  # failure back for good under the same key: the next attempt asks under a new one. A ready
  # session's close Coop failed with a 500 (2026-10-10) read the same 500 on every retry, a
  # person's from Failures too, and the session stayed open on its worker.
  defp handle_close_error({:coop_error, 500, _code, _detail} = reason, session, lease_ref) do
    with {:ok, _advanced} <-
           Custody.advance_close(session.id, lease_ref, session.close_generation) do
      {:error, reason}
    end
  end

  defp handle_close_error(reason, _session, _lease_ref), do: {:error, reason}

  defp mark_closed(session, lease_ref) do
    with {:ok, stored} <- Custody.mark_closed(session.id, lease_ref) do
      {:ok, %{phase: :closed, session: stored}}
    end
  end

  defp plan_from_state("discarded", session, lease_ref, _remote, _settings),
    do: settle_already_discarded(session, lease_ref)

  defp plan_from_state("closed", session, lease_ref, remote, settings) do
    with {:ok, revision} <- Coop.Documents.revision(remote, :session_revision),
         {:ok, frozen} <- freeze_plan(session, lease_ref, revision) do
      frozen
      |> plan_remote(lease_ref, settings)
      |> ask_again_if_cut_off(fn -> plan_again(frozen, lease_ref, revision, settings) end)
      |> recover_quarantined_pool(frozen, lease_ref, remote, settings)
    end
  end

  defp plan_from_state(_state, _session, _lease_ref, _remote, _settings),
    do: {:error, {:coop_protocol_error, :discard_plan_session_state}}

  # The exact planning refusal identifies quarantine. Only a retired routing
  # session with no source, request, active turn or queued input can be retired here.
  defp recover_quarantined_pool(
         {:error, {:coop_error, 409, "invalid_session_state", @quarantine_refusal}} = refusal,
         %Work.Session{} = session,
         lease_ref,
         %{
           "revision" => revision,
           "activity" => "parked",
           "queued_turn_count" => 0,
           "queued_prompt_bytes" => 0
         } = remote,
         settings
       ) do
    if remote["active_turn_id"] in [nil, ""] and remote["workspace"] in [nil, ""] and
         Work.Session.unused_admission_pool?(session) and
         function_exported?(settings.api, :retire_quarantined_session, 4) do
      with {:ok, frozen} <- Custody.begin_quarantine_retirement(session.id, lease_ref, revision) do
        retire_quarantined(frozen, lease_ref, settings)
      end
    else
      refusal
    end
  end

  defp recover_quarantined_pool(result, _session, _lease_ref, _remote, _settings), do: result

  # Replay the frozen retirement even if the remote session now reads as
  # discarded. A record retirement is never proof that its files were removed.
  defp retire_quarantined(session, lease_ref, settings) do
    key = Custody.quarantine_key(session)
    revision = session.discard_plan_expected_revision

    response =
      api_call(fn ->
        settings.api.retire_quarantined_session(
          settings.client,
          session.coop_session_id,
          key,
          revision
        )
      end)

    case response do
      {:ok, response} ->
        confirm_quarantine_retirement(response, session, lease_ref, key, revision)

      {:error, {:coop_error, 409, "revision_conflict", _detail} = reason} ->
        handle_plan_error(reason, session, lease_ref)

      {:error, {:coop_session_replacement_required, _, _} = reason} ->
        with {:ok, _advanced} <-
               Custody.renew_quarantine_key(
                 session.id,
                 lease_ref,
                 session.discard_plan_generation
               ) do
          {:error, {:retention_generation_spent, :plan, reason}}
        end

      {:error, {:coop_error, 404, "session_not_found", _detail}} ->
        {:error, {:coop_protocol_error, :quarantine_retirement_receipt}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp confirm_quarantine_retirement(response, session, lease_ref, key, revision) do
    with {:ok, %{"revision" => returned}} when returned == revision + 1 <-
           mutation_session(response, "Discard", session, ["discarded"]),
         {:ok, stored} <- Custody.settle_quarantine_retirement(session.id, lease_ref, key) do
      {:ok, %{phase: :retained, session: stored}}
    else
      {:error, {:coop_protocol_error, reason}} ->
        {:error, {:coop_mutation_response_unresolved, :quarantine, reason}}

      {:ok, _wrong_revision} ->
        {:error, {:coop_mutation_response_unresolved, :quarantine, :session_revision}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp plan_again(frozen, lease_ref, revision, settings) do
    with {:ok, advanced} <-
           Custody.advance_plan(frozen.id, lease_ref, frozen.discard_plan_generation),
         {:ok, refrozen} <- freeze_plan(advanced, lease_ref, revision) do
      plan_remote(refrozen, lease_ref, settings)
    end
  end

  defp freeze_plan(session, lease_ref, revision) do
    Custody.freeze_plan_revision(
      session.id,
      lease_ref,
      revision,
      session.discard_plan_accept_unmerged,
      session.discard_plan_accept_dirty
    )
  end

  defp plan_remote(session, lease_ref, settings) do
    key = Custody.plan_key(session)

    case api_call(fn ->
           settings.api.plan_discard(
             settings.client,
             session.coop_session_id,
             key,
             session.discard_plan_expected_revision,
             session.discard_plan_accept_dirty,
             session.discard_plan_accept_unmerged
           )
         end) do
      {:ok, response} -> handle_plan_response(response, session, lease_ref, settings)
      {:error, reason} -> handle_plan_error(reason, session, lease_ref)
    end
  end

  defp handle_plan_response(response, session, lease_ref, settings) do
    result =
      with {:ok, plan} <-
             Plan.prepare(
               response,
               session.coop_session_id,
               session.discard_plan_expected_revision,
               session.discard_plan_accept_unmerged,
               session.discard_plan_accept_dirty
             ),
           {:ok, stored} <-
             Custody.store_plan(
               session.id,
               lease_ref,
               plan,
               settings.retained_recheck_seconds
             ) do
        phase = if stored.cleanup_status == :retained, do: :retained, else: :planned
        {:ok, %{phase: phase, session: stored}}
      end

    case result do
      {:ok, value} -> {:ok, value}
      {:error, reason} -> {:error, {:coop_mutation_response_unresolved, :plan, reason}}
    end
  end

  defp handle_plan_error(
         {:coop_error, 409, code, _detail} = reason,
         session,
         lease_ref
       )
       when code in ["revision_conflict", "discard_plan_stale"] do
    with {:ok, _advanced} <-
           Custody.advance_plan(session.id, lease_ref, session.discard_plan_generation) do
      {:error, {:retention_generation_spent, :plan, reason}}
    end
  end

  # A plan the worker failed, as a close (`handle_close_error/3`).
  defp handle_plan_error({:coop_error, 500, _code, _detail} = reason, session, lease_ref) do
    with {:ok, _advanced} <-
           Custody.advance_plan(session.id, lease_ref, session.discard_plan_generation) do
      {:error, reason}
    end
  end

  defp handle_plan_error(reason, _session, _lease_ref), do: {:error, reason}

  # The fleet keeps a request on the placement it was sent on, under its key,
  # and answers "replacement required" for one whose placement ended. Asked
  # again under the same key, a request cut off that way reads that answer back
  # for good while its worker polls on a newer placement: one plan was retried
  # 392 times on 2026-10-10 as if the worker were away. Such a request is asked
  # once more under a new key, which reaches the placement the worker holds now.
  defp ask_again_if_cut_off(
         {:error, {:coop_session_replacement_required, _session_id, _generation}},
         ask_again
       ),
       do: ask_again.()

  # A fresh operation lookup proved this exact cleanup was interrupted. The
  # old command stays intact; only this leased phase gets one new attempt.
  defp ask_again_if_cut_off({:error, {:coop_cleanup_interrupted, _, _}}, ask_again),
    do: ask_again.()

  defp ask_again_if_cut_off(result, _ask_again), do: result

  defp discard_from_state("discarded", session, lease_ref, _settings),
    do: settle_already_discarded(session, lease_ref)

  defp discard_from_state("closed", session, lease_ref, settings) do
    session
    |> discard_remote(lease_ref, settings)
    |> ask_again_if_cut_off(fn -> discard_again(session, lease_ref, settings) end)
  end

  defp discard_from_state(_state, _session, _lease_ref, _settings),
    do: {:error, {:coop_protocol_error, :discard_session_state}}

  defp discard_again(session, lease_ref, settings) do
    with {:ok, advanced} <-
           Custody.advance_discard(session.id, lease_ref, session.discard_generation) do
      discard_remote(advanced, lease_ref, settings)
    end
  end

  defp discard_remote(session, lease_ref, settings) do
    key = Custody.discard_key(session)

    case api_call(fn ->
           settings.api.discard_session(
             settings.client,
             session.coop_session_id,
             key,
             session.discard_plan_operation_id
           )
         end) do
      {:ok, response} ->
        handle_discard_response(response, session, lease_ref, key)

      {:error, {:coop_error, 409, code, _detail}}
      when code in ["discard_plan_stale", "revision_conflict"] ->
        with {:ok, stored} <-
               Custody.invalidate_discard_plan(
                 session.id,
                 lease_ref,
                 session.discard_plan_generation,
                 session.discard_generation
               ),
             do: {:ok, %{phase: :replan, session: stored}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp handle_discard_response(response, session, lease_ref, key) do
    case mutation_session(response, "Discard", session, ["discarded"]) do
      {:ok, _remote} ->
        with {:ok, stored} <-
               Custody.settle_discard(
                 session.id,
                 lease_ref,
                 key,
                 session.coop_session_id
               ) do
          {:ok, %{phase: :discarded, session: stored}}
        end

      {:error, reason} ->
        {:error, {:coop_mutation_response_unresolved, :discard, reason}}
    end
  end

  defp settle_already_discarded(session, lease_ref) do
    with {:ok, stored} <-
           Custody.settle_remote_discarded(session.id, lease_ref, session.coop_session_id) do
      {:ok, %{phase: :discarded, session: stored}}
    end
  end

  defp fetch_session(session, settings) do
    with {:ok, remote} <-
           api_call(fn ->
             settings.api.get_session(settings.client, session.coop_session_id)
           end),
         :ok <- exact_session(session, remote, @session_states) do
      {:ok, remote}
    end
  end

  defp mutation_session(
         %{"operation" => operation, "session" => remote},
         method,
         session,
         states
       )
       when is_map(operation) and is_map(remote) do
    with :ok <- exact_operation(operation, method, "session", session.coop_session_id),
         :ok <- exact_session(session, remote, states) do
      {:ok, remote}
    end
  end

  defp mutation_session(_response, _method, _session, _states),
    do: {:error, {:coop_protocol_error, :mutation_response}}

  defp exact_operation(
         %{
           "id" => id,
           "method" => method,
           "resource_id" => resource_id,
           "resource_type" => resource_type,
           "state" => "succeeded"
         },
         method,
         resource_type,
         resource_id
       ),
       do: reference(id, :operation_id)

  defp exact_operation(%{"method" => _method}, _expected, _type, _id),
    do: {:error, {:coop_protocol_error, :operation_identity}}

  defp exact_operation(_operation, _method, _type, _id),
    do: {:error, {:coop_protocol_error, :operation_resource}}

  defp exact_session(
         expected,
         %{
           "id" => id,
           "state" => state
         } = remote,
         allowed_states
       ) do
    cond do
      id != expected.coop_session_id or reference(id, :session_id) != :ok ->
        {:error, {:coop_protocol_error, :session_identity}}

      state not in allowed_states ->
        {:error, {:coop_protocol_error, :session_state}}

      CoopFleet.JobAuthority.exact_cleanup_receipt(expected, remote) != :ok ->
        {:error, {:coop_protocol_error, :session_authority}}

      true ->
        :ok
    end
  end

  defp exact_session(_expected, _remote, _allowed_states),
    do: {:error, {:coop_protocol_error, :session_resource}}

  # A client reports its transport failures as errors. One that raises has a
  # bug, which no retry fixes, unless its database is down, which is an
  # outage: read as an outage, a bug was retried forever.
  defp api_call(callback) do
    callback.()
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      {:error, {:retention_database_unavailable, error.__struct__}}

    error ->
      {:error, {:coop_client_exception, error.__struct__}}
  catch
    :exit, reason -> {:error, {:coop_transport_error, {:exit, reason}}}
    kind, reason -> {:error, {:coop_client_exception, {kind, reason}}}
  end

  defp settings(options) when is_list(options) do
    if Keyword.keyword?(options) and Enum.uniq(Keyword.keys(options)) == Keyword.keys(options) do
      settings(Map.new(options))
    else
      {:error, {:invalid_retention_executor, :options}}
    end
  end

  defp settings(%{} = options) do
    allowed = [:api, :client, :closed_session_grace_seconds, :retained_recheck_seconds]

    if Map.keys(options) -- allowed == [] and match?(%{api: _, client: _}, options) do
      settings = %{
        api: options.api,
        client: options.client,
        closed_session_grace_seconds: Map.get(options, :closed_session_grace_seconds, 900),
        retained_recheck_seconds: Map.get(options, :retained_recheck_seconds, 21_600)
      }

      if adapter?(settings.api) and is_integer(settings.closed_session_grace_seconds) and
           settings.closed_session_grace_seconds >= 0 and
           is_integer(settings.retained_recheck_seconds) and
           settings.retained_recheck_seconds > 0,
         do: {:ok, settings},
         else: {:error, {:invalid_retention_executor, :options}}
    else
      {:error, {:invalid_retention_executor, :options}}
    end
  end

  defp settings(_options), do: {:error, {:invalid_retention_executor, :options}}

  defp adapter?(api), do: is_atom(api) and not is_nil(api)

  defp reference(value, _field) when is_binary(value) do
    if Reference.valid?(value), do: :ok, else: {:error, {:coop_protocol_error, :reference}}
  end

  defp reference(_value, field), do: {:error, {:coop_protocol_error, field}}
end
