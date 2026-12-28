defmodule Ryker.Work.RecheckJobTest do
  use ExUnit.Case, async: true
  alias Ryker.CoopFleet.JobSpec
  alias Ryker.Fixtures.WorkerJob
  alias Ryker.Work.{RecheckJob, Session}

  # All ten stopped observations refreshed at least one default source.
  # A new tip is normal. A new repository or selector changes the job.
  test "a refreshed default binding keeps the same primary and companion authority" do
    companion = WorkerJob.build("job:one", "lib")["source"]

    job =
      Map.put(WorkerJob.build("job:one", "app"), "companions", [
        %{"name" => "lib", "source" => companion}
      ])

    prior = session(1, job)
    head = String.duplicate("b", 40)

    binding =
      Map.merge(companion["binding"], %{
        "base_commit" => head,
        "selected_commit" => head,
        "default_commit" => head
      })

    observer =
      job
      |> Map.merge(%{
        "job_ref" => "job:two",
        "repository_read_only" => true,
        "egress" => %{"mode" => "filtered", "rules" => [], "export_destinations" => false}
      })
      |> put_in(["source", "binding"], binding)
      |> put_in(["companions", Access.at(0), "source", "binding"], binding)

    current = session(2, observer)
    assert RecheckJob.restricted?(current)
    assert RecheckJob.follows?(current, prior)

    moved = put_in(observer, ["companions", Access.at(0), "source", "github_repository_id"], 99)
    refute RecheckJob.follows?(session(2, moved), prior)

    selected = %{
      binding
      | "requested" => %{"kind" => "commit", "sha" => head},
        "kind" => "commit",
        "selected_ref" => nil
    }

    pinned = put_in(observer, ["companions", Access.at(0), "source", "binding"], selected)
    refute RecheckJob.follows?(session(2, pinned), prior)
    refute RecheckJob.follows?(%{current | worker_job_digest: prior.worker_job_digest}, prior)
    refute RecheckJob.follows?(%{current | generation: 3}, prior)
  end

  defp session(generation, job) do
    {:ok, digest} = JobSpec.digest(job)

    %Session{
      episode_id: "one",
      execution_kind: :work,
      generation: generation,
      external_ref: job["job_ref"],
      worker_job_document: job,
      worker_job_digest: digest,
      repository_ref: "app",
      repository_context: %{
        "context_ref" => "example",
        "primary_repository" => "app",
        "parallel_goal_limit" => 1,
        "read_only_repositories" => ["lib"]
      }
    }
  end
end
