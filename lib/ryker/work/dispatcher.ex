defmodule Ryker.Work.Dispatcher do
  @moduledoc """
  Claims and executes one durable episode work item.

  Model execution and external delivery use separate claim phases. A model
  worker never owns a Slack delivery, and a transient remote failure releases
  its lease before a bounded PostgreSQL-timed retry. Outcomes that cannot be
  retried safely enter explicit blocked custody instead of looping, and so does
  an exception raised by the executor, named by its module, and a turn whose
  claims already used up its attempts.
  """
  alias Ryker.Backoff
  alias Ryker.CoopFleet
  alias Ryker.ErrorDetail
  alias Ryker.Reference
  alias Ryker.Repo
  alias Ryker.Work.{Custody, Executor}
  alias Ryker.Work.Custody.Turns
  require Logger

  @worker_away_retry_seconds 15
  @worker_outage_max_seconds 2 * 60 * 60
  @worker_outage_retry_max_seconds 5 * 60
  # How long a task the provider couldn't serve waits after each failure before it runs again.
  @provider_waits [60, 120, 240, 480, 600, 600, 600, 600]

  @type result ::
          {:ok,
           :idle
           | {:executed, map()}
           | {:deferred, term()}
           | {:blocked, term()}
           | {:lease_lost, term()}}
          | {:error, term()}

  @spec run_once(keyword()) :: result()
  def run_once(options) do
    with {:ok, settings} <- settings(options),
         {:ok, claim} <-
           Custody.claim_next(settings.worker_ref, settings.lease_seconds, :work) do
      execute_claim(claim, settings)
    end
  end

  @doc false
  @spec run_claim(map(), keyword()) :: result()
  def run_claim(claim, options) when is_map(claim) and is_list(options) do
    with {:ok, settings} <- settings(options), do: execute_claim(claim, settings)
  end

  def run_claim(_claim, _options), do: {:error, {:invalid_work_dispatcher, :claim}}

  defp execute_claim(nil, _settings), do: {:ok, :idle}

  # A new attempt is charged before execution. Custody can resume an expired
  # lease within a bounded window. Beyond it, repeated crashes must stop.
  defp execute_claim(claim, settings) do
    if claim.turn.status == :pending and attempt_count(claim.turn) > settings.max_attempts,
      do: exhausted(claim, :attempts),
      else: execute(claim, settings)
  end

  defp execute(claim, settings) do
    executor_options =
      settings.executor_options
      |> Keyword.put(:lease_seconds, settings.lease_seconds)

    case run_executor(settings.executor, claim, executor_options) do
      {:ok, execution} ->
        {:ok, {:executed, execution}}

      {:error, reason} ->
        reported = reported_reason(reason)

        cond do
          capacity_wait?(reason) ->
            wait_for_capacity(
              claim,
              reported,
              settings.retry_max_seconds,
              "coop_worker_capacity_unavailable"
            )

          rate_limit_wait?(reason) ->
            wait_for_capacity(claim, reported, settings.retry_max_seconds)

          worker_draining?(reported) ->
            wait_for_capacity(
              claim,
              reported,
              settings.retry_max_seconds,
              "coop_worker_draining"
            )

          delay = worker_outage_backoff(reported) ->
            wait_for_capacity(claim, reported, delay)

          worker_away?(reported) ->
            yield_for(claim, reported, @worker_away_retry_seconds)

          true ->
            execution_failure(claim, reason, settings)
        end
    end
  end

  # A deliberate drain can outlive the ordinary heartbeat window. Keep the
  # failed placement's turn available until that worker resumes, even after
  # fleet retirement replaced the placement. It never bypasses placement checks.
  defp worker_draining?({:coop_session_replacement_required, session_id, generation}),
    do: CoopFleet.ControlPlane.awaiting_drained_worker?(session_id, generation)

  defp worker_draining?(_reason), do: false

  # Placement retirement fences old commands. It does not establish that
  # the worker's disk is lost. Wait through a host reboot without spending
  # attempts, while still letting the executor reconcile on each try.
  defp worker_outage_backoff({:coop_session_replacement_required, session_id, generation}) do
    case CoopFleet.ControlPlane.worker_outage_age(session_id, generation) do
      age when is_integer(age) and age < @worker_outage_max_seconds ->
        delay =
          Backoff.delay(
            div(age, 60) + 1,
            @worker_away_retry_seconds,
            @worker_outage_retry_max_seconds
          )

        min(delay, @worker_outage_max_seconds - age)

      _ ->
        nil
    end
  end

  # A revoked placement stays fenced until its old lease has elapsed.
  defp worker_outage_backoff(
         {:coop_session_replacement_pending, _session, _generation, %DateTime{} = deadline}
       ),
       do: max(1, div(DateTime.diff(deadline, Repo.now!(), :millisecond) + 999, 1000))

  defp worker_outage_backoff(_reason), do: nil

  # A worker that misses its polls leaves its session's placement lapsed and kept for it, and
  # its next poll renews that placement. The turn waits without spending attempts: each try
  # while the bundled worker was paused spent one, and a worker away for about three minutes
  # stopped a running turn for a person (2026-10-10). Past the window the worker is gone, and
  # the lapse spends attempts again until the turn stops.
  defp worker_away?({:coop_session_replacement_required, session_id, _generation}),
    do: CoopFleet.ControlPlane.awaiting_worker?(session_id)

  # Nor is a command the worker has taken and is still running. Creating a session in an
  # environment that mounts 17 repositories stages them for one to four minutes, and each
  # 30-second wait for it spent an attempt: one create on the tenant install took five of an
  # alert's eight (2026-11-03), so a slower one, or two alerts at once on its one worker,
  # would stop the alert unanswered.
  defp worker_away?({:coop_worker_command_timeout, command_id}),
    do: CoopFleet.ControlPlane.awaiting_command?(command_id)

  defp worker_away?(_reason), do: false

  # A database that cannot answer is the outage `Ryker.PollingWorker` backs off
  # from. Anything else raised here is a bug in Ryker: the turn stops with the
  # exception's module named and the stack in the log, instead of crashing the
  # worker and being claimed again every lease period with nothing recorded.
  defp run_executor(executor, claim, options) do
    executor.run(claim, options)
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      if claim.turn.status == :pending and Repo.interrupted?(error),
        do: {:error, :work_database_unavailable},
        else: reraise(error, __STACKTRACE__)

    error ->
      Logger.error(
        "work turn #{claim.turn.turn_ref} raised; it is stopped: " <>
          Exception.format(:error, error, __STACKTRACE__)
      )

      {:error, {:work_host_exception, error.__struct__, ErrorDetail.crash_site(__STACKTRACE__)}}
  end

  # Release only a lease we still own. If the database remains down,
  # PollingWorker backs off and the original lease still fences recovery.
  defp execution_failure(
         %{session: %{verification: %{}}, turn: %{status: :pending}} = claim,
         :work_verification_escalated = reason,
         _settings
       ),
       do: rerun(claim, reason)

  defp execution_failure(claim, :work_database_unavailable = reason, settings) do
    if DateTime.diff(Repo.now!(), claim.turn.inserted_at, :second) < 86_400,
      do: wait_for_capacity(claim, reason, settings.retry_max_seconds),
      else: retry_or_block(claim, reason, settings)
  end

  # A source outage can span hours. Reopening the source before the first
  # submission is safe. Keep the failure visible and bound the wait by the
  # age of the original turn, even across restarts.
  defp execution_failure(
         %{
           turn: %{
             status: :pending,
             submission: nil,
             coop_turn_id: nil,
             remote_operation_kind: nil,
             completion_receipt: nil,
             candidate: nil
           }
         } = claim,
         :coop_worker_source_unavailable = reason,
         settings
       ) do
    case DateTime.diff(Repo.now!(), claim.turn.inserted_at, :second) do
      age when age >= 86_400 -> retry_or_block(claim, reason, settings)
      age when age >= 3_600 -> wait_for_capacity(claim, reason, 900)
      age when age >= 600 -> wait_for_capacity(claim, reason, 300)
      _recent -> wait_for_capacity(claim, reason, settings.retry_max_seconds)
    end
  end

  # A person stopped the turn, or its lease ran out and another worker took it. Whoever holds
  # the turn now records what happens to it; this worker has no lease left to write with.
  defp execution_failure(_claim, :work_lease_lost = reason, _settings),
    do: {:ok, {:lease_lost, reason}}

  # What the briefing carried was withdrawn after Coop had the turn: the person edited or
  # deleted their message, or a fact it used was forgotten. The answer cannot be sent, and
  # finishing it was refused again, so it was stranded (2026-10-04 review); a new turn answers
  # from what is current.
  defp execution_failure(
         claim,
         {:work_completion_blocked, _receipt, cause} = reason,
         settings
       )
       when cause in [:work_knowledge_context_stale, :work_validation_state_changed] or
              (is_tuple(cause) and elem(cause, 0) == :work_knowledge_context_stale),
       do: rerun_stale_context(claim, reason, settings)

  # The same withdrawal found before the answer finished: on 2026-10-07 a later attempt of a
  # turn Coop already had found its briefing stale, and the turn stopped for a person.
  defp execution_failure(claim, :work_knowledge_context_stale = reason, settings),
    do: rerun_stale_context(claim, reason, settings)

  defp execution_failure(claim, {:work_knowledge_context_stale, _, _} = reason, settings),
    do: rerun_stale_context(claim, reason, settings)

  defp execution_failure(claim, :work_validation_state_changed = reason, settings),
    do: rerun_stale_context(claim, reason, settings)

  defp execution_failure(claim, :work_wait_state_changed = reason, settings),
    do: rerun_stale_context(claim, reason, settings)

  # A worker restart cancels the agent under a running turn, and Coop fails the turn as
  # acp_cancelled. Such a turn stopped for a person at once, though a new run answered it
  # (2026-10-10, the bundled Coop worker restarted under a Chat turn). Coop fails a turn as
  # acp_quiet when its model sends nothing of its own for 15 minutes after its tools answered:
  # three eval turns sat 12-18 minutes that way, their provider pulsing, until their harness gave
  # up (2026-10-12). Either runs again once, on a fresh agent; a re-run that ends the same way
  # stops for a person, so a worker that keeps failing turns cannot loop them.
  defp execution_failure(
         %{turn: %{status: :pending, turn_ref: turn_ref}} = claim,
         {:work_turn_terminal, "failed", code, _detail} = reason,
         settings
       )
       when code in ["acp_cancelled", "acp_quiet"] do
    if Custody.reruns(turn_ref) > 0,
      do: stop_or_defer(claim, reason, settings),
      else: rerun(claim, reason)
  end

  # Eight retries kept loading a missing provider transcript for a live diagnostic
  # request. Its pre-send failure needs a fresh conversation, not outage backoff.
  # Cancellation proves the old turn terminal and closes its poisoned session;
  # the next turn then rotates and reconstructs the complete host briefing.
  defp execution_failure(
         %{turn: %{status: :pending}, session: %{workspace_task: nil}} = claim,
         {:work_provider_context_lost, code, detail} = reason,
         settings
       ) do
    runs = Custody.reruns(claim.turn.turn_ref)

    if runs < length(@provider_waits),
      do: rerun(claim, reason, runs + 1),
      else: stop_or_defer(claim, {:work_turn_terminal, "failed", code, detail}, settings)
  end

  defp execution_failure(claim, {:work_provider_context_lost, code, detail}, settings),
    do: execution_failure(claim, {:work_turn_terminal, "failed", code, detail}, settings)

  # A provider HTTP 429 stopped a task on 2026-10-28. A quota can reset long
  # after the ordinary outage budget: keep custody and cap the delay, not the
  # number of fresh runs. A person's cancellation still takes precedence.
  defp execution_failure(
         %{turn: %{status: :pending}} = claim,
         {:work_provider_limited, failed_at, code, detail},
         _settings
       ) do
    reruns = Custody.quota_reruns(claim.turn.turn_ref)
    wait = Enum.at(@provider_waits, reruns, List.last(@provider_waits))
    reason = {:work_turn_terminal, "failed", code, detail}

    case remaining_seconds(failed_at, wait) do
      seconds when seconds > 0 -> wait_for_capacity(claim, reason, seconds)
      _over -> rerun(claim, reason, reruns + 1, :provider_limited)
    end
  end

  defp execution_failure(claim, {:work_provider_limited, _failed_at, code, detail}, settings),
    do: execution_failure(claim, {:work_turn_terminal, "failed", code, detail}, settings)

  # The provider couldn't serve the model. OpenAI's was "at capacity" from about 05:25 to 06:10
  # UTC on 2026-10-13: a question in Slack stopped for a person at once, and a run started by
  # hand at 06:12 answered it. Coop leaves a provider outage to Ryker when its model ladder has
  # nowhere else to go, so the task runs again by itself on a fresh agent once its wait after
  # the failure is over: 1, 2, 4 and 8 minutes, then every 10, about an hour in all. A run that
  # fails the same way after those asks a person.
  defp execution_failure(
         %{turn: %{status: :pending}} = claim,
         {:work_provider_unavailable, failed_at, code, detail},
         settings
       ) do
    reason = {:work_turn_terminal, "failed", code, detail}
    reruns = Custody.reruns(claim.turn.turn_ref)

    case Enum.at(@provider_waits, reruns) do
      nil -> stop_or_defer(claim, reason, settings)
      wait -> rerun_after(claim, reason, failed_at, wait, reruns + 1)
    end
  end

  defp execution_failure(claim, {:work_provider_unavailable, _failed_at, code, detail}, settings),
    do: execution_failure(claim, {:work_turn_terminal, "failed", code, detail}, settings)

  # A finished turn whose saving hit Coop down, a 5xx, a 429 or a command
  # timeout stopped at once and waited for a click, though trying again
  # finishes it (2026-10-04 review). Such a failure is tried again until the
  # turn's attempts run out. The executor reports a failed saving as
  # work_completion_blocked, which still stopped at once: a checkpoint the
  # worker picked up 42 s late left the answer to a question on PR
  # AndrewDryga/test#24 unsent until a click (2026-10-12).
  defp execution_failure(claim, {:work_completion_blocked, receipt, reason}, settings),
    do: retry_completion(claim, receipt, reason, settings)

  defp execution_failure(
         %{turn: %{status: :pending, completion_receipt: receipt}} = claim,
         reason,
         settings
       )
       when is_map(receipt),
       do: retry_completion(claim, receipt, reason, settings)

  defp execution_failure(claim, reason, settings)
       when reason in [:triage_request_expired, :github_request_withdrawn],
       do: stop_or_defer(claim, reason, settings)

  defp execution_failure(claim, {:work_execution_blocked, reason}, settings),
    do: stop_or_defer(claim, reason, settings)

  defp execution_failure(claim, {:work_poll_window_elapsed, phase} = reason, settings)
       when phase in [:operation, :turn],
       do: yield_progress(claim, reason, settings)

  defp execution_failure(claim, :work_derived_context_busy = reason, settings),
    do: yield_progress(claim, reason, settings)

  # A missing account is a setup refusal before the prompt. Retrying
  # session creation with the same authority cannot repair that refusal.
  defp execution_failure(
         %{turn: %{turn_ref: "turn:recheck:" <> _}} = claim,
         {:work_generation_spent, :session_create,
          {:coop_operation_failed, "network_unavailable", detail} = reason},
         settings
       ) do
    case Ryker.Coop.Documents.worker_refusal(%{
           "error_code" => "network_unavailable",
           "error_detail" => detail
         }) do
      :account -> stop_or_defer(claim, reason, settings)
      _ -> retry_or_block(claim, reason, settings)
    end
  end

  defp execution_failure(claim, reason, settings) do
    case retry_class(reason) do
      :transient -> retry_or_block(claim, reported_reason(reason), settings)
      :blocked -> stop_or_defer(claim, reason, settings)
    end
  end

  defp retry_completion(claim, receipt, reason, settings) do
    if retry_class(reason) == :transient and attempt_count(claim.turn) < settings.max_attempts,
      do: defer(claim, reported_reason(reason), settings),
      else: block_completion(claim, receipt, reason)
  end

  # Rebuilding cannot repair a selector that keeps offering the same stale
  # context. Carry the rerun count across owners instead of minting an
  # unlimited sequence of first reruns, each with a fresh claim budget.
  defp rerun_stale_context(claim, reason, settings) do
    runs = Custody.reruns(claim.turn.turn_ref)

    if runs >= settings.max_attempts do
      case reason do
        {:work_completion_blocked, _receipt, :work_validation_state_changed} ->
          stop_and_block(claim, {:work_retry_exhausted, :work_validation_state_changed})

        {:work_completion_blocked, receipt, _stale} ->
          block_completion(claim, receipt, {:work_retry_exhausted, reason})

        _stale ->
          exhausted(claim, reason)
      end
    else
      rerun(claim, reason, runs + 1)
    end
  end

  defp rerun(claim, reason, run \\ 1) do
    cause = if reason == :work_wait_state_changed, do: :wait_state_changed
    rerun(claim, reason, run, cause)
  end

  defp rerun(claim, reason, run, cause) do
    case Custody.request_rerun(
           claim.episode.id,
           claim.episode.key,
           claim.turn.turn_ref,
           claim.turn.id,
           claim.lease_ref,
           run,
           cause,
           ErrorDetail.detail(rerun_reason(reason))
         ) do
      {:ok, _request} -> {:ok, {:deferred, {:work_rerun_pending, reason}}}
      {:error, :recheck_transfer_forbidden} -> stop_and_block(claim, reason)
      {:error, rerun_reason} -> custody_failed(reason, rerun_reason)
    end
  end

  defp rerun_reason({:work_completion_blocked, _receipt, reason}), do: reason
  defp rerun_reason(reason), do: reason

  # Waiting is not a failed attempt: the turn yields as a running one does, until the wait
  # after its failure is over. A failure with no time of its own runs again at once.
  defp rerun_after(claim, reason, failed_at, wait, run) do
    case remaining_seconds(failed_at, wait) do
      seconds when seconds > 0 -> yield_for(claim, reason, seconds)
      _over -> rerun(claim, reason, run)
    end
  end

  defp remaining_seconds(nil, _wait), do: 0

  defp remaining_seconds(failed_at, wait),
    do: DateTime.diff(DateTime.add(failed_at, wait, :second), DateTime.utc_now(), :second)

  defp retry_or_block(claim, reason, settings) do
    cond do
      claim.turn.status == :cancel_pending ->
        defer(claim, reason, settings)

      attempt_count(claim.turn) >= settings.max_attempts ->
        exhausted(claim, reason)

      true ->
        defer(claim, reason, settings)
    end
  end

  defp defer(claim, reason, settings) do
    retry_seconds =
      Backoff.delay(
        attempt_count(claim.turn),
        settings.retry_base_seconds,
        settings.retry_max_seconds
      )

    {error_code, error_detail} = describe_error(reason)

    case Custody.defer(
           claim.episode.id,
           claim.turn.turn_ref,
           claim.lease_ref,
           retry_seconds,
           error_code,
           error_detail
         ) do
      {:ok, _turn} -> {:ok, {:deferred, reason}}
      {:error, defer_reason} -> custody_failed(reason, defer_reason)
    end
  end

  defp yield_progress(claim, reason, settings),
    do: yield_for(claim, reason, settings.retry_base_seconds)

  defp wait_for_capacity(claim, reason, retry_seconds, error_code \\ nil) do
    {reason_code, detail} = describe_error(reason)

    case Custody.wait_for_capacity(
           claim.episode.id,
           claim.turn.turn_ref,
           claim.lease_ref,
           retry_seconds,
           error_code || reason_code,
           detail
         ) do
      {:ok, _turn} -> {:ok, {:deferred, reason}}
      {:error, wait_reason} -> custody_failed(reason, wait_reason)
    end
  end

  defp yield_for(claim, reason, retry_seconds) do
    case Custody.yield_progress(
           claim.episode.id,
           claim.turn.turn_ref,
           claim.lease_ref,
           retry_seconds
         ) do
      {:ok, _turn} -> {:ok, {:deferred, reason}}
      {:error, yield_reason} -> custody_failed(reason, yield_reason)
    end
  end

  defp stop_or_defer(%{turn: %{status: :cancel_pending}} = claim, reason, settings),
    do: defer(claim, reason, settings)

  defp stop_or_defer(claim, reason, _settings), do: stop_and_block(claim, reason)

  defp exhausted(claim, reason) do
    reason = {:work_retry_exhausted, reason}

    if Turns.completion_matches?(claim.turn, claim.turn.completion_receipt),
      do: block_completion(claim, claim.turn.completion_receipt, reason),
      else: stop_and_block(claim, reason)
  end

  defp stop_and_block(claim, reason) do
    {error_code, error_detail} = describe_error(reason)
    detail = ErrorDetail.bound("#{error_code}: #{error_detail}")

    case Custody.request_block(
           claim.episode.id,
           claim.episode.key,
           claim.turn.turn_ref,
           claim.lease_ref,
           detail
         ) do
      {:ok, _request} -> {:ok, {:deferred, {:work_stop_pending, reason}}}
      {:error, stop_reason} -> custody_failed(reason, stop_reason)
    end
  end

  # The reason's own code is what the recovery brief reads to explain a stopped
  # completion; the completion receipt already says which kind of block this is.
  defp block_completion(claim, receipt, reason) do
    {code, detail} = describe_error(reason)

    case Custody.block_completion(
           claim.episode.id,
           claim.turn.turn_ref,
           claim.lease_ref,
           receipt,
           code,
           detail
         ) do
      {:ok, _turn} -> {:ok, {:blocked, reason}}
      {:error, block_reason} -> custody_failed(reason, block_reason)
    end
  end

  defp custody_failed(reason, :work_lease_lost), do: {:ok, {:lease_lost, reason}}

  defp custody_failed(reason, custody_reason),
    do: {:error, {:work_dispatch_failed, reason, custody_reason}}

  defp attempt_count(%{status: :cancel_pending, cancel_attempt_count: count}), do: count
  # The October 24 recovery spent all eight claims before a person retried its
  # completed result. Lifetime attempts must survive, but cannot consume the new
  # bounded finalization budget. Only the exact completed proof may use it.
  defp attempt_count(turn) do
    if turn.checkpoint_retry_generation > 0 and
         Turns.completion_matches?(turn, turn.completion_receipt),
       do: turn.work_attempt_count - turn.completion_retry_base_count,
       else: turn.work_attempt_count
  end

  defp capacity_wait?({:coop_worker_capacity_unavailable, _session_id}), do: true
  defp capacity_wait?({:coop_worker_storage_refused, _session_id, _detail}), do: true
  defp capacity_wait?({:coop_error, _status, "storage_unavailable", _detail}), do: true

  defp capacity_wait?(
         {:work_generation_spent, :workspace_checkpoint,
          {:coop_error, _status, "storage_unavailable", _detail}}
       ),
       do: true

  defp capacity_wait?(
         {:work_generation_spent, :session_create,
          {:coop_operation_failed, "storage_unavailable", _detail}}
       ),
       do: true

  defp capacity_wait?({:work_completion_blocked, _receipt, reason}), do: capacity_wait?(reason)
  defp capacity_wait?(_reason), do: false

  defp rate_limit_wait?({:coop_error, 429, _code, _detail}), do: true
  defp rate_limit_wait?({:work_generation_spent, _phase, reason}), do: rate_limit_wait?(reason)

  defp rate_limit_wait?({:work_completion_blocked, _receipt, reason}),
    do: rate_limit_wait?(reason)

  defp rate_limit_wait?(_reason), do: false

  defp retry_class({:store_failed, _operation, error}),
    do: if(Repo.interrupted?(error), do: :transient, else: :blocked)

  defp retry_class({:work_generation_spent, _phase, _reason}), do: :transient
  defp retry_class({:work_cancellation_unresolved, _reason}), do: :transient
  defp retry_class({:coop_mutation_response_unresolved, _phase, _reason}), do: :transient
  defp retry_class({:coop_unavailable, _detail}), do: :transient
  defp retry_class({:coop_worker_command_timeout, _command_id}), do: :transient
  defp retry_class({:coop_upgrade_required, :repository_freshness_v2}), do: :transient
  defp retry_class({:coop_transport_error, _detail}), do: :transient
  defp retry_class({:coop_error, 429, _code, _detail}), do: :transient
  defp retry_class({:coop_error, status, _code, _detail}) when status >= 500, do: :transient
  # A fetch that stalled past its deadline, or a mirror another fetch holds;
  # one GitHub keeps refusing still blocks once the attempts run out.
  defp retry_class(:coop_worker_source_unavailable), do: :transient
  defp retry_class(:work_validation_context_changed), do: :transient
  defp retry_class(:work_remote_operation_in_flight), do: :transient
  # The worker missed its polls and the session's placement lapsed under a command the turn
  # was waiting on (2026-10-10). The worker's next poll renews it, and the next attempt waits
  # for that or moves a turn Coop does not run yet to a new session
  # (`Ryker.Work.Executor.Sessions`).
  defp retry_class({:coop_session_replacement_required, _session_id, _generation}),
    do: :transient

  defp retry_class(_reason), do: :blocked

  defp reported_reason({:work_generation_spent, _phase, reason}), do: reported_reason(reason)
  defp reported_reason({:work_completion_blocked, _receipt, reason}), do: reported_reason(reason)
  defp reported_reason(reason), do: reason

  defp describe_error({:work_cancellation_unresolved, reason} = failure) do
    {ErrorDetail.code(cancellation_cause(reason), :work_cancellation_unresolved),
     ErrorDetail.detail(failure)}
  end

  defp describe_error({:work_retry_exhausted, {:work_completion_blocked, _receipt, reason}}),
    do: describe_error({:work_retry_exhausted, reason})

  defp describe_error(reason), do: ErrorDetail.describe(reason, :work_execution_failed)

  defp cancellation_cause({phase, reason})
       when phase in [:session_create_fence, :turn_submit_fence, :fence_idempotency_conflict],
       do: cancellation_cause(reason)

  defp cancellation_cause({:error, reason}), do: cancellation_cause(reason)
  defp cancellation_cause(reason), do: reason

  defp settings(options) when is_list(options) do
    allowed = [
      :executor,
      :executor_options,
      :lease_seconds,
      :max_attempts,
      :retry_base_seconds,
      :retry_max_seconds,
      :worker_ref
    ]

    if Keyword.keyword?(options) and Enum.all?(Keyword.keys(options), &(&1 in allowed)) do
      validate_settings(%{
        executor: Keyword.get(options, :executor, Executor),
        executor_options: Keyword.get(options, :executor_options, []),
        lease_seconds: Keyword.get(options, :lease_seconds, 300),
        max_attempts: Keyword.get(options, :max_attempts, 8),
        retry_base_seconds: Keyword.get(options, :retry_base_seconds, 1),
        retry_max_seconds: Keyword.get(options, :retry_max_seconds, 60),
        worker_ref: Keyword.fetch!(options, :worker_ref)
      })
    else
      {:error, {:invalid_work_dispatcher, :options}}
    end
  rescue
    KeyError -> {:error, {:invalid_work_dispatcher, :options}}
  end

  defp settings(_options), do: {:error, {:invalid_work_dispatcher, :options}}

  defp validate_settings(settings) do
    with :ok <- setting(is_atom(settings.executor), :executor),
         :ok <- setting(keyword?(settings.executor_options), :executor_options),
         :ok <- setting(positive?(settings.lease_seconds), :lease_seconds),
         :ok <- setting(positive?(settings.max_attempts), :max_attempts),
         :ok <- setting(positive?(settings.retry_base_seconds), :retry_base_seconds),
         :ok <-
           setting(
             Backoff.valid?(settings.retry_base_seconds, settings.retry_max_seconds),
             :retry_max_seconds
           ),
         :ok <- setting(Reference.valid?(settings.worker_ref), :worker_ref) do
      {:ok, settings}
    end
  end

  defp keyword?(value), do: is_list(value) and Keyword.keyword?(value)
  defp positive?(value), do: is_integer(value) and value > 0

  defp setting(true, _field), do: :ok
  defp setting(false, field), do: {:error, {:invalid_work_dispatcher, field}}
end
