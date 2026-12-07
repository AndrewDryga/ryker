defmodule Ryker.Fixtures.PushOffer do
  @moduledoc false
  alias Ryker.CoopFleet.{ControlPlane, Worker}
  alias Ryker.Fixtures
  alias Ryker.Fixtures.CoopWorkers
  alias Ryker.GitHub
  alias Ryker.Publication.Executor
  alias Ryker.Repo

  def open!(suffix) do
    %{publication: pub, review: review} =
      Fixtures.Publication.reviewed!(suffix, gate: "startup_error")

    target = Fixtures.GitHubActions.publication_target(%{"head_commit" => review["parent_head"]})

    attrs = %{
      publication_id: pub.id,
      publication_ref: pub.ref,
      generation: pub.review_generation,
      recovery_generation: pub.recovery_generation,
      review_fingerprint: pub.review_fingerprint,
      candidate_head: review["candidate_head"],
      candidate_tree: review["candidate_tree"],
      expected_head: target["head_commit"],
      target: target,
      binding_ref: target["binding_ref"],
      repository_id: target["repository_id"],
      number: target["number"],
      question: "Should I push the retained change to this PR?",
      next_attempt_at: Repo.now!()
    }

    offer = attrs |> GitHub.PushOffer.Changeset.insert() |> Repo.insert!()
    now = Repo.now!()

    open =
      offer
      |> GitHub.PushOffer.Changeset.update(%{status: :open, offered_at: now, comment_id: 101})
      |> Repo.update!()

    %{offer: open, publication: pub, target: target}
  end

  def place_review!(publication, target) do
    session = publication.session_id |> Ryker.Work.Session.Query.by_id() |> Repo.fetch!()
    session |> Ecto.Changeset.change(publication_target: target) |> Repo.update!()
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
          "parent_head" => target["head_commit"]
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
end
