defmodule Ryker.GitHub.Event.Query do
  @moduledoc "GitHub's webhook deliveries, for every read of `github_repository_events`."
  use Ryker, :query
  alias Ryker.GitHub.Event
  alias Ryker.Settings

  def all, do: from(events in Event, as: :github_repository_events)

  def by_id(queryable \\ all(), id),
    do: where(queryable, [github_repository_events: e], e.id == ^id)

  def filed_notice(binding, digest) do
    from(e in all(),
      where:
        e.binding_ref == ^binding and e.payload_digest == ^digest and not is_nil(e.episode_id)
    )
  end

  def recent_for_episode(episode_id, count) do
    from(e in all(),
      where: e.episode_id == ^episode_id,
      order_by: [desc: e.occurred_at, desc: e.id],
      limit: ^count
    )
  end

  def by_delivery_refs(queryable \\ all(), delivery_refs),
    do: where(queryable, [github_repository_events: e], e.delivery_ref in ^delivery_refs)

  def by_delivery(queryable \\ all(), binding_ref, delivery_ref) do
    where(
      queryable,
      [github_repository_events: e],
      e.binding_ref == ^binding_ref and e.delivery_ref == ^delivery_ref
    )
  end

  def by_payload_digest(queryable, digest),
    do: where(queryable, [github_repository_events: e], e.payload_digest == ^digest)

  def rearmed_review_label(binding, digest) do
    from(e in all(),
      where:
        e.binding_ref == ^binding and e.payload_digest == ^digest and e.reason == "review_rearmed"
    )
  end

  @doc """
  Deliveries GitHub may send again and Ryker take: failed, or received and
  not processed since before `abandoned_before`.
  """
  def retryable(queryable, abandoned_before) do
    where(
      queryable,
      [github_repository_events: e],
      e.disposition == "failed" or
        (e.disposition == "received" and
           coalesce(e.takeover_at, e.inserted_at) < ^abandoned_before)
    )
  end

  @doc """
  What a repository's deliveries say, as its page shows them: how many wait
  to be taken, how many failed, how many duplicate copies were ignored, and
  when the last one arrived.
  """
  def repository_health(repository_ref) do
    all()
    |> join(:inner, [github_repository_events: e], b in Settings.GitHubBinding,
      on: b.name == e.binding_ref,
      as: :github_binding_settings
    )
    |> where([github_binding_settings: b], b.repository_ref == ^repository_ref)
    |> select([github_repository_events: e], %{
      duplicate_count: coalesce(sum(e.duplicate_count), 0),
      failed: filter(count(e.id), e.disposition == "failed"),
      last_event_at: max(e.occurred_at),
      pending: filter(count(e.id), e.disposition == "received")
    })
  end

  def select_delivery_states(queryable) do
    select(
      queryable,
      [github_repository_events: e],
      {e.delivery_ref, e.disposition, coalesce(e.takeover_at, e.inserted_at)}
    )
  end

  # The first attempt owns a nil takeover time. A late completion cannot
  # overwrite a receipt taken by a different processor, even after failure.
  def owned(%Event{id: id, takeover_at: at}) do
    query = from(e in by_id(id), where: e.disposition == "received")

    if is_nil(at),
      do: where(query, [github_repository_events: e], is_nil(e.takeover_at)),
      else: where(query, [github_repository_events: e], e.takeover_at == ^at)
  end

  def recent_denials(binding, since) do
    from(e in all(),
      where:
        e.binding_ref == ^binding.name and e.repository_id == ^binding.repository_id and
          e.denial_reserved_at > ^since,
      select: e.denial_thread
    )
  end

  def select_rows(queryable), do: select(queryable, [github_repository_events: e], e)

  def inserted_since(queryable \\ all(), since),
    do: where(queryable, [github_repository_events: e], e.inserted_at >= ^since)

  @doc "How many events each disposition holds, as `{disposition, count}`."
  def count_by_disposition(queryable) do
    queryable
    |> group_by([github_repository_events: e], e.disposition)
    |> select([github_repository_events: e], {e.disposition, count(e.id)})
  end
end
