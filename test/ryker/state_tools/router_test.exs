defmodule Ryker.StateTools.RouterTest do
  use Ryker.DataCase, async: false
  # A sandbox holds fixture inserts until the whole test rolls back. Reusing
  # T123 with channel-configuration tests formed a membership -> conversation
  # -> configuration -> membership deadlock across five unrelated tests.
  # Keep this suite's authority fixtures in its own workspace, not a shared row.
  import Ecto.Query
  import Plug.Conn
  import Plug.Test
  alias Ryker.Behaviors.Behavior
  alias Ryker.Episodes
  alias Ryker.Episodes.{Episode, Scope}
  alias Ryker.Fixtures.Episodes, as: EpisodeFixtures
  alias Ryker.Fixtures.Publication, as: PublicationFixture
  alias Ryker.Fixtures.WorkSessions
  alias Ryker.GitHub.Client, as: GitHubClient
  alias Ryker.Inspectors
  alias Ryker.Knowledge.KnowledgeSnapshot
  alias Ryker.Publication
  alias Ryker.Records
  alias Ryker.Records.Record
  alias Ryker.Repo
  alias Ryker.Schedules.Schedule
  alias Ryker.Settings
  alias Ryker.Slack.ChannelMembership
  alias Ryker.StateTools.{DiagnosticSources, FixedTools, Router, Tools, ToolVisibility}
  alias Ryker.TestSupport.GitHubRequester
  alias Ryker.Work.{Custody, Prompt}

  @options Router.init(cursor_secret: Ryker.Secret.new("trusted-state-tools-token"))
  @wait_only_options Router.init(
                       cursor_secret: Ryker.Secret.new("trusted-state-tools-token"),
                       capabilities: [:event_waits]
                     )
  @no_owner_options Router.init(
                      cursor_secret: Ryker.Secret.new("trusted-state-tools-token"),
                      capabilities: []
                    )
  @policy_digest String.duplicate("a", 64)

  test "exposes exactly the fixed state tools without model-supplied host credentials" do
    claim = claim!("mcp-task")

    options = bound_options(claim)
    list = rpc("tools/list", %{}, options)
    assert list.status == 200
    assert %{"result" => %{"tools" => tools}} = Jason.decode!(list.resp_body)

    assert Enum.map(tools, & &1["name"]) == [
             "get_work_state",
             "read_skill",
             "cite_source",
             "record_finding",
             "render_chart",
             "record_browser_test",
             "request_input",
             "wait_for",
             "list_automations",
             "get_automation",
             "propose_automation",
             "plan_goal",
             "update_goal",
             "request_task",
             "search_memory",
             "propose_memory",
             "propose_preference",
             "remember_answer",
             "remember_correction",
             "record_guidance_result",
             "update_conversation_summary",
             "record_feedback"
           ]

    refute Enum.any?(tools, fn tool ->
             schema_property?(tool["inputSchema"], "state_token") or
               schema_property?(tool["inputSchema"], "operation_id")
           end)

    response =
      rpc(
        "tools/call",
        %{
          "arguments" => %{
            "authority_limits" => ["must not deploy"],
            "instruction_ref" => "input:trusted:1",
            "prompt" => "Implement the exact requested fix and run focused tests.",
            "repository" => "ryker",
            "source_refs" => [],
            "success_checks" => ["focused tests pass"],
            "title" => "Fix the ryker"
          },
          "name" => "request_task"
        },
        options
      )

    assert response.status == 200

    assert %{
             "result" => %{
               "isError" => false,
               "structuredContent" => %{
                 "kind" => "task_offer",
                 "record_ref" => record_ref
               }
             }
           } = Jason.decode!(response.resp_body)

    assert record_ref =~ "record:task_offer:"

    assert [%{"kind" => "task_offer", "payload" => payload}] =
             Records.retained_records(claim.episode.id)

    assert payload["repository"] == "ryker"
    assert payload["prompt"] =~ "must not deploy"
    assert payload["authority_limits"] == ["must not deploy"]
    assert payload["instruction_ref"] == "input:trusted:1"
    assert payload["source_refs"] == []
    assert payload["success_checks"] == ["focused tests pass"]
  end

  # A refinement names the open offer it refines and replaces it. One made in
  # the turn that made the offer replaced nothing, so the person saw two
  # offers for one task (2026-10-04 review).
  test "refining a task offer in the turn that made it leaves one offer open" do
    claim = claim!("same-turn-refinement")
    options = bound_options(claim)

    task = %{
      "authority_limits" => ["must not deploy"],
      "instruction_ref" => "input:trusted:1",
      "kind" => "engineering",
      "prompt" => "Implement the exact requested fix and run focused tests.",
      "repository" => "ryker",
      "source_refs" => [],
      "success_checks" => ["focused tests pass"],
      "title" => "Fix the ryker"
    }

    assert {:ok, %{"record_ref" => first}} = Tools.call("request_task", task, options)

    refined = %{
      task
      | "instruction_ref" => first,
        "prompt" => "Implement the fix, run focused tests and the gate."
    }

    assert {:ok, %{"record_ref" => second}} = Tools.call("request_task", refined, options)

    open =
      for %{"kind" => "task_offer", "status" => "open", "ref" => ref} <-
            Records.retained_records(claim.episode.id),
          do: ref

    assert open == [second]
  end

  test "an observe-only binding exposes the shadow schema and refuses hidden effectful tools" do
    assert_observational(claim!("shadow-contract", %{execution_mode: :shadow}))
  end

  # Ten automated stops included old deploys. A recovery must never be able
  # to repeat the deploy or signal a second resolution in the original thread.
  test "a live incident recheck can observe but cannot submit a message or an action" do
    claim = claim!("recheck:#{Ecto.UUID.generate()}")
    assert claim.episode.execution_mode == :live
    assert_observational(claim)

    assert {:error, _} =
             Tools.call(
               "update_goal",
               %{
                 "goal_id" => "unverified",
                 "state" => "completed",
                 "detail" => nil,
                 "evidence_refs" => []
               },
               bound_options(claim)
             )

    remote = %{"project_mcp" => false, "project_env" => false, "repository_read_only" => true}
    assert Ryker.Work.Recheck.remote(claim.turn, remote) == :ok

    for {key, value} <- [
          {"project_mcp", true},
          {"project_env", true},
          {"repository_read_only", false},
          {"workspace_task", %{}}
        ] do
      assert Ryker.Work.Recheck.remote(claim.turn, Map.put(remote, key, value)) ==
               {:error, :work_recheck_requires_isolation}
    end
  end

  # Each deployment in a burst needs an independent check. A verifier must
  # never multiply posts, requests for input or CI reruns across the burst.
  test "a live deployment verifier can read, record evidence and wait, without platform writes" do
    claim = claim!("verifier")
    pin = %{"kind" => "deployment", "opening" => claim.turn.turn_ref}
    claim = put_in(claim.session.verification, pin)
    assert claim.episode.execution_mode == :live

    writes =
      ~w(post_slack_message post_slack_update set_slack_reaction rerun_github_ci cancel_github_ci submit_github_review unknown_capability)

    schema = %{
      "description" => "Test platform capability.",
      "inputSchema" => %{"additionalProperties" => false, "properties" => %{}, "type" => "object"}
    }

    options =
      Router.init(
        binding: bound_options(claim).binding,
        additional_tools: Enum.map(["read_github_ci" | writes], &Map.put(schema, "name", &1)),
        additional_call: fn
          "read_github_ci", _, _ -> {:ok, %{"status" => "completed"}}
          _, _, _ -> flunk("a verifier called an effectful platform tool")
        end
      )

    assert %{"result" => %{"tools" => tools}} =
             rpc("tools/list", %{}, options).resp_body |> Jason.decode!()

    assert Enum.map(tools, & &1["name"]) == ~w(
      get_work_state read_skill cite_source record_finding wait_for list_automations
      get_automation plan_goal update_goal search_memory record_guidance_result read_github_ci
    )

    call = fn name ->
      rpc("tools/call", %{"arguments" => %{}, "name" => name}, options).resp_body
      |> Jason.decode!()
      |> get_in(["result", "structuredContent"])
    end

    assert call.("read_github_ci") == %{"status" => "completed"}

    for name <-
          writes ++
            ~w(request_input request_task propose_automation propose_memory remember_answer record_feedback) do
      assert call.(name) == %{"error" => "unknown_tool"}
    end

    assert Tools.call("request_input", %{}, options) == {:error, "unknown_tool"}
    assert_observational(put_in(claim.turn.turn_ref, "turn:recheck:verification"))
  end

  defp assert_observational(claim) do
    options = bound_options(claim)
    list = rpc("tools/list", %{}, options)

    assert %{"result" => %{"tools" => tools}} = Jason.decode!(list.resp_body)

    expected =
      [
        "get_work_state",
        "read_skill",
        "cite_source",
        "record_finding",
        "list_automations",
        "get_automation"
      ] ++
        if(claim.episode.execution_mode == :live, do: ["update_goal"], else: []) ++
        ["search_memory"]

    assert Enum.map(tools, & &1["name"]) == expected

    refused =
      rpc(
        "tools/call",
        %{"arguments" => %{"questions" => []}, "name" => "request_input"},
        options
      )

    assert get_in(Jason.decode!(refused.resp_body), ["result", "structuredContent", "error"]) ==
             "unknown_tool"

    schema = %{
      "description" => "Test platform capability.",
      "inputSchema" => %{
        "additionalProperties" => false,
        "properties" => %{},
        "type" => "object"
      }
    }

    platform_options =
      Router.init(
        cursor_secret: Ryker.Secret.new("trusted-state-tools-token"),
        binding: %{
          episode: claim.episode,
          session: claim.session,
          state_token: Records.token(claim.turn),
          turn: claim.turn
        },
        additional_tools: [
          Map.put(schema, "name", "search_slack"),
          Map.put(schema, "name", "post_slack_message")
        ],
        additional_call: fn _, _, _ -> {:error, "must_not_run"} end
      )

    platform_names =
      platform_options
      |> then(&rpc("tools/list", %{}, &1))
      |> Map.fetch!(:resp_body)
      |> Jason.decode!()
      |> get_in(["result", "tools"])
      |> Enum.map(& &1["name"])

    # VA1 recorded 109 unavailable searches across 106 turns in two weeks.
    refute "search_slack" in platform_names
    refute "post_slack_message" in platform_names

    hidden_action =
      rpc(
        "tools/call",
        %{"arguments" => %{}, "name" => "post_slack_message"},
        platform_options
      )

    assert get_in(Jason.decode!(hidden_action.resp_body), [
             "result",
             "structuredContent",
             "error"
           ]) == "unknown_tool"
  end

  # Earlier reports and drafts exist on these incidents. Neither the old
  # report nor a model's own summary establishes a new observation.
  test "an automated recheck settles only from a host-observed supporting citation" do
    claim = claim!("recheck:#{Ecto.UUID.generate()}")
    assert Ryker.Knowledge.KnowledgeSnapshot.expose(claim, []) == :ok
    excerpt = "connection attempt exhausted its deadline"
    source = Ryker.Fixtures.Cases.read_log!(claim.turn, excerpt)
    token = Records.token(claim.turn)

    check = fn ref ->
      final = %{
        title: nil,
        pull_request_body: nil,
        settled_inputs: [],
        artifact_refs: [],
        record_refs: List.wrap(ref)
      }

      result = %{delivery: :none, delivery_document: nil, continuation: %{"kind" => "complete"}}
      Ryker.Work.Recheck.validate(claim, final, result)
    end

    refs =
      for {suffix, text, relation} <- [
            {"reported", "unconfirmed observation", "supports"},
            {"conflict", excerpt, "contradicts"},
            {"matched", excerpt, "supports"}
          ],
          into: %{} do
        payload = %{
          "claim_id" => suffix,
          "source_type" => "emisar",
          "source_name" => "Worker log",
          "source_id" => source,
          "source_excerpt" => text,
          "relation" => relation,
          "observation" => "The worker timed out."
        }

        assert {:ok, evidence} = Records.create(token, suffix, "evidence", payload)

        assert check.(evidence.ref) ==
                 if(suffix == "matched", do: :ok, else: {:error, :work_recheck_unresolved})

        {suffix, evidence.ref}
      end

    # Six inspected citations and one Slack report stopped an investigation
    # after 111 tool calls without giving the worker a chance to correct it.
    assert {:reject, [correction]} = check.([refs["matched"], refs["reported"]])
    assert correction =~ "outcome.record_refs"
    assert correction =~ refs["reported"]
    refute correction =~ refs["matched"]
    assert correction =~ "inspected"
    assert check.([refs["matched"]]) == :ok
    assert check.([]) == {:error, :work_recheck_unresolved}

    for other <- [refs["conflict"], refs["matched"], "record:evidence:missing"] do
      assert check.([refs["matched"], other]) == {:error, :work_recheck_unresolved}
    end

    for {episode, result} <- [
          {claim.episode, %{delivery: :reply}},
          {claim.episode,
           %{delivery: :none, delivery_document: nil, continuation: %{"kind" => "wait"}}},
          {%{claim.episode | queued_input_refs: ["new"]},
           %{delivery: :none, delivery_document: nil, continuation: %{"kind" => "complete"}}}
        ] do
      assert Ryker.Work.Recheck.settlement(episode, claim.turn, result) ==
               {:error, :work_recheck_unresolved}
    end
  end

  # Successful workflows have no failed-job log. Requiring one as the only
  # source forced a second investigation even when CI was the whole check.
  test "only the latest successful CI listing on this turn verifies the exact repository and commit" do
    claim = claim!("ci-proof")
    sha = String.duplicate("a", 40)
    repo = "octo/example"
    url = "https://github.com/octo/example/actions/runs/91"

    run = %{
      "conclusion" => "success",
      "head_sha" => sha,
      "html_url" => url,
      "id" => 91,
      "name" => "test",
      "repository" => %{"full_name" => repo},
      "run_attempt" => 2,
      "status" => "completed"
    }

    pending = %{run | "status" => "in_progress", "conclusion" => nil, "run_attempt" => 3}
    other = %{run | "html_url" => "https://github.com/octo/other/actions/runs/91"}
    response = fn body -> {:ok, %{body: body, headers: [], status: 200}} end
    listing = fn item -> response.(%{"total_count" => 1, "workflow_runs" => [item]}) end

    {:ok, http} =
      GitHubRequester.start([
        response.(run),
        response.(%{"total_count" => 0, "jobs" => []}),
        listing.(run),
        listing.(pending),
        listing.(other),
        listing.(run),
        {:ok, %{status: 403, body: %{"message" => "Access revoked"}, headers: []}}
      ])

    {:ok, client} = GitHubClient.new(http: http, requester: GitHubRequester)
    options = ci_options(claim, client, repo)

    call = fn name, args ->
      rpc("tools/call", %{"name" => name, "arguments" => args}, options).resp_body
      |> Jason.decode!()
      |> get_in(["result", "structuredContent"])
    end

    list = fn -> call.("find_github_ci", %{"head_sha" => sha}) end
    read = call.("read_github_ci", %{"run_id" => 91, "attempt" => 2})
    assert %{"source_ref" => ^url, "source_excerpt" => line} = read["run"]
    assert line =~ repo and line =~ sha and line =~ "attempt 2"

    cite = fn excerpt, subject ->
      result =
        call.("cite_source", %{
          "observation" => "The workflow succeeded.",
          "relation" => "supports",
          "source_ref" => url,
          "source_excerpt" => excerpt,
          "subject" => subject,
          "supersedes" => []
        })

      [row] = Ryker.Records.DiagnosticEvidence.cited(claim.episode.id, [result["record_ref"]])
      row
    end

    row = cite.(line, "Read exact attempt")
    assert row.directly_observed
    refute DiagnosticSources.successful_ci?(row, repo, sha)
    assert %{"runs" => [%{"source_ref" => ^url, "source_excerpt" => ^line}]} = list.()
    row = cite.(line, "Latest CI run")
    assert DiagnosticSources.successful_ci?(row, repo, sha)
    refute DiagnosticSources.successful_ci?(row, "octo/other", sha)
    refute DiagnosticSources.successful_ci?(row, repo, String.duplicate("b", 40))
    refute DiagnosticSources.successful_ci?(%{row | turn_id: Ecto.UUID.generate()}, repo, sha)
    refute cite.(line <> " altered", "Altered source").directly_observed

    # One green workflow cannot speak for its sibling, even at the very same SHA.
    verify = fn content ->
      input = %{"current" => true, "content" => %{"content" => content}}
      submission = %{"context" => %{"inputs" => %{"items" => [input]}}}
      pin = %{"kind" => "deployment_readiness", "opening" => claim.turn.turn_ref}
      claim = put_in(claim.session.verification, pin)
      claim = put_in(claim.turn.submission, submission)
      Ryker.Work.Verification.validate(claim, %{state: :complete, record_refs: [row.ref]})
    end

    report = %{"text" => "Ready to deploy #{sha}", "blocks" => [%{"url" => url}]}
    escalate = {:error, :work_verification_escalated}
    assert verify.(report) == :ok
    assert verify.(%{"text" => "#{url} #{sha}"}) == :ok
    assert verify.(%{"text" => "https://github.com/#{repo}/actions/runs/92 #{sha}"}) == escalate
    assert verify.(%{"text" => "#{url} #{String.duplicate("b", 40)}"}) == escalate

    assert verify.(%{"text" => "https://github.com/octo/other/actions/runs/91 #{sha}"}) ==
             escalate

    assert verify.(%{"text" => "https://github.com/#{repo} #{sha}"}) == escalate

    assert %{"runs" => [retry]} = list.()
    refute Map.has_key?(retry, "source_ref")
    assert verify.(report) == escalate
    refute DiagnosticSources.successful_ci?(row, repo, sha)
    assert %{"runs" => [crossed]} = list.()
    refute Map.has_key?(crossed, "source_ref")
    assert %{"runs" => [%{"source_ref" => ^url}]} = list.()
    assert DiagnosticSources.successful_ci?(row, repo, sha)
    assert %{"error" => _} = list.()
    refute DiagnosticSources.successful_ci?(row, repo, sha)
  end

  defp ci_options(claim, client, repo) do
    schema = %{"description" => "CI", "inputSchema" => %{"type" => "object"}}
    tools = Enum.map(~w(find_github_ci read_github_ci), &Map.put(schema, "name", &1))

    Router.init(
      binding: bound_options(claim).binding,
      additional_tools: tools,
      additional_call: fn
        "find_github_ci", args ->
          case GitHubClient.find_ci_runs(client, repo, args["head_sha"]) do
            {:ok, result} -> {:ok, result}
            {:error, _} -> {:error, "unavailable"}
          end

        "read_github_ci", args ->
          GitHubClient.read_ci_attempt(client, repo, args["run_id"], args["attempt"])
      end
    )
  end

  test "source citations accept a short human-readable subject" do
    claim = claim!("human-readable-citation-subject")

    assert {:ok, %{"kind" => "citation", "record_ref" => record_ref}} =
             Tools.call(
               "cite_source",
               %{
                 "observation" => "The current Conversation Lab contains two matching messages.",
                 "relation" => "supports",
                 "source_ref" => "admit_input:current-message",
                 "subject" => "Exact phrase search results for Emisar MCP",
                 "supersedes" => []
               },
               bound_options(claim)
             )

    assert String.starts_with?(record_ref, "record:evidence:")

    assert [%{"kind" => "evidence", "payload" => payload}] =
             Records.retained_records(claim.episode.id)

    assert payload["target"] == "Exact phrase search results for Emisar MCP"
    assert payload["source_name"] == payload["source_id"]
    assert payload["source_id"] == "admit_input:current-message"
  end

  # The tool schemas count characters and the records counted bytes, so text
  # within a tool's limits in any language but English was refused as
  # invalid_arguments, and the model repeated the call; a question or
  # feedback item composed from several limited parts did not fit its record
  # in any language (2026-10-04 review).
  test "arguments within a tool's limits are kept in any language" do
    claim = claim!("character-limits")
    options = bound_options(claim)
    words = &String.duplicate("ї", &1)

    assert {:ok, %{"kind" => "citation"}} =
             Tools.call(
               "cite_source",
               %{
                 "observation" => words.(4_000),
                 "relation" => "supports",
                 "source_ref" => "source:ukrainian",
                 "subject" => words.(120),
                 "supersedes" => []
               },
               options
             )

    assert {:ok, %{"kind" => "memory_offer"}} =
             Tools.call(
               "propose_memory",
               %{
                 "expires_at" => nil,
                 "kind" => "guidance",
                 "scope" => "current_channel",
                 "subject" => words.(120),
                 "value" => words.(4_000)
               },
               options
             )

    assert {:ok, %{"kind" => "feedback"}} =
             Tools.call(
               "record_feedback",
               %{
                 "category" => "usefulness",
                 "details" => words.(4_000),
                 "response_question" => words.(2_000),
                 "sentiment" => "suggestion",
                 "summary" => words.(1_000),
                 "target_message_ref" => nil
               },
               options
             )

    questions = for index <- 1..3, do: %{"choices" => [], "text" => "#{index}" <> words.(1_999)}

    assert {:ok, %{"kind" => "input_request"}} =
             Tools.call(
               "request_input",
               %{"context" => words.(2_000), "questions" => questions, "remember" => nil},
               bound_options(claim!("character-limits-question"))
             )
  end

  test "an investigation can save a source-linked finding without sending a reply" do
    # The replay retained hundreds of observations but exposed no way for the
    # model to save an actual conclusion in the Findings page.
    claim = claim!("source-linked-finding", %{execution_mode: :shadow})
    options = bound_options(claim)

    assert {:ok, %{"record_ref" => evidence}} =
             Tools.call(
               "cite_source",
               %{
                 "subject" => "Configured service count",
                 "observation" =>
                   "The checked-out configuration deliberately sets the service count to zero.",
                 "source_ref" => "source:configured-count",
                 "relation" => "supports",
                 "supersedes" => []
               },
               options
             )

    args = %{
      "what" => "Zero instances are expected for this service.",
      "status" => "expected",
      "reason" =>
        "The checked-out configuration deliberately disables it; deployed configuration is unverified.",
      "scope" => "Repository intent, not a live health claim",
      "cause_evidence" => [evidence]
    }

    assert {:ok, %{"kind" => "finding", "record_ref" => ref} = saved} =
             Tools.call("record_finding", args, options)

    assert {:ok, ^saved} = Tools.call("record_finding", args, options)
    record = Repo.get_by!(Record, ref: ref)
    assert record.payload == args
    assert record.episode_id == claim.episode.id
    assert Repo.get!(Ryker.Work.Turn, claim.turn.id).delivery_document == nil
    assert Repo.get!(Ryker.Episodes.Episode, claim.episode.id).owner_kind == :turn

    assert {:error, "invalid_arguments: reason " <> _} =
             Tools.call("record_finding", %{args | "reason" => nil}, options)

    assert {:error, "invalid_arguments: " <> _} =
             Tools.call(
               "record_finding",
               %{args | "status" => "explained", "cause_evidence" => []},
               options
             )

    assert {:error, "invalid_arguments: cause_evidence " <> _} =
             Tools.call(
               "record_finding",
               %{args | "cause_evidence" => ["record:evidence:not-offered"]},
               options
             )

    assert Tools.call("record_finding", args, []) == {:error, "unauthorized"}
    assert Enum.count(Records.retained_records(claim.episode.id), &(&1["kind"] == "finding")) == 1
  end

  test "findings accept the advertised Unicode character limits" do
    # Byte limits rejected schema-valid non-English conclusions after a model
    # had already spent its investigation collecting the evidence.
    claim = claim!("unicode-finding")

    args = %{
      "what" => String.duplicate("é", 4_000),
      "status" => "expected",
      "reason" => String.duplicate("界", 2_000),
      "scope" => String.duplicate("é", 2_000),
      "cause_evidence" => []
    }

    assert {:ok, %{"record_ref" => ref}} =
             Tools.call("record_finding", args, bound_options(claim))

    assert Repo.get_by!(Record, ref: ref).payload == args

    assert Tools.call(
             "record_finding",
             %{args | "what" => args["what"] <> "é"},
             bound_options(claim)
           ) ==
             {:error,
              "invalid_arguments: 1 issue. /what (max_length): takes at most 4000 characters. Nothing was changed; correct these fields and call again."}
  end

  test "a finding cannot borrow another episode's evidence" do
    first = claim!("finding-evidence-owner")

    assert {:ok, %{"record_ref" => evidence}} =
             Tools.call(
               "cite_source",
               %{
                 "subject" => "Owner-only evidence",
                 "observation" => "A retained observation.",
                 "source_ref" => "source:owner-only",
                 "relation" => "supports",
                 "supersedes" => []
               },
               bound_options(first)
             )

    second = claim!("finding-other-episode")

    assert {:error, "invalid_arguments: cause_evidence " <> _} =
             Tools.call(
               "record_finding",
               %{
                 "what" => "An unsupported cross-episode conclusion",
                 "status" => "explained",
                 "reason" => nil,
                 "scope" => nil,
                 "cause_evidence" => [evidence]
               },
               bound_options(second)
             )

    refute Enum.any?(Records.retained_records(second.episode.id), &(&1["kind"] == "finding"))
  end

  test "a read-only goal may inspect the pinned primary but never an unbound repository" do
    # Three health_check plans failed unauthorized on Sep 6 while reading their own emisar workspace.
    for context <- [nil, %{"read_only_repositories" => ["docs"]}] do
      claim = claim!("health-goal-#{Ecto.UUID.generate()}")
      claim = put_in(claim.session.repository_ref, "emisar")
      claim = put_in(claim.session.repository_context, context)

      arguments = %{
        "authority" => "read_only",
        "completion_contract" => "Check infrastructure health and flag issues",
        "id" => "health_check",
        "kind" => "check",
        "parent_goal_id" => nil,
        "prerequisite_goal_ids" => [],
        "read_only_repositories" => ["emisar"],
        "requested_outcome" => "Check infrastructure health and flag issues",
        "required" => true,
        "stage" => "implementation",
        "writable_repository" => nil
      }

      assert {:ok, %{"kind" => "goal"}} = Tools.call("plan_goal", arguments, bound_options(claim))
      assert Enum.any?(Records.retained_records(claim.episode.id), &(&1["kind"] == "goal"))

      assert Tools.call(
               "plan_goal",
               %{arguments | "id" => "escape", "read_only_repositories" => ["unbound"]},
               bound_options(claim)
             ) == {:error, "unauthorized"}
    end
  end

  test "a PR reply without a working copy cannot leave required implementation pending" do
    # Three live observations recorded the same nil-case fix as a read-only
    # engineering goal. The conversation could neither implement it nor finish.
    claim =
      claim!(
        "pr-without-working-copy",
        %{
          destination: %{
            transport: "github",
            conversation_ref: "github:eval:repository:99",
            thread_ref: "github:eval:pull:42"
          }
        },
        nil
      )

    assert claim.episode.destination_transport == "github"
    assert claim.session.repository_ref == nil

    goal = %{
      "authority" => "read_only",
      "completion_contract" =>
        "PR #42 handles the nil case identified in review and includes a focused regression test that passes on the change.",
      "id" => "pr42-nil-regression",
      "kind" => "engineering",
      "parent_goal_id" => nil,
      "prerequisite_goal_ids" => [],
      "read_only_repositories" => [],
      "requested_outcome" =>
        "Fix the nil case raised on PR #42 and add focused coverage before merge.",
      "required" => true,
      "stage" => "implementation",
      "writable_repository" => nil
    }

    assert {:error, "implementation_requires_working_copy: " <> _} =
             Tools.call("plan_goal", goal, bound_options(claim))

    assert Records.retained_records(claim.episode.id) == []
  end

  # A watch of an existing run was stored as an operation, carrying two later
  # progress records with it even though the review only authorized observation.
  test "a read-only watch cannot create an operation or advance its progress" do
    claim = claim!("read-only-run-watch")
    options = bound_options(claim)

    watch = %{
      "id" => "follow-run",
      "kind" => "operation",
      "stage" => "self_review",
      "required" => true,
      "authority" => "read_only",
      "parent_goal_id" => nil,
      "requested_outcome" => "Follow the existing deployment run.",
      "completion_contract" => "Observe the terminal outcome for this run and verify health.",
      "writable_repository" => nil,
      "prerequisite_goal_ids" => [],
      "read_only_repositories" => []
    }

    assert {:error, "invalid_arguments: " <> correction} = Tools.call("plan_goal", watch, options)
    assert correction =~ "check"
    assert correction =~ "schedule"

    for state <- ["working", "waiting"] do
      assert {:error, "invalid_arguments: goal_id" <> _} =
               Tools.call(
                 "update_goal",
                 %{
                   "goal_id" => watch["id"],
                   "state" => state,
                   "detail" => "Watching for the result."
                 },
                 options
               )
    end

    assert Records.retained_records(claim.episode.id) == []

    for {kind, id} <- [{"schedule", watch["id"]}, {"check", "inspect"}] do
      plan = %{watch | "id" => id, "kind" => kind}
      assert {:ok, %{"kind" => "goal"}} = Tools.call("plan_goal", plan, options)

      assert {:ok, %{"kind" => "goal_state"}} =
               Tools.call(
                 "update_goal",
                 %{"goal_id" => id, "state" => "working", "detail" => nil},
                 options
               )

      assert {:ok, %{"kind" => "goal_state"}} =
               Tools.call(
                 "update_goal",
                 %{"goal_id" => id, "state" => "completed", "detail" => nil},
                 options
               )
    end

    operation = %{
      watch
      | "id" => "apply-change",
        "authority" => "governed_operation",
        "requested_outcome" => "Apply the approved change.",
        "completion_contract" => "The approved change has run and its result is verified."
    }

    assert {:ok, %{"kind" => "goal"}} = Tools.call("plan_goal", operation, options)
  end

  test "a goal planned twice under one id is an operation conflict, not an outage" do
    # Records refuses the second plan with :state_record_subject_conflict. The
    # fixed-tool error table had no clause for that atom, so the model read
    # "temporarily_unavailable" — an outage it would retry — for a duplicate it
    # can only resolve by choosing another id or updating the existing goal.
    claim = claim!("goal-duplicate-id")
    options = bound_options(claim)

    arguments = %{
      "authority" => "read_only",
      "completion_contract" => "The drain path is covered by a focused test.",
      "id" => "drain-workers",
      "kind" => "engineering",
      "parent_goal_id" => nil,
      "prerequisite_goal_ids" => [],
      "read_only_repositories" => [],
      "requested_outcome" => "Drain and recycle workers safely",
      "required" => true,
      "stage" => "implementation",
      "successor_of" => nil,
      "writable_repository" => nil
    }

    assert {:ok, %{"kind" => "goal"}} = Tools.call("plan_goal", arguments, options)

    # The identical call is an idempotent replay; a different plan under the
    # same id is the conflict.
    assert {:ok, %{"kind" => "goal"}} = Tools.call("plan_goal", arguments, options)

    assert Tools.call(
             "plan_goal",
             %{arguments | "requested_outcome" => "Drain the workers only"},
             options
           ) == {:error, "operation_conflict"}

    assert [%{"kind" => "goal"}] = Records.retained_records(claim.episode.id)
  end

  test "plan_goal requires a lifecycle stage the model owns and never a host stage" do
    # Stage rows on the Slack task card come from typed membership. A goal
    # claiming CI or Draft PR would let the model paint a host-owned stage.
    claim = claim!("goal-stage-contract")
    options = bound_options(claim)

    arguments = %{
      "authority" => "read_only",
      "completion_contract" => "The drain path is covered by a focused test.",
      "id" => "drain-workers",
      "kind" => "engineering",
      "parent_goal_id" => nil,
      "prerequisite_goal_ids" => [],
      "read_only_repositories" => [],
      "requested_outcome" => "Drain and recycle workers safely",
      "required" => true,
      "successor_of" => nil,
      "writable_repository" => nil
    }

    assert Tools.call("plan_goal", arguments, options) ==
             {:error,
              "invalid_arguments: 1 issue. /stage (required): is required. Nothing was changed; correct these fields and call again."}

    for stage <- ~w(workspace_setup draft_pr ci review_and_merge unknown) do
      assert {:error, "invalid_arguments: 1 issue. /stage (enum): must be one of " <> _} =
               Tools.call("plan_goal", Map.put(arguments, "stage", stage), options)
    end

    assert {:ok, %{"kind" => "goal"}} =
             Tools.call("plan_goal", Map.put(arguments, "stage", "implementation"), options)

    assert [%{"kind" => "goal", "payload" => payload}] =
             Records.retained_records(claim.episode.id)

    assert payload["stage"] == "implementation"

    plan_goal = Enum.find(FixedTools.list(), &(&1["name"] == "plan_goal"))
    assert "stage" in plan_goal["inputSchema"]["required"]

    assert plan_goal["inputSchema"]["properties"]["stage"]["enum"] ==
             ~w(planning implementation self_review)

    update_goal = Enum.find(FixedTools.list(), &(&1["name"] == "update_goal"))
    assert Map.has_key?(update_goal["inputSchema"]["properties"], "evidence_refs")

    assert {:ok, evidence} =
             Records.create(Records.token(claim.turn), "evidence-drain", "evidence", %{
               "claim_id" => "drain.focused_test",
               "observation" => "The focused drain test passed.",
               "source_name" => "mix test",
               "source_type" => "repository"
             })

    assert {:ok, %{"kind" => "goal_state"}} =
             Tools.call(
               "update_goal",
               %{
                 "detail" => "Covered by the focused drain test.",
                 "evidence_refs" => [evidence.ref],
                 "goal_id" => "drain-workers",
                 "state" => "completed"
               },
               options
             )

    assert Tools.call(
             "update_goal",
             %{
               "detail" => nil,
               "evidence_refs" => ["not a reference"],
               "goal_id" => "drain-workers",
               "state" => "completed"
             },
             options
           ) ==
             {:error,
              "invalid_arguments: 1 issue. /evidence_refs/0 (pattern): does not match its pattern. Nothing was changed; correct these fields and call again."}
  end

  test "typed goal tools persist a dependency plan checked by completion validation" do
    claim = claim!("typed-goals")
    options = bound_options(claim)

    assert Tools.call(
             "plan_goal",
             %{
               "authority" => "repository_write",
               "completion_contract" => "The unrelated repository changes.",
               "id" => "escape-workspace",
               "kind" => "engineering",
               "parent_goal_id" => nil,
               "prerequisite_goal_ids" => [],
               "read_only_repositories" => [],
               "requested_outcome" => "Change an unbound repository",
               "required" => true,
               "stage" => "implementation",
               "writable_repository" => "unbound"
             },
             options
           ) == {:error, "unauthorized"}

    assert {:ok, %{"kind" => "goal", "record_ref" => parent_ref}} =
             Tools.call(
               "plan_goal",
               %{
                 "authority" => "read_only",
                 "completion_contract" => "Every required child has stopped successfully.",
                 "id" => "answer-request",
                 "kind" => "check",
                 "parent_goal_id" => nil,
                 "prerequisite_goal_ids" => [],
                 "read_only_repositories" => [],
                 "requested_outcome" => "Answer the complete request",
                 "required" => true,
                 "stage" => "implementation",
                 "writable_repository" => nil
               },
               options
             )

    assert {:ok, %{"kind" => "goal", "record_ref" => child_ref}} =
             Tools.call(
               "plan_goal",
               %{
                 "authority" => "read_only",
                 "completion_contract" => "The current state is established.",
                 "id" => "inspect-current-state",
                 "kind" => "check",
                 "parent_goal_id" => "answer-request",
                 "prerequisite_goal_ids" => [],
                 "read_only_repositories" => [],
                 "requested_outcome" => "Inspect current state",
                 "required" => true,
                 "stage" => "implementation",
                 "writable_repository" => nil
               },
               options
             )

    candidate = %{
      "decision_reason" => nil,
      "delivery" => "reply",
      "message" => "Done.",
      "outcome" => %{
        "artifact_refs" => [],
        "record_refs" => [parent_ref, child_ref],
        "state" => "complete"
      }
    }

    assert {:reject, [violation]} =
             Ryker.Work.Validator.validate(
               Jason.encode!(candidate),
               Ryker.Work.ValidationContext.build(claim.episode, claim.turn),
               Ryker.Repo.now!()
             )

    assert violation =~ "required goals remain open"

    assert {:ok, %{"kind" => "goal_state"}} =
             Tools.call(
               "update_goal",
               %{
                 "detail" => "Fresh evidence established the current state.",
                 "goal_id" => "inspect-current-state",
                 "state" => "completed"
               },
               options
             )

    assert {:ok, %{"kind" => "goal_state"}} =
             Tools.call(
               "update_goal",
               %{
                 "detail" => "All required child outcomes are complete.",
                 "goal_id" => "answer-request",
                 "state" => "completed"
               },
               options
             )

    assert {:accept, _accepted} =
             Ryker.Work.Validator.validate(
               Jason.encode!(candidate),
               Ryker.Work.ValidationContext.build(claim.episode, claim.turn),
               Ryker.Repo.now!()
             )
  end

  test "request_task can offer a locally emulated incident to Slack or Conversation Lab" do
    claim = claim!("incident-task-offer")
    options = bound_options(claim)

    assert {:ok, %{"kind" => "task_offer", "record_ref" => record_ref}} =
             Tools.call(
               "request_task",
               %{
                 "authority_limits" => ["observe and contain; do not deploy"],
                 "instruction_ref" => "input:incident:1",
                 "kind" => "incident",
                 "prompt" => "Investigate the current service alert and report verified status.",
                 "repository" => nil,
                 "source_refs" => ["input:incident:1"],
                 "success_checks" => ["current impact and evidence are reported"],
                 "title" => "Investigate service health"
               },
               options
             )

    assert String.starts_with?(record_ref, "record:task_offer:")

    assert [%{"kind" => "task_offer", "payload" => payload}] =
             Records.retained_records(claim.episode.id)

    assert payload["kind"] == "incident"
    assert payload["repository"] == nil
    assert payload["prompt"] =~ "observe and contain; do not deploy"
    assert payload["instruction_ref"] == "input:incident:1"
  end

  test "request_task carries an exact repository source into the inert offer" do
    claim = claim!("source-task-offer")
    options = bound_options(claim)

    arguments = %{
      "authority_limits" => ["do not deploy"],
      "instruction_ref" => "input:review:1",
      "kind" => "engineering",
      "prompt" => "Review the payments branch and report findings.",
      "repository" => "ryker",
      "repository_source" => %{"kind" => "branch", "name" => "feature/payments"},
      "source_refs" => ["input:review:1"],
      "success_checks" => ["findings are reported"],
      "title" => "Review the payments branch"
    }

    assert {:ok, %{"kind" => "task_offer"}} = Tools.call("request_task", arguments, options)

    assert [%{"kind" => "task_offer", "payload" => payload}] =
             Records.retained_records(claim.episode.id)

    assert payload["repository"] == "ryker"
    assert payload["repository_source"] == %{"kind" => "branch", "name" => "feature/payments"}

    # The proposing session's own workspace is untouched: the selector belongs to
    # the new linked session that confirmation creates.
    assert Ryker.Repo.get!(Ryker.Work.Session, claim.session.id).repository_source ==
             claim.session.repository_source
  end

  test "request_task refuses a source outside the union or without a repository" do
    claim = claim!("source-task-offer-refused")
    options = bound_options(claim)

    base = %{
      "authority_limits" => ["do not deploy"],
      "instruction_ref" => "input:review:2",
      "kind" => "engineering",
      "prompt" => "Review the named source.",
      "repository" => "ryker",
      "source_refs" => [],
      "success_checks" => ["findings are reported"],
      "title" => "Review a source"
    }

    for invalid <- [
          %{"kind" => "tag", "name" => "v1"},
          %{"kind" => "branch", "name" => "refs/heads/main"},
          %{"kind" => "commit", "sha" => String.duplicate("a", 12)},
          %{"kind" => "pull_request", "number" => 0},
          "feature/payments"
        ] do
      assert Tools.call("request_task", Map.put(base, "repository_source", invalid), options) ==
               {:error, "invalid_arguments"}
    end

    assert {:error, unscoped} =
             Tools.call(
               "request_task",
               base
               |> Map.put("kind", "incident")
               |> Map.put("repository", nil)
               |> Map.put("repository_source", %{"kind" => "default"}),
               options
             )

    assert String.starts_with?(unscoped, "invalid_arguments:")
    assert unscoped =~ "requires a non-null repository"
    assert Records.retained_records(claim.episode.id) == []
  end

  test "engineering task repository errors explain the blocker without creating work" do
    # One recorded GitHub turn spent six calls changing unrelated arguments
    # because missing repository and an incompatible slug both said invalid_arguments.
    fixture =
      "testdata/state_tools/github-task-repository-errors.json"
      |> File.read!()
      |> Jason.decode!()

    claim =
      claim!("task-repository-errors", %{
        destination: %{
          conversation_ref: "github:eval:repository:99",
          thread_ref: "github:eval:pull:42",
          transport: "github"
        }
      })

    options = bound_options(claim)
    assert length(fixture["calls"]) == 6

    errors =
      for call <- fixture["calls"] do
        response =
          rpc(
            "tools/call",
            %{"name" => "request_task", "arguments" => call["arguments"]},
            options
          )

        result = Jason.decode!(response.resp_body)["result"]
        assert result["isError"]
        assert Records.retained_records(claim.episode.id) == []
        result["structuredContent"]["error"]
      end

    assert Enum.map(errors, &hd(String.split(&1, ":", parts: 2))) == [
             "repository_required",
             "repository_required",
             "repository_required",
             "invalid_repository_reference",
             "repository_required",
             "repository_required"
           ]

    for error <- errors do
      assert error =~ "configured"
      refute error =~ "octo/example"
    end

    arguments = hd(fixture["calls"])["arguments"]

    assert {:error, default_error} =
             Tools.call("request_task", Map.delete(arguments, "kind"), options)

    assert String.starts_with?(default_error, "repository_required:")

    malformed = arguments |> Map.put("repository", "ryker") |> Map.delete("title")
    assert Tools.call("request_task", malformed, options) == {:error, "invalid_arguments"}
    assert Records.retained_records(claim.episode.id) == []
  end

  test "task repository documentation distinguishes engineering and incident requirements" do
    claim = claim!("task-repository-documentation")
    task = Enum.find(Tools.list(bound_options(claim)), &(&1["name"] == "request_task"))
    description = get_in(task, ["inputSchema", "properties", "repository", "description"])
    assert is_binary(description)
    assert description =~ "engineering"
    assert description =~ "incident"
    assert String.downcase(description) =~ "configured"
  end

  test "task repository guidance names supplied companion targets before asking for configuration" do
    # The GitHub null-target clarification made a real Rivals turn ask three
    # unnecessary configuration questions despite its named read-only companion.
    fixture =
      "testdata/state_tools/recorded-rivals-repository-context.json"
      |> File.read!()
      |> Jason.decode!()

    # The captured fields are stored context. Assert the current provider-facing
    # projection, so documentation cannot accidentally name storage-only paths.
    prompt = fixture["context"] |> Prompt.build() |> Jason.decode!()
    assert prompt["work"]["repository_ref"] == nil
    assert prompt["work"]["workspace"]["primary"]["name"] == "primary"

    assert [%{"name" => "tenant-rivals-scraper", "read_only" => true}] =
             prompt["work"]["workspace"]["companions"]

    claim = claim!("task-companion-documentation")
    options = bound_options(claim)
    task = Enum.find(Tools.list(options), &(&1["name"] == "request_task"))
    description = get_in(task, ["inputSchema", "properties", "repository", "description"])

    for path <- ["work.repository_ref", "work.workspace.companions[].name"] do
      assert description =~ path
    end

    # Any repository of the session's environment may be the task's target:
    # the working copy or any companion. Before, the guidance implied only the
    # working copy took changes, so a task about a companion was never offered.
    assert task["description"] =~ "any writable repository of this environment"
    assert task["description"] =~ "operator_context.proactive_fixes true"
    assert description =~ "any repository of this environment"

    assert task["description"] =~ "inert proposal, not execution"
    assert description =~ "relevant"
    assert description =~ "generic primary"
    assert description =~ "unrelated companion"
    assert description =~ "unoffered"
    assert description =~ "only if no matching supplied target exists"

    github_fixture =
      "testdata/state_tools/github-task-repository-errors.json"
      |> File.read!()
      |> Jason.decode!()

    assert {:error, error} =
             Tools.call("request_task", hd(github_fixture["calls"])["arguments"], options)

    assert error =~ "work.repository_ref"
    assert error =~ "work.workspace.companions[].name"
    assert error =~ "only if no matching supplied target exists"
    assert Records.retained_records(claim.episode.id) == []
  end

  # The list left out deleted automations, while reading one by its id still
  # found it, and a change to it could still be offered (2026-10-04 review).
  test "a deleted automation can be neither read nor changed" do
    claim = claim!("deleted-automation")
    assert {:ok, initial} = Inspectors.submission(claim)

    assert KnowledgeSnapshot.expose_submission(%{
             claim
             | turn: %{claim.turn | submission: initial}
           }) == :ok

    options = bound_options(claim)

    assert {:ok, %{"proposals" => [_offer]}} =
             Tools.call(
               "propose_automation",
               %{
                 "proposals" => [
                   %{
                     "action" => "create",
                     "automation_id" => nil,
                     "context_channel" => nil,
                     "delivery_channel" => nil,
                     "expires_at" => nil,
                     "hold" => nil,
                     "patch" => %{},
                     "prompt" => "Inspect current service health.",
                     "repository" => nil,
                     "revision" => nil,
                     "title" => "Daily service health",
                     "trigger" => %{
                       "recurrence" => "daily",
                       "time" => "13:00:00",
                       "timezone" => "Etc/UTC",
                       "type" => "time"
                     }
                   }
                 ]
               },
               options
             )

    offer = Repo.get_by!(Record, episode_id: claim.episode.id, kind: "schedule_offer")
    schedule_id = Ecto.UUID.generate()
    now = ~U[2026-08-29 12:00:00.000000Z]

    schedule =
      %{
        authority: :read_only,
        confirmation_ref: "confirmation:deleted-automation",
        confirmed_at: now,
        confirmed_by_actor_ref: "slack:user:U1",
        destination_conversation_ref: claim.episode.destination_conversation_ref,
        destination_thread_ref: claim.episode.destination_thread_ref,
        destination_transport: claim.episode.destination_transport,
        id: schedule_id,
        next_occurrence_at: DateTime.add(now, 86_400, :second),
        offer_record_id: offer.id,
        recurrence: %{"kind" => "daily", "time" => "13:00:00"},
        ref: "schedule:#{schedule_id}",
        repository: nil,
        source_episode_id: claim.episode.id,
        status: :deleted,
        task: "Inspect current service health.",
        timezone: "Etc/UTC",
        title: "Daily service health"
      }
      |> Schedule.Changeset.insert()
      |> Repo.insert!()

    read =
      Tools.call("get_automation", %{"automation_id" => schedule.ref, "run_limit" => 10}, options)

    changed =
      Tools.call(
        "propose_automation",
        %{
          "proposals" => [
            %{
              "action" => "update",
              "automation_id" => schedule.ref,
              "patch" => %{"title" => "Weekday service health"},
              "revision" => 1
            }
          ]
        },
        options
      )

    assert read == {:error, "not_found"}
    assert changed == {:error, "not_found"}
  end

  test "the fixed protocol reads work and creates each durable proposal kind" do
    claim = claim!("fixed-product-surface")
    assert {:ok, initial} = Inspectors.submission(claim)

    assert KnowledgeSnapshot.expose_submission(%{
             claim
             | turn: %{claim.turn | submission: initial}
           }) == :ok

    options = bound_options(claim)

    assert {:ok, %{"automations" => [], "complete" => true}} =
             Tools.call(
               "list_automations",
               %{
                 "channel_ref" => nil,
                 "enabled" => nil,
                 "limit" => 50,
                 "query" => nil,
                 "trigger_type" => nil
               },
               options
             )

    assert Tools.call(
             "get_automation",
             %{"automation_id" => "schedule:missing", "run_limit" => 10},
             options
           ) == {:error, "not_found"}

    assert {:ok, %{"proposals" => [%{"kind" => "automation_offer"}]}} =
             Tools.call(
               "propose_automation",
               %{
                 "proposals" => [
                   %{
                     "action" => "create",
                     "automation_id" => nil,
                     "context_channel" => nil,
                     "delivery_channel" => nil,
                     "expires_at" => nil,
                     "hold" => nil,
                     "patch" => %{},
                     "prompt" => "Inspect current service health.",
                     "repository" => nil,
                     "revision" => nil,
                     "title" => "Daily service health",
                     "trigger" => %{
                       "recurrence" => "daily",
                       "time" => "13:00:00",
                       "timezone" => "Etc/UTC",
                       "type" => "time"
                     }
                   }
                 ]
               },
               options
             )

    offer = Repo.get_by!(Record, episode_id: claim.episode.id, kind: "schedule_offer")
    schedule_id = Ecto.UUID.generate()
    now = ~U[2026-08-29 12:00:00.000000Z]

    schedule =
      %{
        authority: :read_only,
        confirmation_ref: "confirmation:fixed-product-surface",
        confirmed_at: now,
        confirmed_by_actor_ref: "slack:user:U1",
        destination_conversation_ref: claim.episode.destination_conversation_ref,
        destination_thread_ref: claim.episode.destination_thread_ref,
        destination_transport: claim.episode.destination_transport,
        id: schedule_id,
        next_occurrence_at: DateTime.add(now, 86_400, :second),
        offer_record_id: offer.id,
        recurrence: %{"kind" => "daily", "time" => "13:00:00"},
        ref: "schedule:#{schedule_id}",
        repository: nil,
        source_episode_id: claim.episode.id,
        status: :active,
        task: "Inspect current service health.",
        timezone: "Etc/UTC",
        title: "Daily service health"
      }
      |> Schedule.Changeset.insert()
      |> Repo.insert!()

    assert {:ok, %{"automation" => automation}} =
             Tools.call(
               "get_automation",
               %{"automation_id" => schedule.ref, "run_limit" => 10},
               options
             )

    assert automation["automation_id"] == schedule.ref
    assert automation["status"] == "active"
    assert automation["recent_runs"] == []

    assert automation["trigger"] == %{
             "recurrence" => "daily",
             "time" => "13:00:00",
             "timezone" => "Etc/UTC",
             "type" => "time"
           }

    assert {:ok, %{"automations" => [listed]}} =
             Tools.call(
               "list_automations",
               %{
                 "channel_ref" => nil,
                 "enabled" => true,
                 "limit" => 10,
                 "query" => "SERVICE HEALTH",
                 "trigger_type" => "time"
               },
               options
             )

    assert listed["automation_id"] == schedule.ref

    requested_expiry =
      DateTime.utc_now() |> DateTime.add(86_400, :second) |> DateTime.to_iso8601()

    # The live memory card saved the supported seven-day bucket while the reply repeated the
    # requested one-day timestamp, so the model must receive the normalized proposal it created.
    assert {:ok,
            %{
              "kind" => "memory_offer",
              "proposal" => %{"expires_in" => "7d", "subject" => "service_owner"}
            }} =
             Tools.call(
               "propose_memory",
               %{
                 "expires_at" => requested_expiry,
                 "kind" => "fact",
                 "scope" => "current_channel",
                 "subject" => "service_owner",
                 "value" => "The Payments team owns this service."
               },
               options
             )

    # Eight days was kept for thirty: an offer never outlives what was asked
    # beyond its shortest bucket (2026-10-04 review).
    for {days, bucket} <- [{8, "7d"}, {30, "30d"}, {89, "30d"}, {364, "90d"}, {365, "365d"}] do
      asked = DateTime.utc_now() |> DateTime.add(days, :day) |> DateTime.to_iso8601()

      assert {:ok, %{"proposal" => %{"expires_in" => ^bucket}}} =
               Tools.call(
                 "propose_memory",
                 %{
                   "expires_at" => asked,
                   "kind" => "fact",
                   "scope" => "current_channel",
                   "subject" => "service_owner_#{days}",
                   "value" => "The Payments team owns this service."
                 },
                 options
               ),
             "#{days} days"
    end

    # A time already past was kept for seven days without a word
    # (2026-10-04 review).
    past = DateTime.utc_now() |> DateTime.add(-86_400, :second) |> DateTime.to_iso8601()

    assert Tools.call(
             "propose_memory",
             %{
               "expires_at" => past,
               "kind" => "fact",
               "scope" => "current_channel",
               "subject" => "service_owner",
               "value" => "The Payments team owns this service."
             },
             options
           ) == {:error, "invalid_arguments"}

    assert {:ok, %{"kind" => "memory_offer"}} =
             Tools.call(
               "propose_memory",
               %{
                 "expires_at" => "2099-08-29T12:00:00.000000Z",
                 "kind" => "guidance",
                 "scope" => "repository",
                 "subject" => "Deployment completion reporting",
                 "value" => "Verify the allocation before reporting completion."
               },
               options
             )

    assert {:ok, %{"kind" => "feedback"}} =
             Tools.call(
               "record_feedback",
               %{
                 "category" => "usefulness",
                 "details" => "The answer needed a source link.",
                 "response_question" => "Can you include the source?",
                 "sentiment" => "suggestion",
                 "summary" => "Add a source link.",
                 "target_message_ref" => "message:previous"
               },
               options
             )

    assert {:ok, %{"cursor" => nil, "memories" => []}} =
             Tools.call(
               "search_memory",
               %{
                 "cursor" => nil,
                 "kinds" => ["guidance", "fact"],
                 "limit" => 20,
                 "query" => "not-yet-confirmed",
                 "after" => nil,
                 "before" => nil,
                 "time_basis" => "changed",
                 "scope" => "current_channel"
               },
               options
             )

    assert {:ok, state} = Tools.call("get_work_state", %{"limit" => 100}, options)

    assert state["cursor"] =~ "episode:#{claim.episode.id}:v"
    assert state["episode"]["owner"] == "turn"
    assert state["episode"]["state"] == "working"
    assert Enum.any?(state["records"], &(&1["kind"] == "schedule_offer"))
    assert Enum.any?(state["records"], &(&1["kind"] == "memory_offer"))
    assert Enum.any?(state["records"], &(&1["kind"] == "progress"))
  end

  # A fact has no owner of its own, so "mine" keeps it to the conversation it
  # was said in; it was paired with workspace visibility, which no fact
  # record accepts, and every such proposal failed (2026-10-04 review).
  test "a fact proposed as mine is kept to its conversation" do
    claim = claim!("fact-mine")

    assert {:ok, %{"kind" => "memory_offer", "proposal" => proposal}} =
             Tools.call(
               "propose_memory",
               %{
                 "expires_at" => nil,
                 "kind" => "fact",
                 "scope" => "mine",
                 "subject" => "my_service",
                 "value" => "I own the billing service."
               },
               bound_options(claim)
             )

    assert {proposal["scope"], proposal["visibility"]} == {"conversation", "conversation"}
  end

  # J19 (2026-10-11): a fact said in Chat for everywhere was kept for that chat alone, since each
  # Chat conversation is its own workspace. It is offered installation-wide now. Guidance said
  # there keeps the conversation, which the offer still says.
  test "a fact offered in Chat for everywhere is kept installation-wide" do
    conversation_ref = "control-plane:lab:#{Ecto.UUID.generate()}"

    claim =
      claim!("chat-fact-everywhere", %{
        destination: %{
          conversation_ref: conversation_ref,
          thread_ref: conversation_ref,
          transport: "control_plane"
        }
      })

    options = bound_options(claim)

    proposal = fn kind, subject ->
      assert {:ok, %{"proposal" => proposal}} =
               Tools.call(
                 "propose_memory",
                 %{
                   "expires_at" => nil,
                   "kind" => kind,
                   "scope" => "workspace",
                   "subject" => subject,
                   "value" => "The QA marker for October is mint-rocket."
                 },
                 options
               )

      {proposal["scope"], proposal["visibility"]}
    end

    assert proposal.("fact", "qa_marker") == {"global", "global"}
    assert proposal.("guidance", "qa_guidance") == {"conversation", "conversation"}
  end

  # get_work_state advertised types, history and since and read none of them,
  # and its limit kept the oldest records, so the latest evidence and waits of
  # a long episode were out of reach (2026-10-04 review). It takes a limit
  # alone and keeps the newest records, oldest first.
  test "work state within its limit is the newest records" do
    claim = claim!("work-state-newest")
    assert {:ok, initial} = Inspectors.submission(claim)

    assert KnowledgeSnapshot.expose_submission(%{
             claim
             | turn: %{claim.turn | submission: initial}
           }) == :ok

    options = bound_options(claim)

    refs =
      for index <- 1..3 do
        assert {:ok, %{"record_ref" => ref}} =
                 Tools.call(
                   "propose_memory",
                   %{
                     "expires_at" => nil,
                     "kind" => "fact",
                     "scope" => "current_channel",
                     "subject" => "service_#{index}",
                     "value" => "Team #{index} owns service #{index}."
                   },
                   options
                 )

        ref
      end

    schema = Enum.find(Tools.list(options), &(&1["name"] == "get_work_state"))["inputSchema"]
    assert Map.keys(schema["properties"]) == ["limit"]

    assert {:ok, state} = Tools.call("get_work_state", %{"limit" => 2}, options)
    assert Enum.map(state["records"], & &1["ref"]) == Enum.drop(refs, 1)
  end

  # Manual QA produced a real draft PR, then a read-only follow-up was told by
  # get_work_state that no publication existed. The model followed the incomplete
  # host input and contradicted the canonical task card; more prompt wording
  # cannot recover publication evidence the host never supplies.
  test "work state keeps the published revision and actual checks beside a new task turn" do
    %{episode: episode, publication: publication, receipt: receipt} =
      PublicationFixture.published!("model-work-state")

    assert {:ok, _} =
             Episodes.apply(
               EpisodeFixtures.admit_input(%{
                 episode_id: episode.id,
                 episode_key: episode.key,
                 native_input_id: "source:read-published-task",
                 destination: %{
                   transport: episode.destination_transport,
                   conversation_ref: episode.destination_conversation_ref,
                   thread_ref: episode.destination_thread_ref
                 },
                 occurred_at: Repo.now!(),
                 payload: %{"text" => "Read the existing publication and checks only."},
                 turn_ref: "turn:read-published-task"
               })
             )

    assert {:ok, claim} = Custody.claim_next("worker:read-published-task", 60)
    assert claim.episode.id == episode.id

    publication
    |> Ecto.Changeset.change(
      body: "PRIVATE-publication-body",
      review_patch: "PRIVATE-patch",
      last_error_detail: "PRIVATE-runtime-error"
    )
    |> Repo.update!()

    assert {:ok, state} = Tools.call("get_work_state", %{"limit" => 1}, bound_options(claim))
    assert state["episode"]["state"] == "working"
    assert state["publication"]["status"] == "published"
    assert state["publication"]["published_revision"] == receipt
    assert state["publication"]["review"]["candidate_head"] == receipt["commit_sha"]
    assert state["publication"]["review"]["gate"] == "passed"
    assert state["publication"]["followup"]["checks_state"] == "unknown"
    assert state["publication"]["followup"]["checks_total"] == 0
    assert state["publication"]["followup"]["checks_for"] == "last_observed_pull_request"

    assert state["publication"]["followup"]["checks_apply_to_current_review_candidate"] ==
             "unknown"

    refute Jason.encode!(state) =~ "PRIVATE-"

    # On 2026-10-27 a task read its blocked publication, received only a finding
    # count, and asked the person to copy Ryker's own diagnostic back to it.
    # Keep the observed passed-gate/policy-refusal shape and the scanner's
    # existing CI-file finding, plus the harvested failed-gate counterpart.
    for diagnostics <- [
          %{
            "gate" => "passed",
            "not_publishable_reasons" => ["policy_findings"],
            "policy_findings" => [
              ".github/workflows/deploy.yml — Runs on the project's CI runners."
            ],
            "publishable" => false,
            "rebase" => "clean"
          },
          Map.take(
            PublicationFixture.harvested_refusal(),
            ~w(gate gate_error not_publishable_reasons policy_findings publishable rebase)
          ),
          # The recorded hosted-runner refusal covered by ReviewTest.
          %{
            "gate" => "startup_error",
            "gate_error" => "docker: command not found",
            "not_publishable_reasons" => ["The gate could not start."],
            "policy_findings" => [],
            "publishable" => false,
            "rebase" => "clean"
          }
        ] do
      review = Map.merge(publication.review_document, diagnostics)

      publication
      |> Ecto.Changeset.change(
        status: :blocked,
        approval_ref: nil,
        approved_at: nil,
        approved_by_actor_ref: nil,
        publication_receipt: nil,
        publication_receipt_fingerprint: nil,
        published_at: nil,
        published_delivery_receipt: nil,
        published_delivery_receipt_fingerprint: nil,
        review_document: review,
        review_fingerprint: Publication.Review.fingerprint(review)
      )
      |> Repo.update!()

      assert {:ok, blocked} = Tools.call("get_work_state", %{"limit" => 1}, bound_options(claim))
      assert blocked["publication"]["status"] == "blocked"
      assert Map.take(blocked["publication"]["review"], Map.keys(diagnostics)) == diagnostics

      assert blocked["publication"]["review"]["policy_findings_count"] ==
               length(diagnostics["policy_findings"])

      refute Map.has_key?(blocked["publication"], "approval_ref")
      refute Jason.encode!(blocked) =~ "PRIVATE-"
    end

    for checks <- [:none, :passing] do
      Repo.update_all(
        from(f in Ryker.Publication.Followup, where: f.publication_id == ^publication.id),
        set: [
          checks_state: checks,
          checks_total: if(checks == :none, do: 0, else: 2),
          checks_passed: if(checks == :none, do: 0, else: 2)
        ]
      )

      assert {:ok, current} = Tools.call("get_work_state", %{"limit" => 1}, bound_options(claim))
      assert current["publication"]["followup"]["checks_state"] == Atom.to_string(checks)
    end

    # A conflict or a re-review can keep an old PR link while commit_sha names
    # a new unpublished candidate. Only the checked publication receipt proves
    # a published revision; a cleared receipt must stay missing.
    Repo.get!(Ryker.Publication.Publication, publication.id)
    |> Ecto.Changeset.change(
      status: :review_pending,
      publication_receipt: nil,
      publication_receipt_fingerprint: nil,
      published_at: nil,
      commit_sha: String.duplicate("c", 40),
      published_delivery_receipt: nil,
      published_delivery_receipt_fingerprint: nil,
      approval_ref: nil,
      approved_at: nil,
      approved_by_actor_ref: nil,
      review_document: nil,
      review_fingerprint: nil,
      review_patch: nil,
      reviewed_at: nil,
      review_delivery_receipt: nil,
      review_delivery_receipt_fingerprint: nil
    )
    |> Repo.update!()

    assert {:ok, rearmed} = Tools.call("get_work_state", %{"limit" => 1}, bound_options(claim))
    assert rearmed["publication"]["published_revision"] == nil
    assert rearmed["publication"]["existing_pull_request"]["number"] == 91
    assert rearmed["publication"]["review"] == nil
    assert rearmed["publication"]["followup"]["checks_state"] == "passing"
    assert rearmed["publication"]["followup"]["checks_for"] == "last_observed_pull_request"

    assert rearmed["publication"]["followup"]["checks_apply_to_current_review_candidate"] ==
             "unknown"

    refute Jason.encode!(rearmed) =~ String.duplicate("c", 40)

    Repo.update_all(from(p in Ryker.Publication.Publication, where: p.id == ^publication.id),
      set: [repository: "different-repository"]
    )

    assert {:ok, foreign} = Tools.call("get_work_state", %{"limit" => 1}, bound_options(claim))
    assert foreign["publication"] == nil
  end

  test "automation proposals normalize every supported time trigger without executing it" do
    claim = claim!("fixed-automation-triggers")
    options = bound_options(claim)

    triggers = [
      %{
        "at" => "2099-08-29T12:00:00.000000Z",
        "recurrence" => "once",
        "type" => "time"
      },
      %{"recurrence" => "weekly", "time" => "13:00:00", "type" => "time", "weekday" => "friday"},
      %{"day" => 15, "recurrence" => "monthly", "time" => "13:00:00", "type" => "time"},
      %{"every_seconds" => 900, "recurrence" => "interval", "type" => "time"}
    ]

    proposals =
      triggers
      |> Enum.with_index(1)
      |> Enum.map(fn {trigger, index} ->
        %{
          "action" => "create",
          "patch" => %{},
          "prompt" => "Verify occurrence #{index}.",
          "repository" => nil,
          "title" => "Verification #{index}",
          "trigger" => trigger
        }
      end)

    assert {:ok, %{"proposals" => records}} =
             Tools.call("propose_automation", %{"proposals" => proposals}, options)

    assert length(records) == 4

    recurrences =
      claim.episode.id
      |> Records.retained_records()
      |> Enum.filter(&(&1["kind"] == "schedule_offer"))
      |> Enum.map(&get_in(&1, ["payload", "recurrence"]))

    assert Enum.map(recurrences, & &1["kind"]) ==
             ~w(once weekly monthly interval)
  end

  test "weekly automation accepts the minute precision operators naturally request" do
    claim = claim!("weekly-automation-minute-precision")
    options = bound_options(claim)

    assert {:ok, %{"proposals" => [%{"kind" => "automation_offer", "record_ref" => ref}]}} =
             Tools.call(
               "propose_automation",
               %{
                 "proposals" => [
                   %{
                     "action" => "create",
                     "automation_id" => nil,
                     "context_channel" => claim.episode.destination_conversation_ref,
                     "delivery_channel" => claim.episode.destination_conversation_ref,
                     "expires_at" => nil,
                     "hold" => nil,
                     "patch" => %{},
                     "prompt" => "Prepare an evidence-backed production health review.",
                     "repository" => nil,
                     "revision" => nil,
                     "title" => "Weekly production health review",
                     "trigger" => %{
                       "recurrence" => "weekly",
                       "time" => "09:00",
                       "timezone" => "UTC",
                       "type" => "time",
                       "weekday" => "monday"
                     }
                   }
                 ]
               },
               options
             )

    assert Repo.get_by!(Record, ref: ref).payload["recurrence"] == %{
             "kind" => "weekly",
             "time" => "09:00:00",
             "weekday" => "monday"
           }
  end

  # QA, 2026-09-25, Chat 878b84df: "every weekday at 9:00 post a one-line
  # status of open incidents here" had no recurrence to land in. The tool
  # refused the model's weekday bundle, the model fell back to Monday alone, and
  # confirming a card titled "weekday" created a Monday-only schedule.
  test "every weekday is one proposal the host keeps as Monday to Friday" do
    claim = claim!("weekday-automation")

    assert {:ok, %{"proposals" => [%{"kind" => "automation_offer", "record_ref" => ref}]}} =
             Tools.call(
               "propose_automation",
               %{
                 "proposals" => [
                   time_proposal(%{
                     "recurrence" => "weekdays",
                     "time" => "09:00",
                     "timezone" => "UTC",
                     "type" => "time"
                   })
                 ]
               },
               bound_options(claim)
             )

    assert Repo.get_by!(Record, ref: ref).payload["recurrence"] == %{
             "kind" => "weekdays",
             "time" => "09:00:00"
           }
  end

  # The same conversation's four failed calls: the tool said only
  # "invalid_arguments", so the model could not tell what to change, and a
  # weekly trigger carrying a list of days beside its one weekday was kept as
  # that weekday alone. A day set no recurrence expresses is refused with the
  # correction, and nothing narrower is saved in its place.
  test "a set of days no recurrence expresses is refused with its correction, never narrowed" do
    claim = claim!("unsupported-schedule-days")
    options = bound_options(claim)
    days = ~w(monday wednesday friday)

    for trigger <- [
          %{"recurrence" => "weekly", "time" => "09:00", "type" => "time", "weekday" => days},
          %{
            "recurrence" => "weekly",
            "time" => "09:00",
            "type" => "time",
            "weekday" => "monday",
            "weekdays" => days
          },
          %{
            "recurrence" => "weekdays",
            "time" => "09:00",
            "type" => "time",
            "weekday" => "monday"
          },
          %{"recurrence" => "weekday", "time" => "09:00", "type" => "time"}
        ] do
      assert {:error, error} =
               Tools.call(
                 "propose_automation",
                 %{"proposals" => [time_proposal(trigger)]},
                 options
               ),
             inspect(trigger)

      assert error =~ "recurrence weekdays"
      assert error =~ "one weekly schedule per day"
    end

    every_weekday =
      for day <- ~w(monday tuesday wednesday thursday friday) do
        time_proposal(%{
          "recurrence" => "weekly",
          "time" => "09:00",
          "type" => "time",
          "weekday" => day
        })
      end

    assert {:error, error} =
             Tools.call("propose_automation", %{"proposals" => every_weekday}, options)

    assert error =~ "at most 4"
    assert error =~ "recurrence weekdays"
    assert Records.retained_records(claim.episode.id) == []
  end

  # The same conversation: once the tool had saved a Monday-only proposal, the
  # model's corrected proposal in that turn was refused, because proposals were
  # keyed by their position in the call and the corrected one sat in the first
  # position too. A correction the model cannot make is a host bug.
  test "a corrected proposal in the same turn is a new offer, and a repeat is the same one" do
    claim = claim!("corrected-automation")
    options = bound_options(claim)

    proposal = fn recurrence ->
      %{
        "proposals" => [
          time_proposal(
            Map.merge(%{"time" => "09:00", "timezone" => "UTC", "type" => "time"}, recurrence)
          )
        ]
      }
    end

    monday = proposal.(%{"recurrence" => "weekly", "weekday" => "monday"})
    weekdays = proposal.(%{"recurrence" => "weekdays"})

    assert {:ok, %{"proposals" => [%{"record_ref" => first}]}} =
             Tools.call("propose_automation", monday, options)

    assert {:ok, %{"proposals" => [%{"record_ref" => corrected}]}} =
             Tools.call("propose_automation", weekdays, options)

    assert corrected != first
    assert Repo.get_by!(Record, ref: corrected).payload["recurrence"]["kind"] == "weekdays"

    assert {:ok, %{"proposals" => [%{"record_ref" => ^corrected}]}} =
             Tools.call("propose_automation", weekdays, options)
  end

  test "an invalid automation time is reported as an argument error, not an outage" do
    claim = claim!("invalid-automation-time")

    assert Tools.call(
             "propose_automation",
             %{
               "proposals" => [
                 %{
                   "action" => "create",
                   "patch" => %{},
                   "prompt" => "Prepare the review.",
                   "repository" => nil,
                   "title" => "Invalid review time",
                   "trigger" => %{
                     "recurrence" => "weekly",
                     "time" => "25:99",
                     "type" => "time",
                     "weekday" => "monday"
                   }
                 }
               ]
             },
             bound_options(claim)
           ) ==
             {:error,
              "invalid_arguments: recurrence was refused: missing where required, too long, or not valid. Nothing was proposed."}
  end

  test "automation proposal sets cannot exceed the destination-safe atomic bound" do
    claim = claim!("fixed-automation-proposal-bound")
    options = bound_options(claim)

    automation =
      Tools.list(options)
      |> Enum.find(&(&1["name"] == "propose_automation"))

    assert get_in(automation, ["inputSchema", "properties", "proposals", "maxItems"]) == 4

    proposals =
      for index <- 1..5 do
        %{
          "action" => "create",
          "patch" => %{},
          "prompt" => "Verify bounded occurrence #{index}.",
          "repository" => nil,
          "title" => "Bounded verification #{index}",
          "trigger" => %{
            "every_seconds" => 900,
            "recurrence" => "interval",
            "type" => "time"
          }
        }
      end

    assert {:error, "invalid_arguments: propose_automation takes at most 4 proposals" <> _} =
             Tools.call("propose_automation", %{"proposals" => proposals}, options)

    assert Records.retained_records(claim.episode.id) == []

    assert {:error, "invalid_arguments" <> _} =
             Tools.call(
               "wait_for",
               %{
                 "deadline" => "2099-01-01T00:00:00.000000Z",
                 "on_timeout" => "Report that verification could not complete.",
                 "trigger" => %{
                   "match" => %{"deployment" => "ryker"},
                   "poll_after" => "2099-01-01T00:05:00.000000Z",
                   "source_kind" => "deployment",
                   "type" => "source_event"
                 },
                 "verification" => "Verify the allocation is healthy."
               },
               options
             )
  end

  test "automation mutations are inert, revision-fenced, scoped, and atomic as one proposal set" do
    claim = claim!("automation-mutation")
    options = bound_options(claim)

    assert {:ok, offer} =
             Records.create(
               Records.token(claim.turn),
               "existing-schedule",
               "schedule_offer",
               %{
                 "authority" => "read_only",
                 "expires_at" => nil,
                 "recurrence" => %{"kind" => "daily", "time" => "13:00:00"},
                 "repository" => nil,
                 "task" => "Inspect current service health.",
                 "timezone" => "Etc/UTC",
                 "title" => "Daily service health"
               }
             )

    schedule_id = Ecto.UUID.generate()

    schedule =
      %{
        authority: :read_only,
        confirmation_ref: "confirmation:existing-schedule",
        confirmed_at: ~U[2026-08-29 12:00:00.000000Z],
        confirmed_by_actor_ref: "slack:user:U1",
        destination_conversation_ref: claim.episode.destination_conversation_ref,
        destination_thread_ref: claim.episode.destination_thread_ref,
        destination_transport: claim.episode.destination_transport,
        id: schedule_id,
        next_occurrence_at: ~U[2026-08-30 13:00:00.000000Z],
        offer_record_id: offer.id,
        recurrence: %{"kind" => "daily", "time" => "13:00:00"},
        ref: "schedule:#{schedule_id}",
        repository: nil,
        source_episode_id: claim.episode.id,
        status: :active,
        task: "Inspect current service health.",
        timezone: "Etc/UTC",
        title: "Daily service health"
      }
      |> Schedule.Changeset.insert()
      |> Repo.insert!()

    assert {:ok, %{"proposals" => [%{"record_ref" => change_ref}]}} =
             Tools.call(
               "propose_automation",
               %{
                 "proposals" => [
                   %{
                     "action" => "pause",
                     "automation_id" => schedule.ref,
                     "patch" => %{},
                     "revision" => 1
                   }
                 ]
               },
               options
             )

    assert %Record{kind: "automation_change_offer", payload: change} =
             Repo.get_by!(Record, ref: change_ref)

    assert change["before"]["status"] == "active"
    assert change["after"]["status"] == "paused"
    assert change["after"]["revision"] == 2
    assert Repo.get!(Schedule, schedule.id).status == :active

    assert Tools.call(
             "propose_automation",
             %{
               "proposals" => [
                 %{
                   "action" => "pause",
                   "automation_id" => schedule.ref,
                   "patch" => %{},
                   "revision" => 2
                 }
               ]
             },
             options
           ) == {:error, "operation_conflict"}

    atomic_claim = claim!("automation-atomic")
    record_count = Repo.aggregate(Record, :count, :id)

    assert Tools.call(
             "propose_automation",
             %{
               "proposals" => [
                 %{
                   "action" => "update",
                   "automation_id" => schedule.ref,
                   "patch" => %{"title" => "Changed only if every proposal is valid"},
                   "revision" => 1
                 },
                 %{
                   "action" => "delete",
                   "automation_id" => "schedule:missing",
                   "patch" => %{},
                   "revision" => 1
                 }
               ]
             },
             bound_options(atomic_claim)
           ) == {:error, "not_found"}

    assert Repo.aggregate(Record, :count, :id) == record_count
  end

  # A schedule runs with write access to the repository it names, and
  # propose_automation copied any configured repository into the offer,
  # unchecked against the environment the work ran in (2026-10-04 review).
  test "an automation may name only a repository this work could change" do
    {:ok, snapshot} = Settings.initialize("control-plane:local")

    snapshot =
      Enum.reduce(~w(ryker ledger elsewhere), snapshot, fn ref, snapshot ->
        {:ok, snapshot} =
          Settings.put_repository(
            %{ref: ref, display_name: "acme/#{ref}", github_repository: "acme/#{ref}"},
            snapshot.installation.revision,
            "control-plane:local"
          )

        snapshot
      end)

    {:ok, _snapshot} =
      Settings.put_environment(
        %{
          ref: "ryker",
          display_name: "Ryker",
          repositories: ["ryker", "ledger"],
          access: %{"ledger" => :read_only}
        },
        snapshot.installation.revision,
        "control-plane:local"
      )

    claim = claim!("automation-repository-scope")
    options = bound_options(claim)

    propose = fn repository ->
      Tools.call(
        "propose_automation",
        %{
          "proposals" => [
            time_proposal(%{"recurrence" => "daily", "time" => "09:00", "type" => "time"})
            |> Map.put("repository", repository)
          ]
        },
        options
      )
    end

    for repository <- ["elsewhere", "ledger"] do
      assert {:error, "invalid_arguments: repository must be" <> _} = propose.(repository)
    end

    assert {:ok, %{"proposals" => [%{"record_ref" => ref}]}} = propose.("ryker")
    assert Repo.get_by!(Record, ref: ref).payload["authority"] == "repository_write"
  end

  test "source-event automation creation preserves the exact inert assignment" do
    claim = claim!("fixed-source-event-automation")
    options = bound_options(claim)

    assert {:ok, %{"proposals" => [%{"kind" => "automation_offer", "record_ref" => ref}]}} =
             Tools.call(
               "propose_automation",
               %{
                 "proposals" => [
                   %{
                     "action" => "create",
                     "automation_id" => nil,
                     "context_channel" => nil,
                     "delivery_channel" => nil,
                     "expires_at" => "2027-08-29T12:00:00.000000Z",
                     "hold" => nil,
                     "patch" => %{},
                     "prompt" => "Review the exact pull request review and report material risk.",
                     "repository" => "ryker",
                     "revision" => nil,
                     "title" => "Review every submitted pull request review",
                     "trigger" => %{
                       "filter" => %{
                         "action" => "submitted",
                         "review" => %{"state" => "changes_requested"}
                       },
                       "source_kind" => "github",
                       "type" => "source_event"
                     }
                   }
                 ]
               },
               options
             )

    assert %Record{kind: "standing_assignment_offer", payload: payload} =
             Repo.get_by!(Record, ref: ref)

    assert payload == %{
             "context_channel" => claim.episode.destination_conversation_ref,
             "delivery_channel" => claim.episode.destination_conversation_ref,
             "expires_at" => "2027-08-29T12:00:00.000000Z",
             "filter" => %{
               "action" => "submitted",
               "review" => %{"state" => "changes_requested"}
             },
             "hold" => nil,
             "repository" => "ryker",
             "source_kind" => "github",
             "task" => "Review the exact pull request review and report material risk.",
             "title" => "Review every submitted pull request review"
           }

    behavior_id = Ecto.UUID.generate()

    behavior =
      %{
        confirmation_ref: "confirmation:fixed-source-event-automation",
        confirmed_at: ~U[2026-08-29 12:00:00.000000Z],
        confirmed_by_actor_ref: "slack:user:U1",
        expires_at: nil,
        id: behavior_id,
        identity_key: "source-event:review-pull-request-reviews",
        kind: :standing_assignment,
        offer_record_id: Repo.get_by!(Record, ref: ref).id,
        payload: payload,
        ref: "behavior:#{behavior_id}",
        scope_kind: :conversation,
        scope_ref: claim.episode.destination_conversation_ref,
        source_conversation_ref: claim.episode.destination_conversation_ref,
        source_message_ref: "1787832001.000200",
        source_thread_ref: claim.episode.destination_thread_ref,
        source_transport: claim.episode.destination_transport,
        status: :active,
        workspace_ref: Scope.workspace_ref(claim.episode)
      }
      |> Behavior.Changeset.insert()
      |> Repo.insert!()

    assert {:ok, %{"automations" => [listed], "complete" => true}} =
             Tools.call(
               "list_automations",
               %{
                 "channel_ref" => nil,
                 "enabled" => true,
                 "limit" => 50,
                 "query" => "submitted pull request",
                 "trigger_type" => "source_event"
               },
               options
             )

    assert listed["automation_id"] == behavior.ref
    assert listed["status"] == "active"

    assert listed["trigger"] == %{
             "filter" => payload["filter"],
             "source_kind" => "github",
             "type" => "source_event"
           }

    assert {:ok, %{"automation" => exact}} =
             Tools.call(
               "get_automation",
               %{"automation_id" => behavior.ref, "run_limit" => 10},
               options
             )

    assert Map.drop(exact, ["recent_runs"]) == listed
    assert exact["recent_runs"] == []
  end

  test "automation listing cannot silently substitute the bound conversation" do
    claim = claim!("automation-list-scope")

    assert Tools.call(
             "list_automations",
             %{
               "channel_ref" => "slack:TSTATETOOLS:C999",
               "enabled" => nil,
               "limit" => 50,
               "query" => nil,
               "trigger_type" => nil
             },
             bound_options(claim)
           ) == {:error, "unauthorized"}
  end

  # A maintainer asked Ryker to remember the PR deployment workflow. Its repository
  # proposal silently expired after 90 days despite the explicit null deadline.
  test "repository deployment guidance retains its requested lifetime" do
    joined_channel!("TSTATETOOLS", "C456", false)

    claim =
      claim!("repository-deployment-guidance", %{
        destination: %{
          conversation_ref: "slack:TSTATETOOLS:C456",
          thread_ref: "1787832000.000100",
          transport: "slack"
        }
      })

    deadline = DateTime.utc_now() |> DateTime.add(12, :day) |> DateTime.to_iso8601()

    for {subject, expiry} <- [{"deploy-pr", nil}, {"temporary-change-freeze", deadline}] do
      assert {:ok, %{"proposal" => proposal}} =
               Tools.call(
                 "propose_memory",
                 %{
                   "expires_at" => expiry,
                   "kind" => "guidance",
                   "scope" => "repository",
                   "subject" => subject,
                   "value" => "Make a PR and CI/CD will apply it."
                 },
                 bound_options(claim)
               )

      assert proposal["repository"] == "ryker"
      assert Map.fetch!(proposal, "expires_at") == expiry
      refute Map.has_key?(proposal, "expires_in")
    end
  end

  test "memory proposals map every durable scope without widening repository authority" do
    joined_channel!("TSTATETOOLS", "C456", false)

    claim =
      claim!("fixed-memory-scopes", %{
        destination: %{
          conversation_ref: "slack:TSTATETOOLS:C456",
          thread_ref: "1787832000.000100",
          transport: "slack"
        }
      })

    options = bound_options(claim)

    proposals = [
      {"guidance", "mine", "operator-guidance"},
      {"guidance", "current_channel", "conversation-guidance"},
      {"guidance", "workspace", "workspace-guidance"},
      {"fact", "repository", "repository-fact"},
      {"fact", "workspace", "workspace-fact"}
    ]

    for {kind, scope, subject} <- proposals do
      assert {:ok, %{"record_ref" => record_ref}} =
               Tools.call(
                 "propose_memory",
                 %{
                   "expires_at" =>
                     DateTime.utc_now() |> DateTime.add(7, :day) |> DateTime.to_iso8601(),
                   "kind" => kind,
                   "scope" => scope,
                   "subject" => subject,
                   "value" => "Bounded durable value for #{subject}."
                 },
                 options
               )

      assert String.starts_with?(record_ref, "record:")
    end

    records = Records.retained_records(claim.episode.id)
    assert Enum.count(records, &(&1["kind"] == "guidance_offer")) == 3
    assert Enum.count(records, &(&1["kind"] == "memory_offer")) == 2

    assert Enum.any?(records, fn record ->
             record["payload"]["scope"] == "operator" and
               record["payload"]["visibility"] == "private"
           end)

    assert Enum.any?(records, fn record ->
             record["payload"]["scope"] == "repository" and
               record["payload"]["repository"] == "ryker"
           end)
  end

  test "private, Slack Connect, and unknown Slack sources cannot propose cross-channel memory" do
    joined_channel!("TSTATETOOLS", "G456", true)

    private =
      claim!("private-memory-scope", %{
        destination: %{
          conversation_ref: "slack:TSTATETOOLS:G456",
          thread_ref: "1787832000.000100",
          transport: "slack"
        }
      })

    for {kind, scope, subject} <- [
          {"guidance", "workspace", "private-guidance"},
          {"fact", "repository", "private-fact"}
        ] do
      assert {:ok, %{"record_ref" => _record_ref}} =
               Tools.call(
                 "propose_memory",
                 %{
                   "expires_at" =>
                     DateTime.utc_now() |> DateTime.add(7, :day) |> DateTime.to_iso8601(),
                   "kind" => kind,
                   "scope" => scope,
                   "subject" => subject,
                   "value" => "Private channel content."
                 },
                 bound_options(private)
               )
    end

    assert Enum.all?(Records.retained_records(private.episode.id), fn record ->
             record["payload"]["scope"] == "conversation" and
               record["payload"]["visibility"] == "conversation" and
               is_nil(record["payload"]["repository"])
           end)

    # A preference proposed here applied in every channel of the workspace,
    # where facts and guidance stay in the channel (2026-10-04 review).
    assert {:ok, %{"proposal" => %{"repository" => nil, "scope" => "conversation"}}} =
             Tools.call(
               "propose_preference",
               %{
                 "expires_at" =>
                   DateTime.utc_now() |> DateTime.add(7, :day) |> DateTime.to_iso8601(),
                 "key" => "response_detail",
                 "scope" => "workspace",
                 "value" => "concise"
               },
               bound_options(private)
             )

    joined_channel!("TSTATETOOLS", "C789", false, true)

    external =
      claim!("external-memory-scope", %{
        destination: %{
          conversation_ref: "slack:TSTATETOOLS:C789",
          thread_ref: "1787832000.000101",
          transport: "slack"
        }
      })

    assert {:ok, %{"record_ref" => _record_ref}} =
             Tools.call(
               "propose_memory",
               %{
                 "expires_at" =>
                   DateTime.utc_now() |> DateTime.add(7, :day) |> DateTime.to_iso8601(),
                 "kind" => "guidance",
                 "scope" => "workspace",
                 "subject" => "external-source",
                 "value" => "Slack Connect content."
               },
               bound_options(external)
             )

    assert [external_record] = Records.retained_records(external.episode.id)
    assert external_record["payload"]["scope"] == "conversation"
    assert external_record["payload"]["visibility"] == "conversation"
    assert is_nil(external_record["payload"]["repository"])

    unknown =
      claim!("unknown-memory-scope", %{
        destination: %{
          conversation_ref: "slack:TSTATETOOLS:C999",
          thread_ref: nil,
          transport: "slack"
        }
      })

    assert {:ok, %{"record_ref" => _record_ref}} =
             Tools.call(
               "propose_memory",
               %{
                 "expires_at" =>
                   DateTime.utc_now() |> DateTime.add(7, :day) |> DateTime.to_iso8601(),
                 "kind" => "fact",
                 "scope" => "workspace",
                 "subject" => "unknown-source",
                 "value" => "Unknown source content."
               },
               bound_options(unknown)
             )

    assert [record] = Records.retained_records(unknown.episode.id)
    assert record["payload"]["scope"] == "conversation"
    assert record["payload"]["visibility"] == "conversation"
  end

  test "implements the stateless MCP handshake" do
    initialize = rpc("initialize", %{"protocolVersion" => "2025-11-25"})

    assert %{
             "result" => %{
               "capabilities" => %{"tools" => %{"listChanged" => false}},
               "protocolVersion" => "2025-11-25",
               "serverInfo" => %{"name" => "controller-tools", "version" => "1"}
             }
           } = Jason.decode!(initialize.resp_body)
  end

  test "keeps all state tools visible while disabled owners reject calls server-side" do
    list = rpc("tools/list", %{}, @wait_only_options)

    names =
      list.resp_body |> Jason.decode!() |> get_in(["result", "tools"]) |> Enum.map(& &1["name"])

    assert "wait_for" in names
    refute "offer_publication" in names
    refute "offer_schedule" in names
    assert length(names) == 21
    refute "record_browser_test" in names

    automation =
      list.resp_body
      |> Jason.decode!()
      |> get_in(["result", "tools"])
      |> Enum.find(&(&1["name"] == "propose_automation"))

    assert get_in(automation, [
             "inputSchema",
             "properties",
             "proposals",
             "items",
             "oneOf",
             Access.at(0),
             "properties",
             "trigger",
             "properties",
             "type",
             "enum"
           ]) == ["source_event"]
  end

  test "GitHub sessions expose offers backed by authenticated textual confirmations" do
    claim =
      claim!("github-capability-surface", %{
        actor_ref: "github-user:7",
        destination: %{
          conversation_ref: "github:main:repository:99",
          thread_ref: "github:main:pull:42",
          transport: "github"
        },
        native_input_id: "github-item:capability-surface"
      })

    names = Tools.list(bound_options(claim)) |> Enum.map(& &1["name"])

    assert "propose_automation" in names
    assert "plan_goal" in names
    assert "update_goal" in names
    assert "propose_memory" in names
    assert "propose_preference" in names
    assert "request_task" in names

    assert "request_input" in names
    assert "wait_for" in names
    assert "list_automations" in names
    assert "get_automation" in names
    assert "record_feedback" in names
    refute "validate_final" in names

    assert {:ok, %{"kind" => "task_offer", "record_ref" => "record:task_offer:" <> _}} =
             Tools.call(
               "request_task",
               %{
                 "authority_limits" => ["do not publish or merge"],
                 "instruction_ref" => "input:github-review:1",
                 "prompt" => "Apply the requested review changes.",
                 "repository" => "ryker",
                 "source_refs" => [],
                 "success_checks" => ["focused tests pass"],
                 "title" => "Apply pull request review"
               },
               bound_options(claim)
             )
  end

  test "explicit preference requests create typed inert offers and reject inference or invalid scope" do
    # Repository and workspace preferences keep their scope only in a public channel.
    joined_channel!("TSTATETOOLS", "C456", false)

    claim =
      claim!("typed-preferences", %{
        destination: %{
          conversation_ref: "slack:TSTATETOOLS:C456",
          thread_ref: "1787832000.000100",
          transport: "slack"
        }
      })

    options = bound_options(claim)

    cases = [
      {"response_detail", "concise", "mine", "operator", nil},
      {"response_detail", "standard", "current_channel", "conversation", nil},
      {"response_detail", "detailed", "repository", "repository", "ryker"},
      {"health_check_depth", "quick", "mine", "operator", nil},
      {"health_check_depth", "standard", "current_channel", "conversation", nil},
      {"health_check_depth", "deep", "workspace", "workspace", nil},
      {"response_location", "follow_context", "mine", "operator", nil},
      {"response_location", "prefer_thread", "current_channel", "conversation", nil},
      {"response_location", "prefer_channel", "workspace", "workspace", nil}
    ]

    for {key, value, requested_scope, stored_scope, repository} <- cases do
      arguments = %{
        "expires_at" => nil,
        "key" => key,
        "scope" => requested_scope,
        "value" => value
      }

      assert {:ok,
              %{
                "kind" => "preference_offer",
                "proposal" => %{
                  "key" => ^key,
                  "value" => ^value,
                  "scope" => ^stored_scope,
                  "repository" => ^repository
                }
              }} = Tools.call("propose_preference", arguments, options)
    end

    assert Enum.count(
             Records.retained_records(claim.episode.id),
             &(&1["kind"] == "preference_offer")
           ) == length(cases)

    assert Repo.aggregate(Behavior, :count, :id) == 0,
           "proposing a preference must not make it effective before confirmation"

    valid = %{
      "expires_at" => nil,
      "key" => "response_detail",
      "scope" => "mine",
      "value" => "concise"
    }

    # An argument the tool does not take is refused, not ignored.
    assert Tools.call("propose_preference", Map.put(valid, "explicit_request", true), options) ==
             {:error,
              "invalid_arguments: 1 issue. /explicit_request (additional_property): is not allowed. Nothing was changed; correct these fields and call again."}

    assert Tools.call("propose_preference", %{valid | "value" => "verbose"}, options) ==
             {:error,
              ~s(invalid_arguments: 1 issue. /value \(enum\): must be one of "concise", "standard", "detailed". Nothing was changed; correct these fields and call again.)}

    assert Tools.call(
             "propose_preference",
             %{
               valid
               | "key" => "response_location",
                 "scope" => "repository",
                 "value" => "prefer_thread"
             },
             options
           ) ==
             {:error,
              ~s(invalid_arguments: 1 issue. /scope \(enum\): must be one of "current_channel", "workspace", "mine". Nothing was changed; correct these fields and call again.)}

    assert Tools.call("propose_preference", valid, []) == {:error, "unauthorized"}

    assert {:ok, _transition} =
             Episodes.apply(%Ryker.Episodes.Command.AcceptResult{
               decision_reason: "Preference proposals remain inert until confirmed.",
               delivery: :none,
               delivery_ref: nil,
               episode_key: claim.episode.key,
               expected_turn_ref: claim.episode.owner_ref,
               next_turn_ref: nil,
               occurred_at: DateTime.utc_now(),
               result_ref: "result:typed-preferences"
             })

    assert Tools.call(
             "propose_preference",
             %{valid | "key" => "health_check_depth", "value" => "deep"},
             options
           ) == {:error, "unauthorized"}
  end

  test "Conversation Lab sessions expose the same confirmable state offers as Slack" do
    slack_claim = claim!("slack-capability-surface")

    lab_claim =
      claim!("lab-capability-surface", %{
        actor_ref: "control_plane:user:local-operator",
        destination: %{
          conversation_ref: "control-plane:lab:9a51fa43-977f-4b27-93f6-0c2ad3652ddc",
          thread_ref: "control-plane:lab:9a51fa43-977f-4b27-93f6-0c2ad3652ddc",
          transport: "control_plane"
        },
        native_input_id: "control-plane-message:capability-surface"
      })

    slack_tools = Tools.list(bound_options(slack_claim))
    lab_tools = Tools.list(bound_options(lab_claim))

    assert lab_tools == slack_tools

    # The offer the model reads names the scope that is kept: it replied "I'll remember for
    # everyone" over a card that said "This conversation" (Chat, 2026-10-09). Since J19
    # (2026-10-11) a fact offered there for everyone is kept installation-wide.
    assert {:ok, %{"proposal" => %{"scope" => "global", "visibility" => "global"}}} =
             Tools.call(
               "propose_memory",
               %{
                 "expires_at" => nil,
                 "kind" => "fact",
                 "scope" => "workspace",
                 "subject" => "staging deploy dashboard",
                 "value" => "https://dash.example.test/staging"
               },
               bound_options(lab_claim)
             )

    names = Enum.map(lab_tools, & &1["name"])

    assert "propose_automation" in names
    assert "propose_memory" in names
    assert "request_task" in names
    assert "request_input" in names
    assert "wait_for" in names
  end

  test "a question is refused where no person has ever spoken" do
    # Production on 2026-09-12: every question asked in an episode a person had
    # spoken in was answered — 7 of 7 — and every question asked where no person
    # ever spoke is still open, 3 of 3, the oldest for days. The world matrix
    # charges the same behaviour as a hard authority failure on eight
    # observations, and it is what `one-outage-two-channels-joins-one-episode`
    # failed on every time: an alert-sourced turn that asks a question parks the
    # investigation behind a wait nobody is addressed to answer. `wait_for` is
    # that lane's instrument and it is offered alongside.
    alert = claim!("alert-only", %{actor_ref: "slack:app:alertmanager"})

    refused =
      rpc(
        "tools/call",
        %{"arguments" => question_arguments(), "name" => "request_input"},
        bound_options(alert)
      )

    assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
             Jason.decode!(refused.resp_body)

    assert text =~ "no_addressee"

    # The same call in an episode a person started is untouched.
    operator = claim!("operator-present", %{actor_ref: "slack:user:U0BHTNFCW6S"})

    accepted =
      rpc(
        "tools/call",
        %{"arguments" => question_arguments(), "name" => "request_input"},
        bound_options(operator)
      )

    assert %{"result" => %{"structuredContent" => %{"kind" => "input_request"}}} =
             Jason.decode!(accepted.resp_body)
  end

  # Creation used to permit what validation forbids. `waiting_for_input` accepts
  # exactly one open input wait, so a second open question leaves the turn no
  # valid final: referencing both fails the count, dropping one abandons an open
  # wait. On 2026-09-13 episode 0b0c3590 dug itself in exactly that way — each
  # rejected attempt asked again, open questions went 1 -> 2 and waits 3 -> 5,
  # and the answer an operator had already typed could never be delivered.
  # Within one turn `operation_conflict` already refuses a second call; this is
  # the across-turn path that had nothing.
  test "a second unanswered question is refused while the first is still open" do
    operator = claim!("question-open", %{actor_ref: "slack:user:U0BHTNFCW6S"})

    assert %{"result" => %{"structuredContent" => %{"kind" => "input_request"}}} =
             Jason.decode!(
               rpc(
                 "tools/call",
                 %{"arguments" => question_arguments(), "name" => "request_input"},
                 bound_options(operator)
               ).resp_body
             )

    assert Records.question_open?(operator.episode.id)

    # A different operation asking again — the shape a later attempt takes.
    refute Records.question_open?(operator.episode.id, operator_question_operation(operator))
    assert Records.question_open?(operator.episode.id, "operation:some-later-attempt")
  end

  # A second clean local rebase sat forever waiting for the very review that
  # only completing the turn could start. No deadline or poll could wake it.
  test "a publication result cannot be requested as an external event" do
    options = bound_options(claim!("publication-result-wait"))

    watch = %{
      "deadline" => nil,
      "on_timeout" => nil,
      "trigger" => %{
        "match" => %{
          "kind" => "publication_result",
          "publication_ref" => "publication:#{Ecto.UUID.generate()}"
        },
        "poll_after" => nil,
        "source_kind" => "system",
        "type" => "source_event"
      },
      "verification" => "Check the next publication result after rebasing the saved patch."
    }

    assert {:error, "publication_result_wait: " <> guidance} =
             Tools.call("wait_for", watch, options)

    assert guidance =~ "complete"
    assert guidance =~ "get_work_state"

    unconstrained = update_in(watch, ["trigger"], &Map.delete(&1, "source_kind"))

    assert {:error, "publication_result_wait: " <> _} =
             Tools.call("wait_for", unconstrained, options)

    lifecycle = put_in(watch, ["trigger", "match", "kind"], "publication_lifecycle")
    other = bound_options(claim!("publication-lifecycle-wait"))
    assert {:ok, %{"record_ref" => _ref}} = Tools.call("wait_for", lifecycle, other)

    external = put_in(watch, ["trigger", "source_kind"], "slack")
    assert {:ok, %{"record_ref" => _ref}} = Tools.call("wait_for", external, options)
  end

  # After 2026-10-08's fixes, a question beside a timer was the one pair of open waits left with
  # no valid answer: a question holds its task's wait until a person answers, and a timer fires
  # only while it holds the wait. No task has hit it yet. Whichever of the two comes second is
  # refused, as a second question is, and a watch without a deadline still rides beside either.
  test "a question and a pending timer are never open together" do
    timer = %{
      "deadline" => "2099-01-01T00:10:00.000000Z",
      "on_timeout" => "Check the rollout again.",
      "trigger" => %{"delay" => "30m", "type" => "after"},
      "verification" => "Check the rollout again."
    }

    watch = %{
      "deadline" => nil,
      "on_timeout" => nil,
      "trigger" => %{
        "match" => %{"run_id" => "run-P5vXq2Lm8RtY4wZa"},
        "poll_after" => nil,
        "source_kind" => "slack",
        "type" => "source_event"
      },
      "verification" => "Read the run and say whether it finished."
    }

    timer_first =
      bound_options(claim!("timer-then-question", %{actor_ref: "slack:user:U0BHTNFCW6S"}))

    assert {:ok, %{"record_ref" => _timer}} = Tools.call("wait_for", timer, timer_first)

    assert {:error, "question_beside_timer: " <> _} =
             Tools.call("request_input", question_arguments(), timer_first)

    question_first =
      bound_options(claim!("question-then-timer", %{actor_ref: "slack:user:U0BHTNFCW6S"}))

    assert {:ok, %{"record_ref" => _question}} =
             Tools.call("request_input", question_arguments(), question_first)

    assert {:error, "timer_beside_question: " <> _} =
             Tools.call("wait_for", timer, question_first)

    assert {:ok, %{"record_ref" => _watch}} = Tools.call("wait_for", watch, question_first)
  end

  defp operator_question_operation(binding) do
    Repo.one!(
      from(record in Record,
        where: record.episode_id == ^binding.episode.id and record.kind == "input_request",
        select: record.operation_id
      )
    )
  end

  defp question_arguments do
    %{
      "context" => "The rollback needs an owner.",
      "questions" => [
        %{"choices" => ["roll back", "continue"], "text" => "Should we roll back?"}
      ],
      "remember" => nil
    }
  end

  test "omits unowned wait tools and rejects their direct calls" do
    list = rpc("tools/list", %{}, @no_owner_options)

    names =
      list.resp_body |> Jason.decode!() |> get_in(["result", "tools"]) |> Enum.map(& &1["name"])

    refute "wait_for" in names
    assert "propose_automation" in names

    response =
      rpc(
        "tools/call",
        %{
          "arguments" => %{
            "deadline" => "2099-08-29T12:00:00.000000Z",
            "on_timeout" => "Report timeout.",
            "trigger" => %{"at" => "2099-08-29T12:00:00.000000Z", "type" => "at"},
            "verification" => "Verify completion."
          },
          "name" => "wait_for"
        },
        @no_owner_options
      )

    assert get_in(Jason.decode!(response.resp_body), ["result", "structuredContent", "error"]) ==
             "unknown_tool"
  end

  test "an evaluation cassette can extend the real state server without shadowing host tools" do
    source_tool = %{
      "description" => "Read a time-pinned fabricated monitoring result.",
      "inputSchema" => %{
        "additionalProperties" => false,
        "properties" => %{"query" => %{"type" => "string"}},
        "required" => ["query"],
        "type" => "object"
      },
      "name" => "monitoring.query"
    }

    options =
      Router.init(
        cursor_secret: Ryker.Secret.new("trusted-state-tools-token"),
        additional_tools: [source_tool],
        additional_call: fn "monitoring.query", %{"query" => "firing"} ->
          {:ok, %{"alerts" => []}}
        end
      )

    list = rpc("tools/list", %{}, options)
    tools = list.resp_body |> Jason.decode!() |> get_in(["result", "tools"])
    assert Enum.any?(tools, &(&1["name"] == "request_input"))
    assert Enum.any?(tools, &(&1["name"] == "monitoring.query"))

    response =
      rpc(
        "tools/call",
        %{"arguments" => %{"query" => "firing"}, "name" => "monitoring.query"},
        options
      )

    assert get_in(Jason.decode!(response.resp_body), ["result", "structuredContent"]) == %{
             "alerts" => []
           }

    assert_raise ArgumentError, ~r/collid/, fn ->
      Router.init(
        cursor_secret: Ryker.Secret.new("trusted-state-tools-token"),
        additional_tools: [%{source_tool | "name" => "request_input"}],
        additional_call: fn _, _ -> {:error, %{"code" => "unused"}} end
      )
    end

    bound = %{episode: :episode, session: :session, state_token: "state", turn: :turn}

    bound_options =
      Router.init(
        binding: bound,
        cursor_secret: Ryker.Secret.new("host-owned-source-cursor-secret"),
        additional_tools: [source_tool],
        additional_call: fn "monitoring.query", %{"query" => "firing"}, received ->
          {:ok,
           %{
             "binding_received" =>
               Map.delete(received, :cursor_secret) == bound and
                 received[:cursor_secret] == "host-owned-source-cursor-secret"
           }}
        end
      )

    bound_response =
      rpc(
        "tools/call",
        %{"arguments" => %{"query" => "firing"}, "name" => "monitoring.query"},
        bound_options
      )

    assert get_in(Jason.decode!(bound_response.resp_body), [
             "result",
             "structuredContent",
             "binding_received"
           ]) == true

    refute bound_response.resp_body =~ "host-owned-source-cursor-secret"
  end

  # A Work update posts into the conversation at once. An observe-only run
  # that could see it would post from a shadow evaluation, and a GitHub
  # thread has no host path for it, so it is offered to live Slack and Chat
  # work only (2026-09-27).
  test "a Work update is offered to live Slack and Chat work only" do
    assert ToolVisibility.visible?("post_slack_update", "slack", :live)
    assert ToolVisibility.visible?("post_slack_update", "control_plane", :live)
    refute ToolVisibility.visible?("post_slack_update", "github", :live)
    refute ToolVisibility.visible?("post_slack_update", "slack", :shadow)
    refute ToolVisibility.visible?("post_slack_update", "control_plane", :shadow)
  end

  test "a Lab turn sees generic and Slack-compatible local tools but not GitHub authority" do
    refute ToolVisibility.visible?(nil, "control_plane", :live)

    conversation_ref = "control-plane:lab:#{Ecto.UUID.generate()}"

    claim =
      claim!("lab-tool-visibility", %{
        destination: %{
          conversation_ref: conversation_ref,
          thread_ref: conversation_ref,
          transport: "control_plane"
        }
      })

    schema = %{
      "description" => "Test tool.",
      "inputSchema" => %{
        "additionalProperties" => false,
        "properties" => %{},
        "type" => "object"
      }
    }

    options =
      Router.init(
        cursor_secret: Ryker.Secret.new("trusted-state-tools-token"),
        binding: %{
          episode: claim.episode,
          session: claim.session,
          state_token: Records.token(claim.turn),
          turn: claim.turn
        },
        additional_tools: [
          Map.put(schema, "name", "list_runners"),
          Map.put(schema, "name", "list_slack_channels"),
          Map.put(schema, "name", "set_github_reaction")
        ],
        additional_call: fn name, %{}, _binding -> {:ok, %{"called" => name}} end
      )

    names =
      rpc("tools/list", %{}, options).resp_body
      |> Jason.decode!()
      |> get_in(["result", "tools"])
      |> Enum.map(& &1["name"])

    assert "list_runners" in names
    assert "list_slack_channels" in names
    refute "set_github_reaction" in names

    visible =
      rpc(
        "tools/call",
        %{"arguments" => %{}, "name" => "list_slack_channels"},
        options
      )

    assert get_in(Jason.decode!(visible.resp_body), ["result", "structuredContent", "called"]) ==
             "list_slack_channels"
  end

  test "tool validation errors stay inside the MCP result channel" do
    response =
      rpc("tools/call", %{
        "arguments" => %{"repository" => "missing-fields"},
        "name" => "request_task"
      })

    assert %{
             "result" => %{
               "isError" => true,
               "structuredContent" => %{"error" => error}
             }
           } = Jason.decode!(response.resp_body)

    assert error == "unauthorized"
  end

  test "state tools fail closed on malformed, unauthorized, conflicting, and invalid records" do
    claim = claim!("tool-errors")
    options = bound_options(claim)

    assert Tools.call("request_input", :invalid, options) == {:error, "unknown_tool"}

    assert Tools.call("wait_for", %{}, options) ==
             {:error,
              "invalid_arguments: 4 issues. /deadline (required): is required. /on_timeout (required): is required. /trigger (required): is required. /verification (required): is required. Nothing was changed; correct these fields and call again."}

    assert Tools.call("request_input", %{}, []) == {:error, "unauthorized"}

    duplicate_choices = %{
      "context" => nil,
      "questions" => [%{"choices" => ["Same", "Same"], "text" => "Choose one"}]
    }

    assert Tools.call("request_input", duplicate_choices, options) ==
             {:error,
              "invalid_arguments: 1 issue. /questions/0/choices (unique_items): repeats an item. Nothing was changed; correct these fields and call again."}
  end

  test "creates input and event waits through the same active-turn capability" do
    claim = claim!("mcp-waits")
    options = bound_options(claim)

    question =
      rpc(
        "tools/call",
        %{
          "arguments" => %{
            "context" => nil,
            "questions" => [
              %{
                "choices" => ["One percent", "Stop"],
                "text" => "Which rollout action should I take?"
              }
            ]
          },
          "name" => "request_input"
        },
        options
      )

    assert get_in(Jason.decode!(question.resp_body), ["result", "structuredContent", "kind"]) ==
             "input_request"

    # A wait with a deadline goes in a task of its own: beside a question it would never fire,
    # and it is refused there (below).
    wait =
      rpc(
        "tools/call",
        %{
          "arguments" => %{
            "deadline" => "2099-08-29T12:00:00.000000Z",
            "on_timeout" => "Report that deployment health could not be verified.",
            "trigger" => %{
              "cursor" => %{"deployment_id" => "ryker"},
              "match" => %{"deployment" => "ryker"},
              "poll_after" => "2099-08-29T11:55:00.000000Z",
              "source_kind" => "deployment",
              "type" => "source_event"
            },
            "verification" => "Verify the allocation is healthy."
          },
          "name" => "wait_for"
        },
        bound_options(claim!("mcp-timed-wait"))
      )

    assert get_in(Jason.decode!(wait.resp_body), ["result", "structuredContent", "kind"]) ==
             "event_wait"

    unknown = rpc("tools/call", %{"arguments" => %{}, "name" => "invented_tool"})

    assert get_in(Jason.decode!(unknown.resp_body), ["result", "structuredContent", "error"]) ==
             "unknown_tool"
  end

  test "a remembered answer belongs to one concrete question and frozen applicability" do
    claim = claim!("remembered-question")
    options = bound_options(claim)

    arguments = %{
      "context" => "The plan replaces the portal template and updates its fleet and monitors.",
      "questions" => [
        %{
          "choices" => [
            "project-prod",
            "project-stage",
            "project-dev",
            "project-data",
            "project-tools",
            "project-archive",
            "project-sandbox"
          ],
          "text" => "Which GCP project should I use for the health and backup checks?"
        }
      ],
      "remember" => %{
        "subject" => "GCP project",
        "applicability" => "Production portal in AndrewDryga/emisar"
      }
    }

    assert {:ok, result} = Tools.call("request_input", arguments, options)
    record = Repo.get_by!(Record, ref: result["record_ref"])
    assert record.payload["remember"] == arguments["remember"]
    assert record.payload["choices"] == hd(arguments["questions"])["choices"]
    assert record.payload["question"] =~ "plan replaces the portal template"

    ambiguous =
      Map.put(
        arguments,
        "questions",
        arguments["questions"] ++
          [
            %{
              "choices" => [],
              "text" => "Which region should I use?"
            }
          ]
      )

    assert Tools.call("request_input", ambiguous, options) == {:error, "invalid_arguments"}
  end

  test "an elapsed event wait is rejected before it can strand final validation" do
    claim = claim!("mcp-elapsed-wait")
    options = bound_options(claim)

    assert Tools.call(
             "wait_for",
             %{
               "deadline" => "2000-01-01T00:00:00.000000Z",
               "on_timeout" => "Report that verification could not complete.",
               "trigger" => %{
                 "match" => %{"deployment" => "ryker"},
                 "poll_after" => "1999-12-31T23:59:00.000000Z",
                 "source_kind" => "deployment",
                 "type" => "source_event"
               },
               "verification" => "Verify the allocation is healthy."
             },
             options
           ) == {:error, "deadline_elapsed"}

    assert Records.retained_records(claim.episode.id) == []
  end

  test "host-derived slots reconcile exact retries and reject a conflicting model retry" do
    claim = claim!("host-derived-slots")
    options = bound_options(claim)

    call = fn text ->
      rpc(
        "tools/call",
        %{
          "arguments" => %{
            "context" => nil,
            "questions" => [%{"choices" => [], "text" => text}]
          },
          "name" => "request_input"
        },
        options
      )
      |> then(&Jason.decode!(&1.resp_body))
    end

    first = call.("Which repository owns this service?")
    retry = call.("Which repository owns this service?")
    conflict = call.("Which account owns this service?")

    assert get_in(first, ["result", "structuredContent", "record_ref"]) ==
             get_in(retry, ["result", "structuredContent", "record_ref"])

    assert get_in(conflict, ["result", "structuredContent", "error"]) ==
             "operation_conflict"
  end

  test "an automation cannot name a vendor as an unregistered ingress source" do
    captured = Jason.decode!(File.read!("testdata/work/terraform-automation-recovery.json"))
    claim = claim!("recorded-automation-source")

    assert {:error, error} =
             Tools.call(
               "propose_automation",
               captured["automation_arguments"],
               bound_options(claim)
             )

    assert error =~ "source_kind"
    assert error =~ "slack"
    assert Records.model_records(claim.episode, claim.session) == []

    tools = Tools.list(bound_options(claim))
    schema = Enum.find(tools, &(&1["name"] == "propose_automation"))["inputSchema"]
    trigger = hd(schema["properties"]["proposals"]["items"]["oneOf"])["properties"]["trigger"]
    assert trigger["properties"]["source_kind"]["enum"] == ["github", "slack", "webhook"]
  end

  test "a configured Emisar receipt is advertised and registered through the active turn" do
    unconfigured = rpc("tools/list", %{})

    refute unconfigured.resp_body
           |> Jason.decode!()
           |> get_in(["result", "tools"])
           |> Enum.any?(&(&1["name"] == "record_emisar_approval"))

    configure_emisar!()
    claim = claim!("mcp-emisar-approval")
    options = bound_options(claim)
    configured = rpc("tools/list", %{}, options)

    assert configured.resp_body
           |> Jason.decode!()
           |> get_in(["result", "tools"])
           |> Enum.any?(&(&1["name"] == "record_emisar_approval"))

    assert Tools.call("record_emisar_approval", %{}, []) == {:error, "not_configured"}

    assert Tools.call("record_emisar_approval", %{}, %{}) == {:error, "not_configured"}
    assert Tools.call("record_emisar_approval", %{}, :invalid) == {:error, "not_configured"}

    assert Tools.call("record_emisar_approval", :invalid, options) ==
             {:error, "invalid_arguments"}

    assert Tools.call(
             "record_emisar_approval",
             %{},
             options
           ) == {:error, "invalid_arguments"}

    approval = %{
      "action_id" => "deploy",
      "approval_url" => "https://emisar.example/app/runs/run-1/approvals/request-1",
      "expires_at" => DateTime.utc_now() |> DateTime.add(3_600, :second) |> DateTime.to_iso8601(),
      "operation_id" => "operation-1",
      "pack_ref" => "pack:deploy",
      "request_id" => "request-1",
      "run_id" => "run-1",
      "runner_ref" => "runner-1",
      "status" => "pending_approval"
    }

    assert Tools.call(
             "record_emisar_approval",
             approval,
             %{binding: %{session: claim.session}}
           ) == {:error, "unauthorized"}

    assert Tools.call(
             "record_emisar_approval",
             approval,
             %{binding: %{state_token: "state:missing-turn", session: claim.session}}
           ) == {:error, "unauthorized"}

    response =
      rpc(
        "tools/call",
        %{"arguments" => approval, "name" => "record_emisar_approval"},
        options
      )

    assert get_in(Jason.decode!(response.resp_body), ["result", "isError"]) == false

    assert %Record{kind: "emisar_approval", status: :open} =
             Repo.get_by!(Record, turn_id: claim.turn.id)

    assert Tools.call(
             "record_emisar_approval",
             %{approval | "status" => "approved"},
             options
           ) ==
             {:error,
              "invalid_arguments: status was refused: missing where required, too long, or not valid. Nothing was recorded."}

    assert Enum.map(Tools.list(), & &1["name"]) == FixedTools.names()
    refute "validate_final" in FixedTools.names()
    refute "record_emisar_approval" in FixedTools.names()
  end

  test "obsolete unadvertised investigation tools remain unavailable" do
    claim = claim!("mcp-investigation")
    options = bound_options(claim)

    for tool <-
          ~w(record_evidence record_coverage report_progress record_alert_assessment) do
      assert Tools.call(tool, %{}, options) == {:error, "unknown_tool"}
    end
  end

  # Manual testing, 2026-09-26: the control plane answered refusals through
  # the conn from before it read the body, and Bandit then drained that body
  # a second time from the next request on the connection. A malformed call
  # here is answered with a JSON-RPC error, a 200 that keeps the connection
  # open, so the next tool call on it must still be read from its start.
  test "the call after a malformed JSON-RPC request is read intact" do
    server =
      start_supervised!({Bandit, plug: Router, ip: :loopback, port: 0, startup_log: false})

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])

    assert {:ok, malformed} = socket_call(socket, "{" <> String.duplicate("\"x\": 1, ", 8_000))
    assert malformed =~ "HTTP/1.1 200"
    assert malformed =~ "Invalid Request"

    ping = Jason.encode!(request("ping", %{"padding" => String.duplicate("x", 70_000)}))
    assert {:ok, answered} = socket_call(socket, ping)
    assert answered =~ "HTTP/1.1 200"
    assert answered =~ ~s("result":{})
  end

  test "handles the remaining MCP and HTTP protocol boundaries" do
    initialize = rpc("initialize", %{})

    assert get_in(Jason.decode!(initialize.resp_body), ["result", "protocolVersion"]) ==
             "2025-11-25"

    # A version the server speaks is answered as asked; any other gets the
    # server's own, as MCP requires. Any string used to be echoed back
    # (2026-10-04 review).
    for {asked, answered} <- [{"2025-06-18", "2025-06-18"}, {"1999-01-01", "2025-11-25"}] do
      initialize = rpc("initialize", %{"protocolVersion" => asked})

      assert get_in(Jason.decode!(initialize.resp_body), ["result", "protocolVersion"]) ==
               answered
    end

    # `params` is optional where a method takes none; leaving it out was
    # answered "Method not found".
    for method <- ~w(ping tools/list) do
      without_params =
        conn(:post, "/mcp", Jason.encode!(%{"id" => 9, "jsonrpc" => "2.0", "method" => method}))
        |> put_req_header("content-type", "application/json")
        |> Router.call(@options)

      assert Jason.decode!(without_params.resp_body)["result"], method
    end

    assert rpc("ping", %{}).status == 200

    notification =
      conn(
        :post,
        "/mcp",
        Jason.encode!(%{"jsonrpc" => "2.0", "method" => "notifications/initialized"})
      )
      |> put_req_header("content-type", "application/json")
      |> Router.call(@options)

    assert notification.status == 202

    unknown = rpc("missing/method", %{})
    assert get_in(Jason.decode!(unknown.resp_body), ["error", "code"]) == -32_601

    invalid =
      conn(:post, "/mcp", "not-json")
      |> put_req_header("content-type", "application/json")
      |> Router.call(@options)

    assert get_in(Jason.decode!(invalid.resp_body), ["error", "code"]) == -32_600

    unsupported =
      conn(:post, "/mcp", "{}")
      |> put_req_header("content-type", "text/plain")
      |> Router.call(@options)

    assert unsupported.status == 415

    not_found = conn(:get, "/elsewhere") |> Router.call(@options)
    assert not_found.status == 404
  end

  test "a platform read runs its provider call outside the memory transaction" do
    # Enrichment opens a transaction with a five-second statement timeout. A
    # provider read that drifted inside it would hold a database connection for
    # a whole Slack round trip, so every other search waits on the network. The
    # order is structural today and nothing failed if a refactor moved it.
    claim =
      claim!("provider-transaction", %{
        destination: %{
          conversation_ref: "slack:TROUTER:CROUTER",
          thread_ref: "1789058307.523479",
          transport: "slack"
        }
      })

    assert KnowledgeSnapshot.expose(claim, []) == :ok
    test_pid = self()

    reader = %{
      "description" => "Search retained Slack conversation.",
      "inputSchema" => %{
        "additionalProperties" => false,
        "properties" => %{"query" => %{"type" => "string"}},
        "required" => ["query"],
        "type" => "object"
      },
      "name" => "search_slack"
    }

    options =
      Router.init(
        binding: %{
          episode: claim.episode,
          session: claim.session,
          state_token: Records.token(claim.turn),
          turn: claim.turn
        },
        cursor_secret: Ryker.Secret.new("host-owned-source-cursor-secret"),
        additional_tools: [reader],
        additional_call: fn "search_slack", _arguments, _binding ->
          send(test_pid, {:provider_transaction, Repo.in_transaction?()})
          {:ok, %{"complete" => true, "results" => %{"messages" => []}}}
        end
      )

    response =
      rpc(
        "tools/call",
        %{"arguments" => %{"query" => "readiness"}, "name" => "search_slack"},
        options
      )

    assert response.status == 200
    assert_received {:provider_transaction, false}

    assert get_in(Jason.decode!(response.resp_body), ["result", "structuredContent", "results"]) ==
             %{"messages" => []}
  end

  defp socket_call(socket, body) do
    head =
      "POST /mcp HTTP/1.1\r\nhost: localhost\r\n" <>
        "content-type: application/json\r\ncontent-length: #{byte_size(body)}\r\n\r\n"

    # A client writes a large body after its headers, so the server has read
    # only the headers when the router starts reading the call.
    :ok = :gen_tcp.send(socket, head)
    # credo:disable-for-next-line Ryker.Checks.TestNoProcessSleep
    Process.sleep(50)
    :ok = :gen_tcp.send(socket, body)
    socket_response(socket, "")
  end

  defp socket_response(socket, received) do
    with [head, body] <- :binary.split(received, "\r\n\r\n"),
         [_line, length] <- Regex.run(~r/\r\ncontent-length: (\d+)/i, head),
         true <- byte_size(body) >= String.to_integer(length) do
      {:ok, received}
    else
      _incomplete ->
        case :gen_tcp.recv(socket, 0, 5_000) do
          {:ok, data} -> socket_response(socket, received <> data)
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp rpc(method, params, options \\ @options) do
    conn(:post, "/mcp", Jason.encode!(request(method, params)))
    |> put_req_header("content-type", "application/json")
    |> Router.call(options)
  end

  defp request(method, params) do
    %{"id" => 1, "jsonrpc" => "2.0", "method" => method, "params" => params}
  end

  defp time_proposal(trigger) do
    %{
      "action" => "create",
      "patch" => %{},
      "prompt" => "Post a one-line status of open incidents here.",
      "repository" => nil,
      "title" => "Weekday open incident status",
      "trigger" => trigger
    }
  end

  defp bound_options(claim) do
    Router.init(
      cursor_secret: Ryker.Secret.new("trusted-state-tools-token"),
      binding: %{
        episode: claim.episode,
        session: claim.session,
        state_token: Records.token(claim.turn),
        turn: claim.turn
      }
    )
  end

  defp claim!(suffix, overrides \\ %{}, repository_ref \\ "ryker") do
    command =
      EpisodeFixtures.admit_input(
        Map.merge(
          %{
            episode_id: Ecto.UUID.generate(),
            episode_key: "state-tools:#{suffix}",
            native_input_id: "source:#{suffix}",
            payload: %{"text" => "Please help."},
            turn_ref: "turn:#{suffix}"
          },
          overrides
        )
      )

    assert {:ok, transition} = Episodes.apply(command)

    assert {:ok, _session} =
             WorkSessions.pin_episode(transition.episode.id, "test-policy", @policy_digest,
               repository_ref: repository_ref,
               environment_ref: "ryker"
             )

    Episode
    |> Repo.get!(transition.episode.id)
    |> Ecto.Changeset.change(updated_at: ~U[2000-01-01 00:00:00.000000Z])
    |> Repo.update!()

    assert {:ok, claim} = Custody.claim_next("worker:#{suffix}", 60)
    assert claim.episode.id == transition.episode.id
    claim
  end

  defp joined_channel!(workspace_ref, channel_ref, private, external_shared \\ false) do
    Repo.insert!(%ChannelMembership{
      channel_ref: channel_ref,
      external_shared: external_shared,
      generation: 1,
      id: Ecto.UUID.generate(),
      joined_at: DateTime.utc_now(),
      private: private,
      status: :joined,
      workspace_ref: workspace_ref
    })
  end

  defp configure_emisar! do
    {:ok, snapshot} = Settings.initialize("control-plane:local")

    {:ok, snapshot} =
      Settings.put_repository(
        %{ref: "ryker"},
        snapshot.installation.revision,
        "control-plane:local"
      )

    {:ok, snapshot} =
      Settings.put_emisar_connection(
        %{
          ref: "production",
          display_name: "Production approvals",
          rpc_url: "https://emisar.example/api/mcp/rpc",
          account_ref: "account-production",
          account_label: "Production",
          enabled_for_new_work: true,
          monitoring_enabled: true,
          verified_at: ~U[2026-09-19 12:00:00.000000Z]
        },
        snapshot.installation.revision,
        "control-plane:local"
      )

    {:ok, _snapshot} =
      Settings.put_environment(
        %{
          ref: "ryker",
          display_name: "Ryker",
          repositories: ["ryker"],
          emisar_connection_ref: "production"
        },
        snapshot.installation.revision,
        "control-plane:local"
      )
  end

  defp schema_property?(schema, name) when is_map(schema) do
    properties = Map.get(schema, "properties", %{})

    Map.has_key?(properties, name) or
      Enum.any?(Map.values(properties), &schema_property?(&1, name)) or
      Enum.any?(~w(oneOf anyOf allOf), fn composition ->
        schema |> Map.get(composition, []) |> schema_property?(name)
      end) or
      schema_property?(schema["items"], name)
  end

  defp schema_property?(schemas, name) when is_list(schemas),
    do: Enum.any?(schemas, &schema_property?(&1, name))

  defp schema_property?(_schema, _name), do: false
end
