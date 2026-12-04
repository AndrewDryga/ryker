defmodule Ryker.GitHub.PullRequestActivity.Query do
  @moduledoc "Active owned PRs, including corrections requested by CI and review feedback before their turn starts."
  use Ryker, :query
  alias Ryker.Episodes
  alias Ryker.Publication
  alias Ryker.Work

  def active_publications(repository, now) do
    pending =
      from(l in Publication.LifecycleEvent,
        as: :lifecycle_event,
        where: l.publication_id == parent_as(:publication).id and l.wakeup_state == :pending,
        where: not (l.kind == :checks and l.state == :failed),
        select: 1
      )

    from(p in Publication.Publication,
      as: :publication,
      join: e in Episodes.Episode,
      as: :episode,
      on: e.id == p.episode_id,
      join: f in Publication.Followup,
      as: :followup,
      on: f.publication_id == p.id,
      left_join: t in Work.Turn,
      as: :turn,
      on: t.episode_id == e.id and t.turn_ref == e.owner_ref,
      where:
        p.github_repository == ^repository and
          not is_nil(p.pull_request_number),
      where:
        e.execution_mode == :live and e.state != :cancelled and
          (f.pr_state == :open or
             (f.pr_state == :expired and is_nil(p.expected_remote_head_sha))),
      distinct: true,
      select: p.pull_request_number
    )
    |> having_active_work(pending, now)
  end

  @doc "PRs whose comment started a linked task that is working or publishing."
  def active_task_threads(name, repository_id, now) do
    conversation = "github:#{name}:repository:#{repository_id}"

    from(e in Episodes.Episode,
      as: :episode,
      join: source in Episodes.Episode,
      on:
        source.id == e.linked_episode_id and
          source.destination_conversation_ref == e.destination_conversation_ref and
          source.destination_thread_ref == e.destination_thread_ref,
      left_join: t in Work.Turn,
      as: :turn,
      on: t.episode_id == e.id and t.turn_ref == e.owner_ref,
      left_join: p in Publication.Publication,
      as: :publication,
      on: p.episode_id == e.id,
      where:
        e.execution_mode == :live and e.state != :cancelled and
          e.destination_transport == "github" and
          e.destination_conversation_ref == ^conversation and like(e.key, "task-offer:%"),
      distinct: true,
      select: e.destination_thread_ref
    )
    |> where(^active_pipeline(now))
  end

  defp having_active_work(queryable, pending, now) do
    active = dynamic(^active_pipeline(now) or exists(subquery(pending)))
    where(queryable, ^active)
  end

  defp active_pipeline(now) do
    dynamic(
      [publication: p, episode: e, turn: t],
      (e.state == :working and (is_nil(t.id) or t.status != :blocked)) or
        (p.status in [:review_pending, :review_ready, :publish_pending, :published_ready] and
           (is_nil(p.last_error_code) or p.lease_expires_at > ^now))
    )
  end
end
