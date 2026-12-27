defmodule Ryker.Flywheel.Receipt.Query do
  @moduledoc "Analyzed versions of source records."
  use Ryker, :query
  alias Ryker.Flywheel.Receipt

  def all, do: from(receipts in Receipt, as: :flywheel_receipts)

  def matching(identities) do
    rows = Enum.map(identities, &%{source: &1["source"], ref: &1["ref"], version: &1["version"]})
    types = %{source: :string, ref: :string, version: :string}

    from(r in all(),
      join: key in values(rows, types),
      on: r.source == key.source and r.ref == key.ref and r.version == key.version,
      select: %{"source" => r.source, "ref" => r.ref, "version" => r.version}
    )
  end
end
