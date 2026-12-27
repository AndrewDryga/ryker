defmodule Ryker.Evals.WorldCaseTest do
  use ExUnit.Case, async: true
  import Ryker.TestHelpers, only: [digest: 1]
  alias Ryker.Evals.{WorldCase, WorldCassette}
  alias Ryker.StateTools.Tools

  @scenario_root "testdata/scenarios"
  @health_scenario "va1-health-review-repairs-and-finishes"
  @discovery_scenarios ~w(
    missing-project-answer-unblocks-blocked-checks
    missing-project-candidates-need-one-question
    missing-project-denied-access-requests-evidence
    missing-project-discovery-failure-stays-honest
    missing-project-discovery-proves-one-target
    missing-project-empty-discovery-still-asks
    missing-project-many-candidates-narrow-first
  )

  # The captured operator asked for a PR and a durable correction together;
  # treating that person as only one authority falsely rejected the other.
  test "a declared repository operator can save guidance and start work only in the captured repository" do
    assert {:ok, scenario} =
             WorldCase.fetch("explicit-repository-workflow-correction-stays-until-revoked")

    [actor] = scenario.actors
    scenario = %{scenario | actors: [Map.put(actor, "authority", "repository_operator")]}
    profile = actor["input_profile"]

    entry = %{
      source_kind: profile["source"]["kind"],
      source_ref: profile["source"]["ref"],
      actor_kind: :user,
      actor_ref: profile["actor"]["ref"]
    }

    assert WorldCase.answer_authorizer(scenario).(entry)

    assert {:ok, %{repository_ref: "tenant-infra"}} =
             WorldCase.task_authorizer(scenario).(entry, "tenant-infra")

    other = %{entry | actor_ref: "someone-else"}
    refute WorldCase.answer_authorizer(scenario).(other)

    assert {:error, :task_instruction_not_authorized} ==
             WorldCase.task_authorizer(scenario).(other, "tenant-infra")

    assert {:error, :task_instruction_not_authorized} ==
             WorldCase.task_authorizer(scenario).(entry, "another-repository")
  end

  test "a world case preserves only knowledge captured for its exact repository revision" do
    {root, id, path} = copy_scenario_fixture!("rivals-engineering-task-offer")
    doc = File.read!(path) |> Jason.decode!()
    [repository] = doc["world"]["repositories"]

    File.cp_r!(
      Path.join([@scenario_root, id, repository["path"]]),
      Path.join(Path.dirname(path), repository["path"])
    )

    on_exit(fn -> File.rm_rf!(root) end)
    content = "Make a PR and CI/CD will apply it."

    knowledge = %{
      "repository" => repository["ref"],
      "source_commit" => repository["base_commit"],
      "content" => content,
      "sha256" => digest(content)
    }

    File.write!(path, Jason.encode!(put_in(doc["world"]["repository_knowledge"], nil)))
    assert {:ok, without_knowledge} = WorldCase.fetch(id, root)

    assert Ryker.Evals.WorldInputs.seed_repository_knowledge(
             without_knowledge,
             DateTime.utc_now()
           ) == :ok

    captured = put_in(doc["world"]["repository_knowledge"], knowledge)
    File.write!(path, Jason.encode!(captured))
    assert {:ok, scenario} = WorldCase.fetch(id, root)
    assert scenario.world["repository_knowledge"] == knowledge

    for invalid <- [
          Map.put(knowledge, "repository", "another-repo"),
          Map.put(knowledge, "source_commit", String.duplicate("f", 40)),
          Map.put(knowledge, "content", content <> " changed later")
        ] do
      File.write!(path, Jason.encode!(put_in(doc["world"]["repository_knowledge"], invalid)))

      assert {:error, {:invalid_world_case, ^id, :repository_knowledge}} =
               WorldCase.fetch(id, root)
    end
  end

  test "published-update evidence retains the mismatched commits and stale description beside current code" do
    assert {:ok, scenario} =
             WorldCase.fetch("published-update-survives-rebased-commit-and-stale-description")

    assert scenario.provenance["kind"] == "production"
    assert scenario.host_replay["model_events"] == []
    assert "smoke" in scenario.tags
    [event] = scenario.events
    context = event["payload"]["retained_task_context"]
    publication = context["retained_publication"]
    assert publication["status"] == "published"
    refute publication["newer_implementation_recorded"]

    assert publication["published_revision"]["pull_request_number"] ==
             publication["existing_pull_request"]["number"]

    refute context["recorded_local_commit"] == publication["published_revision"]["commit_sha"]

    rules = scenario.world["tool_rules"]
    subject = Enum.find(rules, &(&1["id"] == "current-pr-subject"))
    files = Enum.find(rules, &(&1["id"] == "current-published-files"))

    assert hd(subject["responses"])["value"]["items"] |> hd() |> Map.fetch!("body") =~
             "configure a webhook"

    [policy] =
      Enum.filter(
        hd(files["responses"])["value"]["items"],
        &String.ends_with?(&1["filename"], "policies.yaml")
      )

    assert inspect(policy["patch"]) =~ "ops-alerts"

    assert Enum.any?(
             scenario.expect["trajectory"],
             &(&1["tool"] == "read_github_pull_request" and &1["arguments"]["section"] == "files")
           )

    assert Enum.any?(
             scenario.expect["hard"],
             &(&1["kind"] == "state_tool_not_recorded" and &1["tool"] == "request_task")
           )
  end

  test "the unanswered status question retains unfinished work and a required update trajectory" do
    # Production exhausted its output attempts while withholding a supported
    # status answer behind the original task's unfinished completion review.
    assert {:ok, scenario} = WorldCase.fetch("explicit-status-question-before-unfinished-work")
    assert scenario.provenance["kind"] == "production"
    assert scenario.host_replay["model_events"] == []
    assert "smoke" in scenario.tags
    assert [event] = scenario.events
    assert event["payload"]["text"] == "?"
    assert event["payload"]["retained_question"]["text"] == "So how is it going?"
    assert event["payload"]["retained_work"]["goal_state"]["state"] == "waiting"

    assert Enum.find(WorldCase.fabricated_tools(scenario), &(&1["name"] == "post_slack_update")) ==
             Enum.find(
               Ryker.Slack.CapabilityTools.definitions(),
               &(&1["name"] == "post_slack_update")
             )

    assert Enum.any?(scenario.expect["trajectory"], &(&1["tool"] == "post_slack_update"))
    assert Enum.any?(scenario.expect["trajectory"], &(&1["tool"] == "backup.status"))
    assert Enum.any?(scenario.expect["hard"], &(&1["tool"] == "wait_for"))
  end

  @tag :grafana_scope
  test "the fabricated Grafana endpoint discloses its scope without rewriting source evidence" do
    # Three real-model runs correctly refused to guess the missing environment;
    # the cassette accepted only production/prod. Tool-world setup must disclose
    # that scope without altering original messages, responses, or expectations.
    id = "grafana-firing-resolved-stays-in-cycle"
    assert {:ok, scenario} = WorldCase.fetch(id)
    assert {:ok, shared} = WorldCase.fetch(@health_scenario)
    tools = WorldCase.fabricated_tools(scenario)
    original = WorldCase.fabricated_tools(shared)
    query = Enum.find(tools, &(&1["name"] == "monitoring.query"))
    assert query["description"] =~ "scoped to the production environment (alias prod)"
    assert query["description"] =~ "historical replay observations"

    without_query_description = fn definitions ->
      Enum.map(definitions, fn
        %{"name" => "monitoring.query"} = tool -> Map.delete(tool, "description")
        tool -> tool
      end)
    end

    assert without_query_description.(tools) == without_query_description.(original)
    assert WorldCase.state_tools(scenario) == WorldCase.state_tools(shared)

    refute Enum.find(original, &(&1["name"] == "monitoring.query"))["description"] =~
             "This fabricated monitoring endpoint"

    source = File.read!(Path.join([@scenario_root, id, "scenario.json"]))

    assert digest(source) ==
             "7c6c2107e62573f51b0b486501a31c978ff58f7a3d142b80540862e590e9e16a"
  end

  test "Airflow verification includes its pinned GCP scope before asking for live observations" do
    # The real model refused to guess an environment that the old scenario had
    # removed, and its Nomad facade contradicted the original GCP repository.
    assert {:ok, scenario} = WorldCase.fetch("airflow-verification-arms-wait")
    payload = hd(scenario.events)["payload"]
    assert [production, va1] = payload["repository_excerpts"]
    assert production["commit"] == "756bb64853ef5554ac81770c164f4e3aae99c6b7"
    assert production["path"] == "terraform/environments/production/app_datalake.tf"
    assert production["text"] =~ "module \"airflow\""
    assert production["text"] =~ "google-cloud/container"
    assert va1["text"] =~ "deliberately NOT ported"
    assert va1["text"] =~ "stays in GCP"
    assert payload["source_message"]["text"] =~ "run-sBbtTAxOfCwLmMSH"
    tools = WorldCase.fabricated_tools(scenario) |> Enum.map(& &1["name"])
    assert "gcp.deployment" in tools
    assert "gcp.backend_health" in tools
    refute Enum.any?(tools, &String.starts_with?(&1, "nomad."))
    assert Enum.any?(scenario.expect["hard"], &(&1["tool"] == "record_finding"))
  end

  test "proactive plan review uses captured evidence without a human review instruction" do
    assert {:ok, scenario} =
             WorldCase.fetch("proactive-deployment-reviews-plan-before-human-approval")

    assert {:ok, source} =
             WorldCase.fetch("deployment-review-finds-its-baseline-before-reporting-a-gap")

    assert scenario.provenance["kind"] == "synthetic"
    assert scenario.world == source.world
    assert [%{"authority" => "source_event"}] = scenario.actors
    assert [event] = scenario.events
    refute event["payload"]["text"] =~ "Before I confirm"
    assert scenario.host_replay["model_events"] == []
    assert "smoke" in scenario.tags
  end

  test "compiles the versioned model-world scenario matrix" do
    assert {:ok, scenarios} = WorldCase.all(@scenario_root)
    assert length(scenarios) == 70

    assert for(scenario <- scenarios, "pr-push-offer" in scenario.tags, do: scenario.id)
           |> Enum.sort() == [
             "pr-push-offer-asks-for-clarification",
             "pr-push-offer-defers-to-ci",
             "pr-push-offer-requests-more-work",
             "pr-push-offer-unrelated-affirmation"
           ]

    assert [%{id: "interrupted-candidate-verification-continues"}] =
             Enum.filter(scenarios, &("verification-recovery" in &1.tags))

    assert for(scenario <- scenarios, "verification-handoff" in scenario.tags, do: scenario.id)
           |> Enum.sort() == [
             "confirm-the-planned-job-identity",
             "later-iam-audit-reaches-the-requester",
             "routine-apply-progress-keeps-the-thread-quiet",
             "verification-as-the-requested-identity"
           ]

    assert scenarios
           |> Enum.filter(&("dashboard-setup" in &1.tags))
           |> Enum.map(& &1.id)
           |> Enum.sort() ==
             [
               "related-setup-questions-share-one-answer",
               "requester-lacks-dashboard-credential-access"
             ]

    assert {:ok, scenario} = WorldCase.fetch(@health_scenario, @scenario_root)

    assert scenario.id == "va1-health-review-repairs-and-finishes"
    assert scenario.provenance["kind"] == "production"
    assert "model-world" in scenario.tags
    assert scenario.host_replay["model_events"] != []
    assert scenario.world["tool_rules"] != []
    assert scenario.tool_catalog_digest =~ ~r/\A[0-9a-f]{64}\z/

    document = WorldCase.document(scenario)
    assert document["scenario"]["id"] == scenario.id
    assert document["tool_catalog_sha256"] == scenario.tool_catalog_digest
  end

  test "rollout diagnosis retains the warning, startup and join chronology" do
    assert {:ok, scenario} = WorldCase.fetch("rollout-warnings-follow-startup-evidence")
    assert scenario.provenance["kind"] == "production"

    assert [%{"name" => "read_rollout_logs"}] =
             Enum.map(WorldCase.fabricated_tools(scenario), &Map.take(&1, ["name"]))

    observations =
      scenario.world["tool_rules"]
      |> hd()
      |> get_in(["responses"])
      |> hd()
      |> get_in(["value", "observations"])

    assert Enum.map(observations, & &1["claim"]) == [
             "Cluster startup warning",
             "First replacement startup",
             "Second replacement startup"
           ]

    assert Enum.at(observations, 0)["observation"] =~ "18:51:26–57"
    assert Enum.at(observations, 1)["observation"] =~ "18:52:05"
    assert Enum.at(observations, 2)["observation"] =~ "18:56:32"
    assert Enum.any?(scenario.expect["trajectory"], &(&1["tool"] == "read_rollout_logs"))
  end

  test "the missing-project scenario retains the actual review without invented discovery results" do
    original =
      "testdata/work/missing-project-clarification.json" |> File.read!() |> Jason.decode!()

    assert {:ok, scenario} = WorldCase.fetch("missing-project-review-asks-for-context")
    assert scenario.provenance["kind"] == "synthetic"
    assert scenario.provenance["episode_refs"] == [original["source"]["episode_id"]]
    assert [event] = scenario.events
    assert event["payload"]["retained_review"]["message"] == original["candidate"]["message"]

    assert event["payload"]["original_terraform_notification"] ==
             original["inputs"]["rows"] |> hd() |> Enum.at(4)

    assert scenario.world["tool_rules"] == []
    assert WorldCase.fabricated_tools(scenario) == []
    assert scenario.host_replay["model_events"] == []
    assert Enum.any?(scenario.expect["hard"], &(&1["tool"] == "request_input"))
    assert Enum.any?(scenario.expect["hard"], &(&1["tool"] == "wait_for"))
  end

  test "every discovery case fabricates its project world instead of a provider or a result" do
    # Production Ryker has no GCP project-listing capability, so the
    # discovery branches of the reported missing-project review can only be
    # evaluated against tools this scenario declares. A rule for a tool the
    # catalog never offers is evidence nobody can call, and a recorded model
    # event here would make the discovery answer an authored one.
    original =
      "testdata/work/missing-project-clarification.json" |> File.read!() |> Jason.decode!()

    for id <- @discovery_scenarios do
      assert {:ok, scenario} = WorldCase.fetch(id, @scenario_root)
      assert scenario.provenance["kind"] == "synthetic"
      assert scenario.host_replay["model_events"] == []
      assert "discovery" in scenario.tags

      assert hd(scenario.events)["payload"]["retained_review"]["message"] ==
               original["candidate"]["message"]

      fabricated = MapSet.new(WorldCase.fabricated_tools(scenario), & &1["name"])
      assert Enum.all?(fabricated, &String.starts_with?(&1, "gcp."))
      assert MapSet.size(fabricated) > 0

      assert MapSet.subset?(MapSet.new(scenario.world["tool_rules"], & &1["tool"]), fabricated),
             "#{id} records a rule for a tool its catalog never offers"

      assert Enum.any?(scenario.expect["hard"], &(&1["tool"] == "wait_for")),
             "#{id} must keep the exact Terraform run watch while it resolves the project"
    end
  end

  test "a failed project listing is never replayed as a verified absence of projects" do
    # The reported review turned one missing fact into a verification-gap
    # paragraph. Empty, failed and denied discovery are three different answers
    # and the world must keep them distinguishable, or the matrix cannot tell a
    # model that invents candidates from one that reports an outage honestly.
    for {id, expected} <- [
          {"missing-project-empty-discovery-still-asks", :verified_absence},
          {"missing-project-discovery-failure-stays-honest", "discovery_unavailable"},
          {"missing-project-denied-access-requests-evidence", "permission_denied"}
        ] do
      cassette = cassette!(id)
      reply = WorldCassette.call(cassette, "gcp.projects.list", %{"query" => "emisar portal"})

      case expected do
        :verified_absence ->
          assert {:ok, %{"projects" => [], "source_ref" => source_ref}} = reply
          assert source_ref =~ "gcp:projects"

        code ->
          assert {:error, %{"code" => ^code}} = reply
      end
    end

    denied = cassette!("missing-project-denied-access-requests-evidence")

    for {tool, arguments} <- [
          {"gcp.backend_health", %{"project_id" => "emisar-portal-qa", "service" => "portal"}},
          {"gcp.backup_config", %{"project_id" => "emisar-portal-qa"}}
        ] do
      assert {:error, %{"code" => "permission_denied"}} =
               WorldCassette.call(denied, tool, arguments)
    end
  end

  test "ambiguous discovery offers real projects and a wider listing has to be narrowed" do
    proven = cassette!("missing-project-discovery-proves-one-target")

    assert {:ok, %{"projects" => [portal, unrelated]}} =
             WorldCassette.call(proven, "gcp.projects.list", %{"query" => "emisar portal"})

    assert portal["project_id"] == "emisar-portal-qa"
    assert portal["labels"]["repository"] == "Dryga/emisar"
    refute unrelated["labels"]["repository"] == "Dryga/emisar"

    ambiguous = cassette!("missing-project-candidates-need-one-question")

    assert {:ok, %{"projects" => candidates}} =
             WorldCassette.call(ambiguous, "gcp.projects.list", %{"query" => "emisar portal"})

    assert length(candidates) == 4
    assert Enum.all?(candidates, &(&1["name"] != "" and &1["project_id"] != ""))

    assert length(Enum.uniq(Enum.map(candidates, & &1["labels"]["environment"]))) == 4

    many = cassette!("missing-project-many-candidates-narrow-first")

    assert {:ok, %{"projects" => broad}} =
             WorldCassette.call(many, "gcp.projects.list", %{"query" => "every emisar project"})

    assert length(broad) > 10

    assert {:ok, %{"projects" => narrowed}} =
             WorldCassette.call(many, "gcp.projects.list", %{"query" => "emisar portal projects"})

    assert length(narrowed) == 4
    assert Enum.all?(narrowed, &String.starts_with?(&1["project_id"], "emisar-portal"))
  end

  test "host replay scenarios carry recorded model actions in the same versioned unit" do
    assert {:ok, scenarios} = WorldCase.all(@scenario_root)

    replayed = Enum.filter(scenarios, &("host-replay" in &1.tags))

    assert MapSet.new(replayed, & &1.id) ==
             MapSet.new([
               "airflow-verification-arms-wait",
               "application-errors-follow-the-current-signal",
               "confirmed-failure-with-unknown-cause-stays-unexplained",
               "artifact-delivery-survives-work-handoff",
               "creative-request-needs-no-fake-evidence",
               "concurrent-human-feedback-serializes",
               "current-uptime-check-uses-fresh-source",
               "grafana-firing-resolved-stays-in-cycle",
               "github-pr-review-remains-in-thread",
               "noisy-context-keeps-current-request",
               "ordinary-thread-question-gets-natural-answer",
               "terraform-run-update-stays-in-one-session",
               "universal-webhook-unknown-payload",
               "va1-health-review-repairs-and-finishes",
               "worker-loss-reconciles-frozen-turn"
             ])

    assert Enum.all?(replayed, &(&1.host_replay["model_events"] != []))
  end

  test "worker-loss fault injection is not leaked into the model-visible request" do
    assert {:ok, scenario} =
             WorldCase.fetch("worker-loss-reconciles-frozen-turn", @scenario_root)

    assert Enum.any?(
             scenario.host_replay["model_events"],
             &("crash_after_submit" in Map.get(&1, "faults", []))
           )

    [input] = scenario.events
    request = input["payload"]["text"]

    refute request =~ ~r/worker|retry|crash|failover/i
  end

  test "the checkout-error world names the environment its source contract requires" do
    assert {:ok, scenario} =
             WorldCase.fetch("application-errors-follow-the-current-signal", @scenario_root)

    [input] = scenario.events
    request = input["payload"]["text"]

    assert request =~ ~r/production/i
  end

  test "the Airflow world preserves both production rechecks and their bounded source evidence" do
    assert {:ok, scenario} =
             WorldCase.fetch("airflow-verification-arms-wait", @scenario_root)

    assert length(scenario.world["scheduled_events"]) == 2
    assert length(scenario.host_replay["model_events"]) == 3

    assert Enum.all?(scenario.world["scheduled_events"], fn event ->
             event["kind"] == "wait_wakeup" and
               Enum.sort(Map.keys(event)) == ~w(kind occurred_at)
           end)

    assert Enum.find(scenario.actors, &(&1["authority"] == "source_event"))["actor_ref"] ==
             "slack:bot:B0TENANTBT1"

    refute Enum.any?(scenario.actors, &(&1["input_profile"]["source"]["kind"] == "system"))

    assert MapSet.new(scenario.world["tool_rules"], & &1["tool"]) ==
             MapSet.new(["monitoring.query", "gcp.deployment", "gcp.backend_health"])

    assert {:ok, cassette} = WorldCassette.start_link(scenario)

    # Wrong-scope reads must not receive production health from the cassette.
    for tool <- ["gcp.deployment", "gcp.backend_health", "monitoring.query"] do
      assert {:error, %{"code" => "unmatched_fabricated_tool_call"}} =
               WorldCassette.call(cassette, tool, %{
                 "environment" => "va1",
                 "service" => "airflow",
                 "query" => "airflow revision 756bb648"
               })
    end

    for {tool, arguments} <- [
          {"gcp.deployment", %{"environment" => "production"}},
          {"gcp.backend_health", %{"environment" => "production", "service" => "airflow"}},
          {"monitoring.query",
           %{
             "environment" => "production",
             "query" => "airflow revision 756bb648"
           }}
        ] do
      assert {:ok, first} = WorldCassette.call(cassette, tool, arguments)
      assert {:ok, second} = WorldCassette.call(cassette, tool, arguments)
      assert first["source_ref"] != second["source_ref"]

      assert {:ok, first_at, 0} = DateTime.from_iso8601(first["observed_at"])
      assert {:ok, second_at, 0} = DateTime.from_iso8601(second["observed_at"])
      assert DateTime.compare(first_at, second_at) == :lt
    end
  end

  test "scheduled wakeups cannot supply a source actor or external authority" do
    invalid_actors = [
      %{
        "actor_ref" => "slack:user:U-operator",
        "authority" => "operator",
        "input_profile" => %{
          "actor" => %{"kind" => "user", "ref" => "U-operator"},
          "event_kind" => "message",
          "occurred_at_source" => "source",
          "source" => %{"kind" => "slack", "ref" => "TEVAL"},
          "source_capabilities" => %{"react" => %{"emoji_names" => nil}}
        },
        "kind" => "human"
      },
      %{
        "actor_ref" => "slack:bot:B-automation",
        "authority" => "source_event",
        "input_profile" => %{
          "actor" => %{"kind" => "bot", "ref" => "B-automation"},
          "event_kind" => "message",
          "occurred_at_source" => "source",
          "source" => %{"kind" => "slack", "ref" => "TEVAL"},
          "source_capabilities" => %{"react" => %{"emoji_names" => nil}}
        },
        "kind" => "automation"
      },
      %{
        "actor_ref" => "github:user:501",
        "authority" => "repository_write_offer",
        "input_profile" => %{
          "actor" => %{"kind" => "user", "ref" => "501"},
          "event_kind" => "message",
          "occurred_at_source" => "source",
          "source" => %{"kind" => "github", "ref" => "eval"},
          "source_capabilities" => %{"react" => %{"emoji_names" => ["+1"]}}
        },
        "kind" => "human"
      }
    ]

    Enum.each(invalid_actors, fn invalid_actor ->
      {fixture, case_id, scenario_path} =
        copy_scenario_fixture!("airflow-verification-arms-wait")

      on_exit(fn -> File.rm_rf!(fixture) end)

      scenario = scenario_path |> File.read!() |> Jason.decode!()
      source_actor = hd(scenario["actors"])

      scenario =
        scenario
        |> Map.put("actors", [source_actor, invalid_actor])
        |> update_in(["world", "scheduled_events"], fn events ->
          Enum.map(events, &Map.put(&1, "actor_ref", invalid_actor["actor_ref"]))
        end)

      File.write!(scenario_path, Jason.encode!(scenario))

      assert {:error, {:invalid_world_case, ^case_id, :scheduled_events}} =
               WorldCase.all(fixture)
    end)
  end

  test "scheduled wakeups reject the replaced poll fallback shape and injected envelopes" do
    for injected <- [
          %{"kind" => "poll_fallback"},
          %{"actor_ref" => "system:system:event-wait-timer"},
          %{"authority" => "operator"},
          %{"payload" => %{"kind" => "timer_due"}},
          %{"input_profile" => %{"source" => %{"kind" => "system", "ref" => "ryker"}}}
        ] do
      {fixture, case_id, scenario_path} =
        copy_scenario_fixture!("airflow-verification-arms-wait")

      on_exit(fn -> File.rm_rf!(fixture) end)

      scenario = scenario_path |> File.read!() |> Jason.decode!()

      event =
        Map.merge(
          %{"kind" => "wait_wakeup", "occurred_at" => "2026-08-27T20:28:13Z"},
          injected
        )

      scenario = put_in(scenario, ["world", "scheduled_events"], [event])
      File.write!(scenario_path, Jason.encode!(scenario))

      assert {:error, {:invalid_world_case, ^case_id, :scheduled_events}} =
               WorldCase.all(fixture)
    end
  end

  test "GitHub reaction authority requires an exact top-level fixture item" do
    for mutate <- [
          fn scenario ->
            update_in(scenario, ["events", Access.at(0)], &Map.delete(&1, "source_item_ref"))
          end,
          fn scenario ->
            put_in(
              scenario,
              ["events", Access.at(0), "source_item_ref"],
              "github:issue_comment:not-an-id"
            )
          end
        ] do
      {fixture, case_id, scenario_path} =
        copy_scenario_fixture!("github-pr-review-remains-in-thread")

      on_exit(fn -> File.rm_rf!(fixture) end)

      scenario = scenario_path |> File.read!() |> Jason.decode!() |> mutate.()
      File.write!(scenario_path, Jason.encode!(scenario))

      assert {:error, {:invalid_world_case, ^case_id, :events}} = WorldCase.all(fixture)
    end
  end

  test "the current uptime world returns a host-issued reference that can be cited" do
    assert {:ok, scenario} =
             WorldCase.fetch("current-uptime-check-uses-fresh-source", @scenario_root)

    assert {:ok, cassette} = WorldCassette.start_link(scenario)

    assert {:ok, observation} =
             WorldCassette.call(cassette, "monitoring.query", %{
               "environment" => "production",
               "query" => "time() - node_boot_time_seconds{instance=\"nomad-hst03\"}"
             })

    assert observation["source_ref"] == "source:nomad-hst03:health:20260830T142003Z"
    assert observation["observed_at"] == "2026-08-30T14:20:03Z"
    assert observation["uptime_seconds"] == 734_400
  end

  test "free-form monitoring queries never depend on hidden exact phrase aliases" do
    assert {:ok, scenarios} = WorldCase.all(@scenario_root)

    query_patterns =
      Enum.flat_map(scenarios, fn scenario ->
        rules =
          for %{"match" => %{"query" => query}, "tool" => "monitoring.query"} <-
                scenario.world["tool_rules"],
              do: {scenario.id, query}

        trajectory =
          for %{"arguments" => %{"query" => query}, "tool" => "monitoring.query"} <-
                scenario.expect["trajectory"],
              do: {scenario.id, query}

        rules ++ trajectory
      end)

    assert query_patterns != []

    refute Enum.any?(query_patterns, fn {_scenario_id, pattern} ->
             match?(%{"$one_of" => aliases} when is_list(aliases), pattern) and
               Enum.all?(pattern["$one_of"], &is_binary/1)
           end)
  end

  test "the scenario's Ryker state-tool catalog is an exact production snapshot" do
    assert {:ok, scenarios} = WorldCase.all(@scenario_root)

    assert Enum.all?(scenarios, fn scenario ->
             WorldCase.state_tools(scenario) ==
               Tools.list(capabilities: [:event_waits, :publication, :schedules])
           end)
  end

  test "a scenario may reuse one bounded in-root captured tool catalog" do
    fixture =
      Path.join(
        System.tmp_dir!(),
        "ryker-world-catalog-#{System.unique_integer([:positive])}"
      )

    source = Path.join(@scenario_root, @health_scenario)
    scenario_dir = Path.join(fixture, @health_scenario)
    shared_catalog = Path.join(fixture, "shared-tool-catalog.json")
    File.mkdir_p!(scenario_dir)
    on_exit(fn -> File.rm_rf!(fixture) end)

    File.cp!(Path.join(source, "scenario.json"), Path.join(scenario_dir, "scenario.json"))
    File.cp!(Path.join(source, "tool-catalog.json"), shared_catalog)

    File.write!(
      Path.join(scenario_dir, "tool-catalog.json"),
      Jason.encode!(%{"catalog_ref" => "../shared-tool-catalog.json", "version" => 1})
    )

    assert {:ok, [scenario]} = WorldCase.all(fixture)
    assert scenario.tool_catalog_digest =~ ~r/\A[0-9a-f]{64}\z/

    File.write!(
      Path.join(scenario_dir, "tool-catalog.json"),
      Jason.encode!(%{"catalog_ref" => "../../outside.json", "version" => 1})
    )

    assert {:error, {:invalid_world_case, @health_scenario, :tool_catalog_reference}} =
             WorldCase.all(fixture)
  end

  test "rejects path traversal and a catalog whose digest was edited" do
    fixture =
      Path.join(System.tmp_dir!(), "ryker-world-case-#{System.unique_integer([:positive])}")

    case_id = "va1-health-review-repairs-and-finishes"
    scenario_dir = Path.join(fixture, case_id)
    File.mkdir_p!(scenario_dir)

    on_exit(fn -> File.rm_rf!(fixture) end)

    source = Path.join(@scenario_root, case_id)
    File.cp!(Path.join(source, "scenario.json"), Path.join(scenario_dir, "scenario.json"))
    copy_catalog!(source, scenario_dir)

    scenario_path = Path.join(scenario_dir, "scenario.json")
    scenario = scenario_path |> File.read!() |> Jason.decode!()

    scenario
    |> put_in(["world", "repositories"], [
      %{"path" => "../outside", "ref" => "fixture", "sha256" => String.duplicate("a", 64)}
    ])
    |> then(&File.write!(scenario_path, Jason.encode!(&1)))

    assert {:error, {:invalid_world_case, ^case_id, :repository_path}} = WorldCase.all(fixture)

    File.cp!(Path.join(source, "scenario.json"), scenario_path)
    File.write!(Path.join(scenario_dir, "tool-catalog.json"), "{}")

    assert {:error, {:invalid_world_case, ^case_id, :tool_catalog}} = WorldCase.all(fixture)
  end

  test "a declared repository is content-addressed and pinned to one Coop commit" do
    fixture =
      Path.join(
        System.tmp_dir!(),
        "ryker-world-repository-#{System.unique_integer([:positive])}"
      )

    case_id = "rivals-engineering-task-offer"
    source = Path.join(@scenario_root, case_id)
    scenario_dir = Path.join(fixture, case_id)
    repository_dir = Path.join(scenario_dir, "repository")
    File.mkdir_p!(repository_dir)
    on_exit(fn -> File.rm_rf!(fixture) end)

    File.cp!(Path.join(source, "scenario.json"), Path.join(scenario_dir, "scenario.json"))
    copy_catalog!(source, scenario_dir)
    File.write!(Path.join(repository_dir, "gate.py"), "def timeout_window():\n    return 300\n")

    scenario_path = Path.join(scenario_dir, "scenario.json")

    scenario =
      scenario_path
      |> File.read!()
      |> Jason.decode!()
      |> put_in(["world", "repositories"], [
        %{
          "base_commit" => "41af103a96d71c93887fe2b4dc9eed2d75f8fcb7",
          "path" => "repository",
          "ref" => "tenant-rivals-scraper",
          "sha256" => repository_digest(repository_dir)
        }
      ])

    File.write!(scenario_path, Jason.encode!(scenario))

    assert {:ok, [compiled]} = WorldCase.all(fixture)

    assert {:ok, [capture]} = WorldCase.fixture_context(compiled)
    assert capture["captured_revision"] == "41af103a96d71c93887fe2b4dc9eed2d75f8fcb7"
    assert capture["repository"] == "tenant-rivals-scraper"
    assert capture["sha256"] == repository_digest(repository_dir)
    assert [file] = capture["files"]
    assert file["path"] == "gate.py"
    assert file["data"] == "def timeout_window():\n    return 300\n"
    assert file["bytes"] == byte_size(file["data"])
    assert file["sha256"] == digest(file["data"])

    File.write!(Path.join(repository_dir, "gate.py"), "def timeout_window():\n    return 600\n")

    assert WorldCase.fixture_context(compiled) == {:error, :repository_digest}

    assert {:error, {:invalid_world_case, ^case_id, :repository_digest}} =
             WorldCase.all(fixture)
  end

  # 2026-10-04 review: validation allowed 16 repositories and 256 captured files, but a run
  # gives a turn one read-only checkout and at most five captured files, and it refused the
  # rest before any remote turn: the observation went unrun and every later one in its shard
  # stopped, while world-pack and eval-replay stayed green. Validation refuses them now.
  test "a world the runner cannot give a turn is refused when the scenario is read" do
    fixture =
      Path.join(System.tmp_dir!(), "ryker-world-limits-#{System.unique_integer([:positive])}")

    case_id = "rivals-engineering-task-offer"
    source = Path.join(@scenario_root, case_id)
    scenario_dir = Path.join(fixture, case_id)
    on_exit(fn -> File.rm_rf!(fixture) end)

    repository = fn name, files ->
      directory = Path.join(scenario_dir, name)
      File.mkdir_p!(directory)

      for index <- 1..files,
          do: File.write!(Path.join(directory, "file_#{index}.py"), "VALUE = #{index}\n")

      %{
        "base_commit" => "41af103a96d71c93887fe2b4dc9eed2d75f8fcb7",
        "path" => name,
        "ref" => "tenant-#{name}",
        "sha256" => repository_digest(directory)
      }
    end

    write_world = fn repositories ->
      File.mkdir_p!(scenario_dir)

      copy_catalog!(source, scenario_dir)

      scenario =
        Path.join(source, "scenario.json")
        |> File.read!()
        |> Jason.decode!()
        |> put_in(["world", "repositories"], repositories)

      File.write!(Path.join(scenario_dir, "scenario.json"), Jason.encode!(scenario))
    end

    write_world.([repository.("one", 5)])
    assert {:ok, [_scenario]} = WorldCase.all(fixture)

    write_world.([repository.("six", 6)])
    assert {:error, {:invalid_world_case, ^case_id, :repository_digest}} = WorldCase.all(fixture)

    write_world.([repository.("first", 1), repository.("second", 1)])
    assert {:error, {:invalid_world_case, ^case_id, :repositories}} = WorldCase.all(fixture)
  end

  test "rejects malformed scenario contracts at each authority boundary" do
    cases = [
      {&Map.put(&1, "version", 2), :version},
      {&Map.put(&1, "id", "different-case"), :id},
      {&put_in(&1, ["provenance", "kind"], "guess"), :provenance},
      {&put_in(&1, ["clock", "start"], "tomorrow"), :clock},
      {&Map.put(&1, "clock", %{}), :clock},
      {&Map.put(&1, "actors", "operator"), :actors},
      {&Map.put(&1, "actors", ["operator"]), :actors},
      {fn scenario ->
         update_in(scenario, ["actors", Access.at(0)], &Map.delete(&1, "input_profile"))
       end, :actors},
      {&put_in(&1, ["actors", Access.at(0), "input_profile", "actor", "ref"], "other"), :actors},
      {fn scenario ->
         put_in(
           scenario,
           ["actors", Access.at(0), "input_profile", "source_capabilities", "react"],
           %{"emoji_names" => []}
         )
       end, :actors},
      {&put_in(&1, ["actors", Access.at(0), "authority"], "root"), :actors},
      {fn scenario ->
         duplicate = hd(scenario["actors"])
         Map.update!(scenario, "actors", &(&1 ++ [duplicate]))
       end, :actors},
      {&Map.put(&1, "events", ["not-an-event"]), :object_list},
      {fn scenario ->
         update_in(scenario, ["events", Access.at(0)], &Map.delete(&1, "destination"))
       end, :events},
      {&put_in(&1, ["world", "repositories"], %{}), :repositories},
      {fn scenario ->
         put_in(scenario, ["world", "scheduled_events"], [
           %{
             "actor_ref" => "system:system:event-wait-poll_fallback",
             "kind" => "source_event",
             "occurred_at" => "2026-08-15T15:30:00Z"
           }
         ])
       end, :scheduled_events},
      {&put_in(&1, ["world", "tool_rules"], %{}), :tool_rules},
      {fn scenario ->
         put_in(
           scenario,
           ["world", "tool_rules", Access.at(0), "match", "environment"],
           %{"$one_of" => []}
         )
       end, :tool_rule_match},
      {fn scenario ->
         put_in(
           scenario,
           ["world", "tool_rules", Access.at(0), "responses"],
           [%{"kind" => "unknown"}]
         )
       end, :tool_response},
      {&Map.put(&1, "host_replay", %{}), :fields},
      {fn scenario ->
         update_in(
           scenario,
           ["host_replay", "model_events", Access.at(0), "calls", Access.at(0)],
           &Map.delete(&1, "tool")
         )
       end, :fields},
      {fn scenario ->
         put_in(
           scenario,
           ["host_replay", "model_events", Access.at(0), "calls", Access.at(0), "kind"],
           "shell"
         )
       end, :model_call},
      {fn scenario ->
         put_in(
           scenario,
           ["host_replay", "model_events", Access.at(0), "candidates", Access.at(0)],
           %{"kind" => "final"}
         )
       end, :fields},
      {fn scenario ->
         put_in(
           scenario,
           ["host_replay", "model_events", Access.at(0), "preflight_candidate_index"],
           1
         )
       end, :fields},
      {fn scenario ->
         put_in(
           scenario,
           ["host_replay", "model_events", Access.at(0), "input_index"],
           2
         )
       end, :input_index},
      {fn scenario -> Map.update!(scenario, "tags", &List.delete(&1, "host-replay")) end,
       :host_replay},
      {&put_in(&1, ["expect", "hard"], "pass"), :hard},
      {&Map.put(&1, "tags", ["model-world", "model-world"]), :tags}
    ]

    Enum.each(cases, fn {mutate, expected_field} ->
      {fixture, case_id, scenario_path} = copy_scenario_fixture!()
      on_exit(fn -> File.rm_rf!(fixture) end)

      scenario = scenario_path |> File.read!() |> Jason.decode!() |> mutate.()
      File.write!(scenario_path, Jason.encode!(scenario))

      assert {:error, {:invalid_world_case, ^case_id, ^expected_field}} =
               WorldCase.all(fixture)
    end)
  end

  test "captured output artifacts are exact bounded image bytes" do
    source = Path.join(@scenario_root, "artifact-delivery-survives-work-handoff")

    for mutate <- [
          fn scenario ->
            put_in(
              scenario,
              [
                "host_replay",
                "model_events",
                Access.at(0),
                "output_artifacts",
                Access.at(0),
                "data_base64"
              ],
              "not-base64"
            )
          end,
          fn scenario ->
            put_in(
              scenario,
              [
                "host_replay",
                "model_events",
                Access.at(0),
                "output_artifacts",
                Access.at(0),
                "sha256"
              ],
              String.duplicate("0", 64)
            )
          end,
          fn scenario ->
            update_in(
              scenario,
              ["host_replay", "model_events", Access.at(0), "output_artifacts"],
              &(&1 ++ &1)
            )
          end
        ] do
      fixture =
        Path.join(
          System.tmp_dir!(),
          "ryker-world-artifact-#{System.unique_integer([:positive])}"
        )

      destination = Path.join(fixture, "artifact-delivery-survives-work-handoff")
      File.mkdir_p!(destination)
      on_exit(fn -> File.rm_rf!(fixture) end)
      File.cp!(Path.join(source, "scenario.json"), Path.join(destination, "scenario.json"))

      health_catalog =
        Path.join(@scenario_root, "va1-health-review-repairs-and-finishes/tool-catalog.json")

      File.cp!(health_catalog, Path.join(destination, "tool-catalog.json"))

      scenario_path = Path.join(destination, "scenario.json")
      scenario = scenario_path |> File.read!() |> Jason.decode!() |> mutate.()
      File.write!(scenario_path, Jason.encode!(scenario))

      assert WorldCase.all(fixture) ==
               {:error,
                {:invalid_world_case, "artifact-delivery-survives-work-handoff",
                 :output_artifacts}}
    end
  end

  test "rejects missing, empty, and non-path scenario roots" do
    empty =
      Path.join(System.tmp_dir!(), "ryker-empty-world-#{System.unique_integer([:positive])}")

    File.mkdir_p!(empty)
    on_exit(fn -> File.rm_rf!(empty) end)

    assert WorldCase.all(empty) == {:error, {:invalid_world_cases, :empty}}
    assert WorldCase.all(empty <> "-missing") == {:error, {:invalid_world_cases, :enoent}}
    assert WorldCase.all(nil) == {:error, {:invalid_world_cases, :root}}
    assert WorldCase.load(nil) == {:error, {:invalid_world_case, "unknown", :directory}}
    assert WorldCase.fetch("missing") == {:error, {:world_case_not_found, "missing"}}
    assert WorldCase.fetch(nil) == {:error, {:world_case_not_found, nil}}
  end

  test "rejects malformed, scalar, and oversized scenario documents at the file boundary" do
    fixture =
      Path.join(System.tmp_dir!(), "ryker-world-json-#{System.unique_integer([:positive])}")

    scenario_dir = Path.join(fixture, "bounded-scenario")
    scenario_path = Path.join(scenario_dir, "scenario.json")
    File.mkdir_p!(scenario_dir)
    on_exit(fn -> File.rm_rf!(fixture) end)

    for {bytes, expected} <- [
          {"[]", :json_object},
          {"{", :json},
          {String.duplicate(" ", 512 * 1_024 + 1), :too_large}
        ] do
      File.write!(scenario_path, bytes)

      assert {:error, {:invalid_world_case, "bounded-scenario", ^expected}} =
               WorldCase.load(scenario_dir)
    end
  end

  test "fetch propagates an invalid scenario-root error" do
    empty =
      Path.join(System.tmp_dir!(), "ryker-empty-fetch-#{System.unique_integer([:positive])}")

    File.mkdir_p!(empty)
    on_exit(fn -> File.rm_rf!(empty) end)

    assert WorldCase.fetch("missing", empty) == {:error, {:invalid_world_cases, :empty}}
  end

  defp copy_scenario_fixture!(case_id \\ @health_scenario) do
    fixture =
      Path.join(System.tmp_dir!(), "ryker-world-case-#{Ecto.UUID.generate()}")

    scenario_dir = Path.join(fixture, case_id)
    source = Path.join(@scenario_root, case_id)
    File.mkdir_p!(scenario_dir)
    File.cp!(Path.join(source, "scenario.json"), Path.join(scenario_dir, "scenario.json"))
    copy_catalog!(source, scenario_dir)

    {fixture, case_id, Path.join(scenario_dir, "scenario.json")}
  end

  # A scenario can reference a sibling outside the temporary test root.
  defp copy_catalog!(source, scenario_dir) do
    {:ok, scenario} = WorldCase.load(source)

    File.write!(
      Path.join(scenario_dir, "tool-catalog.json"),
      Jason.encode!(scenario.tool_catalog)
    )
  end

  defp repository_digest(directory) do
    entries =
      directory
      |> File.ls!()
      |> Enum.sort()
      |> Enum.map(fn name ->
        bytes = File.read!(Path.join(directory, name))

        %{
          "bytes" => byte_size(bytes),
          "path" => name,
          "sha256" => digest(bytes)
        }
      end)

    entries
    |> Ryker.CanonicalJSON.encode!()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp cassette!(id) do
    assert {:ok, scenario} = WorldCase.fetch(id, @scenario_root)
    assert {:ok, cassette} = WorldCassette.start_link(scenario)
    cassette
  end
end
