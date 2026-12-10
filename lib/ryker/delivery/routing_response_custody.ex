defmodule Ryker.Delivery.RoutingResponseCustody do
  @moduledoc """
  Durable single-owner custody for what routing sends by itself: reactions on
  the message, or a quick reply's messages beside it and its reactions on it.

  Admission freezes the exact emoji and words and the host-owned destination
  in the same transaction as the model decision: one response per message or
  emoji, the messages first in the order written, then the reactions. A
  response is sent only once every earlier one of its input is delivered, so
  a retry or a second worker never reorders them. Platform workers can retry
  delivery, but cannot change the target, what is sent or its order.

  Each response queued, claimed, retried, blocked or delivered is announced
  after the outermost commit (`subscribe_routing_responses/0`), on its message's
  topics too (`Ryker.Ingress.Inbox`).
  """
  alias Ryker.Admission
  alias Ryker.CanonicalJSON
  alias Ryker.Delivery.{Request, RoutingResponse}
  alias Ryker.Delivery.RoutingQuestionReceipt
  alias Ryker.Episodes
  alias Ryker.Ingress
  alias Ryker.Lease
  alias Ryker.Reference
  alias Ryker.Repo
  alias Ryker.Slack
  alias Ryker.UTCDateTime
  alias Ryker.Work

  @type claim :: %{lease_ref: String.t(), response: RoutingResponse.t()}

  @doc false
  @spec enqueue_in_transaction(Ingress.Inbox.Entry.t()) ::
          {:ok, [RoutingResponse.t()]} | {:error, term()}
  def enqueue_in_transaction(
        %Ingress.Inbox.Entry{status: :decided, decision_action: action} = entry
      )
      when action in [:react, :quick_reply, :ask] do
    with :ok <- transaction_open(),
         {:ok, responses} <- decided_responses(entry.decision_document) do
      responses
      |> Enum.map(&linked_entities(&1, entry))
      |> Enum.with_index(1)
      |> Enum.reduce_while({:ok, []}, &insert_response(entry, &1, &2))
      |> then(fn
        {:ok, inserted} -> {:ok, Enum.reverse(inserted)}
        {:error, reason} -> {:error, reason}
      end)
    end
  end

  def enqueue_in_transaction(%Ingress.Inbox.Entry{status: :decided}), do: {:ok, []}
  def enqueue_in_transaction(_entry), do: {:error, {:invalid_routing_response, :entry}}

  defp insert_response(entry, {{kind, document}, position}, {:ok, inserted}) do
    # The response moves independently of its source item. Reactions still name the original.
    target =
      if kind == :message,
        do: Slack.ReplyPlacement.thread(entry),
        else: entry.destination_thread_ref

    entry
    |> RoutingResponse.Changeset.insert(
      Repo.generate_id(),
      position,
      kind,
      document,
      CanonicalJSON.digest(document)
    )
    |> RoutingResponse.Changeset.reply_thread(target)
    |> RoutingResponse.Changeset.question_history(
      Admission.Clarifications.history_dependencies(entry)
    )
    |> Repo.insert()
    |> persistence_result(:routing_response)
    |> case do
      {:ok, response} -> {:cont, {:ok, [response | inserted]}}
      {:error, reason} -> {:halt, {:error, reason}}
    end
  end

  # The words first, as written, then the emoji on the person's message: a
  # reaction that cannot be added never holds back the answer.
  defp decided_responses(%{"action" => "react", "reactions" => [_first | _rest] = reactions}),
    do: {:ok, Enum.map(reactions, &reaction/1)}

  defp decided_responses(%{
         "action" => "quick_reply",
         "messages" => [_first | _rest] = messages,
         "reactions" => reactions
       }) do
    {:ok,
     Enum.map(messages, &{:message, %{"message" => &1}}) ++
       Enum.map(reactions || [], &reaction/1)}
  end

  defp decided_responses(%{"action" => "ask", "messages" => [question]}),
    do: {:ok, [{:message, %{"message" => question}}]}

  defp decided_responses(_decision), do: {:error, {:invalid_routing_response, :decision}}

  defp reaction(emoji_name), do: {:reaction, %{"emoji_name" => emoji_name}}

  # A Slack channel or person the message named is linked back when the quick
  # reply names it the way Slack wrote it; anything else stays text.
  defp linked_entities(
         {:message, %{"message" => message}},
         %Ingress.Inbox.Entry{destination_transport: "slack"} = entry
       ) do
    source = Jason.encode!(entry.content)

    {:message,
     %{
       "message" =>
         Slack.Mentions.adopt_native(message, source, entry.destination_conversation_ref)
     }}
  end

  defp linked_entities(response, _entry), do: response

  @doc """
  The earliest moment after `since` at which a pending response becomes
  claimable by the clock alone: its retry's backoff ends, or the lease of a
  claim nobody renewed runs out. Nil when no pending response waits on the
  clock; a response waiting its turn waits on a delivery, which is announced.
  """
  @spec next_due_at(DateTime.t()) :: DateTime.t() | nil
  def next_due_at(%DateTime{} = since) do
    since
    |> RoutingResponse.Query.select_next_due_after()
    |> Repo.one()
    |> UTCDateTime.earliest()
  end

  @spec claim_next(String.t(), pos_integer()) :: {:ok, claim() | nil} | {:error, term()}
  def claim_next(worker_ref, lease_seconds) do
    with :ok <- reference(worker_ref, :worker_ref),
         :ok <- positive_integer(lease_seconds, :lease_seconds) do
      Repo.transaction(fn -> claim_locked(worker_ref, lease_seconds) end)
    end
  end

  # A reaction lands on the message it answers; a quick reply is a message of
  # its own in the same place, so it names no source item.
  @spec request(RoutingResponse.t()) :: {:ok, Request.t()} | {:error, term()}
  def request(%RoutingResponse{kind: kind} = response) when kind in [:reaction, :message] do
    with :ok <- question_current(response) do
      frozen_request(response)
    end
  end

  def request(_response), do: {:error, {:invalid_routing_response, :request}}

  @doc "The exact earlier intent, for read-only reconciliation of a stale attempted question."
  def reconciliation_request(
        %RoutingResponse{kind: :message, attempt_count: count, retry_generation: generation} =
          response
      )
      when count > 0 or generation > 0, do: frozen_request(response)

  defp frozen_request(%RoutingResponse{kind: kind} = response) do
    Request.new(%{
      conversation_ref: response.conversation_ref,
      document: response.document,
      kind: kind,
      ref: response.delivery_ref,
      source_item_ref: if(kind == :reaction, do: response.source_item_ref),
      thread_ref: response.thread_ref,
      transport: response.transport,
      frozen_at: response.inserted_at
    })
  end

  @doc "Retires a fenced obsolete question without claiming it was delivered or offering Retry."
  def cancel_question(delivery_ref, lease_ref) do
    mutate_claim(delivery_ref, lease_ref, fn response, _now ->
      with {:ok, entry} <- Repo.fetch(Ingress.Inbox.Entry.Query.by_id(response.input_id)),
           true <- entry.decision_action == :ask,
           true <-
             is_nil(response.first_write_started_at) or
               response.transport == "control_plane",
           :ok <- Admission.Clarifications.retire_in_transaction(entry) do
        response
        |> RoutingResponse.Changeset.cancel()
        |> Repo.update()
        |> unwrap_or_rollback(:delivery_cancellation)
      else
        failure -> Repo.rollback({:delivery_cancellation_failed, failure})
      end
    end)
  end

  defp question_current(response) do
    case Repo.fetch(Ingress.Inbox.Entry.Query.by_id(response.input_id)) do
      {:ok, %Ingress.Inbox.Entry{decision_action: :ask} = entry} ->
        if Admission.Clarifications.delivery_current?(entry),
          do: :ok,
          else: {:error, :routing_question_stale}

      _not_a_question ->
        :ok
    end
  end

  @doc """
  Extends the current fenced routing response lease without spending another attempt.
  """
  @spec renew(String.t(), String.t(), pos_integer()) ::
          {:ok, RoutingResponse.t()} | {:error, term()}
  def renew(delivery_ref, lease_ref, lease_seconds) do
    with :ok <- reference(delivery_ref, :delivery_ref),
         :ok <- reference(lease_ref, :lease_ref),
         :ok <- positive_integer(lease_seconds, :lease_seconds) do
      mutate_claim(delivery_ref, lease_ref, fn response, now ->
        lease_expires_at = Lease.renewed(response.lease_expires_at, now, lease_seconds)

        response
        |> RoutingResponse.Changeset.renew(lease_expires_at)
        |> Repo.update()
        |> unwrap_or_rollback(:delivery_renewal)
      end)
    end
  end

  @doc "Reserve an unsent Slack response, or let an edit or deletion of its source supersede it."
  def before_slack_write(claim) do
    case check_source_revision(claim, :reserve) do
      :reserved -> {:reserved, fn -> release_refused_slack_write(claim) end}
      result -> result
    end
  end

  @doc "Settle the unsent response after the publisher releases its lease guardian."
  def supersede_unstarted(claim), do: check_source_revision(claim, :supersede)

  defp check_source_revision(%{response: claimed, lease_ref: lease}, action) do
    Repo.transaction(fn ->
      destination = %{transport: claimed.transport, conversation_ref: claimed.conversation_ref}

      with :ok <- Episodes.ConversationLock.lock(destination),
           {:ok, response} <- leased_response(claimed.delivery_ref, lease, Repo.now!()),
           {:ok, entry} <- Repo.fetch(Ingress.Inbox.Entry.Query.by_id(response.input_id)) do
        check_current_source(entry, response, action)
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
    |> case do
      {:ok, result} -> result
      {:error, reason} -> {:error, reason}
    end
  end

  defp check_current_source(%{decision_action: :ask} = entry, response, action) do
    if Admission.Clarifications.delivery_current?(entry),
      do: check_revision(response, nil, action),
      else: Repo.rollback(:routing_question_stale)
  end

  defp check_current_source(entry, response, action),
    do: check_revision(response, source_change(entry), action)

  defp source_change(entry) do
    case Repo.one(Ingress.Inbox.Entry.Query.newest_later_revision(entry)) do
      nil -> changed_batch_part(entry) || unseen_change(entry)
      revision -> {:revision, revision}
    end
  end

  defp changed_batch_part(
         %{decision_document: %{"same_request_inputs" => [_ | _] = refs}} = entry
       ) do
    refs
    |> Ingress.Inbox.Entry.Query.by_ids()
    |> Repo.all()
    |> Enum.find_value(fn part ->
      revision_exists? = Repo.exists?(Ingress.Inbox.Entry.Query.newest_later_revision(part))

      if revision_exists? or part.operational_pruned_at or part.status == :superseded,
        do: {:thread_update, entry, part.id}
    end)
  end

  defp changed_batch_part(_entry), do: nil

  defp unseen_change(
         %{
           source_kind: "slack",
           actor_kind: :user,
           execution_mode: :live,
           destination_thread_ref: ref
         } = entry
       )
       when is_binary(ref) do
    case Repo.one(Ingress.Inbox.Entry.Query.unseen_routing_update(entry)) do
      nil -> nil
      id -> {:thread_update, entry, id}
    end
  end

  defp unseen_change(_entry), do: nil

  defp check_revision(%{first_write_started_at: nil} = response, nil, :reserve) do
    response |> RoutingResponse.Changeset.reserve_first_write(Repo.now!()) |> Repo.update!()
    :reserved
  end

  # A later refusal cannot release the reservation of an earlier uncertain write.
  defp check_revision(_response, nil, :reserve), do: :ok

  defp check_revision(_response, nil, :supersede), do: Repo.rollback(:slack_write_recheck)

  defp check_revision(%{first_write_started_at: at}, _revision, _action) when not is_nil(at),
    do: Repo.rollback(:slack_write_awaiting_receipt)

  defp check_revision(_response, _revision, :reserve),
    do: Repo.rollback(:slack_thread_changed_before_write)

  defp check_revision(response, {:revision, revision}, :supersede) do
    response
    |> RoutingResponse.Changeset.supersede(revision)
    |> Repo.update!()
    |> broadcast_routing_response_updated()

    {:suppressed, "revision:#{revision}"}
  end

  defp check_revision(response, {:thread_update, entry, update_id}, :supersede) do
    case Admission.reconsider_quick_response_in_transaction(entry) do
      {:ok, turn_ref} ->
        response.input_id
        |> RoutingResponse.Query.unstarted_for()
        |> Repo.all()
        |> Enum.each(fn pending ->
          pending
          |> RoutingResponse.Changeset.reconsider(update_id, turn_ref)
          |> Repo.update!()
          |> broadcast_routing_response_updated()
        end)

        {:suppressed, turn_ref}

      {:error, reason} ->
        Repo.rollback(reason)
    end
  end

  defp release_refused_slack_write(%{response: claimed, lease_ref: lease}) do
    case mutate_claim(claimed.delivery_ref, lease, fn response, _now ->
           response |> RoutingResponse.Changeset.reserve_first_write(nil) |> Repo.update!()
         end) do
      {:ok, _response} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @spec block(String.t(), String.t(), String.t(), String.t()) ::
          {:ok, RoutingResponse.t()} | {:error, term()}
  def block(delivery_ref, lease_ref, error_code, error_detail) do
    with :ok <- reference(delivery_ref, :delivery_ref),
         :ok <- reference(lease_ref, :lease_ref),
         :ok <- bounded_text(error_code, 128, :error_code),
         :ok <- bounded_text(error_detail, 4_096, :error_detail) do
      mutate_claim(delivery_ref, lease_ref, fn response, _now ->
        response
        |> RoutingResponse.Changeset.block(%{
          last_error_code: error_code,
          last_error_detail: error_detail,
          lease_expires_at: nil,
          lease_owner: nil,
          lease_ref: nil,
          next_attempt_at: nil,
          status: :blocked
        })
        |> Repo.update()
        |> unwrap_or_rollback(:delivery_block)
      end)
    end
  end

  @doc """
  Rearms one operator-inspected blocked routing response without changing its intent.
  """
  @spec retry(String.t()) :: {:ok, RoutingResponse.t()} | {:error, term()}
  def retry(delivery_ref) do
    with :ok <- reference(delivery_ref, :delivery_ref) do
      Repo.transaction(fn -> retry_locked(delivery_ref) end)
    end
  end

  @spec defer(String.t(), String.t(), pos_integer(), String.t(), String.t()) ::
          {:ok, RoutingResponse.t()} | {:error, term()}
  def defer(delivery_ref, lease_ref, retry_seconds, error_code, error_detail) do
    with :ok <- reference(delivery_ref, :delivery_ref),
         :ok <- reference(lease_ref, :lease_ref),
         :ok <- positive_integer(retry_seconds, :retry_seconds),
         :ok <- bounded_text(error_code, 128, :error_code),
         :ok <- bounded_text(error_detail, 4_096, :error_detail) do
      mutate_claim(delivery_ref, lease_ref, fn response, now ->
        response
        |> RoutingResponse.Changeset.defer(%{
          last_error_code: error_code,
          last_error_detail: error_detail,
          lease_expires_at: nil,
          lease_owner: nil,
          lease_ref: nil,
          next_attempt_at: DateTime.add(now, retry_seconds, :second)
        })
        |> Repo.update()
        |> unwrap_or_rollback(:delivery_defer)
      end)
    end
  end

  @spec confirm_delivery(String.t(), String.t(), map()) ::
          {:ok, RoutingResponse.t()} | {:error, term()}
  def confirm_delivery(delivery_ref, lease_ref, receipt) do
    with :ok <- reference(delivery_ref, :delivery_ref),
         :ok <- reference(lease_ref, :lease_ref),
         {:ok, receipt} <- Work.DeliveryReceipt.prepare(receipt) do
      fingerprint = Work.DeliveryReceipt.fingerprint(receipt)

      Repo.transaction(fn ->
        confirm_locked(delivery_ref, lease_ref, receipt, fingerprint)
      end)
    end
  end

  defp claim_locked(worker_ref, lease_seconds) do
    now = Repo.now!()

    next =
      RoutingResponse.Query.in_order()
      |> RoutingResponse.Query.claimable_at(now)
      |> RoutingResponse.Query.ordered_by_oldest()
      |> RoutingResponse.Query.limit_to(1)
      |> RoutingResponse.Query.lock_next_free()
      |> Repo.fetch()

    case next do
      {:error, :not_found} ->
        nil

      {:ok, %RoutingResponse{} = response} ->
        lease_ref = "routing-response-lease:#{Ecto.UUID.generate()}"

        claimed =
          response
          |> RoutingResponse.Changeset.claim(%{
            attempt_count: response.attempt_count + 1,
            last_error_code: nil,
            last_error_detail: nil,
            lease_expires_at: DateTime.add(now, lease_seconds, :second),
            lease_owner: worker_ref,
            lease_ref: lease_ref,
            next_attempt_at: nil
          })
          |> Repo.update()
          |> unwrap_or_rollback(:delivery_claim)

        # Reserve the opaque metadata identity before any platform effect.
        # A post can land even when neither its caller nor reconciliation has
        # received the platform timestamp yet.
        remember_question_identity(
          claimed,
          Admission.Clarifications.delivery_identity(claimed.delivery_ref),
          now
        )

        %{lease_ref: lease_ref, response: claimed}
    end
  end

  # Every change to a claimed routing response happens under its row lock and only
  # while the caller still holds the lease it was given.
  defp mutate_claim(delivery_ref, lease_ref, callback) do
    Repo.transaction(fn ->
      now = Repo.now!()

      case leased_response(delivery_ref, lease_ref, now) do
        {:ok, response} -> callback.(response, now)
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp retry_locked(delivery_ref) do
    case fetch_and_lock_response(delivery_ref) do
      {:ok, %RoutingResponse{status: :blocked} = response} ->
        response
        |> RoutingResponse.Changeset.retry()
        |> Repo.update()
        |> unwrap_or_rollback(:delivery_retry)

      {:ok, %RoutingResponse{status: :pending} = response} ->
        response

      {:ok, %RoutingResponse{}} ->
        Repo.rollback(:routing_response_not_retryable)

      {:error, :not_found} ->
        Repo.rollback(:routing_response_not_found)
    end
  end

  defp confirm_locked(delivery_ref, lease_ref, receipt, fingerprint) do
    now = Repo.now!()

    case fetch_and_lock_response(delivery_ref) do
      {:ok,
       %RoutingResponse{status: :delivered, external_receipt_fingerprint: ^fingerprint} = response} ->
        response

      {:ok, %RoutingResponse{status: :delivered}} ->
        Repo.rollback(:routing_response_receipt_conflict)

      {:ok, %RoutingResponse{} = response} ->
        with :ok <- current_lease(response, lease_ref, now),
             :ok <- exact_receipt(response, receipt) do
          delivered =
            response
            |> RoutingResponse.Changeset.deliver(receipt, fingerprint, now)
            |> Repo.update()
            |> unwrap_or_rollback(:delivery_confirmation)

          remember_question_identity(delivered, delivered.external_receipt["message_ref"], now)
          settle_question(delivered, now)
          delivered
        else
          {:error, reason} -> Repo.rollback(reason)
        end

      {:error, :not_found} ->
        Repo.rollback(:routing_response_not_found)
    end
  end

  defp settle_question(response, now) do
    entry = Repo.fetch!(Ingress.Inbox.Entry.Query.by_id(response.input_id))

    if entry.decision_action == :ask do
      Ingress.Inbox.wake_question_answers(entry, now)
      retire_stale_question(entry)
    end
  end

  defp retire_stale_question(entry) do
    unless Admission.Clarifications.delivery_current?(entry) do
      case Admission.Clarifications.retire_in_transaction(entry) do
        :ok -> :ok
        error -> Repo.rollback({:delivery_cancellation_failed, error})
      end
    end
  end

  defp remember_question_identity(response, message_ref, now) do
    entry = Repo.fetch!(Ingress.Inbox.Entry.Query.by_id(response.input_id))

    if entry.decision_action == :ask do
      Repo.insert_all(
        RoutingQuestionReceipt,
        [
          %{
            id: Repo.generate_id(),
            inserted_at: now,
            transport: response.transport,
            conversation_ref: response.conversation_ref,
            message_ref: message_ref
          }
        ],
        on_conflict: :nothing,
        conflict_target: [:transport, :conversation_ref, :message_ref]
      )
    end

    :ok
  end

  defp leased_response(delivery_ref, lease_ref, now) do
    case fetch_and_lock_response(delivery_ref) do
      {:ok, %RoutingResponse{status: :pending} = response} ->
        case current_lease(response, lease_ref, now) do
          :ok -> {:ok, response}
          {:error, reason} -> {:error, reason}
        end

      {:ok, %RoutingResponse{}} ->
        {:error, :routing_response_not_pending}

      {:error, :not_found} ->
        {:error, :routing_response_not_found}
    end
  end

  defp fetch_and_lock_response(delivery_ref) do
    delivery_ref
    |> RoutingResponse.Query.by_delivery_ref()
    |> RoutingResponse.Query.lock_for_update()
    |> Repo.fetch()
  end

  defp current_lease(response, lease_ref, now) do
    if Lease.held?(response, lease_ref, now),
      do: :ok,
      else: {:error, :routing_response_lease_lost}
  end

  # A reaction's receipt names the message it landed on; a quick reply's
  # names the new message it became.
  defp exact_receipt(response, receipt) do
    if receipt["delivery_ref"] == response.delivery_ref and
         receipt["transport"] == response.transport and
         receipt["conversation_ref"] == response.conversation_ref and
         receipt["thread_ref"] == response.thread_ref and
         receipt_message?(response, receipt["message_ref"]),
       do: :ok,
       else: {:error, :routing_response_receipt_mismatch}
  end

  defp receipt_message?(%RoutingResponse{kind: :reaction} = response, message_ref),
    do: message_ref == response.source_item_ref

  defp receipt_message?(%RoutingResponse{kind: :message}, message_ref),
    do: is_binary(message_ref) and message_ref != ""

  defp persistence_result({:ok, value}, _operation) do
    broadcast_routing_response_updated(value)
    {:ok, value}
  end

  defp persistence_result({:error, changeset}, operation),
    do: {:error, {:persistence_failed, operation, changeset.errors}}

  # A renewal only moves the lease's expiry, which no page shows.
  defp unwrap_or_rollback({:ok, value}, :delivery_renewal), do: value

  defp unwrap_or_rollback({:ok, value}, _operation) do
    broadcast_routing_response_updated(value)
    value
  end

  defp unwrap_or_rollback({:error, changeset}, operation),
    do: Repo.rollback({:persistence_failed, operation, changeset.errors})

  defp transaction_open do
    if Repo.in_transaction?(),
      do: :ok,
      else: {:error, :delivery_transaction_required}
  end

  defp reference(value, field), do: bounded_text(value, 1_024, field)

  defp bounded_text(value, maximum, field),
    do: Reference.check(value, field, :invalid_routing_response, maximum)

  defp positive_integer(value, _field) when is_integer(value) and value > 0, do: :ok
  defp positive_integer(_value, field), do: {:error, {:invalid_routing_response, field}}

  # -- PubSub ------------------------------------------------------------------

  @doc """
  Subscribes the caller to routing response changes:
  `{:routing_response_updated, response_id}` once a reaction or quick reply
  routing chose is queued, claimed, retried, blocked or delivered, and that
  change has committed.
  """
  def subscribe_routing_responses, do: Ryker.PubSub.subscribe(routing_responses_topic())

  def unsubscribe_routing_responses, do: Ryker.PubSub.unsubscribe(routing_responses_topic())

  defp routing_responses_topic, do: "delivery:routing_responses"

  defp broadcast_routing_response_updated(%RoutingResponse{id: id} = response) do
    Ingress.Inbox.broadcast_input_updated(response.input_id)

    Repo.after_commit(fn ->
      Ryker.PubSub.broadcast(routing_responses_topic(), {:routing_response_updated, id})
    end)
  end
end
