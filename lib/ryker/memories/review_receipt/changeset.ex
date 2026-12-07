defmodule Ryker.Memories.ReviewReceipt.Changeset do
  @moduledoc false
  use Ryker, :changeset

  def undo(receipt, actor, state), do: change(receipt, undone_by: actor, undo_digest: state)
end
