defmodule Ryker.Memories.ReviewReceipt do
  @moduledoc "A committed operator review and its exact reversible post-write state."
  use Ryker, :schema

  @primary_key {:digest, :string, autogenerate: false}
  schema "memory_review_receipts" do
    field(:action, :string)
    belongs_to(:finding, Ryker.Records.Record)
    belongs_to(:topic, Ryker.Knowledge.ConversationKnowledge)
    field(:target_id, :binary_id)
    field(:actor_ref, :string)
    field(:after_digest, :string)
    field(:undo_digest, :string)
    field(:undone_by, :string)
    timestamps()
  end

  def source_id(receipt), do: receipt.finding_id || receipt.topic_id

  def document(receipt) do
    %{
      "digest" => receipt.digest,
      "action" => receipt.action,
      "source_id" => source_id(receipt),
      "target_id" => receipt.target_id,
      "state" => if(receipt.undone_by, do: "undone", else: "applied")
    }
  end
end
