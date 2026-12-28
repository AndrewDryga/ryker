defmodule Ryker.ControlPlane.Usage.Impact.Query do
  @moduledoc """
  Outcomes of Work in a usage window. Classify by the opening input so a wait
  or a retry keeps its source. Reduce receipts before joining them to money:
  neither a second finding nor another execution generation buys the same call twice.
  """
  use Ryker, :query
  alias Ryker.Episodes
  alias Ryker.Ingress
  alias Ryker.Records
  alias Ryker.StateTools
  alias Ryker.Work

  @automation ~w(bot app system)
  @rollouts ~w(deployment github_rollout terraform_apply)

  def attributed(ledger) do
    opening =
      from(input in Ingress.Inbox.Entry,
        where:
          input.episode_id == parent_as(:execution).episode_id and
            input.decision_action == :start_episode,
        order_by: [asc: input.inserted_at, asc: input.id],
        limit: 1,
        select: %{
          origin_actor: input.actor_ref,
          origin_source: input.source_kind,
          origin_workspace: input.source_ref,
          origin_kind: type(input.actor_kind, :string),
          verification: fragment("?::jsonb->>'verification'", input.decision_document)
        }
      )

    from(e in subquery(ledger),
      as: :execution,
      left_lateral_join: input in subquery(opening),
      on: true,
      where: e.kind == "work" and not is_nil(e.episode_id),
      select_merge:
        map(input, [:origin_actor, :origin_kind, :origin_workspace, :origin_source, :verification])
    )
    |> then(&from(e in subquery(&1), as: :usage))
  end

  def automated(work), do: where(work, [usage: e], e.origin_kind in @automation)

  @metrics ~w(deployments actionable without_findings superseded)a
  def metrics, do: @metrics

  def in_metric(work, value) do
    case Enum.find(@metrics, &(Atom.to_string(&1) == value)) do
      nil -> where(work, false)
      metric -> where(classified(work), [usage: e], field(e, ^metric))
    end
  end

  defp classified(work) do
    evidence = findings(work)

    from(e in work,
      join: t in Work.Turn,
      on: t.id == e.source_id and t.episode_id == e.episode_id,
      join: episode in Episodes.Episode,
      on: episode.id == e.episode_id,
      left_join: f in subquery(evidence),
      on: f.episode_id == episode.id,
      select_merge: %{
        superseded: t.status == :superseded,
        deployments: episode.state == :complete and e.verification in @rollouts and f.inspected,
        actionable: f.supported > 0,
        supported: f.supported,
        without_findings:
          episode.state == :complete and is_nil(episode.history_pruned_at) and
            not coalesce(f.has_finding, false) and not coalesce(f.pruned, false)
      }
    )
    |> then(&from(e in subquery(&1), as: :usage))
  end

  defp findings(work) do
    current =
      Records.Record.Query.all()
      |> Records.Record.Query.in_use()
      |> Records.Record.Query.without_corrected_evidence()

    from(t in Work.Turn,
      where: t.id in subquery(select(work, [usage: e], e.source_id)),
      left_join: r in subquery(current),
      on: r.turn_id == t.id and r.episode_id == t.episode_id and r.kind in ~w(finding evidence),
      group_by: t.episode_id,
      select: %{
        episode_id: t.episode_id,
        pruned: fragment("bool_or(? IS NOT NULL)", t.operational_pruned_at),
        has_finding:
          fragment(
            "bool_or(? = 'finding' AND ?::jsonb->>'status' <> 'checkpoint')",
            r.kind,
            r.payload
          ),
        supported:
          fragment(
            """
            count(*) FILTER (WHERE ? = 'finding' AND ?::jsonb->>'status' = 'explained'
              AND (? OR ? IS NOT NULL) AND ? IS NULL AND ? IS NULL)
            """,
            r.kind,
            r.payload,
            r.directly_observed,
            r.diagnosis_confirmed_by,
            r.related_finding_id,
            r.finding_timeline_at
          ),
        inspected:
          fragment(
            """
            bool_or(? = 'settled' AND ? = 'evidence' AND ? AND ?::jsonb->>'relation' = 'supports'
              AND ?::jsonb->>'kind' = 'complete'
              AND (? IS NULL OR (?::jsonb #>> '{outcome,state}' = 'complete'
                AND jsonb_exists(?::jsonb #> '{outcome,record_refs}', ?))))
            """,
            t.status,
            r.kind,
            r.directly_observed,
            r.payload,
            t.continuation,
            t.delivery_document,
            t.delivery_document,
            t.delivery_document,
            r.ref
          )
      }
    )
  end

  # Cohorts overlap. Expand each ledger row only once per applicable cohort,
  # keeping spend and cost coverage on the same execution population.
  def outcomes(work) do
    by_request =
      from(e in classified(work),
        inner_lateral_join:
          m in fragment(
            """
            SELECT metric FROM (VALUES ('superseded', ?), ('deployments', ?), ('actionable', ?),
              ('without_findings', ?)) AS item(metric, included) WHERE included
            """,
            e.superseded,
            e.deployments,
            e.actionable,
            e.without_findings
          ),
        on: true,
        group_by: [m.metric, e.episode_id],
        select: %{
          metric: m.metric,
          attempts: count(e.id),
          units:
            fragment("CASE WHEN ? = 'actionable' THEN max(?) ELSE 1 END", m.metric, e.supported),
          cost_usd: sum(e.usage_cost_usd),
          estimated_cost_usd: sum(e.estimated_cost_usd),
          costed: count(e.usage_cost_usd),
          estimated: count(e.estimated_cost_usd)
        }
      )

    from(r in subquery(by_request),
      group_by: r.metric,
      select:
        {r.metric,
         %{
           attempts: type(fragment("sum(?)::bigint", r.attempts), :integer),
           requests: count(),
           units: type(fragment("sum(?)::bigint", r.units), :integer),
           priced_units:
             type(
               fragment(
                 "coalesce(sum(?) FILTER (WHERE ? + ? > 0), 0)::bigint",
                 r.units,
                 r.costed,
                 r.estimated
               ),
               :integer
             ),
           cost_usd: coalesce(sum(r.cost_usd), ^Decimal.new(0)),
           estimated_cost_usd: coalesce(sum(r.estimated_cost_usd), ^Decimal.new(0)),
           costed: type(fragment("sum(?)::bigint", r.costed), :integer),
           estimated: type(fragment("sum(?)::bigint", r.estimated), :integer)
         }}
    )
  end

  def lookups(ledger) do
    reads =
      from(c in StateTools.CallRecord,
        join: t in Work.Turn,
        on: t.id == c.turn_id,
        join: s in Work.Session,
        on: s.id == t.session_id,
        join: episode in Episodes.Episode,
        on: episode.id == t.episode_id,
        where:
          c.turn_id in subquery(
            select(where(ledger, [ledger: e], e.kind == "work"), [ledger: e], e.source_id)
          ),
        where:
          c.status == "completed" and not is_nil(c.arguments) and
            c.tool in ~w(get_action find_actions read_github_ci find_github_ci read_github_pull_request search_github),
        group_by: [
          episode.execution_mode,
          episode.destination_conversation_ref,
          s.environment_ref,
          s.emisar_connection_ref,
          s.emisar_account_ref,
          s.repository_ref,
          c.tool,
          c.arguments
        ],
        select: %{calls: count(c.id)}
      )

    from(r in subquery(reads),
      select: %{
        reads: type(fragment("coalesce(sum(?), 0)::bigint", r.calls), :integer),
        repeats: type(fragment("coalesce(sum(? - 1), 0)::bigint", r.calls), :integer)
      }
    )
  end

  # Union concurrent automation intervals first. A queue interval can
  # intersect several of them but each millisecond counts only once.
  def waiting(work) do
    timed =
      where(
        work,
        [usage: e],
        e.timing_recorded and e.remote_queued_at <= e.remote_started_at and
          e.remote_started_at <= e.remote_finished_at
      )

    activity =
      from(e in automated(timed),
        group_by: e.execution_mode,
        select: %{
          mode: e.execution_mode,
          periods:
            fragment("range_agg(tsrange(?, ?, '[)'))", e.remote_started_at, e.remote_finished_at)
        }
      )

    from(e in timed,
      left_join: a in subquery(activity),
      on: a.mode == e.execution_mode,
      where:
        e.origin_kind == "user" and not is_nil(e.origin_actor) and
          e.origin_actor != "local-operator",
      select: %{
        measured: count(),
        queued_ms: type(fragment("coalesce(sum(?), 0)::bigint", e.usage_queued_ms), :integer),
        overlap_ms:
          type(
            fragment(
              """
              coalesce(sum((SELECT sum(floor(extract(epoch from upper(span) - lower(span)) * 1000))
                FROM unnest(tsmultirange(tsrange(?, ?, '[)')) * ?) AS span)), 0)::bigint
              """,
              e.remote_queued_at,
              e.remote_started_at,
              a.periods
            ),
            :integer
          )
      }
    )
  end
end
