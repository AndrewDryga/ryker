defmodule Ryker.Publication.Followups.Polls do
  @moduledoc """
  What a poll records: the pull request's state and checks as GitHub reported
  them for this exact publication, and the lifecycle event each change means.

  A merge, checks turning red or green, a head that moved outside
  this publication, and the hard deadline each become one event, and a
  person's check request is answered with the current state. Failing checks
  wake correction on the reviewed head; a merge wakes the source task's
  remaining verification without treating the merge as deployment evidence.
  Closure is recorded on the follow-up and announced only outside the PR itself.

  An open pull request is checked again every ten minutes until it merges,
  closes or reaches its deadline. A changed head stops verification, while
  status checks keep following the pull request even when
  no GitHub webhook reaches it. A webhook or a person's check request makes
  the next check due at once. A check GitHub does not answer is tried again
  after a delay, and the deadline ends those too.

  After a wakeup other than review feedback, the poll waits for the woken turn
  instead of asking GitHub, until that turn accepts a result, ends another way
  or has held the task for an hour. Then the pull request is checked at once,
  so a webhook or check request that came during the wait is not lost.
  """
  alias Ryker.Episodes
  alias Ryker.ErrorDetail
  alias Ryker.Publication.Custody
  alias Ryker.Publication.Followup
  alias Ryker.Publication.Followups.{Leases, Store}
  alias Ryker.Publication.LifecycleStatus
  alias Ryker.Publication.Publication
  alias Ryker.Repo
  alias Ryker.UTCDateTime
  alias Ryker.Work

  # How often an open pull request is checked when no webhook arrives. Slow on
  # purpose: each check spends GitHub API calls, for up to 30 days.
  @recheck_seconds 10 * 60
  # Coop stops any turn after an hour, so a woken turn still holding the task
  # by then is stuck or starting over; GitHub checks resume either way.
  @task_wait_seconds 60 * 60
  @far_future ~U[9999-01-01 00:00:00.000000Z]

  def store_poll(publication_ref, lease_ref, status) do
    with :ok <- Store.reference(publication_ref, :publication_ref),
         :ok <- Store.reference(lease_ref, :lease_ref),
         {:ok, status} <- LifecycleStatus.prepare(status) do
      Store.transaction(fn -> store_poll_locked(publication_ref, lease_ref, status) end)
    end
  end

  def defer_poll(publication_ref, lease_ref, delay_seconds, reason) do
    with :ok <- Store.reference(publication_ref, :publication_ref),
         :ok <- Store.reference(lease_ref, :lease_ref),
         :ok <- Store.positive(delay_seconds, :delay_seconds) do
      Store.transaction(fn ->
        defer_poll_locked(publication_ref, lease_ref, delay_seconds, reason)
      end)
    end
  end

  def reconcile_verification(publication_ref, lease_ref, interval_seconds) do
    with :ok <- Store.reference(publication_ref, :publication_ref),
         :ok <- Store.reference(lease_ref, :lease_ref),
         :ok <- Store.positive(interval_seconds, :interval_seconds) do
      Store.transaction(fn ->
        reconcile_verification_locked(publication_ref, lease_ref, interval_seconds)
      end)
    end
  end

  # --- what the poll found --------------------------------------------------

  defp store_poll_locked(publication_ref, lease_ref, status) do
    with {:ok, followup, publication, now} <-
           Leases.fetch_and_lock_poll(publication_ref, lease_ref),
         :ok <- exact_status(publication, status) do
      same_head? = status["head_sha"] == publication.commit_sha
      observed_head = if same_head?, do: nil, else: status["head_sha"]
      publication = mark_observed_head!(publication, observed_head, now)
      checks = check_attributes(status, same_head?)

      if status["state"] == "open" and past_deadline?(followup, now),
        do: expire(followup, publication, status, checks, now),
        else: observe_status(followup, publication, status, checks, same_head?, now)
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  # GitHub already shows closure on the PR and in its review threads. Save
  # the outcome without queuing a reply there, even when the head changed.
  # A repeated observation must never fall through to a checks wakeup.
  defp observe_status(
         followup,
         publication,
         %{"state" => "closed", "merged" => false} = status,
         checks,
         _same_head?,
         now
       ) do
    notice =
      unless followup.pr_state == :closed or Store.on_published_pull?(publication) do
        {:closed, :stopped, "PR ##{publication.pull_request_number} was closed without merging."}
      end

    attributes = Map.merge(checks, %{pr_state: :closed, merge_sha: nil, merged_at: nil})
    transition_poll(followup, publication, status, attributes, notice, @far_future, now)
  end

  defp observe_status(followup, publication, status, checks, true, now),
    do: poll_transition(followup, publication, status, checks, now)

  defp observe_status(followup, publication, status, checks, false, now) do
    {attributes, transition} = changed_head_transition(status)
    attributes = Map.merge(attributes, checks)
    next_poll_at = next_check(attributes.pr_state, now)
    transition_poll(followup, publication, status, attributes, transition, next_poll_at, now)
  end

  defp check_attributes(status, true) do
    %{
      checks_state: status["checks_state"],
      checks_total: status["checks_total"],
      checks_passed: status["checks_passed"],
      checks_failed: status["checks_failed"],
      checks_url: status["checks_url"]
    }
  end

  defp check_attributes(_status, false) do
    %{
      checks_state: :unknown,
      checks_total: 0,
      checks_passed: 0,
      checks_failed: 0,
      checks_url: nil
    }
  end

  defp changed_head_transition(%{"merged" => true} = status) do
    {%{
       pr_state: :merged,
       merge_sha: status["merge_sha"],
       merged_at: parse_optional_datetime!(status["merged_at"])
     }, {:merged, :succeeded, "GitHub merged the pull request after its head changed."}}
  end

  defp changed_head_transition(%{"state" => "open"}) do
    {%{pr_state: :stale},
     {:status, :failed,
      "The pull request head changed. Verification paused for the new revision."}}
  end

  # A poll GitHub did not answer is due again after the delay. The deadline
  # was checked only after a poll that worked, so a renamed or transferred
  # repository, a removed App or publication turned off polled every two
  # minutes forever (2026-10-04 review).
  defp defer_poll_locked(publication_ref, lease_ref, delay_seconds, reason) do
    case Leases.fetch_and_lock_poll(publication_ref, lease_ref) do
      {:ok, followup, publication, now} ->
        if past_deadline?(followup, now) do
          observation = %{
            "error" => ErrorDetail.detail(reason),
            "head_sha" => publication.commit_sha
          }

          expire(followup, publication, observation, %{}, now)
        else
          Store.update_followup!(
            followup,
            %{
              failure_count: followup.failure_count + 1,
              last_error: ErrorDetail.detail(reason),
              lease_expires_at: nil,
              lease_owner: nil,
              lease_ref: nil,
              next_poll_at: DateTime.add(now, delay_seconds, :second)
            },
            now
          )
        end

      {:error, reason} ->
        Repo.rollback(reason)
    end
  end

  defp past_deadline?(followup, now), do: DateTime.compare(now, followup.deadline_at) != :lt

  defp expire(followup, publication, observation, attributes, now) do
    attributes = Map.put(attributes, :pr_state, :expired)

    transition =
      if followup.pr_state != :expired,
        do: {:deadline, :failed, "Automatic pull-request tracking reached its hard deadline."}

    transition_poll(
      followup,
      publication,
      observation,
      attributes,
      transition,
      @far_future,
      now
    )
  end

  defp exact_status(publication, status) do
    expected_branch = String.replace_prefix(publication.branch_ref || "", "refs/heads/", "")

    if status["number"] == publication.pull_request_number and
         status["url"] == publication.pull_request_url and status["head_ref"] == expected_branch,
       do: :ok,
       else: {:error, :publication_lifecycle_identity_mismatch}
  end

  defp mark_observed_head!(%{expected_remote_head_sha: head} = publication, head, _now),
    do: publication

  defp mark_observed_head!(publication, observed_head_sha, now) do
    publication
    |> Publication.Changeset.update(%{
      expected_remote_head_sha: observed_head_sha,
      updated_at: now
    })
    |> Repo.update!()
    |> tap(&Custody.broadcast_publication_updated/1)
  end

  defp poll_transition(followup, publication, status, checks, now) do
    pr_state = if status["merged"], do: :merged, else: :open

    attributes =
      Map.merge(checks, %{
        merge_sha: status["merge_sha"],
        merged_at: parse_optional_datetime!(status["merged_at"]),
        pr_state: pr_state
      })

    transition =
      if pr_state == :merged and past_deadline?(followup, now),
        do: {:merged, :succeeded, "GitHub merged the pull request."},
        else: transition(followup, publication, status, pr_state)

    transition_poll(
      followup,
      publication,
      status,
      attributes,
      transition,
      next_check(pr_state, now),
      now
    )
  end

  defp next_check(state, now) when state in [:open, :stale],
    do: DateTime.add(now, @recheck_seconds, :second)

  defp next_check(_pr_state, _now), do: @far_future

  # --- the lifecycle event it means -----------------------------------------

  defp transition(followup, publication, _status, :merged) when followup.pr_state != :merged do
    {:merged, :succeeded,
     "#{subject(publication)} was merged. I'll continue the task's remaining verification and wait for deployment or access if it is not ready yet."}
  end

  defp transition(%{checks_state: old}, publication, %{"checks_state" => "failing"}, _pr)
       when old != :failing do
    {:checks, :failed,
     "GitHub checks are failing for #{checks_target(publication)}. See the Checks tab for details."}
  end

  defp transition(%{checks_state: old}, publication, %{"checks_state" => "passing"} = status, _pr)
       when old != :passing do
    {:checks, :succeeded,
     "GitHub checks passed for #{checks_target(publication)} (#{status["checks_passed"]} of #{status["checks_total"]})."}
  end

  defp transition(_followup, _publication, _status, _pr_state), do: nil

  defp subject(publication) do
    if Store.on_published_pull?(publication),
      do: "This PR",
      else: "Draft PR ##{publication.pull_request_number}"
  end

  defp checks_target(publication) do
    if Store.on_published_pull?(publication),
      do: "this PR",
      else: "PR ##{publication.pull_request_number}"
  end

  # A merge can unblock the task's original verification, such as checking
  # diagnostic access after its IAM change. It grants no deploy or mutation
  # authority. The lifecycle key makes each transition one wakeup.
  defp lifecycle_wakeup?(:checks, :failed), do: true
  defp lifecycle_wakeup?(:checks, :succeeded), do: true
  defp lifecycle_wakeup?(:merged, :succeeded), do: true
  defp lifecycle_wakeup?(_kind, _state), do: false

  defp transition_poll(followup, publication, status, attributes, transition, next_poll_at, now) do
    attributes =
      Map.merge(attributes, %{
        failure_count: 0,
        last_error: nil,
        lease_expires_at: nil,
        lease_owner: nil,
        lease_ref: nil,
        next_poll_at: next_poll_at
      })

    {attributes, event} =
      case transition do
        {kind, state, summary} ->
          key =
            Store.lifecycle_key([
              publication.id,
              Atom.to_string(kind),
              Atom.to_string(state),
              status["head_sha"],
              status["merge_sha"] || ""
            ])

          event =
            Store.lifecycle_event(publication, %{
              key: key,
              kind: kind,
              observation: status,
              occurred_at: now,
              source: nil,
              state: state,
              summary: summary,
              wakeup?:
                status["head_sha"] == publication.commit_sha and not past_deadline?(followup, now) and
                  lifecycle_wakeup?(kind, state)
            })

          {Map.put(attributes, :last_event_key, key), event}

        nil ->
          {attributes, nil}
      end

    updated = Store.update_followup!(followup, attributes, now)
    if event, do: Store.insert_lifecycle_event!(event)
    updated
  end

  defp parse_optional_datetime!(nil), do: nil

  defp parse_optional_datetime!(value) do
    {:ok, datetime} = UTCDateTime.parse(value)
    datetime
  end

  # --- the wait for a woken task --------------------------------------------

  defp reconcile_verification_locked(publication_ref, lease_ref, interval_seconds) do
    with {:ok, followup, _publication, now} <-
           Leases.fetch_and_lock_poll(publication_ref, lease_ref),
         true <- verification_pending?(followup) do
      Store.update_followup!(
        followup,
        wait_attributes(followup, woken_turn(followup, now), now, interval_seconds),
        now
      )
    else
      false -> Repo.rollback(:publication_verification_not_pending)
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp verification_pending?(followup) do
    is_binary(followup.verification_event_ref) and is_integer(followup.verification_sequence)
  end

  # Where the turn the wakeup handed the task to stands: it accepted a result
  # for the wakeup, it is still working on it, or it ended another way. A newer
  # turn took the task (as one does when the wakeup found the task busy), the
  # task was cancelled, the turn was blocked, or it has held the task longer
  # than Coop lets a turn run.
  defp woken_turn(followup, now) do
    cond do
      verification_recorded?(followup) -> :finished
      still_working?(followup, now) -> :working
      verification_recorded?(followup) -> :finished
      true -> :ended
    end
  end

  defp still_working?(followup, now) do
    case Repo.fetch(Episodes.Episode.Query.by_id(followup.episode_id)) do
      {:ok, %Episodes.Episode{state: :working} = episode} ->
        within_wait?(followup, now) and
          (verification_queued?(episode, followup) or
             (episode.owner_kind == :turn and
                episode.owner_ref == followup.verification_turn_ref and
                Work.Custody.turn_in_progress?(followup.episode_id, episode.owner_ref)))

      _other ->
        false
    end
  end

  defp verification_queued?(episode, %Followup{pr_state: :merged} = followup) do
    event =
      followup.episode_id
      |> Episodes.Event.Query.by_episode_id()
      |> Episodes.Event.Query.at_sequence(followup.verification_sequence)
      |> Repo.peek()

    not is_nil(event) and
      (event.dedupe_key in episode.queued_input_refs or
         (event.dedupe_key in episode.active_input_refs and episode.owner_kind == :turn and
            Work.Custody.turn_in_progress?(episode.id, episode.owner_ref)))
  end

  defp verification_queued?(_episode, _followup), do: false

  # Counted from when the wakeup was admitted into the task.
  defp within_wait?(followup, now) do
    admitted_at =
      followup.episode_id
      |> Episodes.Event.Query.by_episode_id()
      |> Episodes.Event.Query.at_sequence(followup.verification_sequence)
      |> Episodes.Event.Query.select_inserted_at()
      |> Repo.one()

    is_struct(admitted_at, DateTime) and DateTime.diff(now, admitted_at) < @task_wait_seconds
  end

  defp verification_recorded?(followup) do
    refs = verification_consumers(followup)

    Enum.any?(refs, fn turn_ref ->
      followup.episode_id
      |> Episodes.Event.Query.by_episode_id()
      |> Episodes.Event.Query.after_sequence(followup.verification_sequence)
      |> Episodes.Event.Query.accepted_for_turn(turn_ref)
      |> Repo.exists?()
    end)
  end

  defp verification_consumers(%Followup{pr_state: :merged} = followup) do
    event =
      followup.episode_id
      |> Episodes.Event.Query.by_episode_id()
      |> Episodes.Event.Query.at_sequence(followup.verification_sequence)
      |> Repo.peek()

    selected =
      if event do
        followup.episode_id
        |> Work.Turn.Query.by_episode_id()
        |> Work.Turn.Query.selected_input(event.dedupe_key)
        |> Repo.all()
        |> Enum.map(& &1.turn_ref)
      else
        []
      end

    Enum.uniq([followup.verification_turn_ref | selected])
  end

  defp verification_consumers(followup), do: [followup.verification_turn_ref]

  defp wait_attributes(_followup, :working, now, interval_seconds),
    do: released(%{next_poll_at: DateTime.add(now, interval_seconds, :second)})

  defp wait_attributes(followup, :finished, now, _interval_seconds),
    do: released(%{next_poll_at: after_wait(followup, now), verified_at: now})

  defp wait_attributes(followup, :ended, now, _interval_seconds) do
    released(%{
      next_poll_at: after_wait(followup, now),
      verification_event_ref: nil,
      verification_sequence: nil,
      verification_turn_ref: nil
    })
  end

  defp released(attributes),
    do: Map.merge(attributes, %{lease_expires_at: nil, lease_owner: nil, lease_ref: nil})

  # GitHub was not asked during the wait, so an open pull request is checked at
  # once: a webhook that came meanwhile gets its check, and the timer resumes
  # from there.
  defp after_wait(%{pr_state: :open}, now), do: now
  defp after_wait(_followup, _now), do: @far_future
end
