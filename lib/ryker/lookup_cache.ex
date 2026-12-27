defmodule Ryker.LookupCache do
  @moduledoc """
  Bounded, short-lived lookup results kept in a separate table per reader.
  A missing table is a miss. The caller always owns the key and lifetime.
  """
  use GenServer

  @maximum_entries 256

  def start_link(tables), do: GenServer.start_link(__MODULE__, tables, name: __MODULE__)

  @spec get(module(), term()) :: {:ok, term()} | :miss
  def get(table, key) do
    case :ets.lookup(table, key) do
      [{^key, value, expires_at}] ->
        if expires_at > now(), do: {:ok, value}, else: :miss

      [] ->
        :miss
    end
  rescue
    ArgumentError -> :miss
  end

  @spec put(module(), term(), term(), pos_integer()) :: :ok
  def put(table, key, value, ttl_ms) when is_integer(ttl_ms) and ttl_ms > 0 do
    if :ets.info(table, :size) >= @maximum_entries, do: :ets.delete_all_objects(table)
    :ets.insert(table, {key, value, now() + ttl_ms})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @impl true
  def init(tables) do
    for table <- tables,
        do: :ets.new(table, [:named_table, :public, :set, read_concurrency: true])

    {:ok, nil}
  end

  defp now, do: System.monotonic_time(:millisecond)
end
