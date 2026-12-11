defmodule Ryker.GitHub.Client.PullRequests do
  @moduledoc """
  Pull requests: the exact pull request with its check state, and a review
  published only while the head it was written against is still current.
  Coop's worker opens and updates pull-request content; the host can close its own.

  A pull request is handed on only in the shape Ryker records: typed author,
  exact refs and head SHA, a github.com pull URL, and a merge SHA and time
  exactly when it merged.
  """
  alias Ryker.GitHub
  alias Ryker.GitHub.Client.{Checks, Comments, Fields, Transport}
  alias Ryker.GitObject
  alias Ryker.UTCDateTime

  def get_pull_request(client, repository, number) do
    with :ok <- Fields.target(repository, number),
         {:ok, response} <-
           Transport.request(client, :get, "/repos/#{repository}/pulls/#{number}", nil) do
      case response do
        %{body: pull, status: 200} -> pull_request(pull)
        other -> Transport.error(other)
      end
    end
  end

  # The lifecycle document holds exactly its own fields
  # (`Ryker.Publication.LifecycleStatus`), so the pull request's author, which
  # other callers read, stays out of it.
  def get_publication_status(client, repository, number) do
    with {:ok, pull} <- get_pull_request(client, repository, number),
         {:ok, checks} <- Checks.summary(client, repository, pull["head_sha"]) do
      {:ok,
       pull
       |> Map.drop(["author_id", "author_type"])
       |> Map.merge(%{
         "checks_failed" => checks.failed,
         "checks_passed" => checks.passed,
         "checks_state" => checks.state,
         "checks_total" => checks.total,
         "checks_url" => "#{GitHub.web_url()}/#{repository}/pull/#{number}/checks"
       })}
    end
  end

  def close_own_pull_request(client, repository, number, actor_id) do
    with :ok <- Fields.target(repository, number),
         true <- GitHub.id?(actor_id) || {:error, :unauthorized},
         {:ok, pull} <- get_pull_request(client, repository, number),
         :ok <- owned_pull(pull, repository, number, actor_id) do
      close_pull(client, repository, number, actor_id, pull)
    end
  end

  defp close_pull(_client, _repository, _number, _actor_id, %{"state" => "closed"} = pull),
    do: {:ok, Map.take(pull, ~w(number state url))}

  defp close_pull(client, repository, number, actor_id, %{"state" => "open"}) do
    with {:ok, response} <-
           Transport.request(client, :patch, "/repos/#{repository}/pulls/#{number}", %{
             "state" => "closed"
           }) do
      closed_response(response, repository, number, actor_id)
    end
  end

  defp closed_response(%{body: body, status: 200}, repository, number, actor_id) do
    with {:ok, pull} <- pull_request(body),
         :ok <- owned_pull(pull, repository, number, actor_id),
         true <-
           pull["state"] == "closed" ||
             {:error, {:github_action_unavailable, :close_unconfirmed}} do
      {:ok, Map.take(pull, ~w(number state url))}
    end
  end

  defp closed_response(response, _repository, _number, _actor_id), do: Transport.error(response)

  defp owned_pull(pull, repository, number, actor_id) do
    cond do
      pull["number"] != number or
          pull["url"] != "#{GitHub.web_url()}/#{repository}/pull/#{number}" ->
        {:error, {:github_action_unavailable, :pull_request_identity}}

      pull["author_id"] != actor_id or pull["author_type"] != "Bot" ->
        {:error, {:github_action_unavailable, :not_owned}}

      pull["merged"] ->
        {:error, {:github_action_unavailable, :already_merged}}

      true ->
        :ok
    end
  end

  def submit_review(client, repository, number, head, event, body, comments) do
    with :ok <- Fields.target(repository, number),
         :ok <- Fields.sha(head),
         :ok <- Fields.text(body),
         :ok <- Fields.positive_id(client.ryker_actor_id) do
      # One Ryker writer per installation. Serialize posts and withdrawals
      # across Work turns without holding a database connection during HTTP.
      lock = {{__MODULE__, client.ryker_actor_id, String.downcase(repository), number}, self()}

      submit = fn -> submit_locked(client, repository, number, head, event, body, comments) end

      case :global.trans(lock, submit, [node()], 5) do
        :aborted -> {:error, {:github_action_unavailable, :review_busy}}
        result -> result
      end
    end
  end

  defp submit_locked(client, repository, number, head, {:approve_or_withdraw, id}, body, []) do
    approve_or_withdraw(client, repository, number, head, {:withdraw, id}, body)
  end

  defp submit_locked(
         client,
         repository,
         number,
         head,
         {:approve_or_withdraw, id, :accepted_limit},
         body,
         []
       ) do
    approve_or_withdraw(client, repository, number, head, {:withdraw, id, :accepted_limit}, body)
  end

  defp submit_locked(client, repository, number, head, {:withdraw, id}, body, []) do
    withdraw(client, repository, number, head, id, body, false)
  end

  defp submit_locked(client, repository, number, head, {:withdraw, id, :accepted_limit}, body, []) do
    withdraw(client, repository, number, head, id, body, true)
  end

  defp submit_locked(client, repository, number, head, event, body, comments)
       when event in ~w(COMMENT REQUEST_CHANGES APPROVE) do
    with {:ok, comments} <- review_comments(comments),
         existing when existing == :not_found or elem(existing, 0) == :ok <-
           Comments.find_native_review(client, repository, number, head),
         {:ok, pull} <-
           Transport.request(client, :get, "/repos/#{repository}/pulls/#{number}", nil),
         :ok <- current_pull_head(pull, head) do
      case reusable_verdict(existing, String.downcase(event)) do
        :not_found -> post_review(client, repository, number, head, event, body, comments)
        reused -> reused
      end
    end
  end

  defp submit_locked(_client, _repository, _number, _head, _event, _body, _comments),
    do: {:error, {:invalid_github_api_request, :review_event}}

  defp approve_or_withdraw(client, repository, number, head, withdrawal, body) do
    case submit_locked(client, repository, number, head, "APPROVE", body, []) do
      {:error, {:github_api_error, status, _}} when status in [403, 422] ->
        submit_locked(client, repository, number, head, withdrawal, body, [])

      result ->
        result
    end
  end

  defp withdraw(client, repository, number, head, id, body, accepted_limit?) do
    with :ok <- Fields.positive_id(id),
         path = "/repos/#{repository}/pulls/#{number}/reviews/#{id}",
         {:ok, review} <- Transport.request(client, :get, path, nil),
         {:ok, previous} <-
           own_change_request(review, client.ryker_actor_id, id, head, accepted_limit?),
         {:ok, pull} <-
           Transport.request(client, :get, "/repos/#{repository}/pulls/#{number}", nil),
         :ok <- current_pull_head(pull, head),
         true <- pull.body["state"] == "open" || {:error, :review_changed},
         :ok <- current_objection(client, repository, number, head, previous),
         {:ok, url} <- dismiss_review(client, path, previous, id, head, body),
         {:ok, current} <-
           withdrawal_verdict(client, repository, number, head, previous, body, url) do
      {:ok,
       Map.merge(current, %{
         "status" => "dismissed",
         "dismissed_review_id" => id,
         "verified_head" => head
       })}
    end
  end

  defp current_objection(client, repository, number, head, %{"commit_id" => head, "id" => id}) do
    case Comments.find_native_review(client, repository, number, head) do
      {:ok, %{"review_id" => ^id, "status" => status}}
      when status in ["request_changes", "dismissed"] ->
        :ok

      {:error, reason} ->
        {:error, reason}

      _changed ->
        {:error, :review_changed}
    end
  end

  defp current_objection(_client, _repository, _number, _head, _previous), do: :ok

  defp withdrawal_verdict(
         _client,
         _repository,
         _number,
         head,
         %{"commit_id" => head, "id" => id},
         _body,
         url
       ),
       do: {:ok, %{"commit_id" => head, "review_id" => id, "url" => url}}

  defp withdrawal_verdict(client, repository, number, head, _previous, body, _url) do
    case submit_locked(client, repository, number, head, "COMMENT", body, []) do
      {:ok, %{"status" => status} = review} when status != "request_changes" ->
        {:ok, Map.take(review, ~w(commit_id review_id url))}

      {:ok, _still_blocked} ->
        {:error, :review_blockers_open}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp reusable_verdict({:ok, %{"status" => status} = review}, event)
       when status == event or event == "comment",
       do: {:ok, review}

  defp reusable_verdict(_review, _event), do: :not_found

  defp post_review(client, repository, number, head_sha, event, body, comments) do
    body = body <> "\n\n" <> Comments.native_review_marker()

    with {:ok, response} <-
           Transport.request(client, :post, "/repos/#{repository}/pulls/#{number}/reviews", %{
             "body" => body,
             "comments" => comments,
             "commit_id" => head_sha,
             "event" => event
           }) do
      expected =
        %{
          "APPROVE" => "APPROVED",
          "REQUEST_CHANGES" => "CHANGES_REQUESTED",
          "COMMENT" => "COMMENTED"
        }[event]

      case response do
        %{
          status: status,
          body: %{"html_url" => url, "id" => id, "state" => ^expected, "commit_id" => ^head_sha}
        }
        when status in [200, 201] and is_integer(id) and id > 0 ->
          {:ok,
           %{
             "commit_id" => head_sha,
             "review_id" => id,
             "status" => String.downcase(event),
             "url" => url
           }}

        %{status: status} when status in [200, 201] ->
          {:error, {:github_protocol_error, :review_verdict}}

        other ->
          Transport.error(other)
      end
    end
  end

  defp own_change_request(
         %{
           status: 200,
           body:
             %{
               "id" => id,
               "state" => state,
               "user" => %{"type" => "Bot", "id" => actor},
               "commit_id" => old
             } = review
         },
         actor,
         id,
         head,
         accepted_limit?
       )
       when state in ["CHANGES_REQUESTED", "DISMISSED"] do
    if GitObject.id?(old) and (old != head or accepted_limit?),
      do: {:ok, review},
      else: {:error, :review_changed}
  end

  defp own_change_request(%{status: 200}, _, _, _, _), do: {:error, :review_changed}
  defp own_change_request(response, _, _, _, _), do: Transport.error(response)

  defp dismiss_review(_, _, %{"state" => "DISMISSED", "html_url" => url}, _, _, _), do: {:ok, url}

  defp dismiss_review(client, path, _review, id, head, body) do
    with {:ok, response} <-
           Transport.request(client, :put, path <> "/dismissals", %{
             "event" => "DISMISS",
             "message" => "Reviewed `#{head}`. " <> body
           }) do
      dismissal_response(response, id)
    end
  end

  defp dismissal_response(
         %{status: 200, body: %{"id" => id, "state" => "DISMISSED", "html_url" => url}},
         id
       ),
       do: {:ok, url}

  defp dismissal_response(%{status: 200}, _),
    do: {:error, {:github_protocol_error, :review_verdict}}

  defp dismissal_response(response, _) do
    case Transport.error(response) do
      {:error, {:github_api_error, status, _}} when status in [403, 422] ->
        {:error, :review_dismissal_forbidden}

      error ->
        error
    end
  end

  defp review_comments(comments) when is_list(comments) and length(comments) <= 20 do
    comments
    |> Enum.reduce_while({:ok, []}, fn comment, {:ok, prepared} ->
      case review_comment(comment) do
        {:ok, normalized} -> {:cont, {:ok, [normalized | prepared]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, prepared} -> {:ok, Enum.reverse(prepared)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp review_comments(_comments), do: {:error, {:invalid_github_api_request, :review_comments}}

  defp review_comment(%{"body" => body, "line" => line, "path" => path, "side" => side})
       when is_binary(body) and byte_size(body) in 1..12_000 and is_integer(line) and line > 0 and
              is_binary(path) and byte_size(path) in 1..1_024 and side in ["LEFT", "RIGHT"] do
    {:ok, %{"body" => body, "line" => line, "path" => path, "side" => side}}
  end

  defp review_comment(_comment), do: {:error, {:invalid_github_api_request, :review_comment}}

  defp current_pull_head(%{body: %{"head" => %{"sha" => head_sha}}, status: 200}, head_sha),
    do: :ok

  defp current_pull_head(%{status: 200}, _head_sha),
    do: {:error, {:github_action_unavailable, :stale_head}}

  defp current_pull_head(response, _head_sha), do: Transport.error(response)

  defp pull_request(
         %{
           "base" => %{"ref" => base_ref},
           "draft" => draft,
           "head" => %{"ref" => head_ref, "sha" => head_sha},
           "html_url" => url,
           "merged" => merged,
           "number" => number,
           "state" => state,
           "user" => %{"id" => author_id, "type" => author_type}
         } = pull
       ) do
    with true <- is_integer(number) and number > 0,
         true <- is_integer(author_id) and author_id > 0 and author_type in ["Bot", "User"],
         true <- is_boolean(draft) and is_boolean(merged),
         true <- state in ["open", "closed"],
         :ok <- Fields.ref_component(base_ref),
         :ok <- Fields.ref_component(head_ref),
         true <- GitObject.id?(head_sha),
         true <- github_pull_url?(url) do
      with {:ok, merge_sha, merged_at} <- merge_identity(pull) do
        {:ok,
         %{
           "author_id" => author_id,
           "author_type" => author_type,
           "base_ref" => base_ref,
           "draft" => draft,
           "head_ref" => head_ref,
           "head_sha" => head_sha,
           "merge_sha" => merge_sha,
           "merged" => merged,
           "merged_at" => merged_at,
           "number" => number,
           "state" => state,
           "url" => url
         }}
      end
    else
      false -> {:error, {:github_protocol_error, :pull_request}}
      {:error, _reason} -> {:error, {:github_protocol_error, :pull_request}}
    end
  end

  defp pull_request(_pull), do: {:error, {:github_protocol_error, :pull_request}}

  defp merge_identity(%{"merged" => true} = pull) do
    sha = pull["merge_commit_sha"]

    with true <- GitObject.id?(sha),
         {:ok, merged_at} <- github_datetime(pull["merged_at"]) do
      {:ok, sha, DateTime.to_iso8601(merged_at)}
    else
      _invalid -> {:error, {:github_protocol_error, :pull_request}}
    end
  end

  defp merge_identity(%{"merged" => false}), do: {:ok, nil, nil}

  defp github_datetime(value) do
    case UTCDateTime.parse(value || "") do
      {:ok, datetime} -> {:ok, datetime}
      _invalid -> {:error, :datetime}
    end
  end

  defp github_pull_url?(value) when is_binary(value) and byte_size(value) <= 2_048 do
    web_host = GitHub.web_host()

    case URI.new(value) do
      {:ok, %URI{scheme: "https", host: ^web_host, path: path}} ->
        is_binary(path) and
          Regex.match?(~r/\A\/[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+\/pull\/[1-9][0-9]*\z/, path)

      _invalid ->
        false
    end
  end

  defp github_pull_url?(_value), do: false
end
