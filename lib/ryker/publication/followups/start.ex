defmodule Ryker.Publication.Followups.Start do
  @moduledoc """
  What starts a follow-up: a publication going out arms one, or rearms it for
  the head it just published, recovery from a stale head or a conflict rearms
  it, and a person's check request or a GitHub webhook about its pull request
  makes the next poll due now.

  Ryker only checks the pull requests it opened, each on its own ten-minute
  timer while it is open (`Followups.Polls`), and never scans a repository. A
  webhook only makes that one check due now. Check events must match the
  reviewed head. A close event asks GitHub for the final state of the known
  pull request, including when a later head was merged.
  """
  alias Ryker.Publication.{Custody, Followup, Publication}
  alias Ryker.Publication.Followups.Store
  alias Ryker.Repo
  alias Ryker.Work

  @default_deadline_seconds 30 * 24 * 60 * 60

  def arm_published_in_transaction(%Publication{status: :published} = publication, now) do
    case Repo.peek(Work.Session.Query.by_id(publication.session_id)) do
      %Work.Session{publication_target: %{"kind" => "existing_pull_request"}} ->
        if publication.approval_ref == "host:publication:draft:#{publication.id}" and
             publication.review_document["gate"] == "none" and
             is_nil(publication.publication_receipt["target_observation"]),
           do: arm_owned_publication(publication, now),
           else: :ok

      _ordinary ->
        arm_owned_publication(publication, now)
    end
  end

  def arm_published_in_transaction(_publication, _now),
    do: Repo.rollback(:publication_not_delivered)

  defp arm_owned_publication(publication, now) do
    attributes = %{
      deadline_at: DateTime.add(now, @default_deadline_seconds, :second),
      episode_id: publication.episode_id,
      id: Repo.generate_id(),
      last_event_key: "baseline",
      next_poll_at: now,
      publication_id: publication.id
    }

    case Repo.fetch(Followup.Query.by_publication_id(publication.id)) do
      # Each generation publishes a new head, often to the same pull request,
      # and its checks are its own. The follow-up kept the previous head's
      # check state, so a new head failing the way the old one did woke
      # nothing (2026-10-04 review).
      {:ok, %Followup{} = followup} ->
        reset_followup!(followup, publication, now)

      {:error, :not_found} ->
        case Repo.insert(Followup.Changeset.insert(attributes)) do
          {:ok, %Followup{} = followup} ->
            Custody.broadcast_publication_updated(publication)
            followup

          {:error, changeset} ->
            Repo.rollback({:publication_followup_persistence_failed, changeset.errors})
        end
    end
  end

  def rearm_stale_in_transaction(%Publication{} = publication, now) do
    case fetch_and_lock_followup(publication) do
      {:ok, %Followup{pr_state: :stale} = followup} ->
        _followup = reset_followup!(followup, publication, now)
        :ok

      {:ok, %Followup{}} ->
        {:error, :publication_recovery_not_stale}

      {:error, :not_found} ->
        {:error, :publication_followup_not_found}
    end
  end

  defp fetch_and_lock_followup(publication) do
    publication.id
    |> Followup.Query.by_publication_id()
    |> Followup.Query.lock_for_update()
    |> Repo.fetch()
  end

  def rearm_conflict_in_transaction(%Publication{} = publication, now) do
    case fetch_and_lock_followup(publication) do
      {:ok, %Followup{} = followup} ->
        _followup = reset_followup!(followup, publication, now)
        :ok

      {:error, :not_found} when is_nil(publication.publication_receipt) ->
        :ok

      {:error, :not_found} ->
        {:error, :publication_followup_not_found}
    end
  end

  def nudge_github_event(repository, event_name, delivery_ref, payload)
      when is_binary(repository) and is_binary(event_name) and is_binary(delivery_ref) and
             is_map(payload) do
    with true <- event_name in ~w(check_run check_suite pull_request workflow_run),
         {:ok, number, head_sha} <- github_event_identity(event_name, payload) do
      {states, head_sha} = poll_scope(event_name, payload, head_sha)
      Store.transaction(fn -> nudge_github_locked(repository, number, head_sha, states) end)
    else
      false -> {:ok, :ignored}
      {:error, _reason} -> {:ok, :ignored}
    end
  end

  def nudge_github_event(_repository, _event_name, _delivery_ref, _payload), do: {:ok, :ignored}

  # --- arming ---------------------------------------------------------------

  defp reset_followup!(followup, publication, now) do
    Store.update_followup!(
      followup,
      %{
        checks_failed: 0,
        checks_passed: 0,
        checks_state: :unknown,
        checks_total: 0,
        checks_url: nil,
        deadline_at: DateTime.add(now, @default_deadline_seconds, :second),
        failure_count: 0,
        last_error: nil,
        last_event_key: "baseline:#{String.slice(publication.commit_sha || "pending", 0, 64)}",
        lease_expires_at: nil,
        lease_owner: nil,
        lease_ref: nil,
        merge_sha: nil,
        merged_at: nil,
        next_poll_at: now,
        pr_state: :open,
        verification_event_ref: nil,
        verification_sequence: nil,
        verification_turn_ref: nil,
        verified_at: nil
      },
      now
    )
  end

  # --- a GitHub webhook -----------------------------------------------------

  # A closed pull request was checked no more, so one a person reopened was
  # never tracked again (2026-10-04 review). GitHub announces the reopen with
  # the pull request open, and that makes its check due; the check finds it
  # open and resumes the timer.
  defp poll_scope(
         "pull_request",
         %{"action" => "reopened", "pull_request" => %{"state" => "open"}},
         _head
       ),
       do: {[:closed], nil}

  defp poll_scope(
         "pull_request",
         %{"action" => "closed", "pull_request" => %{"state" => "closed"}},
         _head
       ),
       do: {[:open, :stale, :expired], nil}

  defp poll_scope("pull_request", %{"pull_request" => %{"state" => "open"}}, head),
    do: {[:open, :closed], head}

  defp poll_scope(_event_name, _payload, head), do: {[:open], head}

  defp nudge_github_locked(repository, number, head_sha, states) do
    now = Repo.now!()

    query =
      repository
      |> Followup.Query.by_pull_request(number, states)
      |> Followup.Query.lock_for_update()

    case Repo.fetch(query) do
      {:error, :not_found} ->
        :ignored

      {:ok, followup} ->
        publication = Repo.fetch!(Publication.Query.by_id(followup.publication_id))

        if is_nil(head_sha) or head_sha == publication.commit_sha do
          Store.update_followup!(followup, %{next_poll_at: now}, now)
          :nudged
        else
          :ignored
        end
    end
  end

  defp github_event_identity("pull_request", %{"pull_request" => pull}) do
    github_pull_identity(pull)
  end

  defp github_event_identity(event, payload)
       when event in ~w(check_run check_suite workflow_run) do
    item = payload[event]

    with %{} <- item,
         [%{"number" => number} | _rest] <- item["pull_requests"],
         true <- is_integer(number) and number > 0 do
      {:ok, number, get_in(item, ["head_sha"]) || get_in(item, ["head_commit", "id"])}
    else
      _invalid -> {:error, :identity}
    end
  end

  defp github_event_identity(_event, _payload), do: {:error, :identity}

  defp github_pull_identity(%{"head" => %{"sha" => sha}, "number" => number})
       when is_integer(number) and number > 0 and is_binary(sha),
       do: {:ok, number, sha}

  defp github_pull_identity(_pull), do: {:error, :identity}
end
