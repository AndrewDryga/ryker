defmodule Ryker.Delivery.Dispatcher do
  @moduledoc """
  Delivers one host-routed message, routing response, model-requested action,
  or weekly report under durable custody.

  Platform publishers receive immutable requests without credentials or
  routing authority. Any ambiguous provider result releases the exact intent
  for a bounded retry; a typed receipt is the only way to settle custody.
  """
  alias Ryker.Artifacts
  alias Ryker.Backoff
  alias Ryker.Defaults
  alias Ryker.Delivery.{Adapters, PlatformActionCustody, Request, Retry, RoutingResponseCustody}
  alias Ryker.Episodes
  alias Ryker.ErrorDetail
  alias Ryker.GitHub
  alias Ryker.LeasedCall
  alias Ryker.Reference
  alias Ryker.Slack
  alias Ryker.WeeklyReport
  alias Ryker.Work

  @options ~w(adapters kind lease_seconds max_attempts retry_base_seconds retry_max_seconds worker_ref)a

  @type kind :: :message | :routing | :action | :report
  @type result ::
          {:ok,
           :idle
           | {:delivered | :held | :cancelled, kind(), String.t()}
           | {:suppressed, kind(), String.t(), String.t()}
           | {:deferred, kind(), String.t(), term()}
           | {:blocked, kind(), String.t(), term()}}
          | {:error, term()}

  @spec run_once(keyword()) :: result()
  def run_once(options) do
    with {:ok, settings} <- settings(options),
         {:ok, claim} <- claim_next(settings) do
      execute(claim, settings)
    end
  end

  @doc """
  The announcements that can make delivery of `kind` claimable: a Work reply
  is a turn, announced on its request's topics; a routing response, a
  model-requested action and a weekly report each have a topic of their own.
  """
  @spec subscriptions(atom()) :: [(-> :ok | {:error, term()})]
  def subscriptions(:message), do: [&Episodes.subscribe_episodes/0]
  def subscriptions(:routing), do: [&RoutingResponseCustody.subscribe_routing_responses/0]
  def subscriptions(:action), do: [&PlatformActionCustody.subscribe_platform_actions/0]
  def subscriptions(:report), do: [&WeeklyReport.Custody.subscribe_reports/0]
  def subscriptions(_kind), do: []

  @doc """
  The earliest moment after `since` at which delivery of `kind` becomes
  claimable by the clock alone, or nil.
  """
  @spec next_due_at(atom(), DateTime.t()) :: DateTime.t() | nil
  def next_due_at(:message, since), do: Work.Custody.next_due_at(since, :delivery)
  def next_due_at(:routing, since), do: RoutingResponseCustody.next_due_at(since)
  def next_due_at(:action, since), do: PlatformActionCustody.next_due_at(since)
  def next_due_at(:report, since), do: WeeklyReport.Custody.next_due_at(since)
  def next_due_at(_kind, _since), do: nil

  defp claim_next(%{kind: :message} = settings) do
    Work.Custody.claim_next(settings.worker_ref, settings.lease_seconds, :delivery)
  end

  defp claim_next(%{kind: :routing} = settings) do
    RoutingResponseCustody.claim_next(settings.worker_ref, settings.lease_seconds)
  end

  defp claim_next(%{kind: :action} = settings) do
    PlatformActionCustody.claim_next(settings.worker_ref, settings.lease_seconds)
  end

  defp claim_next(%{kind: :report} = settings) do
    WeeklyReport.Custody.claim_next(settings.worker_ref, settings.lease_seconds)
  end

  defp execute(nil, _settings), do: {:ok, :idle}

  defp execute(claim, settings) do
    custody = custody(claim, settings)

    with {:ok, {request, receipt}} <- publish(claim, custody, settings),
         {:ok, _settled} <-
           ErrorDetail.at(
             confirm(claim, request, receipt, settings.kind),
             __MODULE__,
             :confirm_receipt
           ) do
      {:ok, {:delivered, custody.kind, request.ref}}
    else
      {:error, {:failure_at, __MODULE__, _operation, :routing_question_stale}} ->
        retire_question(claim, custody, settings)

      {:error, reason} ->
        handle_error(custody, reason, settings)
    end
  end

  defp publish(claim, custody, %{kind: :report} = settings) do
    WeeklyReport.with_evidence(fn -> publish_request(claim, custody, settings) end)
  end

  defp publish(claim, custody, settings), do: publish_request(claim, custody, settings)

  defp publish_request(claim, custody, settings) do
    with {:ok, request} <-
           ErrorDetail.at(request(claim, settings.kind), __MODULE__, :build_request),
         {:ok, receipt} <-
           ErrorDetail.at(
             publish_or_reconcile(claim, request, custody, settings),
             __MODULE__,
             :publish_or_reconcile
           ),
         do: {:ok, {request, receipt}}
  end

  defp publish_or_reconcile(claim, request, custody, settings) do
    case GitHub.ReviewDelivery.receipt(claim, request) do
      :not_found -> publish_with_lease(request, custody, settings)
      receipt -> receipt
    end
  end

  defp retire_question(
         %{response: %{first_write_started_at: nil}} = claim,
         _custody,
         settings
       ),
       do: cancel_question(claim, settings.kind)

  defp retire_question(claim, custody, settings) do
    with {:ok, request} <- RoutingResponseCustody.reconciliation_request(claim.response) do
      result =
        LeasedCall.run(
          fn -> Adapters.reconcile_message(request, settings.adapters) end,
          custody.renew,
          settings.lease_seconds,
          :delivery_publisher_exit
        )

      settle_reconciled_question(result, claim, request, custody, settings)
    end
  end

  defp settle_reconciled_question({:ok, receipt}, claim, request, _custody, _settings) do
    with {:ok, _settled} <- confirm(claim, request, receipt, :routing),
         do: {:ok, {:delivered, :routing, request.ref}}
  end

  defp settle_reconciled_question(
         :not_found,
         claim,
         %{transport: "control_plane"},
         _custody,
         _settings
       ),
       do: cancel_question(claim, :routing)

  defp settle_reconciled_question(:not_found, _claim, _request, custody, settings) do
    # A provider read cannot prove a timed-out post never landed. Keep
    # the uncertainty, and never turn this lookup into a new post.
    handle_error(custody, {:delivery_uncertain, :routing_question_not_found}, settings)
  end

  defp settle_reconciled_question({:error, reason}, _claim, _request, custody, settings),
    do: handle_error(custody, reason, settings)

  defp cancel_question(%{response: response, lease_ref: lease_ref}, :routing) do
    with {:ok, _cancelled} <-
           RoutingResponseCustody.cancel_question(response.delivery_ref, lease_ref),
         do: {:ok, {:cancelled, :routing, response.delivery_ref}}
  end

  # The four custodies hold the same lease shape under different names; the
  # dispatcher talks to them through this one, so the retry policy, the lease
  # renewal cadence and the give-up rule exist once rather than four times.
  # Only a Work reply carries images, so only its custody keeps the files an
  # attempt uploaded; the others never upload one.
  defp custody(claim, %{kind: :message} = settings) do
    %{episode: episode, turn: turn, lease_ref: lease_ref} = claim

    %{
      attempt_count: turn.delivery_attempt_count,
      before_write:
        if(
          is_map(turn.thread_receipt),
          do: &slack_write_reservation(claim, &1)
        ),
      suppress_unstarted: fn ->
        Work.Custody.suppress_unstarted_slack_write(claim, turn.delivery_ref)
      end,
      kind: :message,
      ref: turn.delivery_ref,
      renew: fn ->
        Work.Custody.renew(episode.id, turn.turn_ref, lease_ref, settings.lease_seconds)
      end,
      defer: fn retry_seconds, code, detail, upload_refs ->
        Work.Custody.defer(
          episode.id,
          turn.turn_ref,
          lease_ref,
          retry_seconds,
          code,
          detail,
          upload_refs
        )
      end,
      block: &Work.Custody.block_delivery(episode.id, turn.turn_ref, lease_ref, &1, &2)
    }
  end

  defp custody(%{response: response, lease_ref: lease_ref} = claim, %{kind: :routing} = settings) do
    %{
      attempt_count: response.attempt_count,
      before_write:
        if(response.transport == "slack",
          do: fn _ref -> RoutingResponseCustody.before_slack_write(claim) end
        ),
      suppress_unstarted: fn -> RoutingResponseCustody.supersede_unstarted(claim) end,
      kind: :routing,
      ref: response.delivery_ref,
      renew: fn ->
        RoutingResponseCustody.renew(response.delivery_ref, lease_ref, settings.lease_seconds)
      end,
      defer: fn retry_seconds, code, detail, [] ->
        RoutingResponseCustody.defer(
          response.delivery_ref,
          lease_ref,
          retry_seconds,
          code,
          detail
        )
      end,
      block: &RoutingResponseCustody.block(response.delivery_ref, lease_ref, &1, &2)
    }
  end

  defp custody(%{action: action, lease_ref: lease_ref} = claim, %{kind: :action} = settings) do
    %{
      attempt_count: action.attempt_count,
      before_write:
        if(is_map(action.thread_receipt),
          do: fn _ -> PlatformActionCustody.before_slack_write(claim) end
        ),
      hold_unstarted: fn -> PlatformActionCustody.hold_unstarted(claim) end,
      kind: :action,
      ref: action.action_ref,
      renew: fn ->
        PlatformActionCustody.renew(action.action_ref, lease_ref, settings.lease_seconds)
      end,
      defer: fn retry_seconds, code, detail, [] ->
        PlatformActionCustody.defer(action.action_ref, lease_ref, retry_seconds, code, detail)
      end,
      block: &PlatformActionCustody.block(action.action_ref, lease_ref, &1, &2)
    }
  end

  defp custody(%{report: report, lease_ref: lease_ref}, %{kind: :report} = settings) do
    %{
      attempt_count: report.attempt_count,
      kind: :report,
      ref: report.delivery_ref,
      renew: fn ->
        WeeklyReport.Custody.renew(report.delivery_ref, lease_ref, settings.lease_seconds)
      end,
      defer: fn retry_seconds, code, detail, [] ->
        WeeklyReport.Custody.defer(report.delivery_ref, lease_ref, retry_seconds, code, detail)
      end,
      block: &WeeklyReport.Custody.block(report.delivery_ref, lease_ref, &1, &2)
    }
  end

  defp request(claim, :message), do: message_request(claim)
  defp request(claim, :routing), do: RoutingResponseCustody.request(claim.response)
  defp request(claim, :action), do: PlatformActionCustody.request(claim.action)
  defp request(claim, :report), do: WeeklyReport.Custody.request(claim.report)

  defp confirm(claim, _request, receipt, :message) do
    Work.Custody.confirm_delivery(
      claim.episode.id,
      claim.episode.key,
      claim.turn.turn_ref,
      claim.lease_ref,
      receipt
    )
  end

  defp confirm(claim, request, receipt, :routing),
    do: RoutingResponseCustody.confirm_delivery(request.ref, claim.lease_ref, receipt)

  defp confirm(claim, request, receipt, :action),
    do: PlatformActionCustody.confirm_delivery(request.ref, claim.lease_ref, receipt)

  defp confirm(claim, request, receipt, :report),
    do: WeeklyReport.Custody.confirm_delivery(request.ref, claim.lease_ref, receipt)

  defp message_request(claim) do
    with {:ok, message, record_refs, artifact_refs} <-
           delivery_message(claim.turn.delivery_document),
         {:ok, records} <- delivery_records(claim.episode.id, record_refs, claim.turn.id),
         projection =
           Map.get(Artifacts.Shares.projections([claim.turn.id]), claim.turn.id, %{
             turn_id: claim.turn.id,
             refs: artifact_refs,
             suffix: ""
           }),
         {:ok, artifacts} <- Artifacts.Outputs.fetch_many(projection.turn_id, projection.refs) do
      message = Artifacts.Shares.append(message, projection.suffix)

      document =
        if records == [],
          do: %{"message" => message},
          else: %{
            "message" => message,
            "records" =>
              Slack.ReplyRecords.documents(
                claim.episode.destination_transport,
                claim.episode.id,
                records
              )
          }

      target = Work.Custody.delivery_target(claim.episode, claim.turn)

      Request.new(%{
        also_answered: Work.Custody.also_answered(claim.episode, claim.turn),
        artifacts: Enum.map(artifacts, &artifact_document/1),
        conversation_ref: target["conversation_ref"],
        document: document,
        kind: :message,
        ref: claim.turn.delivery_ref,
        source_item_ref: nil,
        thread_ref: target["thread_ref"],
        transport: target["transport"],
        upload_refs: claim.turn.delivery_upload_refs
      })
    end
  end

  defp delivery_message(%{"message" => message} = document)
       when map_size(document) == 1 and is_binary(message),
       do: {:ok, message, [], []}

  defp delivery_message(
         %{
           "decision_reason" => nil,
           "delivery" => "reply",
           "message" => message,
           "outcome" =>
             %{
               "artifact_refs" => artifact_refs,
               "record_refs" => record_refs,
               "state" => state
             } = outcome
         } = document
       )
       when map_size(document) == 4 and map_size(outcome) == 3 and is_binary(message) and
              is_list(artifact_refs) and is_list(record_refs) and is_binary(state),
       do: {:ok, message, record_refs, artifact_refs}

  defp delivery_message(_document), do: {:error, {:invalid_delivery_message, :document}}

  defp delivery_records(_episode_id, [], _turn_id), do: {:ok, []}

  defp delivery_records(episode_id, refs, turn_id) do
    case Slack.ReplyRecords.fetch(episode_id, refs, turn_id) do
      {:ok, records} -> {:ok, records}
      {:error, _reason} -> {:error, {:invalid_delivery_message, :record_refs}}
    end
  end

  defp artifact_document(artifact) do
    %{
      "bytes" => artifact.byte_size,
      "data" => artifact.data,
      "media_type" => artifact.media_type,
      "name" => artifact.name,
      "ref" => artifact.ref,
      "sha256" => artifact.sha256
    }
  end

  defp publish_with_lease(request, custody, settings) do
    LeasedCall.run(
      fn -> publish_delivery(request, settings.adapters, Map.get(custody, :before_write)) end,
      custody.renew,
      settings.lease_seconds,
      :delivery_publisher_exit
    )
  end

  defp slack_write_reservation(claim, ref) do
    with :ok <- Work.Custody.begin_slack_write(claim, ref),
         do: {:reserved, fn -> Work.Custody.release_refused_slack_write(claim, ref) end}
  end

  defp publish_delivery(request, adapters, before_write) do
    Adapters.publish(request, adapters, before_write)
  catch
    kind, reason -> {:error, {:delivery_publisher_crashed, kind, reason}}
  end

  defp handle_error(custody, {:failure_at, __MODULE__, _step, reason} = failure, settings),
    do: handle_error(custody, reason, settings, failure)

  defp handle_error(custody, reason, settings),
    do: handle_error(custody, reason, settings, reason)

  defp handle_error(
         %{kind: :action} = custody,
         :slack_action_needs_reconsideration,
         _settings,
         _failure
       ) do
    with {:ok, _} <- custody.hold_unstarted.(), do: {:ok, {:held, :action, custody.ref}}
  end

  defp handle_error(
         %{before_write: check} = custody,
         :slack_thread_changed_before_write,
         settings,
         _failure
       )
       when is_function(check, 1) do
    case custody.suppress_unstarted.() do
      {:suppressed, next_ref} -> {:ok, {:suppressed, custody.kind, custody.ref, next_ref}}
      {:error, reason} -> handle_error(custody, reason, settings)
    end
  end

  defp handle_error(custody, reason, settings, failure) do
    case Retry.rate_limited(reason) do
      {:ok, seconds} ->
        # A missing Retry-After must not cause an endless one-second loop.
        delay = max(seconds || 30, backoff(custody, settings))
        defer(custody, reason, delay, {"delivery_rate_limited", ErrorDetail.detail(failure)})

      :error ->
        cond do
          lease_error?(reason) ->
            {:error, reason}

          Retry.retryable?(reason) and custody.attempt_count < settings.max_attempts ->
            defer(custody, reason, backoff(custody, settings), describe_error(failure))

          true ->
            block(custody, reason, failure)
        end
    end
  end

  defp defer(custody, reason, retry_seconds, {error_code, error_detail}) do
    case custody.defer.(retry_seconds, error_code, error_detail, Retry.uploaded(reason)) do
      {:ok, _deferred} -> {:ok, {:deferred, custody.kind, custody.ref, reason}}
      {:error, defer_reason} -> delivery_error(reason, defer_reason)
    end
  end

  defp block(custody, reason, failure) do
    {error_code, error_detail} = describe_error(failure)

    case custody.block.(error_code, error_detail) do
      {:ok, _blocked} -> {:ok, {:blocked, custody.kind, custody.ref, reason}}
      {:error, block_reason} -> delivery_error(reason, block_reason)
    end
  end

  defp delivery_error(reason, custody_reason),
    do: {:error, {:delivery_dispatch_failed, reason, custody_reason}}

  defp lease_error?(:work_lease_lost), do: true
  defp lease_error?(:routing_response_lease_lost), do: true
  defp lease_error?(:platform_action_lease_lost), do: true
  defp lease_error?(:weekly_report_lease_lost), do: true
  defp lease_error?(_reason), do: false

  defp backoff(custody, settings) do
    Backoff.delay(custody.attempt_count, settings.retry_base_seconds, settings.retry_max_seconds)
  end

  defp describe_error(reason), do: ErrorDetail.describe(reason, :delivery_failed)

  # What the options leave out is the shipped default.
  defp settings(options) do
    with true <- Keyword.keyword?(options) and known_unique_keys?(options),
         true <- Enum.all?([:adapters, :kind, :worker_ref], &Keyword.has_key?(options, &1)) do
      :delivery
      |> Defaults.fetch!()
      |> Map.take([:lease_seconds, :max_attempts, :retry_base_seconds, :retry_max_seconds])
      |> Map.merge(Map.new(options))
      |> validate_settings()
    else
      _invalid -> {:error, {:invalid_delivery_dispatcher, :options}}
    end
  end

  defp known_unique_keys?(options) do
    keys = Keyword.keys(options)
    keys == Enum.uniq(keys) and keys -- @options == []
  end

  defp validate_settings(settings) do
    with :ok <- setting(is_map(settings.adapters) and map_size(settings.adapters) > 0, :adapters),
         :ok <- setting(settings.kind in [:message, :routing, :action, :report], :kind),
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

  defp positive?(value), do: is_integer(value) and value > 0

  defp setting(true, _field), do: :ok
  defp setting(false, field), do: {:error, {:invalid_delivery_dispatcher, field}}
end
