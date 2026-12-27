defmodule Ryker.CoopFleet.ModelSocketLedger do
  @moduledoc false
  defstruct pending: %{}, active: %{}

  def enqueue(ledger, lane, lease) do
    %{ledger | pending: Map.update(ledger.pending, lane, [lease], &(&1 ++ [lease]))}
  end

  def receive_event(ledger, %{"type" => "response.created", "response" => %{"id" => id}} = event)
      when is_binary(id) and byte_size(id) in 1..512,
      do: created(ledger, Map.get(event, "stream_id"), id)

  def receive_event(ledger, %{"type" => type, "response" => %{"id" => id}})
      when type in ["response.completed", "response.failed", "response.incomplete"],
      do: completed(ledger, id)

  # An uncorrelated provider error must close the upstream before any hold can be retired.
  def receive_event(_ledger, %{"type" => "error"} = event), do: {:error, event}
  def receive_event(_ledger, %{"type" => "response.created"}), do: :invalid
  def receive_event(ledger, %{}), do: {:ok, ledger, nil}
  def receive_event(_ledger, _invalid), do: :invalid

  defp completed(ledger, id) do
    case Map.pop(ledger.active, id) do
      {nil, _active} -> {:ok, ledger, nil}
      {lease, active} -> {:complete, %{ledger | active: active}, {lease, id}}
    end
  end

  defp created(ledger, lane, id) do
    case {Map.has_key?(ledger.active, id), Map.get(ledger.pending, lane, [])} do
      {false, [lease | rest]} ->
        pending =
          if rest == [],
            do: Map.delete(ledger.pending, lane),
            else: Map.put(ledger.pending, lane, rest)

        {:bind, %{ledger | pending: pending, active: Map.put(ledger.active, id, lease)},
         {lease, id}}

      _unmatched ->
        :invalid
    end
  end
end
