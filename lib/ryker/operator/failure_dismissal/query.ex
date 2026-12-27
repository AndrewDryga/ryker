defmodule Ryker.Operator.FailureDismissal.Query do
  @moduledoc "Failures people left as they are, for every read of `failure_dismissals`."
  use Ryker, :query
  alias Ryker.Operator.FailureDismissal
  alias Ryker.Work

  # Bind the saved cause and owner rather than the words used to display
  # them. A new obligation advances the episode's semantic version.
  defmacro work_stop(turn, episode) do
    quote do
      fragment(
        "encode(sha256(convert_to(jsonb_build_array(?::text, ?, ?, ?)::text, 'UTF8')), 'hex')",
        unquote(turn).id,
        unquote(episode).semantic_version,
        unquote(turn).last_error_code,
        unquote(turn).last_error_detail
      )
    end
  end

  def all, do: from(dismissals in FailureDismissal, as: :failure_dismissals)

  @doc "Stopped requests still asking for attention, before the caller limits the list."
  def unacknowledged_work do
    from(
      [episode_work_turns: turn, episode_kernel_episodes: episode] in Work.Turn.Query.blocked_owners(),
      left_join: left in FailureDismissal,
      on:
        left.kind == "work" and left.ref == episode.key and
          left.work_stop == work_stop(turn, episode),
      where: is_nil(left.ref)
    )
  end

  @doc "Dismissals of any of `kinds` and any of `refs`."
  def by_kinds_and_refs(kinds, refs),
    do: where(all(), [failure_dismissals: d], d.kind in ^kinds and d.ref in ^refs)

  def count_by_kind(queryable \\ all()) do
    queryable
    |> group_by([failure_dismissals: d], d.kind)
    |> select([failure_dismissals: d], {d.kind, count(d.ref)})
  end
end
