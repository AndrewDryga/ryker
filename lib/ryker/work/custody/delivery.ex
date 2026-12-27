defmodule Ryker.Work.Custody.Delivery do
  @moduledoc """
  Delivery of an accepted result and the destination it answers.

  An accepted reply becomes one durable delivery intent that a worker confirms
  with the exact external receipt. A delivery that keeps failing is blocked and
  rearmed by an operator without changing its result or target, and an inactive
  destination pauses the episode until the same opaque pause reference resumes it.
  A destination deleted for good is the one thing that moves a reply: it goes,
  with its content and delivery reference, where the host says people still read.
  """
  import Ryker.Work.Custody.Locks
  alias Ryker.Delivery
  alias Ryker.Episodes
  alias Ryker.GitHub
  alias Ryker.Lease
  alias Ryker.Maps
  alias Ryker.Repo
  alias Ryker.Slack
  alias Ryker.UTCDateTime
  alias Ryker.Waits
  alias Ryker.Work.Cancellation, as: WorkCancellation
  alias Ryker.Work.Custody
  alias Ryker.Work.Custody.Cancellation
  alias Ryker.Work.{DeliveryReceipt, FailureCause, Turn}

  @doc "Reserve a first Slack write under the same lock as ingress."
  def begin_slack_write(claim, ref), do: with_slack_delivery(claim, ref, :reserve)

  @doc "Return a stale, unsent reply to Work once its publisher has released the lease guardian."
  def suppress_unstarted_slack_write(claim, ref), do: with_slack_delivery(claim, ref, :suppress)

  defp with_slack_delivery(%{episode: identity, turn: claimed, lease_ref: lease}, ref, action) do
    destination = %{transport: "slack", conversation_ref: identity.destination_conversation_ref}

    Repo.transaction(fn ->
      with :ok <- Episodes.ConversationLock.lock(destination),
           {:ok, episode} <- Episodes.fetch_and_lock_current_in_transaction(identity.key),
           {:ok, _session, turn} <-
             fetch_and_lock_turn_after_episode(episode.id, claimed.turn_ref),
           :ok <- current_turn_lease(turn, lease, Repo.now!()),
           :ok <- current_delivery_owner(episode, turn),
           :ok <- delivery_pending(turn),
           :ok <- delivery_receipt_unset(turn),
           true <- turn.delivery_ref == ref do
        check_thread(episode, turn, action)
      else
        false -> Repo.rollback(:work_delivery_not_pending)
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
    |> case do
      {:ok, outcome} -> outcome
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Clear only this first write reservation when Slack definitively refused the call."
  def release_refused_slack_write(%{episode: episode, turn: claimed, lease_ref: lease}, ref) do
    case Repo.transaction(fn -> release_reservation(episode.id, claimed.turn_ref, lease, ref) end) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp release_reservation(episode_id, turn_ref, lease, ref) do
    {_session, turn} = leased!(episode_id, turn_ref, lease)

    if turn.delivery_ref == ref and turn.slack_write_lease_ref == lease do
      turn |> Turn.Changeset.release_slack_write() |> Repo.update!()
    end
  end

  defp check_thread(episode, turn, action) do
    case Ryker.Work.ThreadUpdates.verify(episode, turn) do
      :ok when action == :suppress ->
        Repo.rollback(:slack_write_recheck)

      :ok ->
        if is_nil(turn.slack_write_started_at) do
          turn
          |> Turn.Changeset.begin_slack_write(Repo.now!())
          |> Repo.update()
          |> unwrap_or_rollback(:work_delivery)
        end

        :ok

      {:error, :work_validation_state_changed} when not is_nil(turn.slack_write_started_at) ->
        Repo.rollback(:slack_write_awaiting_receipt)

      {:error, :work_validation_state_changed} when action == :reserve ->
        Repo.rollback(:slack_thread_changed_before_write)

      {:error, :work_validation_state_changed} ->
        suppress_before_write(episode, turn)
    end
  end

  defp suppress_before_write(episode, turn) do
    command = %Episodes.Command.SuppressDelivery{
      episode_key: episode.key,
      expected_delivery_ref: turn.delivery_ref,
      input_refs: turn.selected_input_refs || [],
      next_turn_ref: "turn:thread-updated:#{turn.id}",
      occurred_at: Repo.now!()
    }

    with {:ok, [_transition]} <- Episodes.apply_batch_in_transaction([command]),
         {:ok, _settled} <- persist_update(Turn.Changeset.suppress_delivery(turn), :work_delivery) do
      {:suppressed, command.next_turn_ref}
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  @doc false
  @spec confirm_delivery(
          Ecto.UUID.t(),
          String.t(),
          String.t(),
          String.t(),
          map()
        ) :: {:ok, %{episode: Episodes.Episode.t(), turn: Turn.t()}} | {:error, term()}
  def confirm_delivery(episode_id, episode_key, turn_ref, lease_ref, external_receipt) do
    with {:ok, episode_id} <- uuid(episode_id, :episode_id),
         :ok <- reference(episode_key, :episode_key),
         :ok <- reference(turn_ref, :turn_ref),
         :ok <- reference(lease_ref, :lease_ref),
         {:ok, external_receipt} <- DeliveryReceipt.prepare(external_receipt) do
      receipt_fingerprint = DeliveryReceipt.fingerprint(external_receipt)

      Repo.transaction(fn ->
        confirm_delivery_locked(
          episode_id,
          episode_key,
          turn_ref,
          lease_ref,
          external_receipt,
          receipt_fingerprint
        )
      end)
    end
  end

  @doc false
  @spec pause_destination(Ecto.UUID.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, term()}
  def pause_destination(episode_id, episode_key, pause_ref) do
    with {:ok, episode_id} <- uuid(episode_id, :episode_id),
         :ok <- reference(episode_key, :episode_key),
         :ok <- reference(pause_ref, :pause_ref),
         {:ok, intent} <- WorkCancellation.new_block(destination_pause_reason(pause_ref)) do
      fingerprint = WorkCancellation.fingerprint(intent)

      Repo.transaction(fn ->
        pause_destination_locked(episode_id, episode_key, intent, fingerprint)
      end)
    end
  end

  @doc false
  @spec resume_destination(Ecto.UUID.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, term()}
  def resume_destination(episode_id, episode_key, pause_ref) do
    with {:ok, episode_id} <- uuid(episode_id, :episode_id),
         :ok <- reference(episode_key, :episode_key),
         :ok <- reference(pause_ref, :pause_ref) do
      reason = destination_pause_reason(pause_ref)

      Repo.transaction(fn -> resume_destination_locked(episode_id, episode_key, reason) end)
    end
  end

  @doc false
  @spec redirect_delivery(Ecto.UUID.t(), String.t(), String.t(), map()) ::
          {:ok, map()} | {:error, term()}
  def redirect_delivery(episode_id, episode_key, gone_conversation_ref, target) do
    with {:ok, episode_id} <- uuid(episode_id, :episode_id),
         :ok <- reference(episode_key, :episode_key),
         :ok <- reference(gone_conversation_ref, :conversation_ref),
         :ok <- redirect_target(target, gone_conversation_ref) do
      Repo.transaction(fn ->
        redirect_delivery_locked(episode_id, episode_key, gone_conversation_ref, target)
      end)
    end
  end

  defp redirect_delivery_locked(episode_id, episode_key, gone_conversation_ref, target) do
    with {:ok, episode} <- Episodes.fetch_and_lock_current_in_transaction(episode_key),
         :ok <- exact_episode(episode, episode_id) do
      redirect_delivery_owner(episode, gone_conversation_ref, target)
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp redirect_delivery_owner(
         %Episodes.Episode{state: :working, owner_kind: :delivery} = episode,
         gone_conversation_ref,
         target
       ) do
    case fetch_and_lock_delivery_turn(episode.id, episode.owner_ref) do
      {:ok, %Turn{status: status} = turn} when status in [:delivery_pending, :blocked] ->
        redirect_owed_reply(episode, turn, gone_conversation_ref, target, Repo.now!())

      {:ok, %Turn{}} ->
        Repo.rollback(:work_delivery_not_pending)

      {:error, reason} ->
        Repo.rollback(reason)
    end
  end

  defp redirect_delivery_owner(%Episodes.Episode{} = episode, _gone_conversation_ref, _target),
    do: %{episode: episode, status: :settled, turn: nil}

  # An attempt in flight finishes under its own lease, and the next call sees
  # what it came to. Only a reply owed to the gone place moves, so a moved one
  # never moves twice; a reply owed anywhere else is left where it is going,
  # and one blocked there is refused, for a person to see.
  defp redirect_owed_reply(episode, turn, gone_conversation_ref, target, now) do
    cond do
      Lease.held?(turn, turn.lease_ref, now) ->
        %{episode: episode, status: :pending, turn: turn}

      delivery_target(episode, turn)["conversation_ref"] == gone_conversation_ref ->
        move_reply(episode, turn, target)

      turn.status == :delivery_pending ->
        %{episode: episode, status: :pending, turn: turn}

      true ->
        %{episode: episode, status: :refused, turn: turn}
    end
  end

  defp move_reply(episode, turn, target) do
    result =
      turn
      |> Turn.Changeset.redirect_delivery(target)
      |> Repo.update()
      |> persistence_result(:work_delivery_redirect)

    case result do
      {:ok, turn} -> %{episode: episode, status: :pending, turn: turn}
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp redirect_target(%{} = target, gone_conversation_ref) do
    with true <- Maps.exact_keys?(target, ~w(conversation_ref thread_ref transport)),
         :ok <- reference(target["conversation_ref"], :target),
         :ok <- optional_reference(target["thread_ref"], :target),
         :ok <- reference(target["transport"], :target),
         false <- target["conversation_ref"] == gone_conversation_ref do
      :ok
    else
      {:error, reason} -> {:error, reason}
      _invalid -> {:error, {:invalid_work_custody, :target}}
    end
  end

  defp redirect_target(_target, _gone_conversation_ref),
    do: {:error, {:invalid_work_custody, :target}}

  defp pause_destination_locked(episode_id, episode_key, intent, fingerprint) do
    with {:ok, episode} <- Episodes.fetch_and_lock_current_in_transaction(episode_key),
         :ok <- exact_episode(episode, episode_id) do
      pause_destination_owner(episode, intent, fingerprint)
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp resume_destination_locked(episode_id, episode_key, reason) do
    with {:ok, episode} <- Episodes.fetch_and_lock_current_in_transaction(episode_key),
         :ok <- exact_episode(episode, episode_id) do
      resume_destination_owner(episode, reason)
    else
      {:error, error} -> Repo.rollback(error)
    end
  end

  @doc false
  @spec block_delivery(
          Ecto.UUID.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t()
        ) :: {:ok, Turn.t()} | {:error, term()}
  def block_delivery(episode_id, turn_ref, lease_ref, error_code, error_detail) do
    with {:ok, episode_id} <- uuid(episode_id, :episode_id),
         :ok <- reference(turn_ref, :turn_ref),
         :ok <- reference(lease_ref, :lease_ref),
         :ok <- bounded_text(error_code, 128, :error_code),
         :ok <- bounded_text(error_detail, 4_096, :error_detail) do
      Repo.transaction(fn ->
        block_delivery_locked(episode_id, turn_ref, lease_ref, error_code, error_detail)
      end)
    end
  end

  @doc false
  @spec retry_delivery(Ecto.UUID.t(), String.t(), String.t()) ::
          {:ok, Turn.t()} | {:error, term()}
  def retry_delivery(episode_id, turn_ref, delivery_ref) do
    with {:ok, episode_id} <- uuid(episode_id, :episode_id),
         :ok <- reference(turn_ref, :turn_ref),
         :ok <- reference(delivery_ref, :delivery_ref) do
      Repo.transaction(fn -> retry_delivery_locked(episode_id, turn_ref, delivery_ref) end)
    end
  end

  defp confirm_delivery_locked(
         episode_id,
         episode_key,
         turn_ref,
         lease_ref,
         external_receipt,
         receipt_fingerprint
       ) do
    with {:ok, episode} <- Episodes.fetch_and_lock_current_in_transaction(episode_key),
         :ok <- exact_episode(episode, episode_id),
         {:ok, _session, turn} <- fetch_and_lock_turn_after_episode(episode_id, turn_ref),
         {:continue, command, delivered_at} <-
           prepare_delivery_confirmation(
             episode,
             turn,
             lease_ref,
             external_receipt,
             receipt_fingerprint
           ),
         {:ok, [transition]} <- Episodes.apply_batch_in_transaction([command]),
         changeset =
           Turn.Changeset.confirm_delivery(
             turn,
             external_receipt,
             receipt_fingerprint,
             delivered_at
           ),
         {:ok, turn} <- persist_update(changeset, :work_delivery),
         {:ok, _subscription} <-
           Waits.EventSubscriptions.ensure_in_transaction(transition.episode) do
      %{episode: transition.episode, turn: turn}
    else
      {:delivered, turn} -> %{episode: episode_for_result!(episode_key), turn: turn}
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp pause_destination_owner(
         %Episodes.Episode{state: :working, owner_kind: :turn} = episode,
         intent,
         fingerprint
       ) do
    case fetch_turn_identity(episode.id, episode.owner_ref) do
      {:error, :work_turn_not_found} ->
        Cancellation.block_unsubmitted_turn(episode, intent, fingerprint, "destination_paused")

      {:ok, identity} ->
        Cancellation.request_cancellation_for_identity(
          episode,
          identity,
          episode.owner_ref,
          intent,
          fingerprint,
          nil
        )
    end
  end

  defp pause_destination_owner(
         %Episodes.Episode{state: :working, owner_kind: :delivery} = episode,
         intent,
         _fingerprint
       ) do
    pause_destination_delivery(episode, intent)
  end

  defp pause_destination_owner(%Episodes.Episode{} = episode, _intent, _fingerprint),
    do: %{episode: episode, status: :settled, turn: nil}

  defp pause_destination_delivery(episode, intent) do
    now = Repo.now!()

    case fetch_and_lock_delivery_turn(episode.id, episode.owner_ref) do
      {:ok, %Turn{status: :delivery_pending} = turn} ->
        pause_pending_delivery(episode, turn, intent, now)

      {:ok, %Turn{status: :blocked} = turn} ->
        pause_blocked_delivery(episode, turn, intent)

      {:ok, %Turn{}} ->
        Repo.rollback(:work_delivery_not_pending)

      {:error, reason} ->
        Repo.rollback(reason)
    end
  end

  defp pause_pending_delivery(episode, turn, intent, now) do
    if Lease.held?(turn, turn.lease_ref, now),
      do: %{episode: episode, status: :pending, turn: turn},
      else: block_destination_delivery(episode, turn, intent)
  end

  defp pause_blocked_delivery(episode, turn, intent) do
    cond do
      turn.last_error_code == "destination_paused" and
          turn.last_error_detail == intent["reason"] ->
        %{episode: episode, status: :settled, turn: turn}

      turn.last_error_code == "slack_incident_room_inactive" ->
        block_destination_delivery(episode, turn, intent)

      true ->
        %{episode: episode, status: :settled, turn: turn}
    end
  end

  defp block_destination_delivery(episode, turn, intent) do
    result =
      turn
      |> Turn.Changeset.block(%{
        last_error_code: "destination_paused",
        last_error_detail: intent["reason"],
        lease_expires_at: nil,
        lease_owner: nil,
        lease_ref: nil,
        next_attempt_at: nil,
        status: :blocked
      })
      |> Repo.update()
      |> persistence_result(:work_destination_pause)

    case result do
      {:ok, turn} -> %{episode: episode, status: :settled, turn: turn}
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp resume_destination_owner(
         %Episodes.Episode{state: :working, owner_kind: :turn} = episode,
         reason
       ) do
    case Repo.fetch(Turn.Query.current(episode)) do
      {:ok, %Turn{cancellation_intent: %{"action" => "block", "reason" => ^reason}} = turn} ->
        if Ryker.Work.Recheck.recheck?(turn.turn_ref),
          do: %{episode: episode, status: :settled, turn: turn},
          else: resume_destination_turn(episode, turn)

      _not_this_pause ->
        %{episode: episode, status: :settled, turn: nil}
    end
  end

  defp resume_destination_owner(
         %Episodes.Episode{state: :working, owner_kind: :delivery} = episode,
         reason
       ) do
    case fetch_and_lock_delivery_turn(episode.id, episode.owner_ref) do
      {:ok,
       %Turn{
         last_error_code: "destination_paused",
         last_error_detail: ^reason,
         status: :blocked
       } = turn} ->
        changeset = Turn.Changeset.retry_delivery(turn)

        case Repo.update(changeset) do
          {:ok, turn} ->
            Custody.broadcast_turn_updated(turn)
            %{episode: episode, status: :settled, turn: turn}

          {:error, changeset} ->
            Repo.rollback({:work_destination_resume_persistence_failed, changeset.errors})
        end

      {:ok, %Turn{} = turn} ->
        %{episode: episode, status: :settled, turn: turn}

      {:error, reason} ->
        Repo.rollback(reason)
    end
  end

  defp resume_destination_owner(%Episodes.Episode{} = episode, _reason),
    do: %{episode: episode, status: :settled, turn: nil}

  defp resume_destination_turn(
         episode,
         %Turn{
           cancellation_receipt: nil,
           coop_turn_id: nil,
           status: :blocked,
           submission: nil
         } = turn
       ) do
    transfer_local_destination_block(episode, turn)
  end

  defp resume_destination_turn(episode, %Turn{status: status} = turn)
       when status in [:cancel_pending, :blocked] do
    new_turn_ref = "turn:resume-destination:#{turn.id}:v#{episode.semantic_version}"
    transfer_ref = "transfer:resume-destination:#{turn.id}:v#{episode.semantic_version}"

    case WorkCancellation.new_transfer(new_turn_ref, transfer_ref) do
      {:ok, intent} ->
        Cancellation.request_cancellation_for_identity(
          episode,
          turn,
          episode.owner_ref,
          intent,
          WorkCancellation.fingerprint(intent),
          nil
        )

      {:error, reason} ->
        Repo.rollback(reason)
    end
  end

  defp resume_destination_turn(episode, turn),
    do: %{episode: episode, status: :settled, turn: turn}

  defp transfer_local_destination_block(episode, turn) do
    new_turn_ref = "turn:resume-destination:#{turn.id}:v#{episode.semantic_version}"
    transfer_ref = "transfer:resume-destination:#{turn.id}:v#{episode.semantic_version}"

    with {:ok, intent} <- WorkCancellation.new_transfer(new_turn_ref, transfer_ref),
         {:ok, [transition]} <-
           Episodes.apply_batch_in_transaction(
             [WorkCancellation.command(intent, episode, Repo.now!())],
             settled_work_turn_id: turn.id
           ),
         changeset =
           Turn.Changeset.replace_cancellation_disposition(
             turn,
             turn.cancellation_intent,
             turn.cancellation_intent_fingerprint,
             "destination_resumed",
             "The destination became active before remote work was submitted.",
             :superseded
           ),
         {:ok, turn} <- persist_update(changeset, :work_destination_resume) do
      %{episode: transition.episode, status: :settled, turn: turn}
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp fetch_and_lock_delivery_turn(episode_id, delivery_ref) do
    locked =
      episode_id
      |> Turn.Query.by_episode_id()
      |> Turn.Query.by_delivery_ref(delivery_ref)
      |> Turn.Query.lock_for_update()

    with {:error, :not_found} <- Repo.fetch(locked), do: {:error, :work_delivery_turn_not_found}
  end

  defp block_delivery_locked(episode_id, turn_ref, lease_ref, error_code, error_detail) do
    {_session, turn} = leased!(episode_id, turn_ref, lease_ref)

    if turn.status == :delivery_pending do
      turn
      |> Turn.Changeset.block(%{
        last_error_code: error_code,
        last_error_detail: error_detail,
        lease_expires_at: nil,
        lease_owner: nil,
        lease_ref: nil,
        next_attempt_at: nil,
        status: :blocked
      })
      |> Repo.update()
      |> unwrap_or_rollback(:work_delivery_block)
    else
      Repo.rollback(:work_delivery_not_pending)
    end
  end

  defp retry_delivery_locked(episode_id, turn_ref, delivery_ref) do
    case fetch_turn_identity(episode_id, turn_ref) do
      {:ok, %Turn{delivery_ref: ^delivery_ref}} ->
        retry_delivery_owner_locked(episode_id, turn_ref, delivery_ref)

      {:ok, %Turn{}} ->
        Repo.rollback(:work_delivery_ref_mismatch)

      {:error, reason} ->
        Repo.rollback(reason)
    end
  end

  defp retry_delivery_owner_locked(episode_id, turn_ref, delivery_ref) do
    with {:ok, _episode} <- fetch_and_lock_episode_owner(episode_id, :delivery, delivery_ref),
         {:ok, turn} <- fetch_and_lock_turn(episode_id, turn_ref) do
      retry_delivery_turn_locked(turn, delivery_ref)
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp retry_delivery_turn_locked(
         %Turn{status: :blocked, delivery_ref: delivery_ref} = turn,
         delivery_ref
       ) do
    turn
    |> Turn.Changeset.retry_delivery()
    |> Repo.update()
    |> unwrap_or_rollback(:work_delivery_retry)
  end

  defp retry_delivery_turn_locked(
         %Turn{status: :delivery_pending, delivery_ref: delivery_ref} = turn,
         delivery_ref
       ),
       do: turn

  defp retry_delivery_turn_locked(%Turn{}, _delivery_ref),
    do: Repo.rollback(:work_delivery_not_retryable)

  defp prepare_delivery_confirmation(
         episode,
         turn,
         lease_ref,
         external_receipt,
         receipt_fingerprint
       ) do
    now = Repo.now!()

    with :ok <- exact_delivery_ref(turn, external_receipt),
         :ok <- exact_delivery_destination(episode, turn, external_receipt) do
      prepare_identified_delivery(
        episode,
        turn,
        lease_ref,
        external_receipt,
        receipt_fingerprint,
        now
      )
    end
  end

  defp prepare_identified_delivery(episode, turn, lease_ref, receipt, fingerprint, now) do
    if delivery_already_settled?(turn, receipt, fingerprint) do
      {:delivered, turn}
    else
      validate_pending_delivery(episode, turn, lease_ref, now)
    end
  end

  defp validate_pending_delivery(episode, turn, lease_ref, now) do
    with :ok <- delivery_receipt_unset(turn),
         :ok <- current_delivery_owner(episode, turn),
         :ok <- delivery_pending(turn),
         :ok <- current_turn_lease(turn, lease_ref, now) do
      build_delivery_confirmation(episode, turn, now)
    end
  end

  defp exact_delivery_ref(turn, %{"delivery_ref" => delivery_ref})
       when delivery_ref == turn.delivery_ref,
       do: :ok

  defp exact_delivery_ref(_turn, _receipt), do: {:error, :work_delivery_receipt_mismatch}

  defp exact_delivery_destination(episode, turn, receipt) do
    target = delivery_target(episode, turn)

    if receipt["transport"] == target["transport"] and
         receipt["conversation_ref"] == target["conversation_ref"] and
         receipt["thread_ref"] == target["thread_ref"],
       do: :ok,
       else: {:error, :work_delivery_destination_mismatch}
  end

  @doc false
  @spec delivery_target(Episodes.Episode.t(), Turn.t()) :: map()
  def delivery_target(%Episodes.Episode{} = episode, %Turn{delivery_target: %{} = target}) do
    Map.merge(home_target(episode), target)
  end

  def delivery_target(%Episodes.Episode{} = episode, _turn), do: home_target(episode)

  defp home_target(%Episodes.Episode{} = episode) do
    %{
      "conversation_ref" => episode.destination_conversation_ref,
      "thread_ref" => episode.destination_thread_ref,
      "transport" => episode.destination_transport
    }
  end

  @doc """
  The other places this turn's answer answers, oldest first: where each input
  it selected was asked, in the answer's own transport, other than the place
  the answer is posted in. Someone who asked twice, ten seconds apart and so in
  two threads, was answered in the second and saw the first go unanswered
  (2026-10-13); the answer's publisher points each of these at it.
  """
  @spec also_answered(Episodes.Episode.t(), Turn.t()) :: [map()]
  def also_answered(
        %Episodes.Episode{} = episode,
        %Turn{selected_input_refs: [_, _ | _] = refs} = turn
      ) do
    target = Map.take(delivery_target(episode, turn), ~w(conversation_ref thread_ref transport))
    excluded = [target | queued_question_places(episode.id, episode.queued_input_refs -- refs)]

    episode.id
    |> Episodes.Origin.Query.by_episode_id()
    |> Episodes.Origin.Query.by_input_refs(refs)
    |> Episodes.Origin.Query.ordered_by_occurred_at()
    |> Episodes.Origin.Query.with_joined_routing_decision()
    |> Repo.all()
    |> Enum.filter(&point_to_answer?(&1, target))
    |> Enum.map(fn {origin, _entry} -> place(origin) end)
    |> Enum.uniq()
    |> Enum.filter(&(&1["transport"] == target["transport"] and &1 not in excluded))
    |> Enum.take(10)
  end

  def also_answered(_episode, _turn), do: []

  # A move covers the old location without a second notification. Otherwise
  # only a distinct request in a different place earns a link to the answer.
  defp point_to_answer?(
         {origin, %{decision_document: %{"separate_question" => true}} = entry},
         target
       ) do
    conversational_root? =
      origin.conversation_ref == target["conversation_ref"] and
        origin.origin_kind == :channel_root and
        (is_nil(target["thread_ref"]) or
           Slack.ReplyPlacement.direct_chat?(
             entry.destination_conversation_ref,
             entry.source_envelope
           ))

    not conversational_root? and not Slack.ReplyPlacement.explicit?(entry.decision_document)
  end

  defp point_to_answer?(_source, _target), do: false

  # A notice in that thread would tell a person their question was answered
  # when the current turn only covered something earlier in the same thread.
  defp queued_question_places(_episode_id, []), do: []

  defp queued_question_places(episode_id, refs) do
    episode_id
    |> Episodes.Origin.Query.by_episode_id()
    |> Episodes.Origin.Query.by_input_refs(refs)
    |> Episodes.Origin.Query.from_people()
    |> Repo.all()
    |> Enum.map(&place/1)
  end

  defp place(origin),
    do: %{
      "conversation_ref" => origin.conversation_ref,
      "thread_ref" => origin.thread_ref,
      "transport" => origin.transport
    }

  @doc """
  Where this turn's answer goes, as its delivery target will name it: the
  conversation and thread of the input it answers, over the episode's home.
  A Work update posted before the answer goes to the same place.
  """
  @spec answer_target(Episodes.Episode.t(), Turn.t()) :: map()
  def answer_target(%Episodes.Episode{} = episode, %Turn{} = turn),
    do: Map.merge(home_target(episode), reply_target(episode, turn) || %{})

  @doc """
  Whom this turn's answer may name in Slack: the thread's authority when the
  answer goes to Slack, none when it goes elsewhere, such as a comment on a
  Slack task's pull request answered on GitHub, where a Slack mention names
  nobody.
  """
  @spec answer_mentions(Episodes.Episode.t(), Turn.t()) :: map() | nil
  def answer_mentions(%Episodes.Episode{} = episode, %Turn{} = turn) do
    if answer_target(episode, turn)["transport"] == "slack",
      do: Slack.Mentions.authority(episode)
  end

  @doc """
  The origin a reply from this turn answers, or nil when there is nothing to answer.

  This is computed once, when the result is accepted, and then frozen on the
  turn. Later inputs cannot move an answer that has already been accepted.
  """
  @spec reply_target(Episodes.Episode.t(), Turn.t()) :: map() | nil
  def reply_target(%Episodes.Episode{} = episode, %Turn{} = turn),
    do: elem(reply_resolution(episode, turn), 0)

  @doc false
  def acceptance_route(episode, turn, %{delivery: :reply}), do: reply_resolution(episode, turn)

  def acceptance_route(episode, turn, %{decision_reason: "publication_pending"}),
    do: {reply_target(episode, turn), []}

  def acceptance_route(_episode, _turn, _result), do: {nil, []}

  defp reply_resolution(_episode, %Turn{delivery_target: %{} = target}), do: {target, []}

  defp reply_resolution(episode, turn) do
    case answering_origin(episode, turn) do
      %Episodes.Origin{transport: "slack"} = origin -> slack_reply_target(episode, turn, origin)
      nil -> {root_task_target(nil, episode), []}
      origin -> {place(origin), []}
    end
  end

  defp slack_reply_target(episode, turn, origin) do
    refs =
      Enum.uniq(
        (turn.selected_input_refs || episode.active_input_refs) ++ episode.queued_input_refs
      )

    routed =
      episode.id
      |> Episodes.Origin.Query.by_episode_id()
      |> Episodes.Origin.Query.by_input_refs(refs)
      |> Episodes.Origin.Query.by_conversation("slack", origin.conversation_ref)
      |> Episodes.Origin.Query.ordered_by_occurred_at_desc()
      |> Episodes.Origin.Query.with_joined_routing_decision()
      |> Repo.all()

    selected =
      Enum.find_value(routed, fn
        {%{input_ref: ref}, entry} when ref == origin.input_ref -> entry
        _other -> nil
      end)

    moves =
      Enum.filter(routed, fn
        {source, %{decision_document: %{} = decision}} ->
          DateTime.compare(source.occurred_at, origin.occurred_at) != :lt and
            Slack.ReplyPlacement.explicit?(decision)

        _other ->
          false
      end)

    case moves do
      [{_, entry} | _] ->
        moved = Map.put(place(origin), "thread_ref", Slack.ReplyPlacement.thread(entry))

        # The accepted answer performs the move. A placement-only request
        # stays in the episode's history without starting a second reply.
        consumed =
          for {source, %{decision_document: %{"placement_only" => true}}} <- moves,
              source.input_ref in episode.queued_input_refs,
              do: source.input_ref

        {moved, consumed}

      [] ->
        entry = batch_opening(routed, selected) || selected
        {default_slack_target(episode, origin, entry), []}
    end
  end

  defp default_slack_target(episode, origin, entry) do
    thread =
      cond do
        entry ->
          Slack.ReplyPlacement.thread(entry)

        origin.source_kind not in ["slack", nil] ->
          Turn.Query.last_answer_thread(episode.id, origin.conversation_ref, origin.occurred_at)
          |> Repo.peek()
          |> case do
            %{external_receipt: receipt} -> receipt["thread_ref"]
            nil -> origin.thread_ref
          end

        true ->
          origin.thread_ref
      end

    origin |> place() |> Map.put("thread_ref", thread) |> root_task_target(episode)
  end

  defp batch_opening(routed, %{routing_batch_ref: head, id: id})
       when head != id and is_binary(head) do
    Enum.find_value(routed, fn
      {_origin, %{id: ^head, decision_document: %{"same_request_inputs" => refs}} = entry} ->
        if id in refs, do: entry

      _other ->
        nil
    end)
  end

  defp batch_opening(_routed, _entry), do: nil

  defp root_task_target(nil, episode), do: posted_root_target(episode, nil)

  defp root_task_target(
         %{"transport" => "slack", "conversation_ref" => conversation, "thread_ref" => nil} =
           target,
         %Episodes.Episode{destination_conversation_ref: conversation} = episode
       ),
       do: posted_root_target(episode, target)

  defp root_task_target(target, _episode), do: target

  defp posted_root_target(episode, fallback) do
    case Slack.TaskCards.root_reply_target(episode) do
      :pending -> nil
      nil -> fallback
      target -> target
    end
  end

  @doc false
  def bind_task_destination(
        episode,
        %Turn{
          status: :delivery_pending,
          delivery_target: nil,
          delivery_attempt_count: 0,
          external_receipt: nil
        } = turn
      ) do
    case Slack.TaskCards.root_reply_target(episode) do
      :pending -> :pending
      nil -> {:ok, turn}
      target -> turn |> Turn.Changeset.bind_delivery_target(target) |> Repo.update()
    end
  end

  def bind_task_destination(_episode, %Turn{} = turn), do: {:ok, turn}

  @doc "Queues a host notice when a native Slack Stop or GitHub worker failure settles."
  def notify_blocked_request(
        %Episodes.Episode{execution_mode: :live, destination_transport: "slack"} = episode,
        %Turn{
          status: :blocked,
          last_error_code: "operator_stop",
          cancellation_intent: %{"cancel_ref" => ref, "stop" => %{"source" => "slack_session"}}
        } = turn
      ) do
    with {:ok, request} <-
           Delivery.HostNote.request(%Delivery.HostNote{
             transport: "slack",
             conversation_ref: episode.destination_conversation_ref,
             thread_ref: episode.destination_thread_ref,
             execution_mode: :live,
             ref: ref,
             message: "Stopped this run."
           }) do
      Delivery.PlatformActionCustody.enqueue_slack_stop_notice_in_transaction(turn, request)
    end
  end

  def notify_blocked_request(
        %Episodes.Episode{
          execution_mode: :live,
          owner_ref: owner,
          owner_kind: :turn,
          state: :working
        } = episode,
        %Turn{turn_ref: owner, status: :blocked, result_ref: nil, last_error_code: code} = turn
      )
      when code not in ["operator_stop", "destination_paused"] do
    with %Episodes.Origin{
           transport: "github",
           source_kind: "github",
           actor_ref: "github:user:" <> _,
           source_ref: binding
         } = origin <- answering_origin(episode, turn),
         true <- github_comment?(origin.source_item_ref),
         {:ok, request} <-
           Delivery.HostNote.request(%Delivery.HostNote{
             transport: "github",
             conversation_ref: origin.conversation_ref,
             thread_ref: origin.thread_ref,
             execution_mode: :live,
             ref: "github-blocked-notice:" <> origin.id,
             message: blocked_message(turn)
           }),
         {:ok, %{binding: ^binding, thread: %{kind: kind}}} when kind in ["pull", "review_thread"] <-
           GitHub.Target.parse(request),
         true <- Repo.exists?(GitHub.CommentActivity.Query.current_origin(origin.id)) do
      Delivery.PlatformActionCustody.enqueue_blocked_notice_in_transaction(turn, request)
    else
      _ -> :ok
    end
  end

  def notify_blocked_request(_episode, _turn), do: :ok

  defp github_comment?("github:issue_comment:" <> _), do: true
  defp github_comment?("github:pull_request_review:" <> _), do: true
  defp github_comment?("github:pull_request_review_comment:" <> _), do: true
  defp github_comment?(_other), do: false

  # A PR can have a different audience from the task. Keep worker logs and private paths out.
  defp blocked_message(turn) do
    reason =
      case turn do
        %{last_error_detail: "work_turn_terminal: {:work_turn_terminal, " <> terminal} ->
          if String.starts_with?(terminal, ~s("failed", "acp_quiet",)),
            do: "My worker timed out before returning an answer.",
            else: "My worker ended before returning an answer."

        %{last_error_code: "invalid_coop_worker_job"} ->
          "My worker couldn't start the saved job."

        %{completion_receipt: receipt} when is_map(receipt) ->
          "I couldn't verify the result."

        _ ->
          if FailureCause.worker_internal_error?(turn.last_error_detail),
            do: "My worker kept returning server errors while I was finishing the request.",
            else: "I couldn't finish the requested work."
      end

    "I stopped working on this request. " <>
      reason <>
      " A Ryker operator can review the failure and retry the request from the Failures page."
  end

  defp answering_origin(%Episodes.Episode{} = episode, %Turn{selected_input_refs: refs})
       when is_list(refs) and refs != [] do
    newest_origin(episode, refs)
  end

  defp answering_origin(%Episodes.Episode{} = episode, %Turn{selected_input_refs: nil}),
    do: active_origin(episode)

  defp answering_origin(%Episodes.Episode{} = episode, %Turn{selected_input_refs: []}),
    do: active_origin(episode)

  defp answering_origin(_episode, _turn), do: nil

  defp active_origin(%Episodes.Episode{active_input_refs: [_ | _] = refs} = episode),
    do: newest_origin(episode, refs)

  defp active_origin(_episode), do: nil

  # An episode may hold evidence from several conversations, so the input a
  # reply answers is the newest by occurrence, not by this episode's own
  # event sequence.
  defp newest_origin(%Episodes.Episode{} = episode, refs) do
    episode.id
    |> Episodes.Origin.Query.by_episode_id()
    |> Episodes.Origin.Query.by_input_refs(refs)
    |> Episodes.Origin.Query.ordered_by_occurred_at_desc()
    |> Episodes.Origin.Query.limit_to(1)
    |> Repo.peek()
  end

  defp delivery_already_settled?(turn, receipt, fingerprint) do
    turn.status == :settled and turn.external_receipt == receipt and
      turn.external_receipt_fingerprint == fingerprint
  end

  defp delivery_receipt_unset(%Turn{external_receipt: nil}), do: :ok
  defp delivery_receipt_unset(_turn), do: {:error, :work_delivery_receipt_conflict}

  defp current_delivery_owner(episode, turn) do
    if episode.state == :working and episode.owner_kind == :delivery and
         episode.owner_ref == turn.delivery_ref,
       do: :ok,
       else: {:error, :work_delivery_owner_lost}
  end

  defp delivery_pending(%Turn{status: :delivery_pending}), do: :ok
  defp delivery_pending(_turn), do: {:error, :work_delivery_not_pending}

  defp build_delivery_confirmation(episode, turn, now) do
    {next_turn_ref, next_wait} = delivery_continuation(episode, turn, now)

    command = %Episodes.Command.ConfirmDelivery{
      episode_key: episode.key,
      expected_delivery_ref: turn.delivery_ref,
      next_turn_ref: next_turn_ref,
      next_wait: next_wait,
      occurred_at: now
    }

    {:continue, command, now}
  end

  @doc false
  def delivery_continuation(%Episodes.Episode{queued_input_refs: [_first | _rest]}, turn, _now),
    do: {"turn:after:#{turn.id}", nil}

  def delivery_continuation(_episode, %{continuation: %{"kind" => "complete"}}, _now),
    do: {nil, nil}

  def delivery_continuation(
        _episode,
        %{
          continuation: %{
            "deadline_at" => nil,
            "kind" => "wait",
            "wait_kind" => "event",
            "wait_ref" => ref
          }
        },
        _now
      ),
      do: {nil, %{deadline_at: nil, kind: :event, ref: ref}}

  def delivery_continuation(
        _episode,
        %{
          continuation: %{
            "deadline_at" => nil,
            "kind" => "wait",
            "wait_kind" => "input",
            "wait_ref" => wait_ref
          }
        },
        _now
      ),
      do: {nil, %{deadline_at: nil, kind: :input, ref: wait_ref}}

  def delivery_continuation(
        _episode,
        %{
          continuation: %{
            "deadline_at" => deadline_at,
            "kind" => "wait",
            "wait_kind" => "event",
            "wait_ref" => wait_ref
          }
        } = turn,
        now
      ) do
    case UTCDateTime.parse(deadline_at) do
      {:ok, deadline} ->
        if DateTime.compare(deadline, now) == :gt,
          do: {nil, %{deadline_at: deadline, kind: :event, ref: wait_ref}},
          else: {"turn:after:#{turn.id}", nil}

      _elapsed_or_invalid ->
        {"turn:after:#{turn.id}", nil}
    end
  end

  defp destination_pause_reason(pause_ref), do: "destination_paused:#{pause_ref}"
end
