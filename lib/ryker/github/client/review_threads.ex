defmodule Ryker.GitHub.Client.ReviewThreads do
  @moduledoc "Resolve a selected, unchanged thread only on the published PR head."
  alias Ryker.GitHub
  alias Ryker.GitHub.GraphQL

  @query """
  query RykerSelectedThread($id: ID!) {
    node(id: $id) { ... on PullRequestReviewThread {
      id isResolved
      pullRequest { number headRefOid headRefName baseRefName state
        repository { databaseId } headRepository { databaseId } baseRepository { databaseId } }
      comments(first: 1) { nodes { fullDatabaseId body updatedAt
        author { ... on Bot { databaseId } } commit { oid } } }
    } }
  }
  """
  @resolve """
  mutation RykerResolveSelectedThread($id: ID!) {
    resolveReviewThread(input: {threadId: $id}) { thread { id isResolved } }
  }
  """

  def resolve(client, resolution_client, target, finding, commit) do
    resolve_thread(
      client,
      resolution_client,
      finding,
      commit,
      &exact_thread?(&1, target, finding, commit)
    )
  end

  def resolve_followup(configured, number, head, finding) do
    resolve_thread(
      configured.client,
      configured.resolution_client,
      finding,
      head,
      &exact_followup?(&1, configured, number, head, finding)
    )
  end

  defp exact_followup?(%{"pullRequest" => pull} = thread, configured, number, head, finding) do
    pull["number"] == number and pull["state"] == "OPEN" and pull["headRefOid"] == head and
      pull["baseRefName"] == finding["base_ref"] and
      get_in(pull, ["repository", "databaseId"]) == configured.repository_id and
      exact_root?(thread, finding, configured.ryker_actor_id, finding["commit_sha"])
  end

  defp exact_followup?(_thread, _configured, _number, _head, _finding), do: false

  defp resolve_thread(client, resolution_client, finding, commit, verify) do
    variables = %{"id" => finding["thread_id"]}

    with {:ok, %{"node" => %{} = thread}} <-
           GraphQL.request(client.http, @query, variables, requester: client.requester),
         true <- verify.(thread),
         {:ok, result} <- resolve_current(resolution_client, thread) do
      {:ok, Map.put(result, "commit_sha", commit)}
    else
      false -> {:error, :review_changed}
      {:error, reason} -> {:error, reason}
      _invalid -> {:error, :review_changed}
    end
  end

  defp exact_thread?(thread, target, finding, commit) do
    exact_root?(thread, finding, target["app_actor_id"], target["head_commit"]) and
      exact_pull?(thread["pullRequest"] || %{}, target, commit)
  end

  defp exact_root?(thread, finding, app_actor, root_commit) do
    case get_in(thread, ["comments", "nodes"]) do
      [comment] ->
        thread["id"] == finding["thread_id"] and
          GitHub.database_id(comment["fullDatabaseId"]) == finding["comment_id"] and
          comment["body"] == finding["body"] and comment["updatedAt"] == finding["updated_at"] and
          get_in(comment, ["author", "databaseId"]) == app_actor and
          get_in(comment, ["commit", "oid"]) == root_commit

      _missing ->
        false
    end
  end

  defp exact_pull?(pull, target, commit) do
    Map.take(pull, ~w(number state headRefOid headRefName baseRefName)) == %{
      "number" => target["number"],
      "state" => "OPEN",
      "headRefOid" => commit,
      "headRefName" => String.replace_prefix(target["head_ref"], "refs/heads/", ""),
      "baseRefName" => String.replace_prefix(target["base_ref"], "refs/heads/", "")
    } and
      Enum.all?(
        ~w(repository headRepository baseRepository),
        &(get_in(pull, [&1, "databaseId"]) == target["repository_id"])
      )
  end

  defp resolve_current(_client, %{"isResolved" => true, "id" => id}),
    do: {:ok, %{"thread_id" => id, "status" => "resolved"}}

  defp resolve_current(%{http: http, requester: requester}, %{"isResolved" => false, "id" => id}) do
    case GraphQL.request(http, @resolve, %{"id" => id}, requester: requester) do
      {:ok, %{"resolveReviewThread" => %{"thread" => %{"id" => ^id, "isResolved" => true}}}} ->
        {:ok, %{"thread_id" => id, "status" => "resolved"}}

      {:error, :github_forbidden} ->
        {:error, :thread_resolution_forbidden}

      _error ->
        {:error, :github_unavailable}
    end
  end

  defp resolve_current(nil, _thread), do: {:error, :not_configured}
  defp resolve_current(_client, _thread), do: {:error, :review_changed}
end
