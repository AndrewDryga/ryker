defmodule Ryker.GitHub.ReviewFollowup do
  @moduledoc "Re-review a changed PR head while this App's own change request is outstanding."
  alias Ryker.CanonicalJSON
  alias Ryker.Episodes
  alias Ryker.GitHub
  alias Ryker.GitObject
  alias Ryker.Ingress
  alias Ryker.Repo
  alias Ryker.StateTools
  alias Ryker.Work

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
            "payload" =>
              %{
                "action" => "created",
                "comment" => %{"body" => body, "in_reply_to_id" => parent},
                "pull_request" => %{
                  "state" => "open",
                  "number" => number,
                  "head" => %{"sha" => head}
                }
              } = payload
          }
        } = input,
        binding,
        lookup
      )
      when is_binary(body) and is_integer(parent) and parent > 0 do
    if "review" in binding.action_grants and GitObject.id?(head) do
      input = %{
        input
        | destination: %{input.destination | thread_ref: "github:#{binding.name}:pull:#{number}"}
      }

      if GitHub.ReviewResolutions.acceptance_reply?(payload),
        do: acceptance_request(input, number, head, payload["comment"]),
        else: fix_report_request(input, binding, lookup, number, head, body)
    else
      :none
    end
  end

  def reply_request(_input, _binding, _lookup), do: :none

  defp fix_report_request(input, binding, lookup, number, head, body) do
    with [commit] <-
           Regex.run(~r/\AFixed in ([0-9a-f]{7,40})(?:[.\s]|\z)/i, body, capture: :all_but_first),
         true <- String.starts_with?(head, String.downcase(commit)),
         false <- String.contains?(body, ["?", "@"]),
         {:ok, id} when is_integer(id) <- lookup.(binding, number, head) do
      {:ok, with_request(input, number, head, id)}
    else
      {:error, reason} -> {:error, reason}
      _other -> :none
    end
  end

  defp acceptance_request(input, number, head, %{"id" => reply, "in_reply_to_id" => finding}) do
    request =
      "A maintainer asked to accept finding #{finding} in PR ##{number} at #{head}. Read the original finding and current review. Use submit_github_review with comment_id #{finding} and acceptance_comment_id #{reply} in resolved_findings. Leave other blockers open unless verified. Use accept_fixes with the current change request's review_id only when all blockers have been addressed."

    {:ok,
     %{
       input
       | content: Map.merge(input.content, %{"review_acceptance" => true, "request" => request})
     }}
  end

  defp with_request(input, number, head, id) do
    request =
      "Re-review PR ##{number} at #{head}. Check what changed since review #{id} and verify every open blocker. Use submit_github_review with resolved_findings for earlier threads you verified on this head. If all blockers are addressed, use accept_fixes with review_id #{id}. If blockers remain, request_changes. Distinguish code findings from pending or failed CI."

    %{input | content: Map.merge(input.content, %{"request" => request, "prior_review_id" => id})}
  end

  @doc "Groups authorized requests for the same PR revision while preserving their event identity."
  def coalesce(%{content: %{"review_acceptance" => true}} = input, :review_request),
    do: {input, false}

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

  @doc "Reads the App's published review for the requested head before starting model work."
  def verdict(client, binding, number, head) do
    client = %{client | ryker_actor_id: binding.ryker_actor_id}

    case GitHub.Client.get_pull_request(client, binding.repository_full_name, number) do
      {:ok, %{"head_sha" => ^head, "state" => "open"}} ->
        GitHub.Client.Comments.find_native_review(
          client,
          binding.repository_full_name,
          number,
          head
        )

      {:ok, %{"state" => "closed"}} ->
        :closed

      {:ok, _changed} ->
        :stale_head

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "An explicit label may recover an unfinished review without duplicating one in flight."
  def record_label(input, settings) do
    Repo.transaction(fn ->
      with {:ok, receipt} <- Ingress.Inbox.record(input, settings),
           {:ok, result} <- retry_label(input, settings, receipt),
           :ok <- remember_rearm(input, result) do
        result
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp remember_rearm(input, %{status: :rearmed}), do: GitHub.Events.remember_review_rearm(input)
  defp remember_rearm(_input, _receipt), do: :ok

  defp retry_label(
         %{event_ref: event_ref},
         _settings,
         %{entry: %{event_ref: event_ref}} = receipt
       ),
       do: {:ok, receipt}

  defp retry_label(input, settings, %{status: :duplicate}) do
    with {:ok, entry} <- fetch_latest_request(input) do
      if GitHub.Events.review_rearmed?(input),
        do: {:ok, %{entry: entry, status: :rearmed}},
        else: retry_request(entry, input, settings)
    end
  end

  defp fetch_latest_request(input) do
    input
    |> Ingress.Inbox.Entry.Query.revisions_of()
    |> Ingress.Inbox.Entry.Query.ordered_by_recent()
    |> Ingress.Inbox.Entry.Query.limit_to(1)
    |> Ingress.Inbox.Entry.Query.lock_for_update()
    |> Repo.fetch()
  end

  defp retry_request(%{status: :blocked} = entry, _input, _settings) do
    with {:ok, entry} <- Ingress.Inbox.rearm(Ingress.Inbox.ref(entry)) do
      {:ok, %{entry: entry, status: :rearmed}}
    end
  end

  defp retry_request(%{status: :pending} = entry, _input, _settings), do: in_progress(entry)

  defp retry_request(entry, input, settings) do
    case fetch_episode(entry.episode_id) do
      {:ok, %{state: :working, owner_kind: :turn} = episode} ->
        retry_turn(episode, entry, input, settings)

      {:ok, %{state: :working}} ->
        in_progress(entry)

      _finished ->
        record_new_attempt(entry, input, settings)
    end
  end

  defp fetch_episode(nil), do: {:error, :not_found}
  defp fetch_episode(id), do: Repo.fetch(Episodes.Episode.Query.by_id(id))

  defp retry_turn(episode, entry, input, settings) do
    turn =
      Work.Turn.Query.by_episode_id(episode.id) |> Work.Turn.Query.by_turn_ref(episode.owner_ref)

    case Repo.fetch(turn) do
      {:ok, %{status: :blocked} = turn} ->
        retry_blocked_turn(episode, turn, entry, input, settings)

      _in_flight ->
        in_progress(entry)
    end
  end

  defp retry_blocked_turn(episode, turn, entry, input, settings) do
    with {:ok, current} <- Episodes.fetch_and_lock_current_in_transaction(episode.key),
         true <- current.owner_ref == turn.turn_ref and review_only?(current, turn, entry),
         {:ok, %{workspace_task: nil}} <- Repo.fetch(Work.Session.Query.by_id(turn.session_id)),
         expected <- Work.Custody.recovery_fingerprint(turn),
         {:ok, _episode} <- Work.Custody.retry_blocked(episode.key, expected) do
      {:ok, %{entry: entry, status: :rearmed}}
    else
      {:error, :work_recovery_changed} -> in_progress(entry)
      {:error, reason} -> {:error, reason}
      _mixed_work -> record_new_attempt(entry, input, settings)
    end
  end

  defp review_only?(%{queued_input_refs: [], active_input_refs: [ref]} = episode, turn, entry) do
    expected = entry.event_ref

    case Episodes.active_input_events(episode) do
      [%{payload: %{"payload" => %{"event_ref" => ^expected}}}] ->
        (turn.selected_input_refs || []) in [[], [ref]]

      _other ->
        false
    end
  end

  defp review_only?(_episode, _turn, _entry), do: false

  defp record_new_attempt(entry, input, settings),
    do: Ingress.Inbox.record(%{input | revision: entry.revision + 1}, settings)

  defp in_progress(entry), do: {:ok, %{entry: entry, status: :duplicate, label_in_progress: true}}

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
