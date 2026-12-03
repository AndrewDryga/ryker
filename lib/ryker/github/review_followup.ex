defmodule Ryker.GitHub.ReviewFollowup do
  @moduledoc "Re-review a changed PR head while this App's own change request is outstanding."
  alias Ryker.CanonicalJSON
  alias Ryker.Episodes
  alias Ryker.GitHub
  alias Ryker.GitObject
  alias Ryker.StateTools

  @query """
  query RykerOutstandingReview($owner: String!, $name: String!, $number: Int!, $author: String!) {
    repository(owner: $owner, name: $name) {
      pullRequest(number: $number) {
        state headRefOid
        reviews(last: 1, author: $author, states: [APPROVED, CHANGES_REQUESTED, DISMISSED]) {
          nodes { databaseId state author { ... on Bot { databaseId } } commit { oid } }
        }
      }
    }
  }
  """

  def outstanding(client, binding, login, number, head) do
    [owner, name] = String.split(binding.repository_full_name, "/")
    vars = %{"owner" => owner, "name" => name, "number" => number, "author" => login <> "[bot]"}
    actor = binding.ryker_actor_id

    case GitHub.GraphQL.request(client.http, @query, vars, requester: client.requester) do
      {:ok, %{"repository" => %{"pullRequest" => pull}}} -> outstanding_review(pull, actor, head)
      _unavailable -> {:error, :github_unavailable}
    end
  end

  defp outstanding_review(
         %{
           "state" => "OPEN",
           "headRefOid" => head,
           "reviews" => %{
             "nodes" => [
               %{
                 "databaseId" => id,
                 "state" => "CHANGES_REQUESTED",
                 "author" => %{"databaseId" => actor},
                 "commit" => %{"oid" => old}
               }
             ]
           }
         },
         actor,
         head
       )
       when is_integer(id) and id > 0 and old != head do
    if GitObject.id?(old), do: {:ok, id}, else: {:error, :github_unavailable}
  end

  defp outstanding_review(
         %{"state" => _, "headRefOid" => _, "reviews" => %{"nodes" => nodes}},
         _,
         _
       )
       when is_list(nodes), do: {:ok, nil}

  defp outstanding_review(_, _, _), do: {:error, :github_unavailable}

  def request(
        %{
          content:
            %{
              "event_name" => "pull_request",
              "payload" => %{
                "action" => action,
                "sender" => %{"type" => "User"},
                "pull_request" => %{
                  "state" => "open",
                  "number" => number,
                  "head" => %{"sha" => head}
                }
              }
            } = content
        } = input,
        binding,
        lookup
      ) do
    with true <-
           action == "synchronize" or
             GitHub.Input.review_requested?("pull_request", content["payload"], binding),
         true <- "review" in binding.action_grants and GitObject.id?(head),
         {:ok, id} when is_integer(id) <- lookup.(binding, number, head) do
      request =
        "Re-review PR ##{number} at #{head} against your earlier change request #{id} and the updated diff. Post one PR-level verdict with submit_github_review. If ready, use accept_fixes with review_id #{id}. If blockers remain, request_changes. Distinguish code findings from pending or failed CI."

      input = %{
        input
        | content: Map.merge(content, %{"request" => request, "prior_review_id" => id})
      }

      {:ok, identify(input, action, number, head, id)}
    else
      {:error, reason} -> {:error, reason}
      _none -> :none
    end
  end

  def request(_input, _binding, _lookup), do: :none

  defp identify(input, "synchronize", number, head, id) do
    identity = CanonicalJSON.digest([input.destination.conversation_ref, number, head, id])

    %{
      input
      | native_input_id: "github-item:" <> identity,
        event_ref: "github-review-followup:" <> identity,
        source_item_ref: "github:review_followup:" <> identity
    }
  end

  defp identify(input, _explicit, _, _, _), do: input

  @doc "A follow-up completes only with a native decision on its frozen PR revision."
  def before_complete(
        %{
          episode: %{destination_transport: "github", execution_mode: :live} = episode,
          turn: turn
        },
        :complete
      ) do
    episode
    |> Episodes.active_input_events()
    |> Enum.find_value(:ok, &missing_verdict(&1.payload["payload"], &1.dedupe_key, episode, turn))
  end

  def before_complete(_claim, _state), do: :ok

  defp missing_verdict(
         %{
           "source" => %{"kind" => "github"},
           "content" => %{
             "prior_review_id" => id,
             "payload" => %{"pull_request" => %{"number" => number, "head" => %{"sha" => head}}}
           }
         },
         input_ref,
         episode,
         turn
       ) do
    target = %{
      "number" => number,
      "head_sha" => head,
      "thread_ref" => episode.destination_thread_ref,
      "conversation_ref" => episode.destination_conversation_ref
    }

    unless StateTools.CallLog.review_verdict?(turn, target, id, input_ref) do
      action = if id, do: "accept_fixes with review_id #{id}", else: "approve"

      {:reject,
       [
         "Submit a native PR verdict on #{head}. Use #{action} if ready, or request_changes for remaining blockers. A comment alone cannot settle this review. If the revision changed or GitHub refused the action, report what happened and use a waiting outcome for the outstanding decision."
       ]}
    end
  end

  defp missing_verdict(_input, _input_ref, _episode, _turn), do: nil
end
