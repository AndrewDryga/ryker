defmodule Ryker.CoopFleet.PublicationGrants do
  @moduledoc false
  alias Ryker.CoopFleet.{Command, ControlPlane, JobAuthority, Placement}
  alias Ryker.Delivery
  alias Ryker.GitHub
  alias Ryker.{Maps, Repo, Settings}
  alias Ryker.Publication
  alias Ryker.Work

  @identity ~w(repository_ref github_repository github_repository_id)
  @request ~w(session_id review_operation_id job_ref job_digest repository command_key request)
  @body ~w(authorization_ref candidate_head candidate_tree branch base_branch expected_head pull_request_number title body)

  def publication_grant(
        certificate,
        job_ref,
        request,
        provider \\ GitHub.InstallationTokens,
        options \\ []
      ) do
    with {:ok, authority} <- publication_grant_authority(certificate, job_ref, request),
         {:ok, %{token: token, expires_at: expires_at}} <-
           GitHub.InstallationTokens.fresh_publication_token(
             provider,
             authority.binding.name,
             Map.take(authority.binding, [:repository_id, :installation_id]),
             authority.workflows_write?
           ),
         :ok <- authorize_target_actor(authority, token, options),
         :ok <- authorize_override_actor(authority, token, options),
         {:ok, current} <- publication_grant_authority(certificate, job_ref, request) do
      if current == authority do
        {:ok,
         Map.merge(request["repository"], %{
           "token" => token,
           "expires_at" => DateTime.to_iso8601(expires_at),
           "actor_id" => authority.binding.ryker_actor_id
         })}
      else
        {:error, :publication_grant_unavailable}
      end
    end
  end

  # A placement lease or the settings can be temporarily unavailable; an exact authority denial
  # is distinct so Coop can finish a revoked publication without retrying forever.
  def publication_grant_authority(certificate, job_ref, request) when is_map(request) do
    with true <- is_binary(request["command_key"]),
         {:ok, worker_id} <- ControlPlane.authenticate_certificate(certificate),
         {:ok, %Command{} = command} <-
           Repo.fetch(Command.Query.by_idempotency_key(request["command_key"])),
         true <- is_binary(command.placement_id),
         {:ok, %Placement{worker_id: ^worker_id, state: :active} = placement} <-
           Repo.fetch(Placement.Query.by_id(command.placement_id)),
         :ok <- live_placement(placement),
         {:ok, %Work.Session{} = session} <-
           Repo.fetch(Work.Session.Query.by_id(placement.session_id)),
         {:ok, snapshot} <- settings() do
      authorize(request, job_ref, session, placement, command, snapshot)
    else
      {:error, :publication_grant_unavailable} -> {:error, :publication_grant_unavailable}
      _revoked_or_unproven -> {:error, :publication_grant_denied}
    end
  end

  def publication_grant_authority(_certificate, _job_ref, _request),
    do: {:error, :publication_grant_denied}

  defp live_placement(placement) do
    if DateTime.compare(placement.lease_expires_at, Repo.now!()) == :gt,
      do: :ok,
      else: {:error, :publication_grant_unavailable}
  end

  defp settings do
    case Settings.fetch() do
      {:ok, snapshot} -> {:ok, snapshot}
      _unavailable -> {:error, :publication_grant_unavailable}
    end
  end

  defp authorize(request, job_ref, session, placement, command, snapshot) do
    job = session.worker_job_document
    body = request["request"]
    source = job && job["source"]

    with true <- Maps.exact_keys?(request, @request),
         true <- is_map(body),
         true <- is_binary(body["base_branch"]) and is_binary(body["authorization_ref"]),
         {:ok, ^session} <- JobAuthority.validate(session),
         true <- exact_job?(request, job_ref, session),
         true <- exact_target?(session, body),
         true <-
           not is_nil(session.publication_target) or
             GitHub.CIRepairAuthority.ordinary_publication_allowed?(session),
         [%Publication.Publication{} = publication] <-
           publications(session.id, body["authorization_ref"]),
         {:ok, offer} <- Publication.Custody.publication_authority(publication),
         true <- Maps.exact_keys?(body, request_fields(session, offer)),
         true <- exact_check_authority?(offer, session.publication_target, body),
         true <- exact_review?(publication, session, request),
         true <- exact_commands?(publication, session, placement, command, request),
         %{repository_id: repository_id} = binding <-
           Enum.find(snapshot.github_bindings, &(&1.repository_ref == source["repository_ref"])),
         %{github_access: :available, github_repository: github_repository} <-
           Enum.find(snapshot.repositories, &(&1.ref == source["repository_ref"])),
         true <-
           repository_id == source["github_repository_id"] and
             github_repository == source["github_repository"],
         true <- target_binding?(session.publication_target, binding, snapshot.github.enabled) do
      # No publication lease is asked for: Ryker holds one only for the second it takes to check
      # on the worker, and a worker retrying the exact command it was sent must be able to finish
      # between those checks (Andrew's PR #2, 2026-10-01, stuck "updating" until anyone looked).
      {:ok,
       %{
         binding: Map.take(binding, [:name, :repository_id, :installation_id, :ryker_actor_id]),
         workflows_write?: binding.granted_permissions["workflows"] == "write",
         placement: {placement.id, placement.generation},
         command: {command.id, command.payload_fingerprint},
         approval:
           {publication.approval_ref, publication.approved_by_actor_ref, publication.approved_at},
         review: publication.review_fingerprint,
         target: session.publication_target,
         override_actor: override_actor(offer),
         api_url: snapshot.github.api_url,
         github_repository: github_repository
       }}
    else
      _unproven -> {:error, :publication_grant_denied}
    end
  end

  defp override_actor(%{actor_id: id, actor_login: login}), do: %{"id" => id, "login" => login}
  defp override_actor(_exception), do: nil

  defp request_fields(%{publication_target: nil}, nil), do: @body
  defp request_fields(_session, nil), do: ["mode" | @body]
  defp request_fields(_session, _offer), do: ["check_override", "mode" | @body]

  defp exact_check_authority?(nil, _target, _body), do: true
  defp exact_check_authority?(%{target: target}, target, body), do: body["check_override"] == true
  defp exact_check_authority?(_offer, _target, _body), do: false

  defp exact_target?(%{publication_target: nil, worker_job_document: job}, body),
    do: "refs/heads/" <> body["base_branch"] == job["source"]["binding"]["default_ref"]

  defp exact_target?(session, body) do
    target = session.publication_target

    case Work.PublicationTarget.parse(target) do
      {:ok, ^target} ->
        Map.take(body, ~w(mode branch base_branch expected_head pull_request_number)) == %{
          "mode" => "existing_pull_request",
          "branch" => String.replace_prefix(target["head_ref"], "refs/heads/", ""),
          "base_branch" => String.replace_prefix(target["base_ref"], "refs/heads/", ""),
          "expected_head" => target["head_commit"],
          "pull_request_number" => target["number"]
        } and
          session.worker_job_document["source"]["binding"]["selected_commit"] ==
            target["head_commit"]

      _invalid ->
        false
    end
  end

  defp target_binding?(nil, _binding, _enabled), do: true

  defp target_binding?(target, binding, enabled) do
    enabled and target["binding_ref"] == binding.name and
      target["repository_id"] == binding.repository_id and
      target["installation_id"] == binding.installation_id and
      target["app_actor_id"] == binding.ryker_actor_id and
      target["repository_ref"] == binding.repository_ref
  end

  defp authorize_target_actor(%{target: nil}, _token, _options), do: :ok

  defp authorize_target_actor(
         %{target: %{"reason" => "automatic_ci_repair"}} = authority,
         token,
         options
       ) do
    with {:ok, http} <-
           Delivery.JSONClient.new(
             base_url: authority.api_url,
             finch: Ryker.CoopFinch,
             receive_timeout: 15_000,
             token_provider: fn -> {:ok, token} end
           ),
         {:ok, client} <-
           GitHub.Client.new(
             http: http,
             requester: Keyword.get(options, :requester, Delivery.JSONClient)
           ),
         do: GitHub.CIRepairAuthority.fresh(authority.target, client)
  end

  defp authorize_target_actor(%{target: %{"authorization" => actor}} = authority, token, options),
    do: authorize_person(authority, actor, :write, token, options)

  defp authorize_override_actor(%{override_actor: nil}, _token, _options), do: :ok

  defp authorize_override_actor(%{override_actor: actor} = authority, token, options),
    do: authorize_person(authority, actor, :maintain, token, options)

  defp authorize_person(authority, actor, minimum_role, token, options) do
    with {:ok, binding} <-
           GitHub.Binding.new(
             Map.put(authority.binding, :repository_full_name, authority.github_repository)
           ),
         {:ok, http} <-
           Delivery.JSONClient.new(
             base_url: authority.api_url,
             finch: Ryker.CoopFinch,
             receive_timeout: 15_000,
             token_provider: fn -> {:ok, token} end
           ),
         :ok <-
           GitHub.RepositoryAccess.authorize(
             binding,
             %{"sender" => %{"id" => actor["id"], "login" => actor["login"], "type" => "User"}},
             http,
             Keyword.merge(options, expected_actor_id: actor["id"], minimum_role: minimum_role)
           ) do
      :ok
    else
      {:error, :actor_not_authorized} -> {:error, :publication_grant_denied}
      _unavailable -> {:error, :publication_grant_unavailable}
    end
  end

  defp exact_job?(request, job_ref, session) do
    job = session.worker_job_document

    is_map(job["source"]) and job["mode"] == "normal" and job["repository_read_only"] == false and
      request["repository"] == Map.take(job["source"], @identity) and
      request["job_ref"] == job_ref and job_ref == session.external_ref and
      request["job_digest"] == session.worker_job_digest and
      request["session_id"] == session.coop_session_id
  end

  defp publications(session_id, approval_ref),
    do: Repo.all(Publication.Publication.Query.by_approval(session_id, approval_ref))

  defp exact_review?(publication, session, request) do
    review = publication.review_document
    body = request["request"]

    is_map(review) and
      Map.take(
        review,
        ~w(candidate_retained job_digest session_id session_revision operation_id candidate_head candidate_tree)
      ) == %{
        "candidate_retained" => true,
        "job_digest" => session.worker_job_digest,
        "session_id" => session.coop_session_id,
        "session_revision" => publication.review_expected_revision,
        "operation_id" => request["review_operation_id"],
        "candidate_head" => body["candidate_head"],
        "candidate_tree" => body["candidate_tree"]
      } and
      exact_review_parent?(session.publication_target, review, body) and
      publication.repository == request["repository"]["repository_ref"]
  end

  defp exact_review_parent?(nil, _review, _body), do: true

  defp exact_review_parent?(%{"head_commit" => head}, review, %{"check_override" => true}),
    do: review["parent_head"] == head and Publication.Review.checks_only?(review)

  defp exact_review_parent?(%{"head_commit" => head}, review, _body) do
    review["parent_head"] == head and review["gate"] == "passed" and review["publishable"] == true
  end

  defp exact_commands?(publication, session, placement, command, request) do
    path =
      "/v1/sessions/#{session.coop_session_id}/reviews/#{request["review_operation_id"]}/publish"

    command.kind == "api_request" and
      command.idempotency_key == Publication.Executor.publish_key(publication) and
      command.session_id == session.id and command.worker_id == placement.worker_id and
      command.placement_generation == placement.generation and
      command.status in [:delivered, :acknowledged, :succeeded, :uncertain] and
      command.payload == %{"method" => "POST", "path" => path, "body" => request["request"]} and
      exact_review_command?(publication, session, placement)
  end

  # The review lives in the worker's session, not in the placement that ran it: a person may
  # approve the draft after that placement lapsed, and the publish then runs on a newer placement
  # of the same session on the same worker (`Ryker.CoopFleet.Client.publish_review/6`). A review
  # from another worker, or from a placement newer than the publish, grants nothing.
  defp exact_review_command?(publication, session, placement) do
    review =
      Repo.peek(Command.Query.by_idempotency_key(Publication.Executor.review_key(publication)))

    match?(%Command{kind: "run_review"}, review) and review.session_id == session.id and
      review.worker_id == placement.worker_id and
      review.placement_generation <= placement.generation and
      review.status in [:succeeded, :uncertain] and
      reviewed_revision(review.payload) == review_identity(session, publication)
  end

  defp review_identity(session, publication) do
    identity = %{
      "coop_session_id" => session.coop_session_id,
      "expected_revision" => publication.review_expected_revision
    }

    case session.publication_target do
      nil -> identity
      %{"head_commit" => head} -> Map.put(identity, "parent_head", head)
    end
  end

  # A review sent to a worker that names reviewed commits also carries the commit's message
  # (`Ryker.CoopFleet.Client.run_review/4`). The message names the commit; the session and the
  # revision are what the grant rests on.
  defp reviewed_revision(%{"commit_message" => message} = payload) when is_binary(message),
    do: Map.delete(payload, "commit_message")

  defp reviewed_revision(payload), do: payload
end
