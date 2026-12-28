defmodule Ryker.Coop.BackgroundSession do
  @moduledoc """
  Preflight for new background sessions. The prospective session carries the
  queue time of the work it represents. It is never persisted or placed.
  """
  alias Ryker.{Adapter, Ingress, Repo, Work}

  @kinds [:learning, :improvement, :weekly_review, :knowledge]
  @maximum_yield_seconds 900

  def placeable?(
        %{api: _, client: _, policy: policy, policy_digest: digest} = settings,
        kind,
        queued_at
      ) do
    accepts?(settings, %Work.Session{
      execution_kind: kind,
      inserted_at: queued_at,
      policy: policy,
      policy_digest: digest
    })
  end

  def placeable?(_settings, _kind, _queued_at), do: true

  def placeable?(settings, repository_ref, policy, queued_at) do
    accepts?(settings, %Work.Session{
      execution_kind: :knowledge,
      inserted_at: queued_at,
      policy: policy.name,
      policy_digest: policy.digest,
      repository_ref: repository_ref
    })
  end

  defp accepts?(%{api: api, client: client}, session) do
    not Adapter.implements?(api, accepts_session?: 2) or api.accepts_session?(client, session)
  end

  # A continuous stream of new requests cannot hold a batch forever. Leased
  # turns and accepted deliveries do not need a new worker from this queue.
  def yield_last_slot?(
        %Work.Session{id: nil, execution_kind: kind, inserted_at: %DateTime{} = queued},
        now
      )
      when kind in @kinds do
    DateTime.diff(now, queued) < @maximum_yield_seconds and
      (Repo.exists?(Ingress.Inbox.Entry.Query.claimable_at(now)) or
         Repo.exists?(Work.OwningTurn.Query.claimable_episode_ids(now, :work)))
  end

  def yield_last_slot?(_session, _now), do: false
end
