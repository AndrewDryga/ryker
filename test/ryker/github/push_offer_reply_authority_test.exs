defmodule Ryker.GitHub.PushOfferReplyAuthorityTest do
  use Ryker.DataCase, async: true
  alias Ryker.CoopFleet.{ControlPlane, Worker}
  alias Ryker.Fixtures.{CoopWorkers, Corrections}
  alias Ryker.GitHub
  alias Ryker.Ingress
  alias Ryker.Publication.{Custody, Executor, Request}
  alias Ryker.Records
  alias Ryker.StateTools.ToolVisibility

  test "a historical or withdrawn human comment cannot grant a push" do
    {input, trusted} = annotated_input()
    source = Corrections.correction!(input: input, text: "Let CI take it from here")
    ref = source.arguments["source_event_ref"]
    config = %{trusted_binding: trusted, access_http: :unreachable}
    decision = %{"instruction_ref" => ref, "decision" => "approve"}

    assert {:ok, {entry, _event}} = Records.TaskInstruction.fetch_source(source.binding, ref)
    assert ToolVisibility.discoverable?("answer_github_push_offer", source.binding)

    work = source.binding
    historical = put_in(work.turn.submission["context"]["inputs"]["items"], [])
    refute ToolVisibility.discoverable?("answer_github_push_offer", historical)

    assert GitHub.PushOfferReplies.answer(decision, historical, config) ==
             {:error, :push_reply_unavailable}

    entry |> Ecto.Changeset.change(github_withdrawn_at: Repo.now!()) |> Repo.update!()

    assert GitHub.PushOfferReplies.answer(decision, source.binding, config) ==
             {:error, :push_reply_unavailable}
  end

  defmodule Requester do
    def request(handler, :get, path, nil, _headers), do: handler.(path)
  end

  test "only a maintainer deciding the live offer queues the exact retained commit for CI" do
    %{offer: offer, publication: publication} = Ryker.Fixtures.PushOffer.open!("text-approval")
    {input, trusted} = annotated_input(offer)
    source = Corrections.correction!(input: input, text: "Let CI take it from here")
    ref = source.arguments["source_event_ref"]
    raw = input.content["payload"]["comment"]
    marker = GitHub.Publisher.marker("github-push-offer:#{offer.id}:question")

    handler = fn
      "/repos/octo/example/issues/comments/101" ->
        {:ok,
         %{
           status: 200,
           body: %{
             "id" => 101,
             "body" => offer.question <> "\n\n" <> marker,
             "created_at" => DateTime.to_iso8601(offer.offered_at),
             "user" => %{"id" => trusted.ryker_actor_id, "type" => "Bot"}
           }
         }}

      "/repos/octo/example/pulls/7" ->
        {:ok,
         %{
           status: 200,
           body: %{
             "number" => 7,
             "state" => "open",
             "merged" => false,
             "user" => %{"id" => 80, "type" => "User"},
             "base" => %{"ref" => "main", "repo" => %{"id" => 17}},
             "head" => %{
               "ref" => "human/fix",
               "repo" => %{"id" => 17},
               "sha" => offer.expected_head
             }
           }
         }}

      "/repos/octo/example/issues/7/labels?" <> _ ->
        {:ok, %{status: 200, body: []}}

      "/repos/octo/example/issues/7/comments?" <> _ ->
        {:ok, %{status: 200, body: [raw]}}

      "/repos/octo/example/pulls/7/reviews?" <> _ ->
        {:ok, %{status: 200, body: []}}

      "/repos/octo/example/pulls/7/comments?" <> _ ->
        {:ok, %{status: 200, body: []}}

      "/repos/octo/example/collaborators/reviewer/permission" ->
        {:ok, %{status: 200, body: %{"permission" => "write", "user" => %{"id" => 70}}}}
    end

    {:ok, client} = GitHub.Client.new(http: handler, requester: Requester)
    config = %{trusted_binding: trusted, access_http: handler, client: client}

    answer = fn intent ->
      GitHub.PushOfferReplies.answer(
        %{"instruction_ref" => ref, "decision" => intent},
        source.binding,
        config
      )
    end

    assert answer.("clarify") == {:ok, %{"status" => "ask_for_clarification"}}
    assert answer.("unrelated") == {:ok, %{"status" => "no_push_requested"}}
    assert answer.("approve") == {:error, :push_maintainer_required}
    assert Repo.reload!(offer).status == :open

    place_review!(publication, offer)
    assert Custody.push_offer_eligible?(publication, offer.target)

    maintain = fn "/repos/octo/example/collaborators/reviewer/permission" ->
      {:ok,
       %{
         status: 200,
         body: %{"permission" => "write", "role_name" => "maintain", "user" => %{"id" => 70}}
       }}
    end

    assert {:ok, %{"status" => "push_requested"}} =
             GitHub.PushOfferReplies.answer(
               %{"instruction_ref" => ref, "decision" => "approve"},
               source.binding,
               %{config | access_http: maintain}
             )

    assert %{status: :approved, actor_id: 70, actor_login: "reviewer"} = Repo.reload!(offer)

    assert %{status: :publish_pending, approved_by_actor_ref: "github-user:70"} =
             approved = Repo.reload!(publication)

    assert {:ok, request} = Request.new(approved)

    assert {:ok, body} =
             Request.worker_body(
               request,
               %{"ryker" => %{base_branch: "main", branch_prefix: "ryker"}},
               offer.target
             )

    assert body["check_override"] == true
    assert body["candidate_head"] == offer.candidate_head
    assert body["candidate_tree"] == offer.candidate_tree
    assert body["expected_head"] == offer.expected_head
    assert body["authorization_ref"] == approved.approval_ref
    assert body["mode"] == "existing_pull_request"
    assert body["pull_request_number"] == offer.number
    assert body["branch"] == "human/fix"
  end

  defp place_review!(publication, offer) do
    session = publication.session_id |> Ryker.Work.Session.Query.by_id() |> Repo.fetch!()
    session |> Ecto.Changeset.change(publication_target: offer.target) |> Repo.update!()
    worker_id = "worker:#{Ecto.UUID.generate()}"
    certificate = "certificate:#{worker_id}"

    {:ok, _} =
      CoopWorkers.authorize(worker_id, "workspace-main", Ryker.Crypto.sha256_hex(certificate))

    poll =
      "testdata/protocol/coop-worker-v2.json"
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

    {:ok, _} = ControlPlane.handle_poll_certificate(certificate, poll)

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
          "expected_revision" => publication.review_expected_revision,
          "parent_head" => offer.expected_head
        },
        Executor.review_key(publication)
      )

    result = %{"status" => 200}

    review
    |> Ecto.Changeset.change(
      status: :succeeded,
      result: result,
      operation_key: review.idempotency_key,
      result_fingerprint: Ryker.CanonicalJSON.digest(result),
      completed_at: Repo.now!()
    )
    |> Repo.update!()

    worker = worker_id |> Worker.Query.by_id() |> Repo.fetch!()

    worker
    |> Ecto.Changeset.change(
      capabilities: [
        %{"name" => "existing-pr-check-override", "version" => "1"} | worker.capabilities
      ]
    )
    |> Repo.update!()
  end

  defp annotated_input(
         offer \\ %{id: Ecto.UUID.generate(), comment_id: 101, question: "Push for CI?"}
       ) do
    {:ok, trusted} =
      GitHub.Binding.new(%{
        name: "github-main",
        installation_id: 41,
        repository_id: 17,
        repository_full_name: "octo/example",
        ryker_actor_id: 30,
        work_profile: nil
      })

    actor = %{"id" => 70, "login" => "reviewer", "type" => "User"}
    timestamp = DateTime.to_iso8601(Repo.now!())
    body = "Let CI take it from here"

    event = %{
      event_name: "issue_comment",
      event_ref: "github-event:" <> Ecto.UUID.generate(),
      delivery_ref: Ecto.UUID.generate(),
      payload: %{
        "action" => "created",
        "sender" => actor,
        "installation" => %{"id" => 41},
        "repository" => %{"id" => 17, "full_name" => "octo/example"},
        "issue" => %{"number" => 7, "state" => "open", "pull_request" => %{}},
        "comment" => %{
          "user" => actor,
          "id" => 102,
          "body" => body,
          "created_at" => timestamp,
          "updated_at" => timestamp
        }
      }
    }

    {:ok, input} = Ingress.Adapters.normalize("github", event, trusted)

    {:ok, annotated} =
      GitHub.PushOfferReplies.attach(input, trusted, fn _, _, _, _, _ -> {:ok, offer} end, fn _,
                                                                                              _ ->
        {:ok, []}
      end)

    {annotated, trusted}
  end
end
