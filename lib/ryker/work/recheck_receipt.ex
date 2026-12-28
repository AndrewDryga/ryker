defmodule Ryker.Work.RecheckReceipt do
  @moduledoc "Check delivery of the specific reply visible in an alert recheck."
  alias Ryker.{CanonicalJSON, Episodes, Records, Repo, UTCDateTime}
  alias Ryker.Work.{Custody, DeliveryReceipt, Turn}

  @spec delivered_at(Episodes.Episode.t(), map()) :: String.t() | nil
  def delivered_at(
        %Episodes.Episode{destination_transport: "slack", id: episode_id} = episode,
        %{"prior_outcome" => %{"source_turn_ref" => id} = prior}
      ) do
    with {:ok, ^id} <- Ecto.UUID.cast(id),
         %Turn{status: :settled, operational_pruned_at: nil, episode_id: ^episode_id} = turn <-
           Repo.peek(Turn.Query.by_id(id)),
         true <- is_binary(turn.result_ref) and is_map(turn.delivery_document),
         ^prior <- Records.DerivedContext.delivery_document(turn),
         true <- CanonicalJSON.digest(turn.delivery_document) == turn.delivery_fingerprint,
         {:ok, receipt} <- DeliveryReceipt.prepare(turn.external_receipt),
         true <- DeliveryReceipt.fingerprint(receipt) == turn.external_receipt_fingerprint,
         true <- receipt["delivery_ref"] == turn.delivery_ref,
         true <- same_thread?(episode, turn, receipt) do
      UTCDateTime.iso8601(turn.delivered_at)
    else
      _ -> nil
    end
  end

  def delivered_at(_, _), do: nil

  defp same_thread?(episode, turn, receipt) do
    target = Map.take(receipt, ~w(transport conversation_ref thread_ref))

    target == Custody.delivery_target(episode, turn) and target["transport"] == "slack" and
      target["conversation_ref"] == episode.destination_conversation_ref and
      target["thread_ref"] == episode.destination_thread_ref
  end
end
