defmodule Ryker.CoopFleet.JobSpecTest do
  use ExUnit.Case, async: true
  alias Ryker.CoopFleet.JobSpec
  alias Ryker.Work.Session

  defp valid_job do
    %{
      "version" => 2,
      "job_ref" => "job:one",
      "source" => %{
        "repository_ref" => "repo:one",
        "github_repository" => "example/repository",
        "github_repository_id" => 17,
        "binding" => %{
          "version" => 1,
          "kind" => "default",
          "requested" => %{"kind" => "default"},
          "remote_identity" => "origin",
          "default_ref" => "refs/heads/main",
          "default_commit" => String.duplicate("a", 40),
          "selected_ref" => "refs/heads/main",
          "selected_commit" => String.duplicate("a", 40),
          "base_commit" => String.duplicate("a", 40),
          "admitted_tree" => String.duplicate("c", 40),
          "resolved_at" => "2026-09-26T12:00:00Z"
        },
        "submodules" => []
      },
      "companions" => [],
      "targets" => ["codex:gpt-6&sol@default"],
      "mode" => "normal",
      "repository_read_only" => true,
      "egress" => %{"mode" => "none", "rules" => [], "export_destinations" => false},
      "limits" => %{
        "max_turns" => 100,
        "max_queued_turns" => 20,
        "max_queued_bytes" => 1_048_576,
        "turn_timeout_ms" => 3_600_000,
        "warm_idle_timeout_ms" => 0,
        "max_patch_bytes" => 1_048_576
      },
      "environment" => %{"CI" => "1"},
      "check" => %{
        "argv" => ["make", "test"],
        "environment" => %{"DATABASE_URL" => "postgres://test"}
      },
      "resources" => %{"cpu_millis" => 2000, "memory_bytes" => 4_294_967_296, "pids" => 512}
    }
  end

  # The upgraded worker removed mode aliases. Accepting one here would publish
  # a job it cannot run; read-only authority now lives only in its explicit flag.
  test "worker jobs use normal mode with an explicit read-only grant" do
    job = Map.put(valid_job(), "mode", "normal")
    assert JobSpec.validate(job) == :ok
    assert job["repository_read_only"]

    for mode <- ~w(readonly bare) do
      assert JobSpec.validate(Map.put(job, "mode", mode)) == {:error, :invalid_coop_worker_job}
    end
  end

  # Work could edit a project but could not start its declared test database or
  # toolchain. Runtime authority must travel in the frozen job, never ambient YAML.
  test "a writable source job binds its project runtime into its immutable digest" do
    job = Map.put(valid_job(), "repository_read_only", false)

    runtime = %{
      "version" => 1,
      "dockerfile" => ".agent/Dockerfile",
      "compose" => "compose.test.yml",
      "environment" => %{}
    }

    assert {:ok, original} = JobSpec.digest(job)
    assert {:ok, configured} = JobSpec.digest(Map.put(job, "runtime", runtime))
    refute configured == original
    assert {:ok, ^original} = JobSpec.digest(job)

    assert JobSpec.validate(Map.put(valid_job(), "runtime", runtime)) ==
             {:error, :invalid_coop_worker_job}

    assert JobSpec.validate(job |> Map.put("source", nil) |> Map.put("runtime", runtime)) ==
             {:error, :invalid_coop_worker_job}
  end

  test "a review job freezes its peer instructions and requires a read-only recipe" do
    fixture =
      "testdata/protocol/coop-job-preset-v1.json"
      |> File.read!()
      |> Jason.decode!()

    %{"job" => job, "digest" => digest} = fixture
    assert {:ok, ^digest} = JobSpec.digest(job)
    [role] = job["preset"]["roles"]

    change = fn field, value ->
      put_in(job, ["preset", "roles"], [Map.put(role, field, value)])
    end

    assert {:ok, updated} = JobSpec.digest(change.("prompt", "Review the changed behavior."))
    refute digest == updated
    assert {:ok, ^digest} = JobSpec.digest(job)

    for invalid <- [
          change.("mode", "delegate"),
          change.("mode", "native"),
          change.("prompt_path", "roles/reader.md"),
          change.("targets", ["claude:opus"]),
          change.("targets", ["claude@first", "claude@second"]),
          change.("targets", ["codex@someone-else"]),
          put_in(job, ["preset", "roles"], [role, role]),
          put_in(job, ["preset", "version"], 2),
          Map.put(job, "preset", nil)
        ] do
      assert JobSpec.digest(invalid) == {:error, :invalid_coop_worker_job}
    end

    writable = Map.put(change.("mode", "delegate"), "repository_read_only", false)
    assert JobSpec.validate(writable) == :ok
  end

  test "only counted services may have a separate digest-bound memory limit" do
    runtime = %{
      "version" => 1,
      "dockerfile" => "",
      "compose" => "compose.yml",
      "environment" => %{},
      "max_services" => 5
    }

    job = Map.merge(valid_job(), %{"repository_read_only" => false, "runtime" => runtime})
    assert {:ok, before} = JobSpec.digest(job)
    split = put_in(job, ["runtime", "service_memory_bytes"], 512 * 1_048_576)
    assert {:ok, after_split} = JobSpec.digest(split)
    refute before == after_split

    for value <- [nil, 0, "1024", 6 * 1_048_576 - 1, job["resources"]["memory_bytes"] + 1] do
      assert {:error, _} =
               JobSpec.validate(put_in(split, ["runtime", "service_memory_bytes"], value))
    end

    assert {:error, _} = JobSpec.validate(put_in(split, ["runtime", "max_services"], 0))

    assert {:error, _} =
             JobSpec.validate(update_in(split, ["runtime"], &Map.delete(&1, "max_services")))
  end

  test "runtime authority has canonical repository paths and an exact versioned shape" do
    job = Map.put(valid_job(), "repository_read_only", false)
    runtime = %{"version" => 1, "dockerfile" => "", "compose" => "", "environment" => %{}}
    assert JobSpec.validate(Map.put(job, "runtime", runtime)) == :ok

    for invalid <- [
          nil,
          Map.delete(runtime, "compose"),
          Map.delete(runtime, "environment"),
          Map.put(runtime, "environment", nil),
          Map.put(runtime, "environment", %{"COOP_IMAGE" => "arbitrary"}),
          Map.put(runtime, "environment", %{"CI" => "1\nEVIL=1"}),
          Map.put(runtime, "environment", %{"CI" => false}),
          Map.put(runtime, "version", 2),
          Map.put(runtime, "version", 1.0),
          Map.put(runtime, "network", true),
          Map.put(runtime, "max_services", 1),
          Map.merge(runtime, %{"compose" => "compose.yml", "max_services" => 65}),
          Map.put(runtime, "dockerfile", "/host/Dockerfile"),
          Map.put(runtime, "dockerfile", "../Dockerfile"),
          Map.put(runtime, "dockerfile", "./Dockerfile"),
          Map.put(runtime, "dockerfile", "dev//Dockerfile"),
          Map.put(runtime, "dockerfile", "dev/../Dockerfile"),
          Map.put(runtime, "dockerfile", "dev\\Dockerfile"),
          Map.put(runtime, "compose", "dev/compose.yml\n"),
          Map.put(runtime, "compose", String.duplicate("a", 1025))
        ] do
      assert JobSpec.validate(Map.put(job, "runtime", invalid)) ==
               {:error, :invalid_coop_worker_job},
             inspect(invalid)
    end
  end

  # Runtime defaults cross a host-parent environment relay. Go's HTML and
  # Unicode escapes expand these values beyond their raw source byte count.
  test "runtime defaults fit their transport budget after canonical worker escaping" do
    value = "x" <> String.duplicate("<>&\u2028", 340) <> "x"
    small = Map.new(1..8, &{"KEY#{&1}", value})
    large = Map.put(small, "KEY9", value)
    job = Map.put(valid_job(), "repository_read_only", false)
    runtime = %{"version" => 1, "dockerfile" => "", "compose" => "", "environment" => small}
    assert JobSpec.validate(Map.put(job, "runtime", runtime)) == :ok

    assert JobSpec.validate(Map.put(job, "runtime", %{runtime | "environment" => large})) ==
             {:error, :invalid_coop_worker_job}

    assert JobSpec.validate(Map.put(job, "environment", large)) == :ok
    assert JobSpec.validate(put_in(job, ["check", "environment"], large)) == :ok
  end

  test "the immutable job digest matches Coop's sorted and escaped Go JSON" do
    for {timestamp, digest} <- [
          {"2026-09-26T12:00:00Z",
           "f99e0c853235d59ca54d9e3d5eec95d2c70b1ef01e1f5fd7af1a02fef1e79b83"},
          {"2026-09-26T12:00:00.12345Z",
           "912849518cdb641b0d52583c78c1eb989f1d3aeeed5649f2b0714609d2cc1ba5"},
          {"2026-09-26T12:00:00.000001Z",
           "f80344cd93c76c3fe1dde45a99b7749bb3719313f7017f0b78cfec95c46f92de"},
          {"2026-09-26T12:00:00.123456789Z",
           "2396bbf41ba21b17d8e7be0e3911496ef319b7adbf786baac381a3763bf043eb"}
        ] do
      assert {:ok, ^digest} =
               JobSpec.digest(
                 put_in(valid_job(), ["source", "binding", "resolved_at"], timestamp)
               )
    end
  end

  # Coop's workers refuse version-1 jobs since job-setup:2 (Coop 33ea84fe). Ryker moved the last
  # sessions holding one on 2026-10-08 and no longer carries the upgrade, so a replacement of
  # one is refused rather than sent to a worker that would refuse it.
  test "a version-1 predecessor is refused" do
    v1 =
      valid_job()
      |> Map.drop(~w(environment check resources))
      |> Map.merge(%{"version" => 1, "project_env" => false, "project_mcp" => false})

    assert JobSpec.rebind(v1, Ryker.CanonicalJSON.worker_digest(v1), "job:replacement") ==
             {:error, :invalid_coop_worker_job}
  end

  test "rebinding a replacement changes only job identity and refuses a corrupted predecessor" do
    job = valid_job()
    assert {:ok, digest} = JobSpec.digest(job)
    assert {:ok, rebound, new_digest} = JobSpec.rebind(job, digest, "job:replacement")
    assert Map.delete(rebound, "job_ref") == Map.delete(job, "job_ref")
    assert rebound["job_ref"] == "job:replacement"
    assert {:ok, ^new_digest} = JobSpec.digest(rebound)
    refute new_digest == digest

    assert JobSpec.rebind(job, String.duplicate("f", 64), "job:replacement") ==
             {:error, :invalid_coop_worker_job}
  end

  test "GitHub identities use the same segment boundaries as the worker" do
    for slug <- ["example/.github", "example/repo.git", String.duplicate("a", 100) <> "/repo"] do
      assert JobSpec.validate(put_in(valid_job(), ["source", "github_repository"], slug)) == :ok
    end

    for slug <- ["example/.", "example/..", "../repo", String.duplicate("a", 101) <> "/repo"] do
      assert JobSpec.validate(put_in(valid_job(), ["source", "github_repository"], slug)) ==
               {:error, :invalid_coop_worker_job}
    end
  end

  test "missing, unknown, oversized and ambiguous authority is refused" do
    job = valid_job()

    invalid = [
      Map.put(job, "version", 1),
      Map.delete(job, "check"),
      Map.put(job, "project_env", false),
      put_in(job, ["environment"], %{"COOP_TOKEN" => "1"}),
      put_in(job, ["environment"], %{"CI" => "1\nEVIL=1"}),
      put_in(job, ["environment"], %{"1CI" => "1"}),
      put_in(job, ["check"], %{"argv" => [], "environment" => %{"CI" => "1"}}),
      put_in(job, ["check", "argv"], [""]),
      put_in(job, ["resources", "cpu_millis"], 5),
      put_in(job, ["resources", "memory_bytes"], 1_024),
      put_in(job, ["resources", "pids"], 0),
      Map.put(job, "worker_path", "/tmp/repo"),
      put_in(job, ["source", "github_repository_id"], 0),
      put_in(job, ["source", "url"], "https://example.invalid/repo"),
      put_in(job, ["source", "binding", "selected_commit"], String.duplicate("b", 40)),
      put_in(job, ["source", "submodules"], [%{"path" => "unapproved"}]),
      put_in(job, ["limits", "max_queued_turns"], 1_001),
      put_in(job, ["egress", "rules"], [%{"to" => %{"domain" => "a.example"}}]),
      put_in(job, ["egress", "export_destinations"], true),
      put_in(job, ["egress"], %{
        "mode" => "filtered",
        "rules" => [%{"to" => %{"service" => "database"}}],
        "export_destinations" => false
      }),
      put_in(job, ["mode"], "bare")
    ]

    Enum.each(invalid, &assert(JobSpec.digest(&1) == {:error, :invalid_coop_worker_job}))
  end

  test "a workspaceless job carries no source or worker-local project settings" do
    job = %{
      valid_job()
      | "source" => nil,
        "repository_read_only" => false,
        "targets" => ["codex"]
    }

    assert JobSpec.validate(job) == :ok

    assert JobSpec.validate(Map.put(job, "project_env", false)) ==
             {:error, :invalid_coop_worker_job}
  end

  test "an empty normal workspace can carry independently authorized companions" do
    source = valid_job()["source"]

    job = %{
      valid_job()
      | "mode" => "normal",
        "source" => nil,
        "companions" => [%{"name" => "library", "source" => source}]
    }

    assert JobSpec.validate(job) == :ok

    assert JobSpec.validate(%{job | "mode" => "bare", "repository_read_only" => false}) ==
             {:error, :invalid_coop_worker_job}
  end

  test "submodule authority binds safe paths and exact recursive identities" do
    child = %{
      "path" => "vendor/library",
      "repository_ref" => "repo:library",
      "github_repository" => "example/library",
      "github_repository_id" => 18,
      "commit" => String.duplicate("d", 40),
      "tree" => String.duplicate("e", 40),
      "submodules" => []
    }

    child = %{child | "submodules" => [%{child | "path" => "nested"}]}
    job = put_in(valid_job(), ["source", "submodules"], [child])
    assert JobSpec.validate(job) == :ok

    for path <- [
          "",
          "/absolute",
          "../escape",
          "a/../b",
          "a//b",
          ".git",
          "a/.GIT/b",
          "a\\b",
          "a\0b"
        ] do
      invalid = put_in(job, ["source", "submodules"], [%{child | "path" => path}])
      assert JobSpec.validate(invalid) == {:error, :invalid_coop_worker_job}
    end

    assert JobSpec.validate(put_in(job, ["source", "submodules"], [child, child])) ==
             {:error, :invalid_coop_worker_job}
  end

  test "session custody accepts only a matching immutable job and digest" do
    job = %{
      valid_job()
      | "source" => nil,
        "repository_read_only" => false,
        "targets" => ["codex"]
    }

    assert {:ok, digest} = JobSpec.digest(job)

    insert = fn options ->
      %{
        id: Ecto.UUID.generate(),
        episode_id: Ecto.UUID.generate(),
        generation: 1,
        policy: "job:one",
        policy_digest: String.duplicate("a", 64),
        repository_ref: nil,
        external_ref: "job:one",
        authority_digest: nil,
        workspace_task: nil
      }
      |> Map.merge(options)
      |> Session.Changeset.insert()
    end

    assert insert.(%{worker_job_document: job, worker_job_digest: digest}).valid?

    refute insert.(%{worker_job_document: job, worker_job_digest: String.duplicate("b", 64)}).valid?

    refute insert.(%{worker_job_document: job}).valid?

    wrong_ref = Map.put(job, "job_ref", "job:another-generation")
    assert {:ok, wrong_ref_digest} = JobSpec.digest(wrong_ref)
    refute insert.(%{worker_job_document: wrong_ref, worker_job_digest: wrong_ref_digest}).valid?
    # historical sessions remain readable
    assert insert.(%{}).valid?
  end
end
