defmodule Ryker.CoopFleet.SessionEvidence.Query do
  @moduledoc "What each Coop session showed of its sandbox, for every read of `coop_session_evidence`."
  use Ryker, :query
  alias Ryker.CoopFleet.SessionEvidence

  def all, do: from(evidence in SessionEvidence, as: :coop_session_evidence)

  @doc "Every capture of session `session_id`, oldest state first."
  def by_session_id(session_id) do
    all()
    |> where([coop_session_evidence: e], e.session_id == ^session_id)
    |> order_by([coop_session_evidence: e], asc: e.first_captured_at, asc: e.id)
  end

  @doc "The latest capture of each session of episode `episode_id`, newest last."
  def latest_for_episode(episode_id) do
    latest =
      from(e in all(),
        where: e.episode_id == ^episode_id,
        distinct: e.session_id,
        order_by: [asc: e.session_id, desc: e.last_captured_at, desc: e.id]
      )

    from(row in subquery(latest), order_by: [asc: row.last_captured_at, asc: row.id])
  end

  @doc """
  On a duplicate capture, keep the original evidence and its first timestamp.
  Increment the count and advance the observation time only if the new clock is later.
  """
  def observe_again do
    from(e in all(),
      update: [
        set: [
          last_captured_at: fragment("GREATEST(?, EXCLUDED.last_captured_at)", e.last_captured_at)
        ],
        inc: [capture_count: 1]
      ]
    )
  end
end
