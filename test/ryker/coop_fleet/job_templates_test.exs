defmodule Ryker.CoopFleet.JobTemplatesTest do
  use ExUnit.Case, async: true
  alias Ryker.Admission.ReadySessions
  alias Ryker.CoopFleet.{JobSpec, JobTemplates}
  alias Ryker.Settings.{Environment, EnvironmentRepository, GitHubBinding, Repository, Work}

  test "repository-free jobs retain tools and semantic repair in an empty read-only workspace" do
    for purpose <- [
          :admission,
          :conversational,
          :incident,
          :learning,
          :schedule_governed,
          :schedule_read_only
        ] do
      execution = JobTemplates.execution(%Work{}, purpose, false)
      assert execution["mode"] == "normal"
      assert execution["repository_read_only"]
      refute Map.has_key?(execution, "project_env")
      refute Map.has_key?(execution, "project_mcp")
      assert execution["environment"] == %{}
      assert execution["check"] == %{"argv" => [], "environment" => %{}}
    end
  end

  # Coop's job-setup:2 refuses a job without finite per-container caps, and
  # Docker refuses a CPU cap above the host's cores: tenant's worker VM has six.
  test "weekly operational review can reach only its provider and has no repository or controller tools" do
    execution = JobTemplates.execution(%Work{}, :weekly_review, false)

    assert execution["egress"] == %{
             "mode" => "filtered",
             "rules" => [],
             "export_destinations" => false
           }

    assert execution["repository_read_only"]
    assert execution["environment"] == %{}
    refute Map.has_key?(execution, "project_mcp")
    refute Map.has_key?(execution, "project_env")

    job =
      Map.merge(execution, %{
        "version" => 2,
        "job_ref" => "ryker-weekly-review:test",
        "source" => nil,
        "companions" => []
      })

    assert {:ok, _digest} = JobSpec.digest(job)
  end

  test "worker sizing leaves the admitted policy digest intact" do
    # Pending sessions must still be able to freeze a job after a deploy.
    assert JobTemplates.execution(%Work{}, :contributor, true)["resources"] == %{
             "cpu_millis" => 1_500,
             "memory_bytes" => 2 * 1_073_741_824,
             "pids" => 4_096
           }
  end

  # Coop keeps a prepared routing agent running for the routing job's warm
  # idle timeout, and a session kept ready is handed out for at most its
  # maximum age. The agent has to outlast that by the five minutes a message
  # may take to reach its turn, or the message would start it cold again.
  # Every other job starts its agent on its first turn and stops it after
  # each, so none holds one of the worker's runtime slots while it idles.
  # Routing shared Work's hour-long turn timeout, and a waiting routing turn
  # gives its attempt back, so one that never finished held its conversation
  # for up to an hour (2026-10-04 review). Over 14 days to 2026-10-05 routing
  # attempts took 15 s at the median and 66 s at most.
  test "a routing turn is ended after five minutes, other work after an hour" do
    routing = JobTemplates.execution(%Work{}, :admission, false)
    assert routing["limits"]["turn_timeout_ms"] == 300_000

    for purpose <- [:conversational, :contributor, :deep, :incident, :learning, :standard] do
      assert JobTemplates.execution(%Work{}, purpose, false)["limits"]["turn_timeout_ms"] ==
               3_600_000
    end
  end

  test "only routing keeps a prepared agent running, and past a ready session's age" do
    for purpose <- [
          :conversational,
          :contributor,
          :deep,
          :incident,
          :learning,
          :schedule,
          :schedule_governed,
          :schedule_read_only,
          :standard
        ] do
      assert JobTemplates.execution(%Work{}, purpose, false)["limits"]["warm_idle_timeout_ms"] ==
               0
    end

    routing = JobTemplates.execution(%Work{}, :admission, false)
    warm_ms = routing["limits"]["warm_idle_timeout_ms"]
    assert warm_ms >= (ReadySessions.maximum_age_seconds() + 5 * 60) * 1_000

    job =
      Map.merge(routing, %{
        "version" => 2,
        "job_ref" => "ryker-admission-ready:#{Ecto.UUID.generate()}",
        "source" => nil,
        "companions" => []
      })

    assert {:ok, _digest} = JobSpec.digest(job)
  end

  test "controller templates require no worker or policy rows" do
    templates = JobTemplates.from_settings(snapshot())
    assert length(templates) == 31
    assert Enum.count(templates, &(&1.scope_kind == :installation)) == 7
    assert Enum.count(templates, &(&1.scope_kind == :repository)) == 14
    assert Enum.count(templates, &(&1.scope_kind == :environment)) == 10
    assert template(templates, :conversational).policy_name == "ryker-repo-app-conversation"
    assert template(templates, :knowledge).policy_name == "ryker-repo-app-knowledge"
  end

  # The first review should cover related callers without switching routine
  # verification or a code change to a more expensive model.
  test "the first review has its own read-only job in a repository and a shared environment" do
    work = %Work{}
    templates = JobTemplates.from_settings(snapshot())
    assert template(templates, :code_review)

    assert Enum.count(templates, &(&1.scope_kind == :environment and &1.purpose == :code_review)) ==
             2

    review = JobTemplates.execution(work, :code_review, true)
    assert review["targets"] == ["codex:gpt-6.3-astra/high@default"]
    assert review["repository_read_only"]
    refute review["preset_name"]
    assert JobTemplates.execution(work, :standard, true)["targets"] == work.standard_models
  end

  test "retained policy categories use the same model settings as generated jobs" do
    work = %Work{
      routing_models: ["routing"],
      conversation_models: ["conversation"],
      standard_models: ["standard"],
      deep_models: ["deep"],
      code_review_models: ["review"],
      contributor_models: ["contributor"],
      schedule_models: ["schedule"],
      incident_models: ["incident"],
      learning_models: ["learning"]
    }

    for template <- JobTemplates.from_settings(snapshot()) do
      field = JobTemplates.model_field_for_policy(template.policy_name)

      assert JobTemplates.execution(work, template.purpose, template.repositories != [])[
               "targets"
             ] == Map.fetch!(work, field)
    end

    assert JobTemplates.model_field_for_policy(nil) == nil
    assert JobTemplates.model_field_for_policy("unknown-deep") == nil
    assert JobTemplates.model_field_for_policy("ryker-deep") == nil
  end

  # Knowledge runs read whole repositories with nobody watching, on the
  # standard Work policy and its open network, so a file could have the model
  # fetch or send anything (2026-10-04 review). Work keeps the open network:
  # a person asked for it, and its tools need it.
  test "a knowledge run's job reaches only its model provider; every other job keeps the network" do
    work = %Work{standard_models: ["codex:gpt-5.6-sol/medium@default"]}
    knowledge = JobTemplates.execution(work, :knowledge, true)

    assert knowledge["egress"] == %{
             "mode" => "filtered",
             "rules" => [],
             "export_destinations" => false
           }

    # Coop runs a filtered repository job only in normal mode, read-only.
    assert {knowledge["mode"], knowledge["repository_read_only"]} == {"normal", true}
    assert knowledge["targets"] == work.standard_models

    for purpose <- [
          :admission,
          :conversational,
          :contributor,
          :deep,
          :incident,
          :learning,
          :schedule,
          :schedule_governed,
          :schedule_read_only,
          :standard
        ] do
      assert JobTemplates.execution(work, purpose, true)["egress"]["mode"] == "open"
    end

    templates = JobTemplates.from_settings(snapshot())

    refute template(templates, :knowledge).authority_digest ==
             template(templates, :standard).authority_digest
  end

  test "model choice changes execution but read-only classes share the same authority" do
    before = JobTemplates.from_settings(snapshot())

    assert template(before, :conversational).authority_digest ==
             template(before, :standard).authority_digest

    assert template(before, :standard).authority_digest ==
             template(before, :deep).authority_digest

    refute template(before, :standard).authority_digest ==
             template(before, :contributor).authority_digest

    snapshot = snapshot()

    changed = %{
      snapshot
      | work: %{snapshot.work | standard_models: ["codex:different-model/high@default"]}
    }

    after_change = JobTemplates.from_settings(changed)

    assert template(before, :standard).authority_digest ==
             template(after_change, :standard).authority_digest

    refute template(before, :standard).policy_digest ==
             template(after_change, :standard).policy_digest

    changed_account = %{
      snapshot
      | work: %{snapshot.work | standard_models: ["codex:different-model/high@other"]}
    }

    refute template(before, :standard).authority_digest ==
             template(JobTemplates.from_settings(changed_account), :standard).authority_digest
  end

  test "unavailable or unpinned source removes that repository and its dependent environment" do
    snapshot = snapshot()
    [app, companion] = snapshot.repositories

    for changed <- [%{app | github_access: :suspended}, %{app | source_commit: nil}] do
      templates = JobTemplates.from_settings(%{snapshot | repositories: [changed, companion]})
      assert length(templates) == 14
      refute Enum.any?(templates, &(&1.scope_kind == :environment or &1.scope_ref == "app"))
    end

    templates = JobTemplates.from_settings(%{snapshot | github_bindings: []})
    assert length(templates) == 7
  end

  test "adding or changing a companion changes environment authority" do
    snapshot = snapshot()
    templates = JobTemplates.from_settings(snapshot)

    environment =
      Enum.find(
        templates,
        &(&1.scope_kind == :environment and &1.repository_ref == "app" and &1.purpose == :standard)
      )

    refute environment.authority_digest == template(templates, :standard).authority_digest

    [scope] = snapshot.environments

    single = %{
      scope
      | repositories: [
          %EnvironmentRepository{repository_ref: "app", position: 0, access: :read_write}
        ]
    }

    refute Enum.any?(
             JobTemplates.from_settings(%{snapshot | environments: [single]}),
             &(&1.scope_kind == :environment)
           )
  end

  # Andrew, 2026-09-27: "can we here limit read or read/write access per
  # repo?" A repository an environment only reads is never a working copy
  # there, so no template opens it as one, writable or not: it is only ever
  # mounted beside the repositories work may change.
  test "a read-only repository is only mounted beside the repositories work may change" do
    snapshot = snapshot()
    [production] = snapshot.environments
    [app, library] = production.repositories
    limited = %{production | repositories: [app, %{library | access: :read_only}]}

    environment =
      %{snapshot | environments: [limited]}
      |> JobTemplates.from_settings()
      |> Enum.filter(&(&1.scope_kind == :environment))

    assert Enum.map(environment, & &1.purpose) |> Enum.sort() ==
             Enum.sort([:code_review, :conversational, :contributor, :deep, :standard])

    for template <- environment do
      assert template.repository_ref == "app"
      assert template.repositories == ["app", "library"]
    end
  end

  defp template(templates, purpose) do
    Enum.find(
      templates,
      &(&1.scope_kind == :repository and &1.scope_ref == "app" and &1.purpose == purpose)
    )
  end

  defp snapshot do
    %{
      work: %Work{},
      repositories:
        Enum.map(
          ["app", "library"],
          &%Repository{
            ref: &1,
            github_repository: "example/" <> &1,
            source_commit: String.duplicate("a", 40)
          }
        ),
      github_bindings: Enum.map(["app", "library"], &%GitHubBinding{repository_ref: &1}),
      environments: [
        %Environment{
          ref: "production",
          repositories: [
            %EnvironmentRepository{repository_ref: "app", position: 0, access: :read_write},
            %EnvironmentRepository{repository_ref: "library", position: 1, access: :read_write}
          ]
        }
      ]
    }
  end
end
