defmodule Ryker.GitHub.PushOffer.Query do
  @moduledoc false
  use Ryker, :query
  alias Ryker.GitHub.PushOffer

  def all, do: from(offers in PushOffer, as: :github_push_offers)
  def by_id(queryable \\ all(), id), do: where(queryable, [o], o.id == ^id)
  def approved(queryable), do: where(queryable, [o], o.status == :approved)
  def lock_for_update(queryable), do: lock(queryable, "FOR UPDATE")

  def open_for_pull(binding, repository, number) do
    from(o in all(),
      where: o.binding_ref == ^binding and o.repository_id == ^repository and o.number == ^number,
      where: o.status in [:pending, :open],
      limit: 2
    )
  end

  def requested_repair(publication) do
    from(o in all(),
      where:
        o.publication_id == ^publication.id and o.generation == ^publication.review_generation and
          o.recovery_generation == ^publication.recovery_generation and
          o.review_fingerprint == ^publication.review_fingerprint and
          o.status == :closed and o.decision == :keep_trying
    )
  end

  def due(bindings, now) do
    from(o in all(),
      where: o.binding_ref in ^bindings and o.next_attempt_at <= ^now,
      where: is_nil(o.lease_expires_at) or o.lease_expires_at <= ^now,
      order_by: [asc: o.next_attempt_at, asc: o.id],
      lock: "FOR UPDATE SKIP LOCKED",
      limit: 1
    )
  end
end
