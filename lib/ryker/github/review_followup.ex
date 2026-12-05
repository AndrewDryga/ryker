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
      databaseId
      pullRequest(number: $number) {
        state headRefOid
        reviews(last: 1, author: $author, states: [APPROVED, CHANGES_REQUESTED, DISMISSED]) {
          nodes { fullDatabaseId state author { ... on Bot { databaseId } } commit { oid } }
        }
      }
    }
  }
  """

  def outstanding(client, binding, login, number, head) do
    with {:ok, %{"pullRequest" => pull}} <- read_review(client, binding, login, number) do
      outstanding_review(pull, binding.ryker_actor_id, head)
    end
  end

  @doc "The App's native verdict on a newer, still-open PR head."
  def superseding_verdict(client, binding, login, number, frozen_head) do
    case read_review(client, binding, login, number) do
      {:ok, %{"databaseId" => id, "pullRequest" => pull}} when id == binding.repository_id ->
        current_review(pull, binding.ryker_actor_id, frozen_head)

      _unavailable ->
        {:error, :github_unavailable}
    end
  end

  defp read_review(client, binding, login, number) do
    [owner, name] = String.split(binding.repository_full_name, "/")
    vars = %{"owner" => owner, "name" => name, "number" => number, "author" => login <> "[bot]"}

    case GitHub.GraphQL.request(client.http, @query, vars, requester: client.requester) do
      {:ok, %{"repository" => %{"pullRequest" => _pull} = repository}} -> {:ok, repository}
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
                 "fullDatabaseId" => id,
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
       when old != head do
    if GitObject.id?(old), do: review_id(id), else: {:error, :github_unavailable}
  end

  defp outstanding_review(
         %{"state" => _, "headRefOid" => _, "reviews" => %{"nodes" => nodes}},
         _,
         _
       )
       when is_list(nodes), do: {:ok, nil}

  defp outstanding_review(_, _, _), do: {:error, :github_unavailable}

  defp current_review(
         %{
           "state" => "OPEN",
           "headRefOid" => head,
           "reviews" => %{
             "nodes" => [
               %{
                 "fullDatabaseId" => id,
                 "state" => state,
                 "author" => %{"databaseId" => actor},
                 "commit" => %{"oid" => head}
               }
             ]
           }
         },
         actor,
         frozen_head
       )
       when head != frozen_head and state in ["APPROVED", "CHANGES_REQUESTED"] do
    with {:ok, id} <- review_id(id), true <- GitObject.id?(head) do
      {:ok, %{"review_id" => id, "head_sha" => head, "state" => state}}
    else
      _invalid -> {:error, :github_unavailable}
    end
  end

  defp current_review(%{"state" => _, "headRefOid" => _, "reviews" => %{"nodes" => nodes}}, _, _)
       when is_list(nodes), do: {:ok, nil}

  defp current_review(_, _, _), do: {:error, :github_unavailable}

  defp review_id(id) when is_integer(id) and id > 0, do: {:ok, id}

  defp review_id(id) when is_binary(id) do
    case Integer.parse(id) do
      {value, ""} when value > 0 -> {:ok, value}
      _invalid -> {:error, :github_unavailable}
    end
  end

  defp review_id(_id), do: {:error, :github_unavailable}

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
      {:ok, with_request(input, number, head, id)}
    else
      {:error, reason} -> {:error, reason}
      _none -> :none
    end
  end

  def request(_input, _binding, _lookup), do: :none

  @doc "A routine fix report in the App's own thread can join the review of that commit."
  def reply_request(
        %{
          content: %{
            "event_name" => "pull_request_review_comment",
            "payload" => %{
              "action" => "created",
              "comment" => %{"body" => body},
              "pull_request" => %{
                "state" => "open",
                "number" => number,
                "head" => %{"sha" => head}
              }
            }
          }
        } = input,
        binding,
        lookup
      )
      when is_binary(body) do
    with true <- "review" in binding.action_grants and GitObject.id?(head),
         [commit] <-
           Regex.run(~r/\AFixed in ([0-9a-f]{7,40})(?:[.\s]|\z)/i, body, capture: :all_but_first),
         true <- String.starts_with?(head, String.downcase(commit)),
         false <- String.contains?(body, ["?", "@"]),
         {:ok, id} when is_integer(id) <- lookup.(binding, number, head) do
      target = %{input.destination | thread_ref: "github:#{binding.name}:pull:#{number}"}
      {:ok, with_request(%{input | destination: target}, number, head, id)}
    else
      {:error, reason} -> {:error, reason}
      _other -> :none
    end
  end

  def reply_request(_input, _binding, _lookup), do: :none

  defp with_request(input, number, head, id) do
    request =
      "Re-review PR ##{number} at #{head} against your earlier change request #{id} and the updated diff. Post one PR-level verdict with submit_github_review. If ready, use accept_fixes with review_id #{id}. If blockers remain, request_changes. Distinguish code findings from pending or failed CI."

    %{input | content: Map.merge(input.content, %{"request" => request, "prior_review_id" => id})}
  end

  @doc "Groups authorized requests for the same PR revision while preserving their event identity."
  def coalesce(
        %{
          content: %{
            "payload" => %{"pull_request" => %{"number" => number, "head" => %{"sha" => head}}}
          }
        } = input,
        :review_request
      ) do
    if GitObject.id?(head) do
      identity = CanonicalJSON.digest([input.destination.conversation_ref, number, head])

      {%{input | event_kind: :event, native_input_id: "github-review:" <> identity, revision: 1},
       true}
    else
      {input, false}
    end
  end

  def coalesce(input, _reason), do: {input, false}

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
         "Ryker needs a recorded native verdict for PR ##{number} at #{head}. Use submit_github_review with #{action} if ready or request_changes for remaining blockers. If the head changed or GitHub refused the action, report the blocker and keep a durable wait for the outstanding decision."
       ]}
    end
  end

  defp missing_verdict(_input, _input_ref, _episode, _turn), do: nil
end
