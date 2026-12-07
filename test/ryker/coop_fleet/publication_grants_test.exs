defmodule Ryker.CoopFleet.PublicationGrantsTest do
  use Ryker.DataCase, async: false
  import Ryker.TestHelpers, only: [digest: 1]
  import Ecto.Changeset, only: [change: 2]
  import Plug.Conn
  import Plug.Test
  alias Ecto.Adapters.SQL.Sandbox
  alias Ryker.CoopFleet.{ControlPlane, PublicationGrants, Router, Worker}
  alias Ryker.Fixtures.CoopWorkers
  alias Ryker.Fixtures.Publication, as: PublicationFixture
  alias Ryker.GitHub.{InstallationTokens, PushOffer, PushOffers}
  alias Ryker.Publication.{Custody, Executor, Request, Review}
  alias Ryker.{Repo, Settings}

  @fixture Path.expand("../../../testdata/protocol/coop-worker-v2.json", __DIR__)

  defmodule Requester do
    def request(
          http,
          :get,
          "/repos/example/repository/collaborators/example-writer/permission",
          nil,
          _headers
        ) do
      {:ok, token} = http.token_provider.()
      send(Process.get(:permission_owner), {:permission, self(), token})

      receive do
        {:person, id} ->
          {:ok, %{status: 200, body: %{"permission" => "write", "user" => %{"id" => id}}}}
      after
        5_000 -> {:error, :test_permission_not_released}
      end
    end

    def request(
          _http,
          :get,
          "/repos/example/repository/collaborators/pr-maintainer/permission",
          nil,
          _headers
        ) do
      send(Process.get(:permission_owner), {:approver_permission, self()})

      receive do
        {:role, role} ->
          {:ok,
           %{
             status: 200,
             body: %{"role_name" => role, "permission" => "write", "user" => %{"id" => 900}}
           }}
      after
        5_000 -> {:error, :test_permission_not_released}
      end
    end

    def request(owner, method, path, body, _headers) do
      send(owner, {:mint, self(), method, path, body})

      receive do
        :complete ->
          {:ok,
           %{
             status: 201,
             body: %{
               "token" => "host-only-publication-token",
               "expires_at" => DateTime.utc_now() |> DateTime.add(3_600) |> DateTime.to_iso8601()
             }
           }}
      after
        5_000 -> {:error, :test_mint_not_released}
      end
    end
  end

  setup do
    suffix = "grant-#{Ecto.UUID.generate()}"
    %{claim: claim, publication: publication} = PublicationFixture.approved!(suffix)
    {:ok, publish} = Custody.claim_next("publication:#{suffix}", 60)
    assert publish.publication.id == publication.id
    publication = publish.publication
    session = claim.session

    {:ok, settings} = Settings.initialize("control-plane:local")

    {:ok, settings} =
      Settings.put_repository(
        %{ref: "ryker", github_repository: "example/repository", base_branch: "main"},
        settings.installation.revision,
        "control-plane:local"
      )

    {:ok, _settings} =
      Settings.put_github_binding(
        %{
          name: "github-main",
          repository_ref: "ryker",
          installation_id: 41,
          repository_id: 17,
          ryker_actor_id: 30
        },
        settings.installation.revision,
        "control-plane:local"
      )

    certificate = "certificate:#{suffix}"
    hash = digest(certificate)
    # A shared worker ID deadlocked async fixtures that took the settings lock
    # after enrollment; sandbox rollback does not isolate unique-index locks.
    worker_id = "worker:#{suffix}"
    {:ok, _worker} = CoopWorkers.authorize(worker_id, "workspace-main", hash)

    poll =
      @fixture
      |> File.read!()
      |> Jason.decode!()
      |> Map.fetch!("poll")
      |> Map.merge(%{
        "acknowledged_command_ids" => [],
        "command_results" => [],
        "event_batches" => []
      })
      |> put_in(["worker", "id"], worker_id)
      |> put_in(["worker", "clock_at"], DateTime.to_iso8601(Repo.now!()))

    {:ok, _response} = ControlPlane.handle_poll_certificate(certificate, poll)

    {:ok, placement} =
      ControlPlane.place_session(
        session.id,
        %{capability_names: [], repository_ref: "ryker", workspace_ref: "workspace-main"},
        60
      )

    {:ok, review} =
      ControlPlane.enqueue_command(
        placement.id,
        "run_review",
        %{
          "coop_session_id" => session.coop_session_id,
          "expected_revision" => publication.review_expected_revision
        },
        Executor.review_key(publication)
      )

    review = complete!(review, 200)

    {:ok, intent} = Request.new(publication)

    {:ok, body} =
      Request.worker_body(intent, %{"ryker" => %{base_branch: "main", branch_prefix: "ryker"}})

    payload = %{
      "method" => "POST",
      "path" =>
        "/v1/sessions/#{session.coop_session_id}/reviews/#{publication.review_document["operation_id"]}/publish",
      "body" => body
    }

    {:ok, command} =
      ControlPlane.enqueue_command(
        placement.id,
        "api_request",
        payload,
        Executor.publish_key(publication)
      )

    command = command |> change(status: :delivered) |> Repo.update!()

    request = %{
      "session_id" => session.coop_session_id,
      "review_operation_id" => publication.review_document["operation_id"],
      "job_ref" => session.external_ref,
      "job_digest" => session.worker_job_digest,
      "repository" =>
        Map.take(
          session.worker_job_document["source"],
          ~w(repository_ref github_repository github_repository_id)
        ),
      "command_key" => command.idempotency_key,
      "request" => body
    }

    %{
      certificate: certificate,
      session: session,
      publication: publication,
      placement: placement,
      review: review,
      command: command,
      request: request
    }
  end

  test "exact manual approval mints a fresh single-repository write token, including after accepted 202",
       %{certificate: certificate, command: command, request: request, session: session} do
    provider = provider!()

    for status <- [:delivered, :succeeded] do
      if status == :succeeded, do: complete!(command, 202)

      {task, minter} = begin_mint(certificate, session, request, provider)
      send(minter, :complete)
      assert {:ok, grant} = Task.await(task)
      assert grant["token"] == "host-only-publication-token"
      assert grant["github_repository_id"] == 17
      assert grant["actor_id"] == 30
      refute Map.has_key?(request, "token")
    end
  end

  test "changed command, candidate, job, review, approval or owner cannot obtain a grant",
       %{
         certificate: certificate,
         publication: publication,
         request: request,
         review: review,
         session: session
       } do
    assert {:ok, _authority} = authority(certificate, session, request)

    for request <- [
          Map.put(request, "command_key", "wrong"),
          Map.put(request, "review_operation_id", "wrong"),
          Map.put(request, "job_digest", String.duplicate("f", 64)),
          put_in(request, ["request", "authorization_ref"], "wrong"),
          put_in(request, ["request", "candidate_head"], String.duplicate("f", 40)),
          put_in(request, ["request", "body"], "Changed after approval")
        ] do
      assert authority(certificate, session, request) == {:error, :publication_grant_denied}
    end

    assert authority("another-worker", session, request) == {:error, :publication_grant_denied}

    review
    |> change(payload: Map.put(review.payload, "expected_revision", 8))
    |> Repo.update!()

    assert authority(certificate, session, request) == {:error, :publication_grant_denied}

    review.__struct__
    |> Repo.get!(review.id)
    |> change(payload: review.payload)
    |> Repo.update!()

    assert {:ok, _authority} = authority(certificate, session, request)

    publication
    |> change(review_document: Map.put(publication.review_document, "candidate_retained", false))
    |> Repo.update!()

    assert authority(certificate, session, request) == {:error, :publication_grant_denied}
  end

  test "an existing PR grant binds the selected head, refs, parent review and requesting person",
       %{
         certificate: certificate,
         command: command,
         publication: publication,
         request: request,
         review: review,
         session: session
       } do
    {:ok, snapshot} = Settings.fetch()

    {:ok, _} =
      Settings.save_github(
        %{enabled: true, app_id: 1234, app_slug: "ryker-test"},
        snapshot.installation.revision,
        "control-plane:local"
      )

    original_review_payload = review.payload

    target =
      Ryker.Fixtures.GitHubActions.publication_target(%{
        "head_commit" => session.worker_job_document["source"]["binding"]["selected_commit"]
      })

    session = session |> change(publication_target: target) |> Repo.update!()

    review_document =
      Map.put(publication.review_document, "parent_head", target["head_commit"])

    publication |> change(review_document: review_document) |> Repo.update!()

    review
    |> change(payload: Map.put(review.payload, "parent_head", target["head_commit"]))
    |> Repo.update!()

    body =
      Map.merge(request["request"], %{
        "mode" => "existing_pull_request",
        "branch" => "human/fix",
        "base_branch" => "main",
        "expected_head" => target["head_commit"],
        "pull_request_number" => 7
      })

    request = Map.put(request, "request", body)

    command
    |> change(payload: Map.put(command.payload, "body", body))
    |> Repo.update!()

    assert {:ok, %{target: ^target}} = authority(certificate, session, request)

    provider = provider!()

    for person <- [123, 124] do
      owner = self()

      task =
        Task.async(fn ->
          Process.put(:permission_owner, owner)

          receive do
            :begin ->
              PublicationGrants.publication_grant(
                certificate,
                session.external_ref,
                request,
                provider,
                requester: Requester
              )
          end
        end)

      Sandbox.allow(Repo, self(), task.pid)
      send(task.pid, :begin)
      assert_receive {:mint, minter, :post, "/app/installations/41/access_tokens", _body}, 5_000
      send(minter, :complete)
      assert_receive {:permission, checker, "host-only-publication-token"}, 5_000
      send(checker, {:person, person})

      if person == 123,
        do: assert({:ok, _grant} = Task.await(task)),
        else: assert(Task.await(task) == {:error, :publication_grant_denied})
    end

    for {field, value} <- [
          {"mode", ""},
          {"branch", "other"},
          {"base_branch", "release"},
          {"expected_head", String.duplicate("f", 40)},
          {"pull_request_number", 8}
        ] do
      assert authority(certificate, session, put_in(request, ["request", field], value)) ==
               {:error, :publication_grant_denied}
    end

    review.__struct__
    |> Repo.get!(review.id)
    |> change(payload: original_review_payload)
    |> Repo.update!()

    assert authority(certificate, session, request) == {:error, :publication_grant_denied}
  end

  # A local check stopped the exact retained fix on an existing PR. Only the
  # maintainer's delivered offer permits that specific change to reach CI.
  test "a check override follows its approved commit and approver all the way to the worker grant",
       %{
         certificate: certificate,
         command: command,
         publication: publication,
         review: review,
         request: request,
         session: session
       } do
    {offer, blocked, session} = open_check_offer!(publication, review, session)
    actor = %{login: "pr-maintainer", id: 900}
    target = offer.target

    assert PushOffers.decide(offer, :approve, actor) == :ok
    assert PushOffers.decide(offer, :approve, actor) == :ok
    approved = Repo.reload!(blocked)
    assert approved.status == :publish_pending
    assert approved.approved_by_actor_ref == "github-user:900"

    assert {:ok, intent} = Request.new(approved)
    repos = %{"ryker" => %{base_branch: "main", branch_prefix: "ryker"}}
    assert Request.worker_body(intent, repos) == {:error, :invalid_publication_target}
    assert {:ok, %{"check_override" => true} = body} = Request.worker_body(intent, repos, target)

    assert Request.worker_body(intent, repos, Map.put(target, "number", 8)) ==
             {:error, :invalid_publication_target}

    request = Map.put(request, "request", body)
    command |> change(payload: Map.put(command.payload, "body", body)) |> Repo.update!()
    assert {:ok, %{override_actor: %{"id" => 900}}} = authority(certificate, session, request)

    assert authority(
             certificate,
             session,
             Map.put(request, "request", Map.delete(body, "check_override"))
           ) == {:error, :publication_grant_denied}

    provider = provider!()

    for role <- ["maintain", "write"] do
      owner = self()

      task =
        Task.async(fn ->
          Process.put(:permission_owner, owner)

          receive do
            :begin ->
              PublicationGrants.publication_grant(
                certificate,
                session.external_ref,
                request,
                provider,
                requester: Requester
              )
          end
        end)

      Sandbox.allow(Repo, self(), task.pid)
      send(task.pid, :begin)
      assert_receive {:mint, minter, :post, "/app/installations/41/access_tokens", _}, 5_000
      send(minter, :complete)
      assert_receive {:permission, checker, _}, 5_000
      send(checker, {:person, 123})
      assert_receive {:approver_permission, checker}, 5_000
      send(checker, {:role, role})

      if role == "maintain",
        do: assert({:ok, _} = Task.await(task)),
        else: assert(Task.await(task) == {:error, :publication_grant_denied})
    end

    approved |> change(recovery_generation: approved.recovery_generation + 1) |> Repo.update!()
    assert authority(certificate, session, request) == {:error, :publication_grant_denied}
  end

  test "asking for another fix gives the original words to Work exactly once without authorizing a push",
       %{publication: publication, review: review, session: session} do
    {offer, blocked, _session} = open_check_offer!(publication, review, session)
    actor = %{login: "pr-maintainer", id: 900, instruction: "Could you try this on Linux first?"}

    assert PushOffers.decide(offer, :keep_trying, actor) == :ok
    assert PushOffers.decide(offer, :keep_trying, actor) == :ok
    assert Repo.reload!(blocked).approval_ref == nil
    assert Repo.reload!(offer).status == :closed

    [event] =
      blocked.episode_id
      |> Ryker.Episodes.Event.Query.by_episode_id()
      |> Ryker.Episodes.Event.Query.by_native_input_id(
        "publication-review:push-offer:#{offer.id}"
      )
      |> Ryker.Episodes.Event.Query.by_kind(:input_admitted)
      |> Repo.all()

    assert event.payload["payload"]["content"]["maintainer_reply"] == actor.instruction
  end

  # A review waits for a person; its placement's lease does not. Once a publish could follow the
  # session to a newer placement on the worker holding it (2026-09-30), the grant still demanded
  # the review's own placement, so both waiting publications came back as
  # publication_authorization_revoked.
  test "a review from an earlier placement on the same worker grants the publish that follows it",
       %{
         certificate: certificate,
         command: command,
         placement: placement,
         request: request,
         session: session
       } do
    placement
    |> change(state: :replaced, lease_expires_at: DateTime.add(Repo.now!(), -60))
    |> Repo.update!()

    {:ok, replaced} =
      ControlPlane.place_session(
        session.id,
        %{capability_names: [], repository_ref: "ryker", workspace_ref: "workspace-main"},
        60
      )

    assert replaced.worker_id == placement.worker_id
    assert replaced.generation > placement.generation
    Repo.delete!(command)

    {:ok, command} =
      ControlPlane.enqueue_command(
        replaced.id,
        "api_request",
        command.payload,
        command.idempotency_key
      )

    command |> change(status: :delivered) |> Repo.update!()
    assert {:ok, %{placement: {id, _generation}}} = authority(certificate, session, request)
    assert id == replaced.id
  end

  # 2026-10-12: the first worker that names reviewed commits (ryker-coop:36ea4007) was refused
  # every publish as revoked. Its review command carries the commit message
  # (`Ryker.CoopFleet.Client.run_review/4`), and the grant compared that command with a payload
  # that has none, so no task's draft pull request could open.
  test "a review that named its commit grants the publish that follows it",
       %{
         certificate: certificate,
         placement: placement,
         publication: publication,
         request: request,
         review: review,
         session: session
       } do
    Repo.delete!(review)

    {:ok, named} =
      ControlPlane.enqueue_command(
        placement.id,
        "run_review",
        Map.put(review.payload, "commit_message", "Append a line to README\n\nAppend one line."),
        Executor.review_key(publication)
      )

    complete!(named, 200)
    assert {:ok, %{placement: {id, _generation}}} = authority(certificate, session, request)
    assert id == placement.id
  end

  # Andrew's PR #2, 2026-10-01: Coop pushed the commit, then its first attempt ended before
  # GitHub showed the new head. Each retry asked for a grant at :44 past the minute while Ryker
  # held the publication's lease for a second at :48 to check on it, so every retry was refused
  # and the publish never finished: the card said it was updating the PR for as long as anyone
  # looked. The grant rests on the exact command Ryker sent; Ryker's own checks need no lease.
  test "a worker retrying an in-flight publish gets its grant between Ryker's checks",
       %{certificate: certificate, publication: publication, request: request, session: session} do
    publication
    |> change(
      lease_ref: nil,
      lease_owner: nil,
      lease_expires_at: nil,
      next_attempt_at: DateTime.add(Repo.now!(), 60)
    )
    |> Repo.update!()

    assert {:ok, _authority} = authority(certificate, session, request)
  end

  test "placement lease expiry is temporary but a retired placement is a terminal denial",
       %{certificate: certificate, placement: placement, request: request, session: session} do
    placement |> change(lease_expires_at: DateTime.add(Repo.now!(), -1)) |> Repo.update!()
    assert route(certificate, session, request).status == 503
    assert authority(certificate, session, request) == {:error, :publication_grant_unavailable}
    placement |> change(state: :retired) |> Repo.update!()
    assert authority(certificate, session, request) == {:error, :publication_grant_denied}
    assert route(certificate, session, request).status == 403
  end

  test "a placement revoked while GitHub mints the token never receives it",
       %{certificate: certificate, placement: placement, request: request, session: session} do
    provider = provider!()
    {task, minter} = begin_mint(certificate, session, request, provider)
    placement |> change(state: :revoking) |> Repo.update!()
    send(minter, :complete)
    assert Task.await(task) == {:error, :publication_grant_denied}
  end

  test "a binding changed during token minting never receives the old repository credential",
       %{certificate: certificate, request: request, session: session} do
    provider = provider!()
    {task, minter} = begin_mint(certificate, session, request, provider)
    {:ok, snapshot} = Settings.fetch()

    {:ok, _snapshot} =
      Settings.put_github_binding(
        %{
          name: "github-main",
          repository_ref: "ryker",
          installation_id: 42,
          repository_id: 17,
          ryker_actor_id: 30
        },
        snapshot.installation.revision,
        "control-plane:local"
      )

    send(minter, :complete)
    assert Task.await(task) == {:error, :publication_grant_unavailable}
  end

  # Required replay CI was blocked at publication. Once the scan allows it, the
  # host must carry the installation's existing workflow grant into its own token.
  test "publication carries installed workflow permission without requiring it for ordinary repositories",
       %{certificate: certificate, request: request, session: session} do
    provider = provider!()

    for level <- [nil, "read", "write"] do
      permissions = if level, do: %{"workflows" => level}, else: %{}
      put_permissions!(permissions)
      expected = %{"contents" => "write", "pull_requests" => "write"}
      expected = if level == "write", do: Map.put(expected, "workflows", "write"), else: expected
      {task, minter} = begin_mint(certificate, session, request, provider, expected)
      send(minter, :complete)
      assert {:ok, grant} = Task.await(task)
      assert grant["github_repository_id"] == 17
    end
  end

  test "workflow permission revoked during minting never reaches the worker",
       %{certificate: certificate, request: request, session: session} do
    put_permissions!(%{"workflows" => "write"})
    provider = provider!()
    expected = %{"contents" => "write", "pull_requests" => "write", "workflows" => "write"}
    {task, minter} = begin_mint(certificate, session, request, provider, expected)
    put_permissions!(%{})
    send(minter, :complete)
    assert Task.await(task) == {:error, :publication_grant_unavailable}
  end

  defp open_check_offer!(publication, review, session) do
    {:ok, settings} = Settings.fetch()

    {:ok, _settings} =
      Settings.save_github(
        %{enabled: true, app_id: 1234, app_slug: "ryker-test"},
        settings.installation.revision,
        "control-plane:local"
      )

    target =
      Ryker.Fixtures.GitHubActions.publication_target(%{
        "head_commit" => session.worker_job_document["source"]["binding"]["selected_commit"]
      })

    session = session |> change(publication_target: target) |> Repo.update!()

    document =
      Map.merge(publication.review_document, %{
        "parent_head" => target["head_commit"],
        "gate" => "failed",
        "publishable" => false,
        "not_publishable_reasons" => ["gate_failed"]
      })

    blocked =
      publication
      |> change(
        status: :blocked,
        approval_ref: nil,
        approved_at: nil,
        approved_by_actor_ref: nil,
        lease_ref: nil,
        lease_owner: nil,
        lease_expires_at: nil,
        next_attempt_at: nil,
        review_document: document,
        review_fingerprint: Review.fingerprint(document)
      )
      |> Repo.update!()

    review
    |> change(payload: Map.put(review.payload, "parent_head", target["head_commit"]))
    |> Repo.update!()

    refute Custody.push_offer_eligible?(blocked, target)
    worker = Repo.fetch!(Worker.Query.by_id(review.worker_id))

    worker
    |> change(
      capabilities: [
        %{"name" => "existing-pr-check-override", "version" => "1"} | worker.capabilities
      ]
    )
    |> Repo.update!()

    assert Custody.push_offer_eligible?(blocked, target)
    now = Repo.now!()

    offer =
      Repo.insert!(%PushOffer{
        publication_id: blocked.id,
        publication_ref: blocked.ref,
        generation: blocked.review_generation,
        recovery_generation: blocked.recovery_generation,
        review_fingerprint: blocked.review_fingerprint,
        expected_head: target["head_commit"],
        candidate_head: document["candidate_head"],
        candidate_tree: document["candidate_tree"],
        binding_ref: target["binding_ref"],
        repository_id: target["repository_id"],
        number: target["number"],
        target: target,
        comment_id: 802,
        offered_at: now,
        question: "Should I push this exact commit?",
        status: :open
      })

    {offer, blocked, session}
  end

  defp put_permissions!(permissions) do
    {:ok, snapshot} = Settings.fetch()
    binding = Enum.find(snapshot.github_bindings, &(&1.name == "github-main"))

    {:ok, _snapshot} =
      binding
      |> Map.take([:name, :repository_ref, :installation_id, :repository_id, :ryker_actor_id])
      |> Map.put(:granted_permissions, permissions)
      |> Settings.put_github_binding(snapshot.installation.revision, "control-plane:local")
  end

  defp authority(certificate, session, request) do
    PublicationGrants.publication_grant_authority(certificate, session.external_ref, request)
  end

  defp complete!(command, status) do
    result = %{"status" => status}

    command
    |> change(
      status: :succeeded,
      result: result,
      operation_key: command.idempotency_key,
      result_fingerprint: Ryker.CanonicalJSON.digest(result),
      completed_at: Repo.now!()
    )
    |> Repo.update!()
  end

  defp provider! do
    start_supervised!(
      {InstallationTokens,
       %{
         app_http: self(),
         name: nil,
         requester: Requester,
         bindings: %{"github-main" => %{repository_id: 17, installation_id: 41}}
       }}
    )
  end

  defp begin_mint(
         certificate,
         session,
         request,
         provider,
         permissions \\ %{"contents" => "write", "pull_requests" => "write"}
       ) do
    task =
      Task.async(fn ->
        receive do
          :begin ->
            PublicationGrants.publication_grant(
              certificate,
              session.external_ref,
              request,
              provider
            )
        end
      end)

    Sandbox.allow(Repo, self(), task.pid)
    send(task.pid, :begin)

    # Each mint runs in its own process, which the test releases.
    assert_receive {:mint, minter, :post, "/app/installations/41/access_tokens",
                    %{
                      "permissions" => ^permissions,
                      "repository_ids" => [17]
                    }},
                   5_000

    {task, minter}
  end

  defp route(certificate, session, request) do
    :post
    |> conn(
      "/v1/coop-workers/jobs/#{session.external_ref}/publication-grants",
      Jason.encode!(request)
    )
    |> put_req_header("content-type", "application/json")
    |> put_peer_data(%{address: {127, 0, 0, 1}, port: 1234, ssl_cert: certificate})
    |> Router.call([])
  end
end
