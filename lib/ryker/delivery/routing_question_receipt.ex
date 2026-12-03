defmodule Ryker.Delivery.RoutingQuestionReceipt do
  @moduledoc """
  Content-free recognition of routing clarifications. A delivery metadata
  digest is reserved before posting; the platform message identity is kept
  on confirmation. This is not
  delivery custody and contains no question, requester or source ancestry.
  It survives input/history pruning so provider reads cannot turn old derived
  question prose into an independent remembered source.
  """
  use Ryker, :schema

  schema "delivery_routing_question_receipts" do
    field(:transport, :string)
    field(:conversation_ref, :string)
    field(:message_ref, :string)
    timestamps(updated_at: false)
  end
end
