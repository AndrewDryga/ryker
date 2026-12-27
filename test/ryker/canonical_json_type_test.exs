defmodule Ryker.CanonicalJSON.TypeTest do
  use ExUnit.Case, async: true
  alias Ryker.CanonicalJSON.Type

  # Every persisted document was serialized once to validate and again
  # to store. Large batches of learning receipts paid twice under lock.
  test "dump validates and emits the canonical bytes in one encoding" do
    value = %{"items" => Enum.to_list(1..10_000)}
    encoded = Ryker.CanonicalJSON.encode!(value)
    {:reductions, start} = Process.info(self(), :reductions)
    assert Ryker.CanonicalJSON.encode!(value) == encoded
    {:reductions, middle} = Process.info(self(), :reductions)
    assert Type.dump(value) == {:ok, encoded}
    {:reductions, finish} = Process.info(self(), :reductions)
    assert finish - middle < 1.6 * (middle - start)
  end

  test "casts, dumps, and loads only valid canonical JSON" do
    value = %{"nested" => [1, true, nil]}

    assert {:ok, ^value} = Type.cast(value)
    assert {:ok, encoded} = Type.dump(value)
    assert encoded == ~s({"nested":[1,true,null]})
    assert {:ok, ^value} = Type.load(encoded)

    assert Type.cast(%{"bad" => {:tuple, 1}}) == :error
    assert Type.dump(%{"bad" => <<0>>}) == :error
    assert Type.load("{") == :error
    assert Type.load(123) == :error
  end
end
