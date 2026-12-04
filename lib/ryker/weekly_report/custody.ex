defmodule Ryker.WeeklyReport.Custody do
  @moduledoc """
  Durable single-owner custody for the weekly report's post.

  The scheduler freezes a week's words and channel once, when the week's
  report falls due (`enqueue/1`); the delivery pool (`Ryker.Delivery.Dispatcher`,
  kind `:report`) claims it under a lease, posts it through the same Slack
  publisher every reply goes through, and settles it with the receipt. Slack
  or network trouble is retried with the delivery lanes' backoff; a refusal a
  retry cannot change blocks it for a person, and the Failures page lists it
  beside every other post (`Ryker.Operator.Delivery`) with the same Post it
  again. A retry posts the same words to the same channel, and the publisher
  looks for a copy already there first, so a report never appears twice.

  Each report queued, claimed, retried, blocked or delivered is announced
  after the outermost commit (`subscribe_reports/0`).
  """
  alias Ryker.ConversationRef
  alias Ryker.Delivery
  alias Ryker.Lease
  alias Ryker.Reference
  alias Ryker.Repo
  alias Ryker.Settings
  alias Ryker.Slack
  alias Ryker.UTCDateTime
  alias Ryker.WeeklyReport.{Report, ReviewCustody}
  alias Ryker.Work

  @type claim :: %{report: Report.t(), lease_ref: Ecto.UUID.t()}

  @doc """
  Freezes one week's report: `week` (that week's Monday), `due_at`,
  `period_start`, `timezone`, `conversation_ref` and `message`, posted to
  Slack. A week already on record keeps what it has: the call returns
  `{:ok, :already_queued}` and writes nothing. With `preview: true` it is a
  preview a person sent, its own post every time and never the week's.
  """
  @spec enqueue(map()) :: {:ok, Report.t() | :already_queued} | {:error, term()}
  def enqueue(%{environment_ref: environment_ref, week: %Date{} = week} = attributes)
      when is_binary(environment_ref) do
    ReviewCustody.with_evidence(fn -> enqueue_frozen(week, attributes) end)
  end

  def enqueue(%{week: %Date{}}), do: {:error, {:invalid_weekly_report, :environment_ref}}
  def enqueue(_attributes), do: {:error, {:invalid_weekly_report, :week}}

  defp enqueue_frozen(week, attributes) do
    id = Repo.generate_id()
    preview = Map.get(attributes, :preview, false) == true

    values = %{
      conversation_ref: attributes.conversation_ref,
      delivery_ref:
        if(preview,
          do: "weekly-report-preview:" <> id,
          else: delivery_ref(attributes.environment_ref, week)
        ),
      environment_ref: attributes.environment_ref,
      named_source_conversation_refs: Map.get(attributes, :named_source_conversation_refs, []),
      document: %{"message" => attributes.message},
      due_at: attributes.due_at,
      id: id,
      period_start: attributes.period_start,
      preview: preview,
      review_id: Map.get(attributes, :review_id),
      timezone: attributes.timezone,
      transport: "slack",
      week: week
    }

    with true <- ReviewCustody.delivery_allowed?(values.review_id),
         {:ok, _request} <- request_for(values) do
      values
      |> Report.Changeset.insert()
      |> Repo.insert(mode: :savepoint)
      |> queued()
    else
      false -> {:error, :weekly_review_source_revoked}
      error -> error
    end
  end

  defp queued({:ok, report}) do
    broadcast_report_updated(report)
    {:ok, report}
  end

  # A unique conflict on the week, or on the delivery reference made from it,
  # is that week's report saved before. Any refusal naming the week read as
  # one, the check on a report's own dates included, and the week's own
  # conflict was reported on its delivery reference and read as an error
  # (2026-10-04 review).
  defp queued({:error, %Ecto.Changeset{errors: errors}}) do
    if Enum.any?(errors, &week_taken?/1),
      do: {:ok, :already_queued},
      else: {:error, {:weekly_report_persistence_failed, :enqueue, errors}}
  end

  defp week_taken?({field, {_message, details}}) when field in [:week, :delivery_ref],
    do: details[:constraint] == :unique

  defp week_taken?(_error), do: false

  @doc "The unique delivery reference for an environment's report week."
  def delivery_ref(environment_ref, %Date{} = week),
    do: "weekly-report:" <> environment_ref <> ":" <> Date.to_iso8601(week)

  @doc "Whether this environment already has a scheduled report for this week."
  def recorded?(environment_ref, %Date{} = week),
    do: Repo.exists?(Report.Query.by_week(environment_ref, week))

  @doc """
  The earliest moment after `since` at which a pending report becomes
  claimable by the clock alone: its retry's backoff ends, or the lease of a
  claim nobody renewed runs out. Nil when none waits on the clock.
  """
  @spec next_due_at(DateTime.t()) :: DateTime.t() | nil
  def next_due_at(%DateTime{} = since) do
    since
    |> Report.Query.select_next_due_after()
    |> Repo.one()
    |> UTCDateTime.earliest()
  end

  @spec claim_next(String.t(), pos_integer()) :: {:ok, claim() | nil} | {:error, term()}
  def claim_next(worker_ref, lease_seconds) do
    with :ok <- reference(worker_ref, :worker_ref),
         :ok <- positive(lease_seconds, :lease_seconds) do
      Repo.transaction(fn -> claim_locked(worker_ref, lease_seconds) end)
    end
  end

  @doc "The report's post as the one immutable message the publishers take."
  @spec request(Report.t()) :: {:ok, Delivery.Request.t()} | {:error, term()}
  def request(%Report{} = report) do
    cond do
      is_nil(report.environment_ref) ->
        {:error, :weekly_report_unscoped}

      not is_nil(report.review_redacted_at) or
          not ReviewCustody.delivery_allowed?(report.review_id) ->
        {:error, :weekly_review_source_revoked}

      not named_sources_public?(report) ->
        {:error, :weekly_review_source_revoked}

      not destination_joined?(report.conversation_ref) ->
        {:error, :weekly_report_destination_unavailable}

      true ->
        request_for(report)
    end
  end

  def request(_report), do: {:error, {:invalid_weekly_report, :request}}

  defp named_sources_public?(%Report{named_source_conversation_refs: []}), do: true

  defp named_sources_public?(report) do
    case ConversationRef.parse_slack(report.conversation_ref) do
      {:ok, workspace, _channel} ->
        allowed =
          Repo.all(Slack.ChannelMembership.Query.public_conversation_refs("slack:" <> workspace))

        Enum.all?(report.named_source_conversation_refs, &(&1 in allowed))

      _unavailable ->
        false
    end
  end

  defp destination_joined?(conversation) do
    with {:ok, workspace, channel} <- ConversationRef.parse_slack(conversation),
         {:ok, %Settings.Slack{enabled: true, workspace_ref: ^workspace}} <-
           Repo.fetch(Settings.Slack.Query.all()) do
      workspace
      |> Slack.ChannelMembership.Query.by_channel(channel)
      |> Slack.ChannelMembership.Query.joined_internal()
      |> Repo.exists?()
    else
      _unavailable -> false
    end
  end

  # The report was frozen when its row was written: no copy of it can be in
  # the channel from before then, so the publisher's search for one starts
  # there rather than at the channel's first message.
  defp request_for(report) do
    Delivery.Request.new(%{
      conversation_ref: report.conversation_ref,
      document: report.document,
      frozen_at: Map.get(report, :inserted_at),
      kind: :message,
      ref: report.delivery_ref,
      source_item_ref: nil,
      thread_ref: nil,
      transport: report.transport
    })
  end

  @spec renew(String.t(), Ecto.UUID.t(), pos_integer()) :: {:ok, Report.t()} | {:error, term()}
  def renew(delivery_ref, lease_ref, lease_seconds) do
    with :ok <- reference(delivery_ref, :delivery_ref),
         {:ok, lease_ref} <- uuid(lease_ref),
         :ok <- positive(lease_seconds, :lease_seconds) do
      mutate_claim(delivery_ref, lease_ref, fn report, now ->
        expiry = Lease.renewed(report.lease_expires_at, now, lease_seconds)
        report |> Report.Changeset.renew(expiry) |> write!(:renew)
      end)
    end
  end

  @spec defer(String.t(), Ecto.UUID.t(), pos_integer(), String.t(), String.t()) ::
          {:ok, Report.t()} | {:error, term()}
  def defer(delivery_ref, lease_ref, retry_seconds, error_code, error_detail) do
    with :ok <- reference(delivery_ref, :delivery_ref),
         {:ok, lease_ref} <- uuid(lease_ref),
         :ok <- positive(retry_seconds, :retry_seconds),
         :ok <- bounded(error_code, 128, :error_code),
         :ok <- bounded(error_detail, 4_096, :error_detail) do
      mutate_claim(delivery_ref, lease_ref, fn report, now ->
        report
        |> Report.Changeset.defer(
          DateTime.add(now, retry_seconds, :second),
          error_code,
          error_detail
        )
        |> write!(:defer)
      end)
    end
  end

  @spec block(String.t(), Ecto.UUID.t(), String.t(), String.t()) ::
          {:ok, Report.t()} | {:error, term()}
  def block(delivery_ref, lease_ref, error_code, error_detail) do
    with :ok <- reference(delivery_ref, :delivery_ref),
         {:ok, lease_ref} <- uuid(lease_ref),
         :ok <- bounded(error_code, 128, :error_code),
         :ok <- bounded(error_detail, 4_096, :error_detail) do
      mutate_claim(delivery_ref, lease_ref, fn report, _now ->
        report |> Report.Changeset.block(error_code, error_detail) |> write!(:block)
      end)
    end
  end

  @doc "Rearms one blocked report a person asked to post again, without changing its words."
  @spec retry(String.t()) :: {:ok, Report.t()} | {:error, term()}
  def retry(delivery_ref) do
    with :ok <- reference(delivery_ref, :delivery_ref) do
      Repo.transaction(fn -> retry_locked(delivery_ref) end)
    end
  end

  @spec confirm_delivery(String.t(), Ecto.UUID.t(), map()) :: {:ok, Report.t()} | {:error, term()}
  def confirm_delivery(delivery_ref, lease_ref, receipt) do
    with :ok <- reference(delivery_ref, :delivery_ref),
         {:ok, lease_ref} <- uuid(lease_ref),
         {:ok, receipt} <- Work.DeliveryReceipt.prepare(receipt) do
      fingerprint = Work.DeliveryReceipt.fingerprint(receipt)
      Repo.transaction(fn -> confirm_locked(delivery_ref, lease_ref, receipt, fingerprint) end)
    end
  end

  @doc "Blocked reports, newest first, at most `limit`, for Failures."
  @spec blocked(pos_integer()) :: [Report.t()]
  def blocked(limit) do
    Report.Query.by_status(:blocked)
    |> Report.Query.ordered_by_recently_updated()
    |> Report.Query.limit_to(limit)
    |> Repo.all()
  end

  defp claim_locked(worker_ref, lease_seconds) do
    now = Repo.now!()

    next =
      now
      |> Report.Query.claimable_at()
      |> Report.Query.ordered_by_due_at()
      |> Report.Query.limit_to(1)
      |> Report.Query.lock_next_free()
      |> Repo.fetch()

    case next do
      {:error, :not_found} ->
        nil

      {:ok, %Report{} = report} ->
        lease_ref = Ecto.UUID.generate()

        report =
          report
          |> Report.Changeset.claim(now, lease_seconds, worker_ref, lease_ref)
          |> write!(:claim)

        %{report: report, lease_ref: lease_ref}
    end
  end

  defp retry_locked(delivery_ref) do
    case fetch_and_lock_report(delivery_ref) do
      {:ok, %Report{environment_ref: nil}} ->
        Repo.rollback(:weekly_report_unscoped)

      {:ok, %Report{review_redacted_at: %DateTime{}}} ->
        Repo.rollback(:weekly_review_source_revoked)

      {:ok, %Report{status: :blocked} = report} ->
        report |> Report.Changeset.retry() |> write!(:retry)

      {:ok, %Report{status: :pending} = report} ->
        report

      {:ok, %Report{}} ->
        Repo.rollback(:weekly_report_not_retryable)

      {:error, :not_found} ->
        Repo.rollback(:weekly_report_not_found)
    end
  end

  defp confirm_locked(delivery_ref, lease_ref, receipt, fingerprint) do
    now = Repo.now!()

    case fetch_and_lock_report(delivery_ref) do
      {:ok, %Report{status: :delivered, external_receipt_fingerprint: ^fingerprint} = report} ->
        report

      {:ok, %Report{status: :delivered}} ->
        Repo.rollback(:weekly_report_receipt_conflict)

      {:ok, %Report{} = report} ->
        with :ok <- current_lease(report, lease_ref, now),
             :ok <- exact_receipt(report, receipt) do
          report
          |> Report.Changeset.confirm(now, receipt, fingerprint)
          |> write!(:confirm)
        else
          {:error, reason} -> Repo.rollback(reason)
        end

      {:error, :not_found} ->
        Repo.rollback(:weekly_report_not_found)
    end
  end

  # Every change to a claimed report happens under its row lock, and only
  # while the caller still holds the lease it was given.
  defp mutate_claim(delivery_ref, lease_ref, callback) do
    Repo.transaction(fn ->
      now = Repo.now!()

      case leased(delivery_ref, lease_ref, now) do
        {:ok, report} -> callback.(report, now)
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp leased(delivery_ref, lease_ref, now) do
    case fetch_and_lock_report(delivery_ref) do
      {:ok, %Report{status: :pending} = report} ->
        with :ok <- current_lease(report, lease_ref, now), do: {:ok, report}

      {:ok, %Report{}} ->
        {:error, :weekly_report_not_pending}

      {:error, :not_found} ->
        {:error, :weekly_report_not_found}
    end
  end

  defp fetch_and_lock_report(delivery_ref) do
    delivery_ref
    |> Report.Query.by_delivery_ref()
    |> Report.Query.lock_for_update()
    |> Repo.fetch()
  end

  defp current_lease(report, lease_ref, now) do
    if Lease.held?(report, lease_ref, now), do: :ok, else: {:error, :weekly_report_lease_lost}
  end

  # The receipt names the new message the report became, in the channel it
  # was frozen for, outside any thread.
  defp exact_receipt(report, receipt) do
    if receipt["delivery_ref"] == report.delivery_ref and
         receipt["transport"] == report.transport and
         receipt["conversation_ref"] == report.conversation_ref and
         is_nil(receipt["thread_ref"]) and is_binary(receipt["message_ref"]),
       do: :ok,
       else: {:error, :weekly_report_receipt_mismatch}
  end

  defp write!(changeset, operation) do
    case Repo.update(changeset) do
      # A renewal only moves the lease's expiry, which no page shows.
      {:ok, updated} when operation == :renew ->
        updated

      {:ok, updated} ->
        broadcast_report_updated(updated)
        updated

      {:error, changeset} ->
        Repo.rollback({:weekly_report_persistence_failed, operation, changeset.errors})
    end
  end

  defp uuid(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, {:invalid_weekly_report, :lease_ref}}
    end
  end

  defp reference(value, field), do: bounded(value, 1_024, field)

  defp bounded(value, maximum, field),
    do: Reference.check(value, field, :invalid_weekly_report, maximum)

  defp positive(value, _field) when is_integer(value) and value > 0, do: :ok
  defp positive(_value, field), do: {:error, {:invalid_weekly_report, field}}

  # -- PubSub ------------------------------------------------------------------

  @doc """
  Subscribes the caller to weekly reports: `{:weekly_report_updated, id}`
  once a report is queued, claimed, retried, blocked or delivered, and that
  change has committed. The delivery pool wakes on it; Failures redraws.
  """
  def subscribe_reports, do: Ryker.PubSub.subscribe(topic())

  def unsubscribe_reports, do: Ryker.PubSub.unsubscribe(topic())

  defp topic, do: "weekly_reports"

  defp broadcast_report_updated(%Report{id: id}) do
    Repo.after_commit(fn -> Ryker.PubSub.broadcast(topic(), {:weekly_report_updated, id}) end)
  end
end
