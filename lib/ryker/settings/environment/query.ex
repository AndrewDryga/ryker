defmodule Ryker.Settings.Environment.Query do
  @moduledoc "Work environments, for every read of `environment_settings` and of who selects one."
  use Ryker, :query
  alias Ryker.Settings.Environment

  def all, do: from(environments in Environment, as: :environment_settings)

  @doc "A deleted ref is reserved while its attributable work or reports are retained."
  def retained_report_history(ref) do
    # Repo.exists? wraps unions in a subquery, which requires a named projection.
    work =
      from(s in "episode_work_sessions", where: s.environment_ref == ^ref, select: %{present: 1})

    inputs =
      from(i in "ingress_inbox_entries",
        where: fragment("?::jsonb->>'environment_ref'", i.work_profile) == ^ref,
        select: %{present: 1}
      )

    reports = from(r in "weekly_reports", where: r.environment_ref == ^ref, select: %{present: 1})

    reviews =
      from(r in "weekly_report_reviews", where: r.environment_ref == ^ref, select: %{present: 1})

    topics =
      from(t in "conversation_knowledge", where: t.environment_ref == ^ref, select: %{present: 1})

    work
    |> union_all(^inputs)
    |> union_all(^reports)
    |> union_all(^reviews)
    |> union_all(^topics)
  end

  def for_weekly_reports(queryable \\ all()),
    do: where(queryable, [environment_settings: e], e.weekly_report_enabled)

  def by_ref(queryable \\ all(), ref),
    do: where(queryable, [environment_settings: e], e.ref == ^ref)

  def ordered_by_ref(queryable), do: order_by(queryable, [environment_settings: e], e.ref)

  @doc "The default environment's ref."
  def default_ref, do: from(e in all(), where: e.is_default, select: e.ref)

  @doc "Each environment as `{ref, display_name, is_default}`."
  def select_names(queryable \\ all()),
    do: select(queryable, [environment_settings: e], {e.ref, e.display_name, e.is_default})

  def with_preloaded_repositories(queryable), do: preload(queryable, :repositories)

  @doc "The default environments other than `ref`: the one a new default replaces."
  def other_defaults(ref),
    do: where(all(), [environment_settings: e], e.is_default and e.ref != ^ref)

  @doc """
  How many Slack channels choose each environment, as `{environment_ref,
  count}`, with nil for those that chose none. Channels live in the Slack
  tables, so they are read there by table name: Settings does not depend on
  Slack.
  """
  def channel_counts do
    from(configuration in "slack_channel_configurations",
      group_by: configuration.environment_ref,
      select: {configuration.environment_ref, count()}
    )
  end

  @doc "The Slack channels that select environment `ref`, read by table name the same way."
  def selecting_channels(ref) do
    from(configuration in "slack_channel_configurations",
      where: configuration.environment_ref == ^ref
    )
  end
end
