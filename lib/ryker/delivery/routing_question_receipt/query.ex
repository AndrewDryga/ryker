defmodule Ryker.Delivery.RoutingQuestionReceipt.Query do
  @moduledoc "Content-free scoped identities of Ryker's published clarification questions."
  use Ryker, :query
  alias Ryker.Delivery.RoutingQuestionReceipt

  def all, do: from(receipt in RoutingQuestionReceipt, as: :delivery_routing_question_receipts)

  def captured_refs(queryable \\ all(), entry, refs) do
    from([delivery_routing_question_receipts: receipt] in queryable,
      where:
        receipt.transport == ^entry.destination_transport and
          receipt.conversation_ref == ^entry.destination_conversation_ref and
          receipt.message_ref in ^refs,
      select: receipt.message_ref
    )
  end
end
