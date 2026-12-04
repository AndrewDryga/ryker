defmodule Ryker.GitHub.Client.Comments do
  @moduledoc """
  Durable delivery on GitHub: issue comments, native pull-request reviews,
  inline review replies, and emoji reactions on either kind of comment.

  Each delivered body carries a marker. A retry walks the exact issue, review
  history or review thread for that marker before it writes again, and never
  reports absence until every bounded page was inspected, so a lost response
  cannot duplicate a visible comment.
  """
  alias Ryker.GitHub.Client.{Fields, Transport}

  @maximum_pages 100
  @page_size 100
  @native_review_marker "<!-- ryker-native-review -->"

  # --- issue comments -------------------------------------------------------

  def find_issue_comment(client, repository, number, marker) do
    with :ok <- Fields.target(repository, number),
         :ok <- Fields.text(marker),
         :ok <- Fields.positive_id(client.ryker_actor_id) do
      find_comments(
        client,
        fn page ->
          "/repos/#{repository}/issues/#{number}/comments?per_page=#{@page_size}&page=#{page}"
        end,
        &marker_match(&1, marker, client.ryker_actor_id)
      )
    end
  end

  def create_issue_comment(client, repository, number, body) do
    with :ok <- Fields.target(repository, number),
         :ok <- Fields.text(body),
         {:ok, response} <-
           Transport.request(
             client,
             :post,
             "/repos/#{repository}/issues/#{number}/comments",
             %{"body" => body}
           ) do
      created_comment(response)
    end
  end

  def update_issue_comment(client, repository, comment_id, body) do
    update_comment(
      client,
      repository,
      comment_id,
      body,
      "/repos/#{repository}/issues/comments/#{comment_id}"
    )
  end

  # --- pull-request reviews -------------------------------------------------

  def find_pull_review(client, repository, number, marker) do
    with :ok <- Fields.target(repository, number),
         :ok <- Fields.text(marker),
         :ok <- Fields.positive_id(client.ryker_actor_id) do
      find_comments(
        client,
        fn page ->
          "/repos/#{repository}/pulls/#{number}/reviews?per_page=#{@page_size}&page=#{page}"
        end,
        &marker_match(&1, marker, client.ryker_actor_id)
      )
    end
  end

  def native_review_marker, do: @native_review_marker

  def find_native_review(client, repository, number, head) do
    path = fn page ->
      "/repos/#{repository}/pulls/#{number}/reviews?per_page=#{@page_size}&page=#{page}"
    end

    latest_native_review(
      client,
      path,
      &native_review_match(&1, head, client.ryker_actor_id),
      1,
      :not_found
    )
  end

  defp latest_native_review(client, path, matcher, page, previous) do
    with {:ok, response} <- Transport.request(client, :get, path.(page), nil),
         {:ok, reviews} <- comments(response),
         latest when latest == :not_found or elem(latest, 0) == :ok <-
           find_comment(Enum.reverse(reviews), matcher) do
      latest = if latest == :not_found, do: previous, else: latest

      cond do
        length(reviews) < @page_size -> latest
        page < @maximum_pages -> latest_native_review(client, path, matcher, page + 1, latest)
        true -> {:error, {:github_reconciliation_incomplete, @maximum_pages * @page_size}}
      end
    end
  end

  @native_verdicts %{
    "APPROVED" => "approve",
    "CHANGES_REQUESTED" => "request_changes",
    "DISMISSED" => "dismissed"
  }

  defp native_review_match(
         %{"state" => state, "commit_id" => head, "user" => %{"id" => actor, "type" => "Bot"}} =
           review,
         head,
         actor
       )
       when is_map_key(@native_verdicts, state),
       do: native_review(review, Map.fetch!(@native_verdicts, state))

  defp native_review_match(
         %{
           "state" => "COMMENTED",
           "body" => body,
           "commit_id" => head,
           "user" => %{"id" => actor, "type" => "Bot"}
         } = review,
         head,
         actor
       )
       when is_binary(body) do
    if String.ends_with?(body, "\n\n" <> @native_review_marker),
      do: native_review(review, "comment"),
      else: :not_found
  end

  defp native_review_match(%{}, _head, _actor), do: :not_found
  defp native_review_match(_, _head, _actor), do: {:error, {:github_protocol_error, :pull_review}}

  defp native_review(%{"id" => id, "html_url" => url, "commit_id" => head}, status)
       when is_integer(id) and id > 0 and is_binary(url) do
    {:ok,
     %{"commit_id" => head, "review_id" => id, "status" => status, "url" => url, "reused" => true}}
  end

  defp native_review(_review, _status), do: {:error, {:github_protocol_error, :review_verdict}}

  def create_pull_review(client, repository, number, body) do
    with :ok <- Fields.target(repository, number),
         :ok <- Fields.text(body),
         {:ok, response} <-
           Transport.request(client, :post, "/repos/#{repository}/pulls/#{number}/reviews", %{
             "body" => body,
             "event" => "COMMENT"
           }) do
      created_review(response)
    end
  end

  def update_pull_review(client, repository, number, review_id, body) do
    with :ok <- Fields.target(repository, number),
         :ok <- Fields.positive_id(review_id),
         :ok <- Fields.text(body),
         {:ok, response} <-
           Transport.request(
             client,
             :put,
             "/repos/#{repository}/pulls/#{number}/reviews/#{review_id}",
             %{"body" => body}
           ) do
      case response do
        %{body: %{"id" => ^review_id}, status: 200} -> :ok
        %{status: 200} -> {:error, {:github_protocol_error, :pull_review}}
        other -> Transport.error(other)
      end
    end
  end

  # --- review replies -------------------------------------------------------

  def find_review_reply(client, repository, number, root_id, marker) do
    with :ok <- Fields.target(repository, number),
         :ok <- Fields.positive_id(root_id),
         :ok <- Fields.text(marker),
         :ok <- Fields.positive_id(client.ryker_actor_id) do
      find_comments(
        client,
        fn page ->
          "/repos/#{repository}/pulls/#{number}/comments?per_page=#{@page_size}&page=#{page}"
        end,
        &review_marker_match(&1, root_id, marker, client.ryker_actor_id)
      )
    end
  end

  def create_review_reply(client, repository, number, root_id, body) do
    with :ok <- Fields.target(repository, number),
         :ok <- Fields.positive_id(root_id),
         :ok <- Fields.text(body),
         {:ok, response} <-
           Transport.request(
             client,
             :post,
             "/repos/#{repository}/pulls/#{number}/comments/#{root_id}/replies",
             %{"body" => body}
           ) do
      created_comment(response)
    end
  end

  def update_review_comment(client, repository, comment_id, body) do
    update_comment(
      client,
      repository,
      comment_id,
      body,
      "/repos/#{repository}/pulls/comments/#{comment_id}"
    )
  end

  # --- reactions ------------------------------------------------------------

  def add_issue_comment_reaction(client, repository, comment_id, emoji_name) do
    reaction(
      client,
      repository,
      comment_id,
      emoji_name,
      "/repos/#{repository}/issues/comments/#{comment_id}/reactions"
    )
  end

  def add_review_comment_reaction(client, repository, comment_id, emoji_name) do
    reaction(
      client,
      repository,
      comment_id,
      emoji_name,
      "/repos/#{repository}/pulls/comments/#{comment_id}/reactions"
    )
  end

  # --- the bounded marker walk ----------------------------------------------

  @doc "Adds or recovers this App's processing indicator, including a lost POST receipt."
  def ensure_processing_reaction(client, repository, kind, comment_id, actor_id) do
    with :ok <- Fields.target(repository, comment_id),
         :ok <- Fields.positive_id(actor_id),
         {:ok, path} <- reaction_path(repository, kind, comment_id),
         {:ok, response} <- Transport.request(client, :post, path, %{"content" => "eyes"}) do
      case response do
        %{
          status: status,
          body: %{"id" => id, "content" => "eyes", "user" => %{"id" => ^actor_id}}
        }
        when status in [200, 201] ->
          valid_comment_id(id)

        %{status: status} when status in [200, 201] ->
          {:error, {:github_protocol_error, :processing_reaction}}

        other ->
          Transport.error(other)
      end
    end
  end

  @doc "Removes only the reaction whose App-owned receipt was saved."
  def remove_processing_reaction(client, repository, kind, comment_id, reaction_id) do
    with :ok <- Fields.target(repository, comment_id),
         :ok <- Fields.positive_id(reaction_id),
         {:ok, path} <- reaction_path(repository, kind, comment_id),
         {:ok, response} <- Transport.request(client, :delete, "#{path}/#{reaction_id}", nil) do
      case response do
        %{status: status} when status in [204, 404] -> :ok
        other -> Transport.error(other)
      end
    end
  end

  defp reaction_path(repository, "issue_comment", id),
    do: {:ok, "/repos/#{repository}/issues/comments/#{id}/reactions"}

  defp reaction_path(repository, "pull_request_review_comment", id),
    do: {:ok, "/repos/#{repository}/pulls/comments/#{id}/reactions"}

  defp reaction_path(_repository, _kind, _id),
    do: {:error, {:invalid_github_request, :comment_kind}}

  defp find_comments(client, path, matcher, page \\ 1) do
    with {:ok, response} <- Transport.request(client, :get, path.(page), nil),
         {:ok, comments} <- comments(response) do
      case find_comment(comments, matcher) do
        {:ok, id} ->
          {:ok, id}

        :not_found when length(comments) < @page_size ->
          :not_found

        :not_found when page < @maximum_pages ->
          find_comments(client, path, matcher, page + 1)

        :not_found ->
          {:error, {:github_reconciliation_incomplete, @maximum_pages * @page_size}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp find_comment(comments, matcher) do
    Enum.reduce_while(comments, :not_found, fn comment, :not_found ->
      case matcher.(comment) do
        :not_found -> {:cont, :not_found}
        result -> {:halt, result}
      end
    end)
  end

  defp marker_match(
         %{"body" => body, "id" => id, "user" => %{"id" => actor_id}},
         marker,
         actor_id
       )
       when is_binary(body) do
    if String.contains?(body, marker), do: valid_comment_id(id), else: :not_found
  end

  defp marker_match(%{}, _marker, _actor_id), do: :not_found

  defp marker_match(_comment, _marker, _actor_id),
    do: {:error, {:github_protocol_error, :comment}}

  defp review_marker_match(%{"in_reply_to_id" => root_id} = comment, root_id, marker, actor_id),
    do: marker_match(comment, marker, actor_id)

  defp review_marker_match(%{}, _root_id, _marker, _actor_id), do: :not_found

  defp review_marker_match(_comment, _root_id, _marker, _actor_id),
    do: {:error, {:github_protocol_error, :comment}}

  defp comments(%{body: body, status: 200}) when is_list(body), do: {:ok, body}
  defp comments(%{status: 200}), do: {:error, {:github_protocol_error, :comments}}
  defp comments(response), do: Transport.error(response)

  # --- writes ---------------------------------------------------------------

  defp created_comment(%{body: %{"id" => id}, status: 201}), do: valid_comment_id(id)
  defp created_comment(%{status: 201}), do: {:error, {:github_protocol_error, :comment}}
  defp created_comment(response), do: Transport.error(response)

  # GitHub answers a new pull request review with 200, unlike a new comment's 201; treating it
  # as an error recorded a posted reply as failed (AndrewDryga/test#3, 2026-09-30).
  defp created_review(%{body: %{"body" => body, "id" => id}, status: status})
       when status in [200, 201] and is_binary(body),
       do: valid_comment_id(id)

  defp created_review(%{status: status}) when status in [200, 201],
    do: {:error, {:github_protocol_error, :pull_review}}

  defp created_review(response), do: Transport.error(response)

  defp update_comment(client, repository, comment_id, body, path) do
    with :ok <- Fields.repository(repository),
         :ok <- Fields.positive_id(comment_id),
         :ok <- Fields.text(body),
         {:ok, response} <- Transport.request(client, :patch, path, %{"body" => body}) do
      case response do
        %{body: %{"id" => ^comment_id}, status: 200} -> :ok
        %{status: 200} -> {:error, {:github_protocol_error, :comment}}
        other -> Transport.error(other)
      end
    end
  end

  defp reaction(client, repository, comment_id, emoji_name, path) do
    with :ok <- Fields.target(repository, comment_id),
         :ok <- Fields.text(emoji_name),
         {:ok, response} <- Transport.request(client, :post, path, %{"content" => emoji_name}) do
      case response do
        %{status: status} when status in [200, 201] -> :ok
        other -> Transport.error(other)
      end
    end
  end

  defp valid_comment_id(id) when is_integer(id) and id > 0, do: {:ok, id}
  defp valid_comment_id(_id), do: {:error, {:github_protocol_error, :comment}}
end
