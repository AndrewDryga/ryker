defmodule Ryker.Learning.Dispatcher do
  @moduledoc "Dispatches exclusively assigned original inputs; replying is a separate decision."
  alias Ryker.Backoff
  alias Ryker.Coop
  alias Ryker.Learning
  alias Ryker.Learning.{Batches, EmptyChat, Executor, FleetSession, LearningRun, ProviderReceipt}
  alias Ryker.Repo
  require Logger

  @maximum_reconciliations 12
  @refused_policy_hold_seconds 300
  @worker_hold_seconds 60
  @transient_waits [60, 120]
  # Coop's MaxTurnTimeout: a session policy cannot allow a longer turn.
  @longest_turn_seconds 24 * 3_600

  def run_once(settings) do
    case Batches.claim(settings.worker_ref, settings) do
      {:ok, :idle} ->
        {:ok, :idle}

      {:ok, %{inputs: []} = claim} ->
        if match?({:ok, _run}, Batches.fetch_outstanding(claim.batch.id)),
          do: resume(claim, settings),
          else: Batches.finish(claim, :superseded, "source_unavailable")

      {:ok, claim} ->
        resume(claim, settings)

      error ->
        error
    end
  end

  defp resume(%{batch: %{budget_version: 1, recovery: %{"action" => "apply"}}} = claim, settings) do
    case Learning.recover_result(claim) do
      {:ok, saved} -> {:ok, saved}
      {:error, :learning_context_busy} -> busy_sources(claim, settings)
      {:error, :learning_lease_lost} -> {:error, :learning_lease_lost}
      {:error, :learning_context_stale} -> Batches.refresh_judgment(claim)
      {:error, {:learning_match_required, _}} -> Batches.refresh_judgment(claim)
      {:error, reason} -> Batches.finish(claim, :deferred, code(reason))
    end
  end

  # The run still out, or else the latest; a batch with neither starts one.
  defp resume(claim, settings) do
    with {:error, :not_found} <- Batches.fetch_outstanding(claim.batch.id),
         {:error, :not_found} <- Batches.fetch_latest(claim.batch.id) do
      prepare(claim, settings)
    else
      {:ok, run} -> resume_run(claim, run, settings)
    end
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      if Repo.interrupted?(error), do: shorten_lease(claim, settings)
      reraise error, __STACKTRACE__
  end

  # Keep the running state so recovery honors any stop already recorded,
  # but shorten our own lease to the normal poll delay. If the database is
  # still unavailable, let the lease expire and report the original error.
  defp shorten_lease(claim, settings) do
    Batches.renew(claim, max(1, settings.step_delay_seconds))
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.warning("learning lease could not be shortened (#{inspect(error.__struct__)})")
  end

  defp resume_run(
         claim,
         %LearningRun{status: :applied, remote_stopped_at: stopped} = run,
         _settings
       )
       when not is_nil(stopped), do: finish(claim, run)

  # The accepted worker result is already terminal. Recheck current sources
  # and retry only its local application after a busy profile becomes free.
  defp resume_run(
         claim,
         %LearningRun{
           status: :responded,
           remote_stopped_at: %DateTime{},
           validation_receipt: receipt
         } = run,
         settings
       )
       when is_map(receipt) do
    case Learning.apply_result(run.id, claim) do
      {:ok, applied} -> finish(claim, applied)
      {:error, :learning_context_busy} -> busy_sources(claim, settings)
      {:error, :learning_lease_lost} -> {:error, :learning_lease_lost}
      {:error, reason} -> Batches.release(claim, reason, settings.step_delay_seconds)
    end
  end

  defp resume_run(claim, %LearningRun{started_at: nil}, settings), do: prepare(claim, settings)

  defp resume_run(claim, %LearningRun{remote_stopped_at: nil} = run, settings),
    do: execute(claim, run, settings)

  # A crash can leave a stopped pass on a running batch before its release.
  # Reapplying that disposition uses the recorded stop time and start count.
  defp resume_run(
         %{recovered?: true} = claim,
         %LearningRun{status: status, remote_stopped_at: %DateTime{}} = run,
         settings
       )
       when status in [:stale, :rejected] do
    case LearningRun.failure_code(run) do
      "learning_provider_limited" ->
        Batches.release(claim, :learning_provider_failed, settings.step_delay_seconds)

      "knowledge_target_unavailable" ->
        Batches.release(claim, :knowledge_target_unavailable, settings.step_delay_seconds)

      "learning_context_stale" ->
        Batches.release(claim, :learning_context_stale, settings.step_delay_seconds)

      code
      when code in ~w(learning_execution_timeout learning_preparation_timeout learning_pickup_timeout
                      learning_model_timeout learning_validation_timeout) ->
        Batches.release(claim, error_reason(code), transient_wait(claim))

      _other ->
        prepare(claim, settings)
    end
  end

  defp resume_run(claim, %LearningRun{}, settings), do: prepare(claim, settings)
  defp resume_run(_claim, _run, _settings), do: {:error, :invalid_learning_run}

  defp prepare(claim, settings) do
    cond do
      # Original inputs remain searchable even when a batch has no lesson.
      is_nil(claim.batch.rebuild_target_id) and
          Enum.all?(claim.inputs, &(EmptyChat.message?(&1) or ProviderReceipt.only?(&1))) ->
        Batches.finish(claim, :no_change, "nothing_to_learn")

      # Every session this policy creates is refused before a message is sent,
      # so a new attempt would only spend a start. Hold until the policy changes.
      Batches.policy_refused?(settings) ->
        Batches.yield(claim, @refused_policy_hold_seconds)

      # No worker would take the session now, so an attempt could only spend a
      # start proving nothing was created. Wait for one instead.
      not Coop.BackgroundSession.placeable?(settings, :learning, claim.batch.inserted_at) ->
        Batches.yield(claim, @worker_hold_seconds)

      true ->
        start(claim, settings)
    end
  end

  defp start(claim, settings) do
    with {:ok, claim} <- Batches.adopt_policy(claim, settings),
         {:ok, run} <- Batches.prepare(claim),
         {:ok, run} <- Batches.begin_execution(claim, run.id) do
      execute(claim, run, settings)
    else
      {:error, :learning_lease_lost} ->
        {:error, :learning_lease_lost}

      {:error, :learning_source_stale} ->
        unavailable_sources(claim, settings)

      {:error, :learning_context_busy} ->
        busy_sources(claim, settings)

      {:error, :learning_context_stale} ->
        Batches.release(claim, :learning_context_stale, settings.step_delay_seconds)

      {:error, :learning_capacity_exceeded} ->
        too_large(claim, settings)

      {:error, reason} ->
        Batches.finish(claim, :deferred, code(reason))
    end
  end

  # The largest message is left out and the rest are learned; a batch whose
  # every message was too large has nothing left to learn from.
  defp too_large(claim, settings) do
    case Batches.retire_largest(claim) do
      {:ok, %{inputs: []}} ->
        Batches.finish(claim, :superseded, "learning_input_too_large")

      {:ok, _claim} ->
        Batches.release(claim, :learning_input_too_large, settings.step_delay_seconds)

      {:error, :learning_capacity_exceeded} ->
        Batches.finish(claim, :deferred, "learning_capacity_exceeded")

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp unavailable_sources(claim, settings) do
    # A source can change between eligibility checking and freezing. Never
    # interpret one invalid member as permission to discard its valid siblings.
    case Batches.retire_unavailable(claim) do
      {:ok, %{inputs: []}} -> Batches.finish(claim, :superseded, "source_unavailable")
      {:ok, _} -> Batches.release(claim, :learning_source_stale, settings.step_delay_seconds)
      error -> error
    end
  end

  defp execute(claim, run, settings) do
    result =
      with {:ok, _} <- Batches.with_lease(claim, fn -> FleetSession.ensure(run) end),
           do: Executor.step(claim, run, settings)

    case result do
      {:ok, {:applied, applied}} ->
        finish(claim, applied)

      {:ok, :waiting} ->
        wait(claim, Batches.fetch_latest(claim.batch.id), settings)

      {:ok, :stopped} ->
        stopped(claim, Batches.fetch_latest(claim.batch.id), settings)

      {:error, :learning_lease_lost} ->
        {:error, :learning_lease_lost}

      {:error, :learning_context_busy} ->
        busy_sources(claim, settings)

      {:error, reason} ->
        failed(claim, Batches.fetch_outstanding(claim.batch.id), reason, settings)
    end
  end

  defp busy_sources(claim, settings) do
    delay = max(1, settings.step_delay_seconds)
    Batches.yield(claim, delay)
  end

  defp wait(claim, {:ok, %{status: status} = run}, settings) when status in [:stale, :rejected],
    do: unresolved(claim, run, settings)

  defp wait(claim, _latest, settings), do: Batches.yield(claim, settings.step_delay_seconds)

  defp stopped(claim, {:ok, %{status: :applied} = run}, _settings), do: finish(claim, run)

  defp stopped(claim, {:ok, run}, settings),
    do: release_stopped(claim, stop_reason(run), settings)

  defp release_stopped(claim, reason, _settings)
       when reason in [
              :learning_execution_timeout,
              :learning_preparation_timeout,
              :learning_pickup_timeout,
              :learning_model_timeout,
              :learning_validation_timeout
            ],
       do: Batches.release(claim, reason, transient_wait(claim))

  defp release_stopped(claim, reason, settings),
    do: Batches.release(claim, reason, settings.step_delay_seconds)

  defp stop_reason(%{error_code: "learning_context_stale"}), do: :learning_context_stale

  # An attempt closed because its worker session can never be addressed sent
  # the model nothing, whatever its first stop was attempted for.
  defp stop_reason(%{stop_receipt: %{"session" => "unaddressable"}}),
    do: :learning_session_unconfirmed

  defp stop_reason(run), do: error_reason(run.error_code)

  # A turn that failed on something that passes waits before the batch's next start, a minute
  # and then two, so its three starts can outlast the fault: the tenant install's batches spent
  # all three within a minute of one network fault on 2026-10-17, then waited for a person to
  # press retry. The claim counts the starts spent before this one.
  defp failed(claim, {:error, :not_found}, {:transient, reason}, _settings),
    do: Batches.release(claim, reason, transient_wait(claim))

  defp failed(claim, {:error, :not_found}, reason, settings),
    do: Batches.release(claim, error_reason(code(reason)), settings.step_delay_seconds)

  defp failed(
         claim,
         {:ok, outstanding},
         {reason, _session},
         _settings
       )
       when reason in [:coop_worker_capacity_unavailable, :learning_storage_unavailable] do
    with {:ok, _run} <- Learning.pause_create_window(outstanding.id, claim),
         do: Batches.yield(claim, @worker_hold_seconds)
  end

  defp failed(claim, {:ok, outstanding}, reason, settings),
    do: unresolved(claim, outstanding, settings, reason)

  defp transient_wait(claim),
    do: Enum.at(@transient_waits, claim.batch.start_count, List.last(@transient_waits))

  defp unresolved(claim, run, settings, reason \\ nil) do
    with {:ok, run} <- Batches.reconciliation_failed(claim, run.id) do
      log_unresolved(run, reason || run.error_code)

      if run.reconcile_attempt_count >= @maximum_reconciliations do
        stop_unresolved(claim, run, settings)
      else
        Batches.yield(claim, Backoff.delay(run.reconcile_attempt_count + 1, 1, 60))
      end
    end
  end

  defp stop_unresolved(claim, run, settings) do
    # One final fence/cancel is reconciliation, not another model execution.
    case Executor.stop(claim, run, :learning_remote_unresolved, settings) do
      {:ok, :stopped} ->
        release_stopped(claim, final_stop_reason(Batches.fetch_latest(claim.batch.id)), settings)

      {:error, :learning_lease_lost} ->
        {:error, :learning_lease_lost}

      _ ->
        expire_or_wait(claim, run, settings)
    end
  end

  # A turn that may have reached the model waits for its worker's stop proof,
  # so uncertainty never buys a second model run. But no Coop turn outlives a
  # day, counted from the end of Ryker's own window to send one; past that
  # nothing more can arrive, and a conversation that waited longer waited
  # forever. Closing costs at most one duplicate model call.
  defp expire_or_wait(claim, run, settings) do
    closed_after = @longest_turn_seconds + Executor.pickup_timeout_seconds()

    case Executor.expire(claim, run, closed_after) do
      {:ok, :stopped} ->
        Batches.release(claim, :learning_attempt_expired, settings.step_delay_seconds)

      {:error, :learning_lease_lost} ->
        {:error, :learning_lease_lost}

      _ ->
        Batches.release(claim, :learning_remote_unresolved, 0)
    end
  end

  defp final_stop_reason({:ok, run}), do: stop_reason(run)

  defp final_stop_reason(_latest), do: :learning_execution_failed

  defp finish(claim, %{result: nil}),
    do: Batches.finish(claim, :applied, "learning_result_pruned")

  defp finish(claim, run) do
    %{"updates" => updates} = Jason.decode!(run.result)

    cond do
      applied_topics?(run, updates) ->
        Batches.finish(claim, :applied)

      Enum.any?(updates, &(&1["action"] == "defer")) ->
        Batches.finish(claim, :no_change, "learning_judgment_deferred")

      true ->
        Batches.finish(claim, :no_change)
    end
  end

  # Runs applied before host filtering used every non-deferred proposal.
  defp applied_topics?(%{applied_topic_count: nil}, updates),
    do: Enum.any?(updates, &(&1["action"] in ["create", "update"]))

  defp applied_topics?(run, _updates), do: run.applied_topic_count > 0

  # The first tries and then every tenth, as repository knowledge does
  # (ffac2d7b): learning retried a step in silence (2026-10-04 review).
  defp log_unresolved(run, reason) do
    count = run.reconcile_attempt_count

    if count <= 3 or rem(count, 10) == 0 do
      Logger.warning(
        "learning could not take its next step for run #{run.id} (try #{count}): " <>
          inspect(reason, limit: 8, printable_limit: 300)
      )
    end
  end

  defp code(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp code(_), do: "learning_execution_failed"
  # Never turn provider or model text into atoms.
  defp error_reason(code) do
    Map.get(
      %{
        "knowledge_target_unavailable" => :knowledge_target_unavailable,
        "knowledge_match_ambiguous" => :knowledge_match_ambiguous,
        "learning_capacity_exceeded" => :learning_capacity_exceeded,
        "learning_match_required" => :learning_match_required,
        "learning_source_stale" => :learning_source_stale,
        "learning_context_stale" => :learning_context_stale,
        "output_contract_failed" => :output_contract_failed,
        "invalid_learning_result" => :invalid_learning_result,
        "learning_execution_timeout" => :learning_execution_timeout,
        "learning_preparation_timeout" => :learning_preparation_timeout,
        "learning_pickup_timeout" => :learning_pickup_timeout,
        "learning_model_timeout" => :learning_model_timeout,
        "learning_validation_timeout" => :learning_validation_timeout,
        "learning_provider_failed" => :learning_provider_failed,
        "learning_session_unconfirmed" => :learning_session_unconfirmed,
        "learning_session_not_isolated" => :learning_session_not_isolated
      },
      code,
      :learning_execution_failed
    )
  end
end
