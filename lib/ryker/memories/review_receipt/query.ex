defmodule Ryker.Memories.ReviewReceipt.Query do
  @moduledoc false
  use Ryker, :query
  alias Ryker.Memories.ReviewReceipt

  def all, do: from(r in ReviewReceipt, as: :memory_review_receipts)
  def by_digest(digest), do: where(all(), [memory_review_receipts: r], r.digest == ^digest)
end
