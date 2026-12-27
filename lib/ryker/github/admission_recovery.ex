defmodule Ryker.GitHub.AdmissionRecovery do
  @moduledoc "Checks stale host review requests before Work has an episode to recover."
  alias Ryker.Admission
  alias Ryker.Config
  alias Ryker.GitHub.{Binding, CommentActivity, Engagement, Input, ReviewFollowup, Target}
  alias Ryker.GitObject
  alias Ryker.Ingress
  alias Ryker.Operator
  alias Ryker.Repo

  @stale [
    "Ryker.Admission.conversation_active_episodes_changed",
    "Ryker.Admission.conversation_episode_count_changed"
  ]

  @doc "Only a current, authorized request may be rearmed. Missing proof leaves it blocked."
  def proof(entry) do
    with {:ok, binding, server, number, head} <- scope(entry),
         {:ok, %{"number" => ^number, "headRefOid" => current} = pull} <-
           server.admission_review.(binding, number, head),
         true <- GitObject.id?(current),
         {operation, observation} <- resolve(pull, entry, binding, server, head) do
      evidence =
        Map.merge(observation, %{
          "repository_id" => binding.repository_id,
          "actor_id" => binding.ryker_actor_id,
          "installation_id" => binding.installation_id,
          "number" => number,
          "requested_head" => head,
          "execution_generation" => entry.execution_generation,
          "context_fingerprint" => entry.admission_context_fingerprint,
          "head_sha" => current
        })

      %{admission: entry, binding: binding, operation: operation, evidence: evidence}
    else
      _unproven -> nil
    end
  end

  defp scope(
         %{
           native_input_id: "github-review:" <> _,
           engagement_receipt: %{"reason" => "review_request"},
           content: %{
             "payload" =>
               %{
                 "pull_request" => %{"number" => number, "head" => %{"sha" => head}},
                 "sender" => %{"type" => "User", "id" => actor}
               } = payload
           }
         } = entry
       ) do
    with true <- Operator.FailureDetail.origin(entry.last_error_detail) in @stale,
         true <- GitObject.id?(head) and entry.actor_ref == "github-user:#{actor}",
         %{server: %{bindings: bindings, admission_review: lookup} = server}
         when is_function(lookup, 3) <- Config.get_env(:github),
         %Binding{name: name, repository_id: id} = binding <- bindings[entry.source_ref],
         :ok <- Binding.authorize_payload(binding, payload),
         true <- "review" in binding.action_grants and requested?(entry.content, binding),
         {:ok, %{binding: ^name, repository_id: ^id, thread: %{kind: "pull", number: ^number}}} <-
           Target.destination(entry.destination_conversation_ref, entry.destination_thread_ref) do
      {:ok, binding, server, number, head}
    else
      _other -> :none
    end
  end

  defp scope(_entry), do: :none

  defp requested?(%{"event_name" => "pull_request", "payload" => payload}, binding) do
    payload["action"] == "synchronize" or
      Input.review_requested?("pull_request", payload, binding)
  end

  # An inline fix report can start a re-review before the push arrives.
  # Settle it only on a later closure or verdict. Never replay the comment.
  defp requested?(%{"prior_review_id" => id} = content, _binding)
       when is_integer(id) and id > 0, do: Input.fix_report?(content)

  defp requested?(_content, _binding), do: false

  defp resolve(%{"state" => state, "closedAt" => at}, entry, _binding, _server, _head)
       when state in ["CLOSED", "MERGED"] do
    if later?(at, entry), do: {:closed, %{"state" => state, "closed_at" => at}}
  end

  defp resolve(%{"state" => "OPEN"} = pull, entry, binding, server, head) do
    case ReviewFollowup.current_review(pull, binding.ryker_actor_id, nil) do
      {:ok, %{} = verdict} ->
        [review] = pull["reviews"]["nodes"]
        at = review["submittedAt"]
        if later?(at, entry), do: {:reviewed, Map.put(verdict, "submitted_at", at)}

      {:ok, nil} ->
        recheck(pull, entry, binding, server, head)

      {:error, _reason} ->
        nil
    end
  end

  defp resolve(_pull, _entry, _binding, _server, _head), do: nil

  defp later?(at, entry) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, time, _offset} -> DateTime.after?(time, entry.occurred_at)
      _invalid -> false
    end
  end

  defp later?(_at, _entry), do: false

  # A push rechecks an outstanding objection automatically. Only the
  # dismissal of that exact objection on a superseded push retires it.
  # Explicit review requests and inline reports have independent intent.
  defp recheck(
         %{
           "headRefOid" => current,
           "reviews" => %{
             "nodes" => [
               %{
                 "author" => %{"databaseId" => actor},
                 "fullDatabaseId" => id,
                 "state" => "DISMISSED"
               }
             ]
           }
         },
         %{
           content: %{
             "event_name" => "pull_request",
             "payload" => %{"action" => "synchronize"},
             "prior_review_id" => prior
           }
         },
         %{ryker_actor_id: actor},
         _server,
         head
       )
       when current != head and is_integer(prior) and prior > 0 do
    if id == prior or id == Integer.to_string(prior),
      do: {:dismissed, %{"review_id" => prior, "state" => "DISMISSED"}}
  end

  defp recheck(
         %{"headRefOid" => head, "number" => number, "isDraft" => false} = pull,
         %{content: %{"event_name" => "pull_request"}} = entry,
         binding,
         server,
         head
       ) do
    with %{repository_access: access, review_verdict: verdict}
         when is_function(access, 2) and is_function(verdict, 3) <- server,
         true <- still_requested?(entry.content, binding, pull),
         true <- available?(entry, binding),
         :ok <- access.(binding, entry.content["payload"]),
         :not_found <- verdict.(binding, number, head) do
      {:rearm, %{"state" => "OPEN", "action" => entry.content["payload"]["action"]}}
    else
      _unproven -> nil
    end
  end

  defp recheck(_pull, _entry, _binding, _server, _head), do: nil

  # The App consumes its own review label at intake. A native reviewer assignment
  # can instead be withdrawn on GitHub and must still name this App.
  defp still_requested?(
         %{"payload" => %{"action" => "review_requested"}} = content,
         binding,
         %{"reviewRequests" => %{"nodes" => requests}} = pull
       )
       when is_list(requests) do
    Enum.any?(
      requests,
      fn
        %{"requestedReviewer" => %{"databaseId" => id}} -> id == binding.ryker_actor_id
        _other -> false
      end
    ) and
      prior_matches?(content, binding, pull)
  end

  defp still_requested?(%{"payload" => %{"action" => "labeled"}} = content, binding, pull),
    do: prior_matches?(content, binding, pull)

  defp still_requested?(
         %{"payload" => %{"action" => "synchronize"}, "prior_review_id" => id} = content,
         binding,
         pull
       )
       when is_integer(id), do: prior_matches?(content, binding, pull)

  defp still_requested?(_content, _binding, _pull), do: false

  defp prior_matches?(%{"prior_review_id" => id}, binding, pull) when is_integer(id) do
    ReviewFollowup.outstanding_review(pull, binding.ryker_actor_id, pull["headRefOid"]) ==
      {:ok, id}
  end

  defp prior_matches?(_content, _binding, %{"reviews" => %{"nodes" => []}}), do: true
  defp prior_matches?(_content, _binding, _pull), do: false

  defp available?(entry, binding) do
    profile = Engagement.work_profile(:review_request, entry, binding, nil)

    active =
      CommentActivity.Query.active_review(
        binding.name,
        binding.repository_id,
        entry.native_input_id
      )

    previous =
      entry.id
      |> Ingress.InputCustodyTransition.Query.by_input_id()
      |> Ingress.InputCustodyTransition.Query.by_kinds([:rearmed])

    entry.work_profile == (profile && Ingress.WorkProfile.document(profile)) and
      not Repo.exists?(active) and not Repo.exists?(previous) and
      is_nil(Repo.one(Ingress.Inbox.Entry.Query.newest_later_revision(entry)))
  end

  @doc "Check the original stop and binding under lock inside the audit transaction."
  def settle(%{admission: entry, binding: binding, operation: operation}) do
    query =
      entry.id
      |> Ingress.Inbox.Entry.Query.by_id()
      |> Ingress.Inbox.Entry.Query.blocked_github_review(nil)
      |> Ingress.Inbox.Entry.Query.lock_for_update()

    with {:ok, ^entry} <- Repo.fetch(query),
         {:ok, ^binding, _, _, _} <- scope(entry),
         true <- operation != :rearm or available?(entry, binding) do
      apply_resolution(entry, operation)
    else
      _changed -> {:error, :review_changed}
    end
  end

  defp apply_resolution(entry, :rearm) do
    with {:ok, updated} <- Repo.update(Ingress.Inbox.Entry.Changeset.refresh_review(entry)) do
      Ingress.Inbox.record_transition_in_transaction(updated, :rearmed,
        owner_ref: "system:github-review-recovery"
      )

      {:ok, updated}
    end
  end

  defp apply_resolution(entry, operation) when operation in [:closed, :reviewed, :dismissed] do
    reason =
      case operation do
        :closed ->
          "The pull request closed before the review started."

        :dismissed ->
          "The pull request moved to a newer commit and the original change request was dismissed."

        :reviewed ->
          "Ryker has since reviewed the pull request's current commit."
      end

    decision = %Admission.Decision{
      action: :ignore,
      episode_ref: nil,
      relation: :unrelated,
      reason: reason,
      repository_source: nil,
      work_class: nil
    }

    ref = "host:github-review-settled:#{entry.id}"

    with {:ok, updated} <-
           Repo.update(Ingress.Inbox.Entry.Changeset.decide(entry, decision, ref, nil)) do
      Ingress.Inbox.broadcast_input_updated(updated)
      {:ok, updated}
    end
  end
end
