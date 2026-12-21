defmodule Ryker.GitHub.ReviewFindings do
  @moduledoc "Current, unresolved Ryker findings and the signed-in person's thumbs-ups."
  alias Ryker.CanonicalJSON
  alias Ryker.GitHub
  alias Ryker.GitHub.InertText
  alias Ryker.GitObject
  alias Ryker.Maps

  @blocking "**Blocking** — "
  @suggestion "**Suggestion** — "
  @severity_label ~r/^\s*(\*\*)?(?:blocking|suggestion)(\*\*)?\s*[:—–-](\*\*)?\s+/iu

  @query """
  query RykerReviewFindings($owner: String!, $name: String!, $number: Int!, $after: String) {
    repository(owner: $owner, name: $name) {
      pullRequest(number: $number) {
        headRefOid headRefName baseRefName state url
        repository { databaseId }
        headRepository { nameWithOwner databaseId }
        baseRepository { databaseId }
        reviewThreads(first: 100, after: $after) {
          pageInfo { hasNextPage endCursor }
          nodes {
            id isResolved isOutdated path line
            comments(first: 1) {
              nodes { fullDatabaseId body updatedAt url author { login ... on Bot { databaseId } }
                commit { oid } reactionGroups { content viewerHasReacted }
                pullRequestReview { fullDatabaseId state } }
            }
          }
        }
      }
    }
  }
  """

  @doc "Reads at most 500 threads; incomplete or changing snapshots are refused."
  def fetch(access, number, options) when is_integer(number) and number > 0 do
    [owner, name] = String.split(access.repository.github_repository, "/")
    variables = %{"owner" => owner, "name" => name, "number" => number, "after" => nil}
    bot_id = access.binding.ryker_actor_id

    with {:ok, pull, threads} <- pages(access.http, variables, nil, [], 5, options),
         "OPEN" <- pull["state"],
         true <- GitObject.id?(pull["headRefOid"]),
         true <- get_in(pull, ["repository", "databaseId"]) == access.binding.repository_id,
         true <- get_in(pull, ["headRepository", "databaseId"]) == access.binding.repository_id,
         true <- get_in(pull, ["baseRepository", "databaseId"]) == access.binding.repository_id,
         true <-
           get_in(pull, ["headRepository", "nameWithOwner"]) ==
             access.repository.github_repository do
      findings = Enum.flat_map(threads, &finding(&1, bot_id, pull["headRefOid"]))

      {:ok,
       %{
         pull: Map.drop(pull, ["reviewThreads"]),
         findings: findings,
         number: number,
         binding: access.binding.name,
         app_actor_id: bot_id,
         installation_id: access.binding.installation_id
       }}
    else
      {:error, reason} -> {:error, reason}
      _unavailable -> {:error, :pull_request_unavailable}
    end
  end

  def fetch(_access, _number, _options), do: {:error, :invalid_action_link}

  @doc "Renders the validated finding's severity before sending the native GitHub comment."
  def label(%{"severity" => severity, "body" => body} = comment) do
    prefix = if severity == "blocking", do: @blocking, else: @suggestion
    text = body |> without_label() |> InertText.inert()
    comment |> Map.delete("severity") |> Map.put("body", prefix <> text)
  end

  # Keep the opening bold marker when it belongs to the whole headline.
  defp without_label(body) do
    Regex.replace(@severity_label, body, fn
      _label, "**", "", "" -> "**"
      _label, _opening, _before_separator, _after_separator -> ""
    end)
  end

  @doc "Reads the App's own findings on a current open PR, including outdated lines."
  def for_followup(configured, number, head) do
    [owner, name] = String.split(configured.repository_full_name, "/")
    variables = %{"owner" => owner, "name" => name, "number" => number, "after" => nil}
    client = configured.client

    with {:ok, pull, threads} <-
           pages(client.http, variables, nil, [], 5, requester: client.requester),
         %{"state" => "OPEN", "headRefOid" => ^head} <- pull,
         true <- get_in(pull, ["repository", "databaseId"]) == configured.repository_id do
      findings = Enum.flat_map(threads, &followup_finding(&1, configured.ryker_actor_id, pull))
      {:ok, findings}
    else
      {:error, reason} -> {:error, reason}
      _changed -> {:error, :review_changed}
    end
  end

  defp followup_finding(
         %{
           "id" => thread,
           "isResolved" => resolved,
           "comments" => %{
             "nodes" => [
               %{
                 "fullDatabaseId" => database_id,
                 "author" => %{"databaseId" => actor},
                 "body" => body,
                 "updatedAt" => timestamp,
                 "commit" => %{"oid" => commit}
               } = comment
             ]
           }
         },
         actor,
         pull
       )
       when is_binary(thread) and is_boolean(resolved) and
              is_integer(actor) and is_binary(body) and is_binary(timestamp) do
    review = comment["pullRequestReview"] || %{}
    typed_blocker = String.starts_with?(body, @blocking)

    case GitHub.database_id(database_id) do
      nil ->
        []

      id ->
        [
          %{
            "thread_id" => thread,
            "comment_id" => id,
            "body" => body,
            "updated_at" => timestamp,
            "commit_sha" => commit,
            "base_ref" => pull["baseRefName"],
            "resolved" => resolved,
            "blocking" => blocks_review?(typed_blocker, review, body),
            "blocking_review_id" =>
              if(typed_blocker, do: GitHub.database_id(review["fullDatabaseId"]))
          }
        ]
    end
  end

  defp followup_finding(_thread, _app_actor_id, _pull), do: []

  defp blocks_review?(true, _review, _body), do: true

  defp blocks_review?(false, %{"state" => "CHANGES_REQUESTED"}, body),
    do: not String.starts_with?(body, @suggestion)

  defp blocks_review?(false, _review, _body), do: false

  @doc "Binds the displayed comment versions and head, without binding later reaction changes."
  def snapshot(review) do
    %{
      "binding" => review.binding,
      "number" => review.number,
      "target" => review.pull,
      "app_actor_id" => review.app_actor_id,
      "installation_id" => review.installation_id,
      "findings" => Enum.map(review.findings, &Map.drop(&1, ["selected"]))
    }
    |> CanonicalJSON.digest()
  end

  @doc "Only checkboxes from the unchanged displayed snapshot may become work."
  def select(review, expected, ids) when is_list(ids) and length(ids) in 1..20 do
    selected = Enum.filter(review.findings, &(&1["thread_id"] in ids))

    cond do
      snapshot(review) != expected -> {:error, :review_changed}
      length(selected) != length(Enum.uniq(ids)) -> {:error, :invalid_selection}
      true -> {:ok, Enum.map(selected, &Map.drop(&1, ["selected"]))}
    end
  end

  def select(_review, _expected, []), do: {:error, :empty_selection}
  def select(_review, _expected, _ids), do: {:error, :invalid_selection}

  @doc "The complete frozen comment version that a selected fix is allowed to address."
  def valid_finding?(finding) do
    Maps.exact_keys?(finding, ~w(thread_id comment_id body updated_at url path line)) and
      GitHub.id?(finding["comment_id"]) and is_integer(finding["line"]) and finding["line"] > 0 and
      Enum.all?(
        [{"thread_id", 256}, {"body", 12_000}, {"path", 1024}, {"updated_at", 64}, {"url", 2048}],
        fn {key, bound} ->
          bounded_text?(finding[key], bound)
        end
      ) and match?({:ok, _, _}, DateTime.from_iso8601(finding["updated_at"])) and
      match?({:ok, %URI{scheme: "https", userinfo: nil}}, URI.new(finding["url"]))
  end

  defp bounded_text?(value, bound) do
    is_binary(value) and String.valid?(value) and byte_size(value) in 1..bound and
      not String.contains?(value, <<0>>)
  end

  defp pages(_http, _variables, _pull, _threads, 0, _options),
    do: {:error, :too_many_review_threads}

  defp pages(http, variables, previous, threads, remaining, options) do
    with {:ok, %{"repository" => %{"pullRequest" => pull}}} <-
           GitHub.GraphQL.request(http, @query, variables, options),
         %{"reviewThreads" => %{"nodes" => nodes, "pageInfo" => page}} <- pull,
         true <- is_list(nodes),
         true <-
           is_nil(previous) or
             Map.drop(previous, ["reviewThreads"]) == Map.drop(pull, ["reviewThreads"]) do
      if page["hasNextPage"] == true do
        pages(
          http,
          %{variables | "after" => page["endCursor"]},
          pull,
          threads ++ nodes,
          remaining - 1,
          options
        )
      else
        {:ok, pull, threads ++ nodes}
      end
    else
      _unavailable -> {:error, :github_unavailable}
    end
  end

  defp finding(
         %{
           "isResolved" => false,
           "isOutdated" => false,
           "id" => id,
           "path" => path,
           "line" => line,
           "comments" => %{"nodes" => [comment]}
         },
         bot,
         head
       ) do
    if get_in(comment, ["author", "databaseId"]) == bot and not is_nil(bot) and
         get_in(comment, ["commit", "oid"]) == head do
      selected =
        Enum.any?(
          comment["reactionGroups"] || [],
          &(&1["content"] == "THUMBS_UP" and &1["viewerHasReacted"] == true)
        )

      finding = %{
        "thread_id" => id,
        "comment_id" => GitHub.database_id(comment["fullDatabaseId"]),
        "body" => comment["body"],
        "updated_at" => comment["updatedAt"],
        "url" => comment["url"],
        "path" => path,
        "line" => line
      }

      if valid_finding?(finding), do: [Map.put(finding, "selected", selected)], else: []
    else
      []
    end
  end

  defp finding(_thread, _bot, _head), do: []
end
