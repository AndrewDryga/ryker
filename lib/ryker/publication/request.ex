defmodule Ryker.Publication.Request do
  @moduledoc """
  Immutable host-authorized input to one draft-pull-request publisher.

  The request identifies the immutable candidate retained by Coop. Code and
  credentials never pass through this value or Ryker's publication database.
  """
  alias Ryker.CanonicalJSON
  alias Ryker.GitHub
  alias Ryker.GitObject
  alias Ryker.Publication.{CheckOverride, Publication, Review}

  @enforce_keys [
    :approval_ref,
    :approved_at,
    :approved_by_actor_ref,
    :body,
    :existing_pull_request,
    :publication_ref,
    :recovery_generation,
    :repository,
    :review,
    :title
  ]
  defstruct @enforce_keys ++ [check_override_target: nil]

  @type t :: %__MODULE__{
          approval_ref: String.t(),
          approved_at: DateTime.t(),
          approved_by_actor_ref: String.t(),
          body: String.t(),
          check_override_target: nil | map(),
          existing_pull_request: nil | map(),
          publication_ref: String.t(),
          recovery_generation: pos_integer(),
          repository: String.t(),
          review: map(),
          title: String.t()
        }

  @spec new(Publication.t()) :: {:ok, t()} | {:error, term()}
  def new(%Publication{status: :publish_pending} = publication) do
    request = %__MODULE__{
      approval_ref: publication.approval_ref,
      approved_at: publication.approved_at,
      approved_by_actor_ref: publication.approved_by_actor_ref,
      body: publication.body,
      existing_pull_request: existing_pull_request(publication),
      publication_ref: publication.ref,
      recovery_generation: publication.recovery_generation,
      repository: publication.repository,
      review: publication.review_document,
      title: publication.title
    }

    with :ok <- reference(request.publication_ref, :publication_ref),
         :ok <- reference(request.approval_ref, :approval_ref),
         :ok <- reference(request.approved_by_actor_ref, :approved_by_actor_ref),
         true <- is_struct(request.approved_at, DateTime),
         true <- is_integer(request.recovery_generation) and request.recovery_generation > 0,
         :ok <- text(request.repository, 256, :repository),
         :ok <- text(request.title, 120, :title),
         :ok <- text(request.body, 8_000, :body),
         :ok <- validate_existing_pull_request(request.existing_pull_request),
         {:ok, offer} <- CheckOverride.approved(publication),
         true <- is_map(offer) or Review.draft_shareable?(request.review),
         :ok <- CanonicalJSON.validate(document(request), max_bytes: 512 * 1_024) do
      {:ok, %{request | check_override_target: offer && offer.target}}
    else
      false -> {:error, {:invalid_publication_request, :identity}}
      {:error, reason} -> {:error, reason}
    end
  end

  def new(%Publication{}), do: {:error, :publication_not_approved}
  def new(_publication), do: {:error, {:invalid_publication_request, :publication}}

  defp document(%__MODULE__{} = request) do
    %{
      "approval_ref" => request.approval_ref,
      "approved_at" => DateTime.to_iso8601(request.approved_at),
      "approved_by_actor_ref" => request.approved_by_actor_ref,
      "body" => request.body,
      "existing_pull_request" => request.existing_pull_request,
      "publication_ref" => request.publication_ref,
      "recovery_generation" => request.recovery_generation,
      "repository" => request.repository,
      "review" => request.review,
      "title" => request.title
    }
  end

  def worker_body(request, repositories, target \\ nil)

  def worker_body(%__MODULE__{} = request, repositories, %{} = target) do
    with {:ok, ^target} <- Ryker.Work.PublicationTarget.parse(target),
         true <- target["repository_ref"] == request.repository,
         true <- request.review["parent_head"] == target["head_commit"],
         true <- target_review?(request, target),
         {:ok, body} <- publication_body(request, repositories) do
      {:ok,
       Map.merge(body, %{
         "mode" => "existing_pull_request",
         "branch" => String.replace_prefix(target["head_ref"], "refs/heads/", ""),
         "base_branch" => String.replace_prefix(target["base_ref"], "refs/heads/", ""),
         "expected_head" => target["head_commit"],
         "pull_request_number" => target["number"]
       })
       |> override_flag(request)}
    else
      _invalid -> {:error, :invalid_publication_target}
    end
  end

  def worker_body(%__MODULE__{check_override_target: nil} = request, repositories, nil),
    do: publication_body(request, repositories)

  def worker_body(%__MODULE__{}, _repositories, _target),
    do: {:error, :invalid_publication_target}

  defp target_review?(%{check_override_target: nil, review: review}, _target),
    do: review["gate"] == "passed" and Review.publishable?(review)

  defp target_review?(%{check_override_target: target, review: review}, target),
    do: Review.checks_only?(review)

  defp target_review?(_request, _target), do: false

  defp override_flag(body, %{check_override_target: nil}), do: body
  defp override_flag(body, _request), do: Map.put(body, "check_override", true)

  defp publication_body(request, repositories) do
    case repositories[request.repository] do
      %{base_branch: base, branch_prefix: prefix} ->
        existing = request.existing_pull_request || request.review["pull_request"]

        {:ok,
         %{
           "authorization_ref" => request.approval_ref,
           "candidate_head" => request.review["candidate_head"],
           "candidate_tree" => request.review["candidate_tree"],
           "branch" => publication_branch(request, existing, prefix),
           "base_branch" => String.replace_prefix(base, "refs/heads/", ""),
           "expected_head" => if(existing, do: existing["head_commit"], else: ""),
           "pull_request_number" => if(existing, do: existing["number"], else: 0),
           "title" => safe_text(request.title),
           "body" => pull_request_body(request)
         }}

      _missing ->
        {:error, {:publication_repository_not_configured, request.repository}}
    end
  end

  defp reference(value, field), do: text(value, 1_024, field)

  defp publication_branch(_request, %{"ref" => ref}, _prefix),
    do: String.replace_prefix(ref, "refs/heads/", "")

  # A new draft takes a branch no pull request has used. GitHub keeps the
  # branch name on a merged or closed pull request, and Coop refuses to open a
  # draft from a branch whose pull request ended, so a later generation's new
  # draft names its generation.
  defp publication_branch(request, nil, prefix) do
    slug =
      request.title
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/, "-")
      |> String.trim("-")
      |> String.slice(0, 42)
      |> String.trim_trailing("-")

    slug = if slug == "", do: "change", else: slug
    suffix = request.publication_ref |> String.split(":") |> List.last() |> String.slice(-10, 10)
    "#{prefix}/#{slug}-#{suffix}#{generation(request.recovery_generation)}"
  end

  defp generation(1), do: ""
  defp generation(generation), do: "-#{generation}"

  # The description is the change. Draft PR AndrewDryga/test#10 opened with
  # "## Ryker task" over the chat reply and a "## Publication proof" list of
  # the Coop session, trees and commits (Slack as Andrew, 2026-10-09); that
  # proof is for an auditor, so it is folded away below.
  defp pull_request_body(request) do
    """
    #{safe_body(request.body)}

    <details>
    <summary>How Ryker checked this change</summary>

    - Coop session: `#{request.review["session_id"]}`
    - Reviewed parent: `#{request.review["parent_head"]}`
    - Reviewed tree: `#{request.review["candidate_tree"]}`
    - Publication commit: `#{request.review["candidate_head"]}`
    - Gate: `#{request.review["gate"]}`
    - Rebase: `#{request.review["rebase"]}`
    </details>
    """
    |> String.trim()
  end

  defp safe_text(value) do
    value
    |> String.replace(~r/[\x00-\x1f\x7f]/u, " ")
    |> GitHub.InertText.inert()
    |> String.split()
    |> Enum.join(" ")
  end

  # The description keeps its lines, so its lists, code blocks and paragraphs
  # reach the pull request; it was joined into one line (2026-10-04 review).
  defp safe_body(value) do
    value
    |> String.replace("\r\n", "\n")
    |> String.replace(~r/[\x00-\x08\x0b-\x1f\x7f]/u, " ")
    |> GitHub.InertText.inert()
    |> String.trim()
  end

  defp validate_existing_pull_request(nil), do: :ok

  defp validate_existing_pull_request(
         %{
           "head_commit" => head_commit,
           "number" => number,
           "ref" => ref,
           "url" => url
         } = pull_request
       )
       when map_size(pull_request) == 4 and is_integer(number) and number > 0 do
    with true <- GitObject.id?(head_commit),
         true <- GitObject.branch_ref?(ref),
         true <- github_pull_url?(url, number) do
      :ok
    else
      false -> {:error, {:invalid_publication_request, :existing_pull_request}}
    end
  end

  defp validate_existing_pull_request(_pull_request),
    do: {:error, {:invalid_publication_request, :existing_pull_request}}

  defp existing_pull_request(%Publication{pull_request_number: nil}), do: nil

  # Every publication that already opened a pull request carries it into its
  # next generation, so a corrected candidate updates that exact draft instead
  # of searching by branch and opening a second one. `head_commit` is the head
  # Ryker last put on its own branch — the head observed when it drifted
  # outside the publication, otherwise the commit this publication published —
  # and Git pushes with a force-with-lease against it, so a branch somebody else
  # moved fails closed rather than being overwritten.
  defp existing_pull_request(%Publication{} = publication) do
    %{
      "head_commit" => publication.expected_remote_head_sha || publication.commit_sha,
      "number" => publication.pull_request_number,
      "ref" => publication.branch_ref,
      "url" => publication.pull_request_url
    }
  end

  defp github_pull_url?(value, number) when is_binary(value) and byte_size(value) <= 2_048 do
    web_host = GitHub.web_host()

    case URI.new(value) do
      {:ok, %URI{scheme: "https", host: ^web_host, path: path}} ->
        is_binary(path) and String.ends_with?(path, "/pull/#{number}") and
          Regex.match?(~r/\A\/[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+\/pull\/[1-9][0-9]*\z/, path)

      _invalid ->
        false
    end
  end

  defp github_pull_url?(_value, _number), do: false

  defp text(value, maximum, field) do
    if is_binary(value) and String.valid?(value) and byte_size(value) in 1..maximum and
         :binary.match(value, <<0>>) == :nomatch and String.trim(value) != "",
       do: :ok,
       else: {:error, {:invalid_publication_request, field}}
  end
end
