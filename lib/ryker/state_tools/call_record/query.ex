defmodule Ryker.StateTools.CallRecord.Query do
  @moduledoc "Each state-tool call a Work turn made, for every read of `episode_work_state_tool_calls`."
  use Ryker, :query
  alias Ryker.StateTools.CallRecord
  alias Ryker.Work

  def all, do: from(calls in CallRecord, as: :episode_work_state_tool_calls)

  def by_turn_id(queryable \\ all(), turn_id),
    do: where(queryable, [episode_work_state_tool_calls: c], c.turn_id == ^turn_id)

  def outside_tools(queryable, names),
    do: where(queryable, [episode_work_state_tool_calls: c], c.tool not in ^names)

  def inspected_reads(turn_id) do
    where(
      by_turn_id(turn_id),
      [episode_work_state_tool_calls: c],
      c.tool == "wait_for_run" and c.status == "completed" and not is_nil(c.answered_at) and
        not is_nil(c.diagnostic_sources) and c.diagnostic_sources != ^%{}
    )
  end

  @doc "The latest `limit` calls an episode's turns made while the turns keep their bodies, newest first."
  def latest_by_episode_id(episode_id, limit) do
    all()
    |> join(:inner, [episode_work_state_tool_calls: c], t in Work.Turn,
      on: t.id == c.turn_id,
      as: :episode_work_turns
    )
    |> where(
      [episode_work_turns: t],
      t.episode_id == ^episode_id and is_nil(t.operational_pruned_at)
    )
    |> order_by([episode_work_state_tool_calls: c], desc: c.called_at, desc: c.id)
    |> limit(^limit)
  end

  @doc "Run identifiers for a new observation under the same pinned Emisar authority."
  def prior_run_ids(session, limit) do
    from(c in all(),
      join: t in Work.Turn,
      on: t.id == c.turn_id,
      join: s in Work.Session,
      on: s.id == t.session_id,
      where: t.episode_id == ^session.episode_id and s.episode_id == ^session.episode_id,
      where: t.status in [:settled, :superseded] and is_nil(t.operational_pruned_at),
      where:
        s.generation < ^session.generation and
          s.emisar_connection_ref == ^session.emisar_connection_ref,
      where:
        s.emisar_account_ref == ^session.emisar_account_ref and
          s.emisar_rpc_url == ^session.emisar_rpc_url,
      where: c.status == "completed" and not is_nil(c.answered_at),
      where:
        (c.tool == "wait_for_run" and not is_nil(c.emisar_run)) or
          (c.tool == "run_action" and not is_nil(c.diagnostic_sources)),
      order_by: [desc: c.answered_at, desc: c.id],
      # Inline successes pair a URL and an ID with identical, nonempty
      # measured output. Return only the URLs, never the output hashes.
      select: {
        c.tool,
        c.emisar_run,
        fragment(
          """
          ARRAY(SELECT source.key FROM jsonb_each(?) AS source
            WHERE source.key LIKE 'https://%'
              AND jsonb_typeof(source.value) = 'array' AND source.value <> '[]'::jsonb
              AND source.value = (? -> split_part(source.key, '/', -1))
            ORDER BY source.key)
          """,
          c.diagnostic_sources,
          c.diagnostic_sources
        )
      },
      limit: ^limit
    )
  end

  # Inline diagnostic sources are emitted only for complete successful runs.
  # wait_for_run also fingerprints failed output, useful to explain a failure
  # but insufficient to close a healthy rollout check.
  def runtime_sources(turn_id) do
    from(c in by_turn_id(turn_id),
      where:
        c.status == "completed" and not is_nil(c.answered_at) and not is_nil(c.diagnostic_sources),
      where: c.tool in ~w(run_action wait_for_run),
      select: {c.tool, c.emisar_run, c.diagnostic_sources}
    )
  end

  @doc "A source excerpt was returned to this turn before it recorded the observation."
  def matching_observation(turn_id, source, digest) do
    from(c in all(),
      join: t in Work.Turn,
      on: t.id == c.turn_id,
      where:
        c.turn_id == ^turn_id and is_nil(t.operational_pruned_at) and c.status == "completed",
      where: fragment("? @> ?", c.diagnostic_sources, type(^%{source => [digest]}, :map))
    )
  end

  # Keep failed listings in the ordering. A later refusal or incomplete
  # answer must never fall through to a previously visible success.
  def latest_ci_listing(turn_id, sha) do
    from(c in by_turn_id(turn_id),
      join: t in Work.Turn,
      on: t.id == c.turn_id,
      where: is_nil(t.operational_pruned_at) and c.tool == "find_github_ci",
      where: fragment("?::jsonb->>'head_sha' = ?", c.arguments, ^sha),
      order_by: [desc: c.answered_at, desc: c.id],
      limit: 1,
      select: c.diagnostic_sources
    )
  end

  def called_since(queryable, since),
    do: where(queryable, [episode_work_state_tool_calls: c], c.called_at >= ^since)

  def submitted_github_review(queryable \\ all(), turn, target) do
    calls = review_calls(queryable, turn, turn.selected_input_refs || [], target)

    from([episode_work_state_tool_calls: c] in calls,
      where: c.answered_at <= ^turn.accepted_at,
      order_by: [desc: c.answered_at, desc: c.id],
      limit: 1,
      select: c.github_review
    )
  end

  def review_verdict(queryable \\ all(), turn, target, prior_id, input_ref) do
    inputs = if input_ref in (turn.selected_input_refs || []), do: [input_ref], else: []
    dismissed = %{"status" => "dismissed", "dismissed_review_id" => prior_id}

    from([episode_work_state_tool_calls: c] in review_calls(queryable, turn, inputs, target),
      join: candidate in Work.CandidateResponse,
      on:
        candidate.turn_id == ^turn.id and candidate.candidate_attempt == ^turn.candidate_attempt,
      where: c.answered_at <= candidate.recorded_at,
      where:
        fragment("?->>'status'", c.github_review) in ["approve", "request_changes"] or
          fragment("? @> ?", c.github_review, type(^dismissed, :map)) or
          (fragment("?->>'status'", c.github_review) == "dismissed" and
             not is_nil(fragment("?->>'review_id'", c.github_review)))
    )
  end

  # A transferred turn can prove which request its verdict answered when it selected
  # just that input. The original call and the candidate keep their own timestamps.
  defp review_calls(queryable, turn, inputs, target) do
    inherit? = length(inputs) == 1

    from([episode_work_state_tool_calls: c] in queryable,
      join: source in Work.Turn,
      on: source.id == c.turn_id,
      where: source.episode_id == ^turn.episode_id,
      where:
        c.turn_id == ^turn.id or
          (^inherit? and source.status == :superseded and
             source.last_error_code == "owner_transferred" and
             source.selected_input_refs == ^inputs and
             fragment("?->>'status'", c.github_review) in [
               "approve",
               "request_changes",
               "dismissed"
             ]),
      where:
        c.tool == "submit_github_review" and c.status == "completed" and
          fragment("? @> ?", c.github_review, type(^target, :map))
    )
  end

  def observed_emisar_runs(queryable \\ all(), turn_id, attempt, connection_ref) do
    from([episode_work_state_tool_calls: c] in queryable,
      join: t in Work.Turn,
      on: t.id == c.turn_id,
      as: :episode_work_turns,
      join: s in Work.Session,
      on: s.id == t.session_id,
      as: :episode_work_sessions,
      join: candidate in Work.CandidateResponse,
      on: candidate.turn_id == t.id and candidate.candidate_attempt == ^attempt,
      as: :work_candidate_responses,
      where: c.turn_id == ^turn_id and s.emisar_connection_ref == ^connection_ref,
      where: c.status == "completed" and not is_nil(c.emisar_run),
      where:
        c.answered_at <= candidate.recorded_at and is_nil(t.operational_pruned_at) and
          is_nil(candidate.operational_pruned_at),
      select: c.emisar_run,
      distinct: true
    )
  end
end
