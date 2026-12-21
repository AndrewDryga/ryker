defmodule Ryker.CoopFleet.JobAuthorityTest do
  use Ryker.DataCase, async: false
  import Ryker.TestHelpers, only: [digest: 1]
  alias Ryker.CoopFleet.{Command, JobAuthority, JobSpec, JobTemplates, Placement, Worker}
  alias Ryker.{Episodes, Repo, Settings}
  alias Ryker.Fixtures.Episodes, as: EpisodeFixtures
  alias Ryker.Fixtures.WorkSessions
  alias Ryker.GitHub.RepositoryFiles
  alias Ryker.TestSupport.RecordedGitHub
  alias Ryker.Work.Custody.Sessions
  alias Ryker.Work.Session

  @actor "control-plane:local"

  defmodule GatedReader do
    def read(_binding, _repository, ".agent/project.yaml", _ref), do: {:ok, "gate: make check\n"}
  end

  defmodule ReviewReader do
    def read(_binding, _repository, ".agent/project.yaml", ref) do
      if ref == String.duplicate("d", 40),
        do: {:ok, "gate: ./updated-check\n"},
        else: {:ok, ~S(gate: ./check "two words" '$HOME' ';') <> "\n"}
    end

    def read(_, _, _, _), do: {:ok, :not_found}
  end

  defmodule RuntimeReader do
    def read(_binding, _repository, path, ref) do
      send(self(), {:runtime_read, path, ref})

      case File.read(path) do
        {:error, :enoent} -> {:ok, :not_found}
        result -> result
      end
    end
  end

  defmodule FrozenSetupReader do
    def read(_binding, _repository, _path, _ref),
      do: raise("read the later project setup of a frozen job")
  end

  defmodule NoRuntimeReader do
    def read(_binding, _repository, ".agent/project.yaml", _ref),
      do: {:ok, "gate: make dev-check\n"}

    def read(_binding, _repository, _path, _ref), do: {:ok, :not_found}
  end

  defmodule MultiServiceReader do
    # The retained test stack has five separately reserved services.
    def read(_, _, ".agent/compose.yml", _),
      do: {:ok, "services: {db: {}, auth: {}, storage: {}, proxy: {}, broker: {}}"}

    def read(_, _, _, _), do: {:ok, :not_found}
  end

  defmodule EnvOnlyReader do
    def read(_binding, _repository, ".agent/project.yaml", ref) do
      value = if ref == String.duplicate("a", 40), do: "before", else: "after"
      {:ok, "box:\n  env:\n    TEST_SETUP: " <> value <> "\n"}
    end

    def read(_binding, _repository, _path, _ref), do: {:ok, :not_found}
  end

  defmodule AddedRuntimeReader do
    def read(binding, repository, path, ref) do
      if ref == String.duplicate("a", 40),
        do: {:ok, :not_found},
        else: RuntimeReader.read(binding, repository, path, ref)
    end
  end

  setup context do
    {:ok, _} = Settings.initialize(@actor)
    snapshot = add_repository!("app", 17)

    snapshot =
      if targets = context[:targets] do
        {:ok, snapshot} =
          Settings.put_pricing_rate(
            %{
              execution_target: "claude:claude-opus-4-6",
              input_usd_per_million: "5",
              cached_input_usd_per_million: "0.5",
              output_usd_per_million: "25",
              effective_from: ~D[2026-09-26],
              provenance: "https://www.anthropic.com/pricing"
            },
            snapshot.installation.revision,
            @actor
          )

        {:ok, snapshot} =
          Settings.save_work(
            %{model_accounts: ["codex@default", "claude@backup"], contributor_models: targets},
            snapshot.installation.revision,
            @actor
          )

        snapshot
      else
        snapshot
      end

    snapshot =
      if context[:contributor_preset] do
        %{"job" => job} =
          "testdata/protocol/coop-job-preset-v1.json" |> File.read!() |> Jason.decode!()

        {:ok, saved} =
          Settings.save_work(
            %{
              presets: %{"review" => Map.take(job, ["targets", "preset"])},
              contributor_preset: "review",
              model_accounts: ["codex@default", "claude@review"]
            },
            snapshot.installation.revision,
            @actor
          )

        saved
      else
        snapshot
      end

    template =
      Enum.find(
        JobTemplates.from_settings(snapshot),
        &(&1.purpose == :contributor and &1.scope_kind == :repository)
      )

    episode_id = Ecto.UUID.generate()

    {:ok, _} =
      Episodes.apply(
        EpisodeFixtures.admit_input(%{
          episode_id: episode_id,
          episode_key: "job:#{episode_id}",
          native_input_id: "job-input:#{episode_id}",
          occurred_at: Repo.now!(),
          turn_ref: "job-turn:#{episode_id}"
        })
      )

    {:ok, session} =
      WorkSessions.pin_episode(episode_id, template.policy_name, template.policy_digest,
        authority_digest: template.authority_digest,
        repository_ref: "app"
      )

    %{session: session, snapshot: snapshot}
  end

  # A verification waited over 219 hours, even on idle workers. The agent
  # and five services together requested 9 cores and 16.5 GiB per worker.
  test "the complete test stack can start on one stock worker", %{session: session} do
    assert {:ok, pinned} =
             JobAuthority.ensure_pinned(
               session,
               "/private/source",
               &prepare/3,
               MultiServiceReader
             )

    job = pinned.worker_job_document
    assert job["runtime"]["max_services"] == 5
    assert job["resources"]["cpu_millis"] * 6 <= 3_000
    # Equal shares fit but left the test box with 939 MiB. Even one test worker ran out.
    box = job["resources"]["memory_bytes"]
    service = job["runtime"]["service_memory_bytes"]
    assert box == 2_816 * 1_048_576
    assert service == div(box, 5)
    assert box + service * 5 <= 5_632 * 1_048_576
    assert {:ok, ^pinned} = JobAuthority.validate(pinned)
  end

  # The old PR and the refreshed branch pinned different Terraform releases.
  # A correct rebase failed the gate in a fresh box with only the old tool.
  @tag :tmp_dir
  test "publication runs the frozen command with the candidate's tool versions", %{
    session: session,
    tmp_dir: dir
  } do
    assert {:ok, pinned} =
             JobAuthority.ensure_pinned(session, "/private/source", &prepare/3, ReviewReader)

    [cmd | args] = pinned.worker_job_document["check"]["argv"]
    File.write!(Path.join(dir, ".tool-versions"), "terraform 1.17.3\n")

    executable!(dir, "asdf", """
    [ "$1" = install ] || exit 22
    [ -z "${FAIL_INSTALL:-}" ] || exit 23
    awk '$1 == "terraform" {print $2}' .tool-versions > "$ASDF_DATA_DIR/installed"
    """)

    executable!(dir, "check", """
    cat "$ASDF_DATA_DIR/installed"
    printf '<%s>' "$@"
    """)

    File.write!(Path.join(dir, "installed"), "1.17.1\n")
    env = [{"PATH", dir <> ":" <> System.fetch_env!("PATH")}, {"ASDF_DATA_DIR", dir}]
    failed = [{"FAIL_INSTALL", "1"} | env]
    assert System.cmd(cmd, args, cd: dir, env: env) == {"1.17.3\n<two words><$HOME><;>", 0}
    assert System.cmd(cmd, args, cd: dir, env: failed) == {"", 23}
    File.rm!(Path.join(dir, ".tool-versions"))

    assert System.cmd(cmd, args, cd: dir, env: failed) == {"1.17.3\n<two words><$HOME><;>", 0}

    File.ln_s!("installed", Path.join(dir, ".tool-versions"))
    assert {message, 1} = System.cmd(cmd, args, cd: dir, env: env, stderr_to_stdout: true)
    assert message =~ "regular file"
  end

  defp executable!(dir, name, script) do
    path = Path.join(dir, name)
    File.write!(path, "#!/bin/sh\nset -eu\n" <> script)
    File.chmod!(path, 0o755)
  end

  test "an old PR takes the check from the authenticated default, keeping the comparison base", %{
    session: session
  } do
    selected = String.duplicate("c", 40)
    default = String.duplicate("d", 40)
    requested = %{"kind" => "commit", "sha" => selected}

    source =
      update_in(source(), ["binding"], fn binding ->
        %{
          binding
          | "kind" => "commit",
            "requested" => requested,
            "selected_ref" => nil,
            "selected_commit" => selected,
            "default_commit" => default
        }
      end)

    session = session |> Ecto.Changeset.change(repository_source: requested) |> Repo.update!()
    prepare = fn _, "app", ^requested -> {:ok, %{source: source}} end

    assert {:ok, pinned} =
             JobAuthority.ensure_pinned(session, "/private/source", prepare, ReviewReader)

    assert gate_command(pinned) == ["./updated-check"]
    assert pinned.worker_job_document["source"] == source
  end

  defp gate_command(session) do
    %{"argv" => ["/bin/sh", "-ec", _setup, "ryker-review" | argv], "environment" => %{}} =
      session.worker_job_document["check"]

    argv
  end

  test "only an unplaced replacement can add tool setup to a frozen gate", %{session: session} do
    {:ok, pinned} =
      JobAuthority.ensure_pinned(session, "/private/source", &prepare/3, NoRuntimeReader)

    job = put_in(pinned.worker_job_document, ["check", "argv"], ["./original-check"])
    {:ok, digest} = JobSpec.digest(job)
    original = pinned |> Session.Changeset.pin_worker_job(job, digest) |> Repo.update!()

    assert {:ok, updated} =
             JobAuthority.ensure_pinned(
               original,
               "/private/source",
               &prepare/3,
               FrozenSetupReader
             )

    assert gate_command(updated) == ["./original-check"]
    assert updated.worker_job_digest != digest
    assert put_in(updated.worker_job_document, ["check"], job["check"]) == job

    assert {:ok, ^updated} =
             JobAuthority.ensure_pinned(updated, "/private/source", &prepare/3, FrozenSetupReader)

    placed = updated |> Session.Changeset.pin_worker_job(job, digest) |> Repo.update!()
    retired_placement!(placed)

    assert {:ok, ^placed} =
             JobAuthority.ensure_pinned(placed, "/private/source", &prepare/3, FrozenSetupReader)
  end

  defp original_stack!(session) do
    {:ok, pinned} =
      JobAuthority.ensure_pinned(session, "/private/source", &prepare/3, MultiServiceReader)

    original =
      pinned.worker_job_document
      |> Map.put("resources", JobTemplates.resources(true))
      |> update_in(["runtime"], &Map.delete(&1, "service_memory_bytes"))

    {:ok, digest} = JobSpec.digest(original)
    pinned |> Session.Changeset.pin_worker_job(original, digest) |> Repo.update!()
  end

  test "even a retired placement keeps its original stack limits", %{session: session} do
    placed = original_stack!(session)
    retired_placement!(placed)

    assert {:ok, ^placed} =
             JobAuthority.ensure_pinned(placed, "/private/source", &prepare/3, FrozenSetupReader)
  end

  test "a placed job keeps its digest when only the service limit would change", %{
    session: session
  } do
    {:ok, pinned} =
      JobAuthority.ensure_pinned(session, "/private/source", &prepare/3, MultiServiceReader)

    original =
      update_in(pinned.worker_job_document, ["runtime"], &Map.delete(&1, "service_memory_bytes"))

    {:ok, digest} = JobSpec.digest(original)
    placed = pinned |> Session.Changeset.pin_worker_job(original, digest) |> Repo.update!()
    retired_placement!(placed)

    assert {:ok, ^placed} =
             JobAuthority.ensure_pinned(placed, "/private/source", &prepare/3, FrozenSetupReader)
  end

  test "a never-placed stack can be resized on retry", %{session: session} do
    waiting = original_stack!(session)

    assert {:ok, recovered} =
             JobAuthority.ensure_pinned(waiting, "/private/source", &prepare/3, FrozenSetupReader)

    refute recovered.worker_job_digest == waiting.worker_job_digest

    assert recovered.worker_job_document["runtime"]["service_memory_bytes"] > 0

    assert recovered.worker_job_document
           |> update_in(["runtime"], &Map.delete(&1, "service_memory_bytes"))
           |> Map.delete("resources") ==
             Map.delete(waiting.worker_job_document, "resources")

    assert {:ok, ^recovered} = JobAuthority.validate(recovered)
  end

  test "a small operator job freezes the requested agent and sidecar caps", %{session: template} do
    id = Ecto.UUID.generate()
    placement = %{repository: "app", environment: "local", cpu_millis: "500", memory_mib: "512"}

    policy = %{
      name: template.policy,
      digest: template.policy_digest,
      repository_ref: "app",
      environment_ref: "local"
    }

    resolve = fn "local", "app" -> {:ok, policy} end

    assert {:ok, job} =
             Ryker.Operator.FleetJobs.submit(id, placement, "Build the change", resolve)

    session = Repo.fetch!(Session.Query.latest_of_episode(job.episode_id))

    assert {:ok, pinned} =
             JobAuthority.ensure_pinned(session, "/private/source", &prepare/3, NoRuntimeReader)

    assert pinned.worker_job_document["resources"] == %{
             "cpu_millis" => 500,
             "memory_bytes" => 512 * 1_048_576,
             "pids" => 4096
           }

    assert pinned.worker_job_document["model_credentials"] == "controller"

    assert Ryker.Operator.FleetJobs.submit(
             id,
             %{placement | cpu_millis: "600"},
             "Build the change",
             resolve
           ) == {:error, :fleet_job_idempotency_conflict}

    assert Ryker.Operator.FleetJobs.submit(
             Ecto.UUID.generate(),
             %{placement | memory_mib: "0"},
             "Build the change",
             resolve
           ) == {:error, :invalid_fleet_job}
  end

  @tag targets: [
         "codex:gpt-6.3-astra/persistent+fast@default",
         "codex:gpt-6.2-sol/ultra@default",
         "claude:claude-fable-5-2/max@backup",
         "claude:claude-opus-4-6/high@backup"
       ]
  test "freezes the model and provider ladder and exact source before placement", %{
    session: session,
    snapshot: snapshot,
    targets: targets
  } do
    assert {:ok, pinned} = JobAuthority.ensure_pinned(session, "/private/source", &prepare/3)
    job = pinned.worker_job_document
    assert job["job_ref"] == session.external_ref
    assert job["targets"] == targets
    assert job["source"] == source()
    assert job["mode"] == "normal"
    refute job["repository_read_only"]
    assert job["version"] == 2
    refute Map.has_key?(job, "project_env")
    assert job["environment"] == %{}
    assert job["check"] == %{"argv" => [], "environment" => %{}}

    assert job["resources"] == %{
             "cpu_millis" => 1_500,
             "memory_bytes" => 2_816 * 1_048_576,
             "pids" => 4_096
           }

    assert job["egress"] == %{"mode" => "open", "rules" => [], "export_destinations" => false}
    assert {:ok, digest} = JobSpec.digest(job)
    assert pinned.worker_job_digest == digest
    assert Repo.get!(Session, session.id).worker_job_document == job
    assert Repo.aggregate(Placement, :count) == 0
    assert Repo.aggregate(Command, :count) == 0

    assert {:ok, _} =
             Settings.save_work(
               %{contributor_models: [hd(snapshot.work.contributor_models)]},
               snapshot.installation.revision,
               @actor
             )

    Repo.update_all(Settings.Repository, set: [github_access: :suspended])

    assert {:ok, ^pinned} =
             JobAuthority.ensure_pinned(Repo.get!(Session, session.id), nil, fn _, _, _ ->
               flunk("refetched a frozen job")
             end)
  end

  @tag :contributor_preset
  test "confirmed contributor work keeps its authorized recipe when the saved preset changes", %{
    session: session
  } do
    assert {:ok, pinned} =
             JobAuthority.ensure_pinned(session, "/private/source", &prepare/3, NoRuntimeReader)

    assert pinned.worker_job_document["preset"]["name"] == "review"
    assert pinned.worker_job_document["targets"] == ["codex:gpt-6-sol@default"]
    refute pinned.worker_job_document["repository_read_only"]
    assert pinned.worker_job_document["source"]["repository_ref"] == "app"
    assert gate_command(pinned) == ["make", "dev-check"]
    snapshot = Settings.fetch!()
    changed = put_in(snapshot.work.presets["review"], ["preset", "lead_prompt"], "Read it again.")

    {:ok, _snapshot} =
      Settings.save_work(
        %{presets: %{"review" => changed}},
        snapshot.installation.revision,
        @actor
      )

    assert {:ok, resumed} =
             JobAuthority.ensure_pinned(
               Repo.get!(Session, session.id),
               "/private/source",
               &prepare/3,
               NoRuntimeReader
             )

    assert resumed.worker_job_document == pinned.worker_job_document
    assert resumed.worker_job_digest == pinned.worker_job_digest
  end

  # Coop's job-setup:2 runs only the check a job names (Coop 33ea84fe): the parent's `gate:`
  # stopped applying to remote reviews, so emisar's `./run gate review` must be in the job.
  test "a working copy's job freezes its repository's gate as the check", %{session: session} do
    content =
      Base.encode64("gate: ./run gate review\nreview:\n  compose: dev/review-compose.yml\n")

    RecordedGitHub.reply([
      {:get, "/repos/example/app/contents/.agent/project.yaml?ref=#{String.duplicate("a", 40)}",
       {:ok, %{status: 200, body: %{"content" => content, "encoding" => "base64"}, headers: []}}},
      {:get, "/repos/example/app/contents/.agent/Dockerfile?ref=#{String.duplicate("a", 40)}",
       {:ok, %{status: 404, body: %{}, headers: []}}},
      {:get, "/repos/example/app/contents/dev/ryker-compose.yml?ref=#{String.duplicate("a", 40)}",
       {:ok, %{status: 404, body: %{}, headers: []}}},
      {:get, "/repos/example/app/contents/.agent/compose.yml?ref=#{String.duplicate("a", 40)}",
       {:ok, %{status: 404, body: %{}, headers: []}}}
    ])

    assert {:ok, pinned} =
             JobAuthority.ensure_pinned(
               session,
               "/private/source",
               &prepare/3,
               RepositoryFiles
             )

    assert gate_command(pinned) == ["./run", "gate", "review"]

    assert RecordedGitHub.unanswered() == []
  end

  test "a gate GitHub cannot read now is a wait, never a job frozen without it", %{
    session: session
  } do
    RecordedGitHub.reply([
      {:get, "/repos/example/app/contents/.agent/project.yaml?ref=#{String.duplicate("a", 40)}",
       {:error, :timeout}}
    ])

    assert JobAuthority.ensure_pinned(
             session,
             "/private/source",
             &prepare/3,
             RepositoryFiles
           ) == {:error, :coop_worker_source_unavailable}

    assert Repo.get!(Session, session.id).worker_job_document == nil
  end

  # Work could change Ryker but could not reach the PostgreSQL its tests need.
  # Harvest the repository's actual test setup and freeze it beside its gate.
  test "a working copy carries the project toolchain and test services from its base commit", %{
    session: session
  } do
    assert {:ok, pinned} =
             JobAuthority.ensure_pinned(session, "/private/source", &prepare/3, RuntimeReader)

    assert pinned.worker_job_document["runtime"] == %{
             "version" => 1,
             "dockerfile" => ".agent/Dockerfile",
             "compose" => "compose.test.yml",
             "max_services" => 1,
             "environment" => %{
               "PGHOST" => "episode-db",
               "PGPORT" => "5432",
               "MIX_BUILD_ROOT" => "_build/box"
             }
           }

    assert pinned.worker_job_document["environment"] == %{}

    assert gate_command(pinned) == ["make", "dev-check"]

    for path <- [
          ".agent/project.yaml",
          ".agent/Dockerfile",
          "dev/ryker-compose.yml",
          "compose.test.yml"
        ] do
      assert_received {:runtime_read, ^path, commit}
      assert commit == source()["binding"]["base_commit"]
    end

    assert {:ok, ^pinned} =
             JobAuthority.ensure_pinned(pinned, "/private/source", &prepare/3, FrozenSetupReader)
  end

  test "an uncreated conversation refreshed to another base uses only that base's runtime", %{
    session: session
  } do
    assert {:ok, pinned} =
             JobAuthority.ensure_pinned(session, "/private/source", &prepare/3, RuntimeReader)

    assert Map.has_key?(pinned.worker_job_document, "runtime")
    moved = String.duplicate("2", 40)

    assert {:ok, refreshed} =
             JobAuthority.ensure_pinned(pinned, nil, prepared_at(moved), NoRuntimeReader)

    assert refreshed.worker_job_document["source"]["binding"]["base_commit"] == moved

    assert refreshed.worker_job_document["runtime"] == %{
             "version" => 1,
             "dockerfile" => "",
             "compose" => "",
             "environment" => %{}
           }

    assert refreshed.worker_job_document["environment"] == %{}
  end

  test "project environment refreshes with its source without overwriting controller authority",
       %{
         session: session
       } do
    assert {:ok, pinned} =
             JobAuthority.ensure_pinned(session, "/private/source", &prepare/3, EnvOnlyReader)

    assert get_in(pinned.worker_job_document, ["runtime", "environment"]) == %{
             "TEST_SETUP" => "before"
           }

    assert pinned.worker_job_document["environment"] == %{}

    controller = %{"TEST_SETUP" => "controller"}
    job = Map.put(pinned.worker_job_document, "environment", controller)
    assert {:ok, digest} = JobSpec.digest(job)
    pinned = pinned |> Session.Changeset.pin_worker_job(job, digest) |> Repo.update!()
    moved = String.duplicate("2", 40)

    assert {:ok, refreshed} =
             JobAuthority.ensure_pinned(pinned, nil, prepared_at(moved), EnvOnlyReader)

    assert get_in(refreshed.worker_job_document, ["runtime", "environment"]) == %{
             "TEST_SETUP" => "after"
           }

    assert refreshed.worker_job_document["environment"] == controller
  end

  test "a new job with no project files can adopt its next source's first test stack", %{
    session: session
  } do
    assert {:ok, pinned} =
             JobAuthority.ensure_pinned(
               session,
               "/private/source",
               &prepare/3,
               AddedRuntimeReader
             )

    moved = String.duplicate("2", 40)

    assert {:ok, refreshed} =
             JobAuthority.ensure_pinned(pinned, nil, prepared_at(moved), AddedRuntimeReader)

    assert refreshed.worker_job_document["runtime"] == %{
             "version" => 1,
             "dockerfile" => ".agent/Dockerfile",
             "compose" => "compose.test.yml",
             "max_services" => 1,
             "environment" => %{
               "PGHOST" => "episode-db",
               "PGPORT" => "5432",
               "MIX_BUILD_ROOT" => "_build/box"
             }
           }
  end

  test "a retained job without runtime cannot gain project authority when its source refreshes",
       %{
         session: session
       } do
    assert {:ok, pinned} = JobAuthority.ensure_pinned(session, "/private/source", &prepare/3)
    retained = Map.delete(pinned.worker_job_document, "runtime")
    assert {:ok, digest} = JobSpec.digest(retained)
    pinned = pinned |> Session.Changeset.pin_worker_job(retained, digest) |> Repo.update!()
    refute Map.has_key?(pinned.worker_job_document, "runtime")
    moved = String.duplicate("2", 40)

    assert {:ok, refreshed} =
             JobAuthority.ensure_pinned(pinned, nil, prepared_at(moved), RuntimeReader)

    assert refreshed.worker_job_document["source"]["binding"]["base_commit"] == moved
    refute Map.has_key?(refreshed.worker_job_document, "runtime")

    assert refreshed.worker_job_document["environment"] ==
             pinned.worker_job_document["environment"]

    refute_received {:runtime_read, ".agent/Dockerfile", _commit}
    refute_received {:runtime_read, "compose.test.yml", _commit}
  end

  # Closing and removing a session run nothing under its grant. Checking a version-1 job as one
  # Ryker would grant today refused every cleanup of a session created before version 2: three
  # sessions on each install stopped as "the worker's answer didn't match this session" the day
  # the workers moved, and kept their folders on the worker (2026-10-04).
  test "a session created under a version-1 job can still be cleaned up, never resumed", %{
    session: session
  } do
    assert {:ok, pinned} = JobAuthority.ensure_pinned(session, "/private/source", &prepare/3)

    v1 =
      pinned.worker_job_document
      |> Map.drop(~w(environment check resources runtime))
      |> Map.merge(%{"version" => 1, "project_env" => false, "project_mcp" => false})

    created =
      pinned
      |> Ecto.Changeset.change(
        worker_job_document: v1,
        worker_job_digest: Ryker.CanonicalJSON.worker_digest(v1),
        coop_session_id: "created-under-version-1"
      )
      |> Repo.update!()

    receipt = %{
      "id" => "created-under-version-1",
      "external_ref" => Session.coop_task_ref(created),
      "job_ref" => created.external_ref,
      "job_digest" => created.worker_job_digest
    }

    assert JobAuthority.exact_cleanup_receipt(created, receipt) == :ok

    assert JobAuthority.exact_receipt(created, receipt) ==
             {:error, {:coop_protocol_error, :session_authority}}

    for {field, value} <- [
          {"external_ref", "offer:other"},
          {"job_ref", "job:other"},
          {"job_digest", String.duplicate("0", 64)}
        ] do
      assert JobAuthority.exact_cleanup_receipt(created, Map.put(receipt, field, value)) ==
               {:error, {:coop_protocol_error, :session_authority}}
    end

    tampered = %{created | worker_job_document: Map.put(v1, "mode", "bare")}

    Repo.update!(
      Ecto.Changeset.change(created, worker_job_document: tampered.worker_job_document)
    )

    assert JobAuthority.exact_cleanup_receipt(tampered, receipt) ==
             {:error, {:coop_protocol_error, :session_authority}}
  end

  test "workspace task identity does not replace the execution generation identity", %{
    session: session
  } do
    session =
      session
      |> Ecto.Changeset.change(workspace_task: %{"offer_ref" => "offer:shared"})
      |> Repo.update!()

    assert {:ok, pinned} = JobAuthority.ensure_pinned(session, "/private/source", &prepare/3)
    assert pinned.worker_job_document["job_ref"] == session.external_ref
    assert Session.coop_task_ref(pinned) == "offer:shared"

    changed = Map.put(pinned.worker_job_document, "job_ref", "offer:shared")
    {:ok, digest} = JobSpec.digest(changed)

    assert JobAuthority.validate(%{
             pinned
             | worker_job_document: changed,
               worker_job_digest: digest
           }) == {:error, {:coop_fleet_authority_mismatch, :worker_job}}
  end

  test "receipts prove the frozen job and independent task, never policy aliases", %{
    session: session
  } do
    expected =
      session
      |> Ecto.Changeset.change(workspace_task: %{"offer_ref" => "offer:shared"})
      |> Repo.update!()

    assert {:ok, pinned} = JobAuthority.ensure_pinned(expected, "/private/source", &prepare/3)
    refute pinned.worker_job_digest == expected.policy_digest

    receipt = %{
      "external_ref" => "offer:shared",
      "job_ref" => expected.external_ref,
      "job_digest" => pinned.worker_job_digest
    }

    assert JobAuthority.exact_receipt(expected, receipt) == :ok
    assert JobAuthority.exact_receipt(pinned, receipt) == :ok

    for {field, value} <- [
          {"external_ref", expected.external_ref},
          {"job_ref", "offer:shared"},
          {"job_digest", expected.policy_digest}
        ] do
      assert JobAuthority.exact_receipt(expected, Map.put(receipt, field, value)) ==
               {:error, {:coop_protocol_error, :session_authority}}
    end

    assert JobAuthority.exact_receipt(expected, %{
             "external_ref" => "offer:shared",
             "policy" => expected.policy,
             "policy_digest" => expected.policy_digest
           }) == {:error, {:coop_protocol_error, :session_authority}}

    changed = %{pinned | worker_job_digest: String.duplicate("0", 64)}

    assert JobAuthority.exact_receipt(changed, receipt) ==
             {:error, {:coop_protocol_error, :session_authority}}
  end

  test "jobless historical receipts authorize only cleanup of the already bound session", %{
    session: session
  } do
    session =
      session |> Ecto.Changeset.change(coop_session_id: "legacy-session") |> Repo.update!()

    receipt = %{"id" => "legacy-session", "external_ref" => session.external_ref}
    assert JobAuthority.exact_cleanup_receipt(session, receipt) == :ok
    assert {:error, _} = JobAuthority.exact_receipt(session, receipt)

    assert {:error, _} =
             JobAuthority.exact_cleanup_receipt(session, Map.put(receipt, "id", "other"))
  end

  test "a one-repository environment retains its repository-scoped execution purpose", %{
    session: session
  } do
    session = session |> Ecto.Changeset.change(environment_ref: "production") |> Repo.update!()
    assert {:ok, pinned} = JobAuthority.ensure_pinned(session, "/private/source", &prepare/3)
    assert pinned.worker_job_document["source"]["repository_ref"] == "app"
  end

  test "no repository authorizes an empty private workspace without fetching code", %{
    session: session
  } do
    template =
      Enum.find(
        JobTemplates.from_settings(Settings.fetch!()),
        &(&1.purpose == :conversational and &1.scope_kind == :installation)
      )

    session =
      session
      |> Ecto.Changeset.change(
        policy: template.policy_name,
        policy_digest: template.policy_digest,
        authority_digest: template.authority_digest,
        repository_ref: nil,
        repository_source: nil,
        environment_ref: "no-repository"
      )
      |> Repo.update!()

    assert {:ok, pinned} =
             JobAuthority.ensure_pinned(session, nil, fn _, _, _ ->
               flunk("empty-workspace job fetched code")
             end)

    assert pinned.worker_job_document["mode"] == "normal"
    assert pinned.worker_job_document["source"] == nil
    assert pinned.worker_job_document["companions"] == []
    assert pinned.worker_job_document["repository_read_only"] == true
  end

  test "repository scope cannot acquire extra companions before source access", %{
    session: session
  } do
    session =
      session
      |> Ecto.Changeset.change(
        repository_context: %{
          "context_ref" => "scope:extra",
          "primary_repository" => "app",
          "read_only_repositories" => ["library"],
          "parallel_goal_limit" => 1
        }
      )
      |> Repo.update!()

    assert JobAuthority.ensure_pinned(session, nil, fn _, _, _ ->
             flunk("unauthorized source access")
           end) == {:error, :coop_worker_job_settings_unavailable}

    assert Repo.get!(Session, session.id).worker_job_document == nil
  end

  test "environment jobs admit exactly their ordered companion list", %{session: session} do
    add_repository!("library", 18)
    snapshot = add_repository!("tools", 19)

    {:ok, snapshot} =
      Settings.put_environment(
        %{
          ref: "production",
          display_name: "Production",
          repositories: ["app", "library", "tools"]
        },
        snapshot.installation.revision,
        @actor
      )

    template =
      Enum.find(
        JobTemplates.from_settings(snapshot),
        &(&1.purpose == :contributor and &1.scope_kind == :environment and
            &1.repository_ref == "app")
      )

    session =
      session
      |> Ecto.Changeset.change(
        environment_ref: "production",
        policy: template.policy_name,
        policy_digest: template.policy_digest,
        authority_digest: template.authority_digest
      )
      |> Repo.update!()

    context = %{
      "context_ref" => "production",
      "primary_repository" => "app",
      "read_only_repositories" => ["library", "tools"],
      "parallel_goal_limit" => 1
    }

    for refs <- [[], ["library"], ["tools", "library"]] do
      changed =
        session
        |> Ecto.Changeset.change(
          repository_context: Map.put(context, "read_only_repositories", refs)
        )
        |> Repo.update!()

      assert JobAuthority.ensure_pinned(changed, nil, fn _, _, _ ->
               flunk("fetched an unapproved source list")
             end) == {:error, :coop_worker_job_settings_unavailable}
    end

    session = session |> Ecto.Changeset.change(repository_context: context) |> Repo.update!()

    assert {:ok, pinned} =
             JobAuthority.ensure_pinned(session, nil, fn _, ref, _ ->
               {:ok,
                %{
                  source:
                    source()
                    |> Map.put("repository_ref", ref)
                    |> Map.put("github_repository", "example/" <> ref)
                    |> Map.put(
                      "github_repository_id",
                      %{"app" => 17, "library" => 18, "tools" => 19}[ref]
                    )
                }}
             end)

    assert Enum.map(pinned.worker_job_document["companions"], & &1["name"]) == [
             "library",
             "tools"
           ]

    assert JobAuthority.validate(pinned) == {:ok, pinned}
  end

  # Work that only reads runs in its environment's default placement and stays about the
  # repository it chose (2026-10-12), so one session kept ready serves a conversation about any
  # repository of the environment. Its job checks out the working copy with the chosen repository
  # mounted beside it; read as the job's own source, the chosen repository matched no setting of
  # the environment and the session could never be created.
  test "a conversation about a repository mounted beside the working copy runs on the working copy's job",
       %{session: session} do
    add_repository!("library", 18)
    snapshot = add_repository!("tools", 19)

    {:ok, snapshot} =
      Settings.put_environment(
        %{
          ref: "production",
          display_name: "Production",
          repositories: ["app", "library", "tools"]
        },
        snapshot.installation.revision,
        @actor
      )

    template =
      Enum.find(
        JobTemplates.from_settings(snapshot),
        &(&1.purpose == :conversational and &1.scope_kind == :environment and
            &1.repository_ref == "app")
      )

    session =
      session
      |> Ecto.Changeset.change(
        environment_ref: "production",
        policy: template.policy_name,
        policy_digest: template.policy_digest,
        authority_digest: template.authority_digest,
        repository_ref: "library",
        repository_context: %{
          "context_ref" => "production",
          "primary_repository" => "app",
          "read_only_repositories" => ["library", "tools"],
          "parallel_goal_limit" => 1
        }
      )
      |> Repo.update!()

    assert {:ok, pinned} =
             JobAuthority.ensure_pinned(session, nil, fn _, ref, _ ->
               {:ok,
                %{
                  source:
                    source()
                    |> Map.put("repository_ref", ref)
                    |> Map.put("github_repository", "example/" <> ref)
                    |> Map.put(
                      "github_repository_id",
                      %{"app" => 17, "library" => 18, "tools" => 19}[ref]
                    )
                }}
             end)

    assert pinned.repository_ref == "library"
    assert pinned.worker_job_document["source"]["repository_ref"] == "app"

    assert Enum.map(pinned.worker_job_document["companions"], & &1["name"]) == [
             "library",
             "tools"
           ]

    assert JobAuthority.validate(pinned) == {:ok, pinned}
  end

  # A new session's repositories were fetched from GitHub one after another
  # before it could be created: in an environment of four repositories a
  # one-line question waited about 11 s for them (Slack as Andrew,
  # 2026-10-09). Each has a mirror of its own, so they are prepared at once.
  test "a session's repositories are prepared at the same time, in their order", %{
    session: session
  } do
    add_repository!("library", 18)
    snapshot = add_repository!("tools", 19)

    {:ok, snapshot} =
      Settings.put_environment(
        %{
          ref: "production",
          display_name: "Production",
          repositories: ["app", "library", "tools"]
        },
        snapshot.installation.revision,
        @actor
      )

    template =
      Enum.find(
        JobTemplates.from_settings(snapshot),
        &(&1.purpose == :contributor and &1.scope_kind == :environment and
            &1.repository_ref == "app")
      )

    session =
      session
      |> Ecto.Changeset.change(
        environment_ref: "production",
        policy: template.policy_name,
        policy_digest: template.policy_digest,
        authority_digest: template.authority_digest,
        repository_context: %{
          "context_ref" => "production",
          "primary_repository" => "app",
          "read_only_repositories" => ["library", "tools"],
          "parallel_goal_limit" => 1
        }
      )
      |> Repo.update!()

    # Each preparation reports in and waits to be let go: all three report in
    # only when none waits for another.
    test = self()

    prepare = fn _, ref, _ ->
      send(test, {:preparing, ref, self()})

      receive do
        :go -> :ok
      end

      {:ok,
       %{
         source:
           source()
           |> Map.put("repository_ref", ref)
           |> Map.put("github_repository", "example/" <> ref)
           |> Map.put("github_repository_id", %{"app" => 17, "library" => 18, "tools" => 19}[ref])
       }}
    end

    pin = Task.async(fn -> JobAuthority.ensure_pinned(session, nil, prepare) end)

    preparing =
      for _repository <- 1..3 do
        assert_receive {:preparing, ref, pid}, 5_000
        {ref, pid}
      end

    assert preparing |> Enum.map(&elem(&1, 0)) |> Enum.sort() == ~w(app library tools)
    Enum.each(preparing, fn {_ref, pid} -> send(pid, :go) end)

    assert {:ok, pinned} = Task.await(pin, 10_000)
    assert pinned.worker_job_document["source"]["repository_ref"] == "app"

    assert Enum.map(pinned.worker_job_document["companions"], & &1["name"]) == [
             "library",
             "tools"
           ]
  end

  # Found live 2026-09-28: review feedback on Ryker's pull request woke its
  # task a day later, and every new session for it failed eight times with
  # "job source identity or working tree does not match": the job kept each
  # companion at the commit its branch had when the task began, and the worker
  # refuses a branch that has moved since. Companions are read-only context:
  # before a session is first placed, each is resolved again.
  test "a task's session not yet placed follows its companions' branches, keeping its own source",
       %{
         session: session
       } do
    add_repository!("library", 18)
    snapshot = add_repository!("tools", 19)

    {:ok, snapshot} =
      Settings.put_environment(
        %{
          ref: "production",
          display_name: "Production",
          repositories: ["app", "library", "tools"]
        },
        snapshot.installation.revision,
        @actor
      )

    template =
      Enum.find(
        JobTemplates.from_settings(snapshot),
        &(&1.purpose == :contributor and &1.scope_kind == :environment and
            &1.repository_ref == "app")
      )

    session =
      session
      |> Ecto.Changeset.change(
        environment_ref: "production",
        policy: template.policy_name,
        policy_digest: template.policy_digest,
        authority_digest: template.authority_digest,
        repository_context: %{
          "context_ref" => "production",
          "primary_repository" => "app",
          "read_only_repositories" => ["library", "tools"],
          "parallel_goal_limit" => 1
        },
        workspace_task: %{"offer_ref" => "offer:woken"}
      )
      |> Repo.update!()

    at = fn commit ->
      fn _root, ref, _selector ->
        binding =
          source()["binding"]
          |> Map.merge(%{
            "default_commit" => commit,
            "selected_commit" => commit,
            "base_commit" => commit
          })

        {:ok,
         %{
           source:
             source()
             |> Map.merge(%{
               "repository_ref" => ref,
               "github_repository" => "example/" <> ref,
               "github_repository_id" => %{"app" => 17, "library" => 18, "tools" => 19}[ref],
               "binding" => binding
             })
         }}
      end
    end

    commits = fn pinned ->
      [
        pinned.worker_job_document["source"]
        | Enum.map(pinned.worker_job_document["companions"], & &1["source"])
      ]
      |> Enum.map(& &1["binding"]["default_commit"])
    end

    began = String.duplicate("1", 40)
    moved = String.duplicate("2", 40)

    assert {:ok, pinned} = JobAuthority.ensure_pinned(session, nil, at.(began))
    assert commits.(pinned) == [began, began, began]

    # Nothing moved: the job and its digest stay as they are.
    assert {:ok, same} = JobAuthority.ensure_pinned(pinned, nil, at.(began))
    assert same.worker_job_digest == pinned.worker_job_digest

    # The companions' branches moved: they are pinned anew; the task's own
    # source stays at the commit it began from. The woken task was placed and
    # its create refused eight times; no worker holds a copy of its job.
    retired_placement!(session)

    key = "ryker:work:create:#{session.id}:g1"

    Repo.insert!(%Command{
      id: Ecto.UUID.generate(),
      session_id: session.id,
      kind: "create_session",
      command_version: 2,
      payload: %{"external_ref" => session.external_ref},
      payload_fingerprint: String.duplicate("f", 64),
      idempotency_key: key,
      operation_key: key,
      status: :failed,
      error: %{"code" => "operation_not_enqueued", "detail" => "refused"},
      result_fingerprint: String.duplicate("e", 64),
      completed_at: DateTime.utc_now()
    })

    assert {:ok, refreshed} = JobAuthority.ensure_pinned(pinned, nil, at.(moved))
    assert commits.(refreshed) == [began, moved, moved]
    assert refreshed.worker_job_digest != pinned.worker_job_digest
    assert JobAuthority.validate(refreshed) == {:ok, refreshed}
    assert Repo.get!(Session, session.id).worker_job_digest == refreshed.worker_job_digest

    # The executor that prepared the create adopts the new job before it reads
    # the worker's receipt: one still holding the old job had its created
    # session closed as "session_authority".
    remote = %{
      "external_ref" => Session.coop_task_ref(refreshed),
      "job_ref" => refreshed.external_ref,
      "job_digest" => refreshed.worker_job_digest
    }

    assert JobAuthority.exact_receipt(pinned, remote) ==
             {:error, {:coop_protocol_error, :session_authority}}

    assert {:ok, adopted} = JobAuthority.prepared(pinned)
    assert adopted.worker_job_digest == refreshed.worker_job_digest
    assert JobAuthority.exact_receipt(adopted, remote) == :ok

    # A session already created on a worker keeps the job it was created with.
    placed =
      refreshed |> Ecto.Changeset.change(coop_session_id: "coop-session-placed") |> Repo.update!()

    assert {:ok, kept} =
             JobAuthority.ensure_pinned(placed, nil, fn _, _, _ ->
               flunk("resolved the sources of a placed session")
             end)

    assert kept.worker_job_digest == refreshed.worker_job_digest
  end

  # A worker stages each repository once and reuses that copy for every later session with the
  # same job; one it no longer holds it stages again only if the branch is still at the job's
  # commit. A conversation's next session copied its predecessor's job, so once the copy was gone
  # (removed to free the tenant install's disk, 2026-10-14) a conversation picked up again would
  # have failed every create the moment its branch moved. Nothing restores a conversation's old
  # workspace, so its own repository is resolved again like its companions.
  test "a conversation's session not yet created follows its own repository's branch too", %{
    session: session
  } do
    session = pinned_with_companions!(session)
    began = session.worker_job_document["source"]["binding"]["default_commit"]
    moved = String.duplicate("2", 40)

    assert {:ok, refreshed} = JobAuthority.ensure_pinned(session, nil, prepared_at(moved))
    assert commits(refreshed) == [moved, moved, moved]
    refute began == moved
    assert JobAuthority.validate(refreshed) == {:ok, refreshed}
    assert Repo.get!(Session, session.id).worker_job_digest == refreshed.worker_job_digest
  end

  test "a conversation in a one-repository environment follows its repository's branch", %{
    session: session
  } do
    began = String.duplicate("1", 40)
    moved = String.duplicate("2", 40)

    assert {:ok, pinned} = JobAuthority.ensure_pinned(session, nil, prepared_at(began))
    assert pinned.worker_job_document["companions"] == []
    assert commits(pinned) == [began]

    assert {:ok, same} = JobAuthority.ensure_pinned(pinned, nil, prepared_at(began))
    assert same.worker_job_digest == pinned.worker_job_digest

    assert {:ok, refreshed} = JobAuthority.ensure_pinned(pinned, nil, prepared_at(moved))
    assert commits(refreshed) == [moved]
    assert JobAuthority.validate(refreshed) == {:ok, refreshed}
  end

  test "a session Coop runs directly has no worker job to adopt", %{session: session} do
    # 09118beb made the executor adopt a job preparation re-pinned before it
    # creates the session. A session Coop runs directly holds no job, and
    # validating one anyway failed its create before any turn: every eval
    # world ran no model, and the gate's world runner test said "unrun".
    assert is_nil(session.worker_job_document)
    assert JobAuthority.prepared(session) == {:ok, session}

    # The caller still has to hold the session's own identity.
    assert JobAuthority.prepared(%{session | generation: session.generation + 1}) ==
             {:error, {:coop_fleet_authority_mismatch, :worker_job}}
  end

  # Found live 2026-09-28: two repositories were removed from Ryker while a
  # #test conversation's authority still named them as companions. A
  # replacement keeps its predecessor's authority, so every new session for
  # that conversation asked the worker to fetch a repository Ryker no longer
  # grants, and Work failed "fetch job source" until its attempts ran out.
  # A replacement may narrow its authority, never widen it.
  test "a replacement's authority drops companions Ryker no longer has", %{session: session} do
    pinned = pinned_with_companions!(session)

    {:ok, snapshot} =
      Settings.put_environment(
        %{ref: "production", display_name: "Production", repositories: ["app", "library"]},
        Settings.fetch!().installation.revision,
        @actor
      )

    {:ok, snapshot} =
      Settings.delete_github_binding("tools", snapshot.installation.revision, @actor)

    {:ok, _snapshot} =
      Settings.delete_repository("tools", snapshot.installation.revision, @actor)

    assert {:ok, authority} =
             JobAuthority.without_removed_repositories(Sessions.session_authority(pinned))

    assert Enum.map(authority.worker_job_document["companions"], & &1["name"]) == ["library"]
    assert authority.repository_context["read_only_repositories"] == ["library"]
    assert {:ok, authority.worker_job_digest} == JobSpec.digest(authority.worker_job_document)
    assert JobAuthority.removed_repositories?(pinned)

    refute JobAuthority.removed_repositories?(%{
             pinned
             | worker_job_document: authority.worker_job_document
           })

    # The companion goes whether or not the session names a repository
    # context. A replacement that kept it would still be one to replace, so
    # Work would replace it again on every attempt.
    assert {:ok, without_context} =
             JobAuthority.without_removed_repositories(%{
               Sessions.session_authority(pinned)
               | repository_context: nil
             })

    assert without_context.worker_job_document == authority.worker_job_document
    assert without_context.repository_context == nil
  end

  for purpose <- [:incident, :schedule_read_only, :schedule_governed] do
    @purpose purpose
    test "#{purpose} work pins only its configured environment repository set", %{
      session: session
    } do
      snapshot = add_repository!("library", 18)

      {:ok, snapshot} =
        Settings.put_environment(
          %{
            ref: "production",
            display_name: "Production",
            repositories: ["app", "library"],
            access: %{"library" => :read_only}
          },
          snapshot.installation.revision,
          @actor
        )

      incident =
        Enum.find(
          JobTemplates.from_settings(snapshot),
          &(&1.purpose == @purpose and &1.scope_kind == :installation)
        )

      context = %{
        "context_ref" => "production",
        "primary_repository" => "app",
        "read_only_repositories" => ["library"],
        "parallel_goal_limit" => 3
      }

      session =
        session
        |> Ecto.Changeset.change(
          environment_ref: "production",
          policy: incident.policy_name,
          policy_digest: incident.policy_digest,
          authority_digest: incident.authority_digest,
          repository_context: context
        )
        |> Repo.update!()

      prepare = fn _, ref, _ ->
        {:ok,
         %{
           source:
             source()
             |> Map.put("repository_ref", ref)
             |> Map.put("github_repository", "example/" <> ref)
             |> Map.put("github_repository_id", %{"app" => 17, "library" => 18}[ref])
         }}
      end

      for invalid <- [
            Map.put(context, "read_only_repositories", []),
            Map.put(context, "read_only_repositories", ["other"])
          ] do
        changed =
          session
          |> Ecto.Changeset.change(repository_context: invalid)
          |> Repo.update!()

        assert JobAuthority.ensure_pinned(changed, nil, fn _, _, _ ->
                 flunk("fetched an unapproved incident source list")
               end) == {:error, :coop_worker_job_settings_unavailable}
      end

      session =
        session
        |> then(&Repo.get!(Session, &1.id))
        |> Ecto.Changeset.change(repository_context: context)
        |> Repo.update!()

      assert {:ok, pinned} = JobAuthority.ensure_pinned(session, nil, prepare)
      assert pinned.worker_job_document["repository_read_only"]
      assert Enum.map(pinned.worker_job_document["companions"], & &1["name"]) == ["library"]

      # Three live conversations were blocked before a model could start when
      # their repository advanced: refreshing a read-only job deleted its check.
      moved = String.duplicate("2", 40)
      assert {:ok, refreshed} = JobAuthority.ensure_pinned(pinned, nil, prepared_at(moved))
      assert commits(refreshed) == [moved, moved]
      assert refreshed.worker_job_document["check"] == %{"argv" => [], "environment" => %{}}
      assert JobAuthority.validate(refreshed) == {:ok, refreshed}
    end
  end

  test "settings changed during source resolution leave no partial job", %{session: session} do
    prepare = fn root, ref, selector ->
      snapshot = Settings.fetch!()

      assert {:ok, _} =
               Settings.save_work(
                 %{ready_routing_sessions: 2},
                 snapshot.installation.revision,
                 @actor
               )

      prepare(root, ref, selector)
    end

    assert JobAuthority.ensure_pinned(session, "/private/source", prepare) ==
             {:error, :coop_worker_job_settings_changed}

    assert Repo.get!(Session, session.id).worker_job_document == nil
    assert Repo.aggregate(Placement, :count) == 0
  end

  test "a simultaneous valid pin wins instead of moving the source on retry", %{session: session} do
    # Sources are prepared in tasks of their own, so the double reports to the test.
    test = self()

    prepare = fn root, _ref, _selector ->
      assert {:ok, pinned} = JobAuthority.ensure_pinned(session, root, &prepare/3)
      send(test, {:winner, pinned.worker_job_digest})
      {:ok, %{source: put_in(source(), ["binding", "resolved_at"], "2026-09-26T13:00:00Z")}}
    end

    assert {:ok, pinned} = JobAuthority.ensure_pinned(session, "/private/source", prepare)
    assert_received {:winner, digest}
    assert pinned.worker_job_digest == digest

    assert pinned.worker_job_document["source"]["binding"]["resolved_at"] ==
             "2026-09-26T12:00:00Z"
  end

  test "source or selector mismatch cannot grant a job", %{session: session} do
    for invalid <- [
          Map.put(source(), "github_repository_id", 18),
          put_in(source(), ["binding", "requested"], %{"kind" => "branch", "name" => "other"})
        ] do
      assert JobAuthority.ensure_pinned(session, "/private/source", fn _, _, _ ->
               {:ok, %{source: invalid}}
             end) == {:error, :coop_worker_source_unavailable}

      assert Repo.get!(Session, session.id).worker_job_document == nil
    end
  end

  # tenantcorp/tenant-core, read-only in a tenant environment, vendors skypjack/entt, which Ryker
  # was never given. Every task there spent eight tries in two minutes and stopped as "source
  # unavailable", and nothing said which repository or why (2026-10-03).
  test "a submodule Ryker cannot fetch stops the job, naming the repository and the submodule",
       %{session: session} do
    refused = fn _root, ref, _selector ->
      {:error, {:coop_worker_source_refused, "example/" <> ref, "skypjack/entt"}}
    end

    assert JobAuthority.ensure_pinned(session, "/private/source", refused) ==
             {:error, {:coop_worker_source_refused, "example/app", "skypjack/entt"}}

    add_repository!("library", 18)
    snapshot = add_repository!("tools", 19)

    {:ok, snapshot} =
      Settings.put_environment(
        %{
          ref: "production",
          display_name: "Production",
          repositories: ["app", "library", "tools"]
        },
        snapshot.installation.revision,
        @actor
      )

    template =
      Enum.find(
        JobTemplates.from_settings(snapshot),
        &(&1.purpose == :contributor and &1.scope_kind == :environment and
            &1.repository_ref == "app")
      )

    session =
      session
      |> Ecto.Changeset.change(
        environment_ref: "production",
        policy: template.policy_name,
        policy_digest: template.policy_digest,
        authority_digest: template.authority_digest,
        repository_context: %{
          "context_ref" => "production",
          "primary_repository" => "app",
          "read_only_repositories" => ["library", "tools"],
          "parallel_goal_limit" => 1
        }
      )
      |> Repo.update!()

    prepare = fn
      _root, "tools", _selector ->
        {:error, {:coop_worker_source_refused, "example/tools", "skypjack/entt"}}

      _root, ref, _selector ->
        {:ok,
         %{
           source:
             source()
             |> Map.put("repository_ref", ref)
             |> Map.put("github_repository", "example/" <> ref)
             |> Map.put("github_repository_id", %{"app" => 17, "library" => 18}[ref])
         }}
    end

    assert JobAuthority.ensure_pinned(session, nil, prepare) ==
             {:error, {:coop_worker_companion_refused, "example/tools", "skypjack/entt"}}

    assert Repo.get!(Session, session.id).worker_job_document == nil
  end

  # Tasks on a tenant repository spent eight tries in two minutes on 2026-11-21, each page
  # saying Ryker couldn't get the code from GitHub, while the repository's every preparation
  # failed after its fetch on what its submodules declared. Such a refusal reached the job as
  # "source unavailable", a wait. It stops the job, naming the repository and the path.
  test "a submodule declaration Ryker cannot follow stops the job, naming the repository and the path",
       %{session: session} do
    unresolved = fn _root, ref, _selector ->
      {:error, {:coop_worker_source_unresolved, "example/" <> ref, "vendor/lib"}}
    end

    assert JobAuthority.ensure_pinned(session, "/private/source", unresolved) ==
             {:error, {:coop_worker_source_unresolved, "example/app", "vendor/lib"}}

    snapshot = add_repository!("tools", 19)

    {:ok, snapshot} =
      Settings.put_environment(
        %{ref: "production", display_name: "Production", repositories: ["app", "tools"]},
        snapshot.installation.revision,
        @actor
      )

    template =
      Enum.find(
        JobTemplates.from_settings(snapshot),
        &(&1.purpose == :contributor and &1.scope_kind == :environment and
            &1.repository_ref == "app")
      )

    session =
      session
      |> Ecto.Changeset.change(
        environment_ref: "production",
        policy: template.policy_name,
        policy_digest: template.policy_digest,
        authority_digest: template.authority_digest,
        repository_context: %{
          "context_ref" => "production",
          "primary_repository" => "app",
          "read_only_repositories" => ["tools"],
          "parallel_goal_limit" => 1
        }
      )
      |> Repo.update!()

    prepare = fn
      _root, "tools", _selector ->
        {:error, {:coop_worker_source_unresolved, "example/tools", "vendor/lib"}}

      _root, "app", _selector ->
        {:ok, %{source: source()}}
    end

    assert JobAuthority.ensure_pinned(session, nil, prepare) ==
             {:error, {:coop_worker_companion_unresolved, "example/tools", "vendor/lib"}}

    assert Repo.get!(Session, session.id).worker_job_document == nil
  end

  test "invalid persisted authority is never silently rebuilt", %{session: session} do
    assert {:ok, pinned} = JobAuthority.ensure_pinned(session, "/private/source", &prepare/3)

    assert JobAuthority.ensure_pinned(
             %{pinned | worker_job_digest: String.duplicate("f", 64)},
             nil,
             fn _, _, _ -> flunk("rebuilt invalid authority") end
           ) == {:error, {:coop_fleet_authority_mismatch, :worker_job}}
  end

  defp add_repository!(ref, id) do
    snapshot = Settings.fetch!()

    {:ok, snapshot} =
      Settings.put_repository(
        %{ref: ref, github_repository: "example/" <> ref, base_branch: "main"},
        snapshot.installation.revision,
        @actor
      )

    {:ok, _} =
      Settings.put_github_binding(
        %{
          name: ref,
          repository_ref: ref,
          installation_id: 41,
          repository_id: id,
          ryker_actor_id: 30
        },
        snapshot.installation.revision,
        @actor
      )

    Repo.get_by!(Settings.Repository, ref: ref)
    |> Ecto.Changeset.change(source_commit: String.duplicate("a", 40))
    |> Repo.update!()

    Settings.fetch!()
  end

  defp prepare("/private/source", "app", %{"kind" => "default"}), do: {:ok, %{source: source()}}

  defp source do
    commit = String.duplicate("a", 40)

    %{
      "repository_ref" => "app",
      "github_repository" => "example/app",
      "github_repository_id" => 17,
      "submodules" => [],
      "binding" => %{
        "version" => 1,
        "kind" => "default",
        "requested" => %{"kind" => "default"},
        "remote_identity" => "origin",
        "default_ref" => "refs/heads/main",
        "selected_ref" => "refs/heads/main",
        "default_commit" => commit,
        "selected_commit" => commit,
        "base_commit" => commit,
        "admitted_tree" => String.duplicate("b", 40),
        "resolved_at" => "2026-09-26T12:00:00Z"
      }
    }
  end

  defp retired_placement!(session) do
    worker_id = "worker-refused-#{session.id}"
    now = DateTime.utc_now()
    requirements = %{"workspace_ref" => "workspace-main"}

    Repo.insert!(%Worker{
      capabilities: [],
      capacity: %{},
      certificate_sha256: digest(worker_id),
      id: worker_id,
      last_seen_at: now,
      state: :eligible,
      workspace_ref: "workspace-main"
    })

    Repo.insert!(%Placement{
      episode_id: session.episode_id,
      generation: 1,
      id: Ecto.UUID.generate(),
      inserted_at: now,
      lease_expires_at: DateTime.add(now, 3_600, :second),
      lease_ref: "placement-lease:#{session.id}",
      requirements: requirements,
      requirements_fingerprint: Ryker.CanonicalJSON.digest(requirements),
      session_id: session.id,
      state: :retired,
      updated_at: now,
      worker_id: worker_id
    })
  end

  defp pinned_with_companions!(session) do
    add_repository!("library", 18)
    snapshot = add_repository!("tools", 19)

    {:ok, snapshot} =
      Settings.put_environment(
        %{
          ref: "production",
          display_name: "Production",
          repositories: ["app", "library", "tools"]
        },
        snapshot.installation.revision,
        @actor
      )

    template =
      Enum.find(
        JobTemplates.from_settings(snapshot),
        &(&1.purpose == :contributor and &1.scope_kind == :environment and
            &1.repository_ref == "app")
      )

    session =
      session
      |> Ecto.Changeset.change(
        environment_ref: "production",
        policy: template.policy_name,
        policy_digest: template.policy_digest,
        authority_digest: template.authority_digest,
        repository_context: %{
          "context_ref" => "production",
          "primary_repository" => "app",
          "read_only_repositories" => ["library", "tools"],
          "parallel_goal_limit" => 1
        }
      )
      |> Repo.update!()

    assert {:ok, pinned} =
             JobAuthority.ensure_pinned(session, nil, fn _, ref, _ ->
               {:ok,
                %{
                  source:
                    source()
                    |> Map.put("repository_ref", ref)
                    |> Map.put("github_repository", "example/" <> ref)
                    |> Map.put(
                      "github_repository_id",
                      %{"app" => 17, "library" => 18, "tools" => 19}[ref]
                    )
                }}
             end)

    pinned
  end

  # A preparation that finds every repository's default branch at `commit`.
  defp prepared_at(commit) do
    fn _root, ref, _selector ->
      binding =
        Map.merge(source()["binding"], %{
          "default_commit" => commit,
          "selected_commit" => commit,
          "base_commit" => commit
        })

      {:ok,
       %{
         source:
           Map.merge(source(), %{
             "repository_ref" => ref,
             "github_repository" => "example/" <> ref,
             "github_repository_id" => %{"app" => 17, "library" => 18, "tools" => 19}[ref],
             "binding" => binding
           })
       }}
    end
  end

  defp commits(%Session{worker_job_document: job}) do
    [job["source"] | Enum.map(job["companions"], & &1["source"])]
    |> Enum.map(& &1["binding"]["default_commit"])
  end
end
