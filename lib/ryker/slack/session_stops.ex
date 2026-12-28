defmodule Ryker.Slack.SessionStops do
  @moduledoc """
  Stops exactly the pending input or Work run whose status Slack had shown
  when a configured operator pressed the native Stop button.
  """
  alias Ryker.ConversationRef
  alias Ryker.Episodes
  alias Ryker.Ingress
  alias Ryker.Repo
  alias Ryker.Slack.{Names, Operators, SessionStopEvent}
  alias Ryker.Slack.{SessionStopNotices, ThreadStatus, ThreadStatusReceipt, ThreadStatusReceipts}
  alias Ryker.Work

  @doc "Resolves the displayed work at click time and checks its live ownership at execution."
  @spec stop(SessionStopEvent.t(), Operators.t() | nil) :: {:ok, atom()} | {:error, term()}
  def stop(%SessionStopEvent{} = event, operators) do
    if Operators.operator?(operators, event.actor_ref) do
      with {:ok, receipt} <- displayed_at_click(event), do: stop_displayed(receipt, event)
    else
      {:ok, :denied}
    end
  end

  defp displayed_at_click(event) do
    receipts =
      ThreadStatusReceipt.Query.by_thread(
        event.workspace_ref,
        event.channel_ref,
        event.thread_ref
      )

    write =
      event.workspace_ref
      |> ThreadStatus.Query.by_thread(event.channel_ref, event.thread_ref)
      |> ThreadStatus.Query.active_write_at(event.occurred_at)
      |> Repo.peek()

    if unacknowledged?(write, receipts) do
      {:error, :slack_stop_status_in_flight}
    else
      previous =
        receipts
        |> ThreadStatusReceipt.Query.latest_acknowledged_at_or_before(event.occurred_at)
        |> Repo.peek()

      overlapping =
        receipts
        |> ThreadStatusReceipt.Query.at_click_with_unsettled_response(event.occurred_at)
        |> Repo.all()

      receipt = unambiguous_receipt(previous, overlapping)
      {:ok, if(receipt && not queue_marker?(receipt), do: receipt)}
    end
  end

  defp unacknowledged?(nil, _receipts), do: false

  defp unacknowledged?(%ThreadStatus{lease_ref: lease_ref}, receipts) do
    receipts |> ThreadStatusReceipt.Query.by_lease_ref(lease_ref) |> Repo.peek() |> is_nil()
  end

  defp unambiguous_receipt(previous, []), do: previous
  defp unambiguous_receipt(nil, [overlapping]), do: overlapping

  defp unambiguous_receipt(previous, [overlapping]) do
    if identity(previous) == identity(overlapping), do: overlapping
  end

  defp unambiguous_receipt(_previous, _overlapping), do: nil

  # A queue reaction has no native Stop, even when the next processing
  # indicator belongs to the same owner. A click across that change is ambiguous.
  defp identity(receipt),
    do: {receipt.origin_kind, receipt.origin_id, receipt.origin_turn_ref, queue_marker?(receipt)}

  defp queue_marker?(receipt), do: receipt.text == ThreadStatusReceipts.queued_text()

  defp stop_displayed(%ThreadStatusReceipt{origin_kind: "input", phase: phase} = receipt, event)
       when phase in ~w(queued admitting admission_retry) do
    conversation = ConversationRef.slack(event.workspace_ref, event.channel_ref)
    ref = stop_ref(event)
    actor = stopper(event)

    result =
      Repo.transaction(fn ->
        case Ingress.Inbox.stop_slack_input(
               receipt.origin_id,
               conversation,
               event.thread_ref,
               ref
             ) do
          {:ok, :stopped} ->
            SessionStopNotices.enqueue(event, ref, actor)
            :stopped

          {:ok, outcome} ->
            outcome

          {:error, reason} ->
            Repo.rollback(reason)
        end
      end)

    case result do
      {:ok, {:admitted, episode_id}} ->
        stop_episode_turn(episode_id, "ingress-turn:#{receipt.origin_id}", event)

      outcome ->
        outcome
    end
  end

  defp stop_displayed(
         %ThreadStatusReceipt{origin_kind: "episode", phase: "working", origin_turn_ref: turn_ref} =
           receipt,
         event
       )
       when is_binary(turn_ref) do
    stop_episode_turn(receipt.origin_id, turn_ref, event)
  end

  defp stop_displayed(_receipt, _event), do: {:ok, :stale}

  defp stop_episode_turn(episode_id, turn_ref, event) do
    conversation = ConversationRef.slack(event.workspace_ref, event.channel_ref)

    episode = episode_id |> Episodes.Episode.Query.by_id() |> Repo.peek()

    case episode do
      %Episodes.Episode{
        destination_transport: "slack",
        destination_conversation_ref: ^conversation,
        destination_thread_ref: thread,
        execution_mode: :live,
        state: :working,
        owner_kind: :turn,
        owner_ref: ^turn_ref
      } = episode
      when thread == event.thread_ref ->
        stop_known_turn(episode, turn_ref, event)

      _changed ->
        {:ok, :stale}
    end
  end

  defp stop_known_turn(episode, turn_ref, event) do
    turn =
      episode.id
      |> Work.Turn.Query.by_episode_id()
      |> Work.Turn.Query.by_turn_ref(turn_ref)
      |> Repo.peek()

    case turn do
      nil -> stop_turn(episode, turn_ref, event)
      %Work.Turn{status: :pending} -> stop_turn(episode, turn_ref, event)
      _already_stopped -> {:ok, :stale}
    end
  end

  defp stop_turn(episode, turn_ref, event) do
    stop = stopper(event)

    case Work.Custody.request_stop(
           episode.id,
           episode.key,
           turn_ref,
           stop_ref(event),
           stop["display_name"] <> " stopped this run.",
           stop
         ) do
      {:ok, %{status: :settled}} -> {:ok, :stopped}
      {:ok, _pending} -> {:ok, :stopping}
      {:error, :work_episode_owner_lost} -> {:ok, :stale}
      {:error, {:work_cancellation_conflict, _}} -> {:ok, :stale}
      {:error, reason} -> {:error, reason}
    end
  end

  defp stopper(event) do
    actor = "slack:user:" <> event.actor_ref

    %{
      "actor_ref" => actor,
      "display_name" => Names.person_for_audit(event.workspace_ref, actor).name,
      "occurred_at" => DateTime.to_iso8601(event.occurred_at),
      "source" => "slack_session"
    }
  end

  defp stop_ref(event), do: "slack-session-stop:" <> event.event_ref
end
