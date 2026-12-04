defmodule Ryker.Ingress.InputCustodyTransition.Query do
  @moduledoc "Each step a message took through custody, for every read of `input_custody_transitions`."
  use Ryker, :query
  alias Ryker.Ingress.InputCustodyTransition

  def all, do: from(transitions in InputCustodyTransition, as: :input_custody_transitions)

  def by_input_ids(queryable \\ all(), input_ids),
    do: where(queryable, [input_custody_transitions: t], t.input_id in ^input_ids)

  def by_kinds(queryable, kinds),
    do: where(queryable, [input_custody_transitions: t], t.kind in ^kinds)

  @doc "Each message's transitions together, in the order they were made."
  def ordered_by_input_and_sequence(queryable),
    do: order_by(queryable, [input_custody_transitions: t], asc: t.input_id, asc: t.sequence)

  def ordered_by_occurred_at_and_sequence(queryable),
    do: order_by(queryable, [input_custody_transitions: t], asc: t.occurred_at, asc: t.sequence)

  def by_input_id(queryable \\ all(), input_id),
    do: where(queryable, [input_custody_transitions: t], t.input_id == ^input_id)

  def retry_scheduled_for(queryable, error_code) do
    where(
      queryable,
      [input_custody_transitions: t],
      t.kind == :retry_scheduled and t.error_code == ^error_code
    )
  end

  def select_last_sequence(queryable),
    do: select(queryable, [input_custody_transitions: t], coalesce(max(t.sequence), 0))
end
