defmodule Ryker.StateTools.EmisarToolsTest do
  # Emisar is `Ryker.TestSupport.EmisarMCP` here (config/test.exs): it answers
  # as emisar.dev did on 2026-09-27 and tells this process what it was sent.
  use Ryker.DataCase, async: false
  import Plug.Conn
  import Plug.Test
  alias Ryker.{Credentials, Episodes, Repo, Settings}
  alias Ryker.Emisar.Approval
  alias Ryker.Episodes.Episode
  alias Ryker.Fixtures.Episodes, as: EpisodeFixtures
  alias Ryker.Fixtures.WorkSessions
  alias Ryker.Inspectors
  alias Ryker.Records
  alias Ryker.Records.Record
  alias Ryker.StateTools.Router
  alias Ryker.Work.Custody

  @actor "control-plane:local"
  @cursor_secret "host-owned-memory-cursor-secret"
  @policy_digest String.duplicate("a", 64)
  @tools_list "testdata/emisar/tools_list.json" |> File.read!() |> Jason.decode!()
  @emisar_names Enum.map(@tools_list["tools"], & &1["name"])

  # 2026-09-27: asked by voice whether it saw any tools in Emisar, Ryker said
  # that during work only the approval receipt was exposed: runner listing,
  # pack listing and action execution were not available. Its briefing said
  # the environment had Emisar, and no Work session there had ever been given
  # one Emisar tool. They were expected from an MCP server on the worker, which
  # the bundled worker never had.
  test "a session in an environment with Emisar lists Emisar's tools, and a call reaches Emisar with that environment's key" do
    key = connect!("https://emisar.dev/api/mcp/rpc")
    options = bound_options(claim!("listed", "ops"))

    {tools, listing} = Ryker.QueryWork.statements(fn -> list(options) end)
    names = Enum.map(tools, & &1["name"])

    # Exactly Emisar's own descriptors, under Emisar's names, after Ryker's own.
    assert Enum.filter(tools, &(&1["name"] in @emisar_names)) == @tools_list["tools"]
    assert Enum.take(names, -length(@emisar_names)) == @emisar_names
    assert "record_emisar_approval" in names
    refute "validate_final" in names

    arguments = %{"limit" => 2, "query" => "disk usage"}

    {answer, calling} =
      Ryker.QueryWork.statements(fn -> call(options, "find_actions", arguments) end)

    # Checking name collisions twice read every active message twice on each request.
    for reads <- [listing, calling],
        do: assert(Ryker.QueryWork.count(reads, "episode_kernel_events") <= 1)

    # Emisar's answer, unchanged.
    assert answer["isError"] == false
    assert answer["structuredContent"] == find_actions()
    assert answer["content"] == [%{"text" => Jason.encode!(find_actions()), "type" => "text"}]

    assert_received {:emisar_mcp,
                     %{
                       body: %{
                         "method" => "tools/call",
                         "params" => %{"arguments" => ^arguments, "name" => "find_actions"}
                       },
                       token: ^key
                     }}
  end

  # 13 reviews asked for action definitions 168 times with 35 distinct
  # argument sets. The runner list can change even while the pack stays put.
  test "related reviews get the exact inspection with fresh runners and their own receipt" do
    connect!("https://inspection.example/api/mcp/rpc")
    prior = bound_options(claim!("first", "ops"))
    current = bound_options(claim!("related", "ops"))
    {search, args, result} = inspection()
    send(self(), {:inspection, "get_action", result})
    assert call(prior, "get_action", args)["structuredContent"] == result

    fresh = %{result | "compatible_runners" => []}
    send(self(), {:inspection, "find_actions", search})
    send(self(), {:inspection, "get_action", fresh})
    answer = call(current, "find_actions", %{"query" => "metric descriptors"})
    assert answer["structuredContent"] == search
    assert [_, %{"text" => attachment}] = answer["content"]
    assert Jason.decode!(attachment) == %{"inspected_action" => fresh}
    calls = Ryker.StateTools.CallLog.list_for_episode(current.binding.episode.id)

    assert Enum.any?(
             calls,
             &(&1.tool == "get_action" and &1.arguments == args and &1.status == "completed")
           )

    assert length(calls) == 2
  end

  test "another key or another immutable pack cannot inherit an inspection" do
    connect!("https://inspection.example/api/mcp/rpc")
    options = bound_options(claim!("other", "ops"))
    {search, args, result} = inspection()
    send(self(), {:inspection, "get_action", result})
    assert call(options, "get_action", args)["structuredContent"] == result
    changed = String.replace(args["pack_ref"], "sha256:a", "sha256:b")

    other =
      search
      |> Map.update!("candidates", fn [candidate] ->
        [
          candidate
          |> Map.put("pack_ref", changed)
          |> put_in(["next", "arguments", "pack_ref"], changed)
        ]
      end)

    send(self(), {:inspection, "find_actions", other})

    assert %{"structuredContent" => ^other, "content" => [%{"text" => _}]} =
             call(options, "find_actions", %{"query" => "metric descriptors"})

    assert {:ok, _} = Credentials.put(:emisar, "production", Ecto.UUID.generate(), @actor)
    send(self(), {:inspection, "find_actions", search})

    assert %{"structuredContent" => ^search, "content" => [%{"text" => _}]} =
             call(options, "find_actions", %{"query" => "metric descriptors"})
  end

  test "a refused inspection cannot return another review's previously visible runners" do
    connect!("https://inspection.example/api/mcp/rpc")
    options = bound_options(claim!("denied", "ops"))
    {search, args, result} = inspection()
    send(self(), {:inspection, "get_action", result})
    assert call(options, "get_action", args)["structuredContent"] == result
    send(self(), {:inspection, "find_actions", search})

    send(
      self(),
      {:inspection, "get_action", %{"ok" => false, "error" => %{"code" => "not_allowed"}}}
    )

    answer = call(options, "find_actions", %{"query" => "metric descriptors"})
    refute Jason.encode!(answer) =~ "compatible_runners"
    calls = Ryker.StateTools.CallLog.list_for_episode(options.binding.episode.id)
    assert Enum.any?(calls, &(&1.tool == "get_action" and &1.status == "failed"))
    assert [_, %{"text" => refusal}] = answer["content"]

    assert %{"inspected_action" => %{"ok" => false, "error" => %{"code" => "not_allowed"}}} =
             Jason.decode!(refusal)

    # No further automatic retry until a successful explicit inspection.
    send(self(), {:inspection, "find_actions", search})

    assert %{"structuredContent" => ^search, "content" => [%{"text" => _}]} =
             call(options, "find_actions", %{"query" => "metric descriptors"})
  end

  test "direct refusal stops follow-up inspections and a shadow turn cannot request one" do
    connect!("https://inspection.example/api/mcp/rpc")
    live = bound_options(claim!("live", "ops"))
    shadow = bound_options(claim!("evaluation", "ops", execution_mode: :shadow))
    {search, args, result} = inspection()

    send(self(), {:inspection, "get_action", result})
    assert call(live, "get_action", args)["structuredContent"] == result
    send(self(), {:inspection, "find_actions", search})

    assert %{"structuredContent" => ^search, "content" => [%{"text" => _}]} =
             call(shadow, "find_actions", %{"query" => "metric descriptors"})

    send(
      self(),
      {:inspection, "get_action", %{"ok" => false, "error" => %{"code" => "not_allowed"}}}
    )

    assert call(live, "get_action", args)["isError"]
    send(self(), {:inspection, "find_actions", search})

    assert %{"structuredContent" => ^search, "content" => [%{"text" => _}]} =
             call(live, "find_actions", %{"query" => "metric descriptors"})

    calls = Ryker.StateTools.CallLog.list_for_episode(live.binding.episode.id)
    assert Enum.count(calls, &(&1.tool == "get_action")) == 2
  end

  defp inspection do
    %{"candidate" => candidate, "inspection" => result} =
      File.read!("testdata/emisar/action_inspection.json") |> Jason.decode!()

    search = %{find_actions() | "candidates" => [candidate], "next" => nil}
    {search, candidate["next"]["arguments"], result}
  end

  # An evaluation run only observes. It was offered the approval receipt it
  # could never record (2026-10-04 review).
  test "an evaluation run in an environment with Emisar is not offered the approval receipt" do
    connect!("https://emisar.dev/api/mcp/rpc")
    options = bound_options(claim!("shadow", "ops", execution_mode: :shadow))

    names = options |> list() |> Enum.map(& &1["name"])
    refute "record_emisar_approval" in names
  end

  test "a session in an environment without Emisar lists no Emisar tool and cannot call one" do
    connect!("https://emisar.dev/api/mcp/rpc")
    options = bound_options(claim!("plain", "plain"))

    names = options |> list() |> Enum.map(& &1["name"])
    assert Enum.filter(names, &(&1 in @emisar_names)) == []
    refute "record_emisar_approval" in names

    assert %{"isError" => true, "structuredContent" => %{"error" => "unknown_tool"}} =
             call(options, "find_actions", %{"query" => "disk"})

    refute_received {:emisar_mcp, _request}
  end

  test "a refused key or an unreachable Emisar lists none of its tools and is a plain tool error" do
    connect!("https://emisar.dev/api/mcp/rpc", "refused-")
    refused = bound_options(claim!("refused", "ops"))

    assert Enum.filter(list(refused), &(&1["name"] in @emisar_names)) == []

    assert %{
             "isError" => true,
             "structuredContent" => %{"error" => "emisar_key_refused: " <> why}
           } =
             call(refused, "find_actions", %{"query" => "disk"})

    assert why =~ "Nothing ran"

    connect!("https://unreachable.example/api/mcp/rpc")
    unreachable = bound_options(claim!("unreachable", "ops"))

    assert Enum.filter(list(unreachable), &(&1["name"] in @emisar_names)) == []

    assert %{"isError" => true, "structuredContent" => %{"error" => "emisar_unavailable: " <> _}} =
             call(unreachable, "run_action", run_arguments())
  end

  # Emisar: "If transport fails after a mutation may have reached Emisar,
  # recover through its operation ID; never repeat the mutation merely because
  # the response was lost."
  test "a mutation whose answer is lost says which operation to recover, and is not sent again" do
    connect!("https://silent.example/api/mcp/rpc")
    options = bound_options(claim!("silent", "ops"))

    assert %{"isError" => true, "structuredContent" => %{"error" => lost}} =
             call(options, "run_action", run_arguments())

    assert %{
             "code" => "emisar_no_answer",
             "message" => message,
             "next" => %{
               "arguments" => %{"operation_id" => operation_id},
               "tool" => "get_operation"
             },
             "operation_id" => operation_id
           } = lost

    assert message =~ "Do not repeat"
    assert_received {:emisar_mcp, %{body: %{"method" => "tools/call"}, headers: headers}}
    assert {"emisar-operation-id", operation_id} in headers
    refute_received {:emisar_mcp, %{body: %{"method" => "tools/call"}}}
  end

  test "a live verifier keeps Emisar policy and operation tracking but cannot register an approval" do
    connect!("https://silent.example/api/mcp/rpc")
    claim = claim!("verifier", "ops")
    pin = %{"kind" => "deployment", "opening" => claim.turn.turn_ref}
    claim = put_in(claim.session.verification, pin)
    options = bound_options(claim)
    names = options |> list() |> Enum.map(& &1["name"])
    refute "record_emisar_approval" in names
    assert Enum.filter(names, &(&1 in @emisar_names)) == @emisar_names

    assert %{"isError" => true, "structuredContent" => %{"error" => "unknown_tool"}} =
             call(options, "record_emisar_approval", %{})

    assert %{
             "structuredContent" => %{
               "error" => %{"code" => "emisar_no_answer", "operation_id" => operation}
             }
           } =
             call(options, "run_action", run_arguments())

    assert_received {:emisar_mcp, %{body: %{"method" => "tools/call"}, headers: headers}}
    assert {"emisar-operation-id", operation} in headers

    recheck = bound_options(put_in(claim.turn.turn_ref, "turn:recheck:verify"))
    refute Enum.any?(list(recheck), &(&1["name"] == "run_action"))

    assert %{"isError" => true, "structuredContent" => %{"error" => "unknown_tool"}} =
             call(recheck, "run_action", run_arguments())

    refute_received {:emisar_mcp, %{body: %{"method" => "tools/call"}}}
  end

  test "an observe-only session sees only Emisar's read-only tools" do
    connect!("https://emisar.dev/api/mcp/rpc")
    options = bound_options(claim!("shadow", "ops", execution_mode: :shadow))

    names = options |> list() |> Enum.map(& &1["name"])
    assert Enum.filter(names, &(&1 in @emisar_names)) == ~w(find_actions get_action wait_for_run)

    assert %{"isError" => true, "structuredContent" => %{"error" => "unknown_tool"}} =
             call(options, "run_action", run_arguments())

    refute_received {:emisar_mcp, %{body: %{"method" => "tools/call"}}}
  end

  test "a completed inline dispatch corroborates only that turn's measured output" do
    connect!("https://inline.example/api/mcp/rpc")
    claim = claim!("inline", "ops")
    assert {:ok, submission} = Inspectors.submission(claim)
    claim = put_in(claim.turn.submission, submission)
    assert Ryker.Knowledge.KnowledgeSnapshot.expose_submission(claim) == :ok
    options = bound_options(claim)
    args = run_arguments()
    [runner] = args["runner_refs"]
    run_id = Ecto.UUID.generate()
    source = "https://inline.example/app/example/runs/#{run_id}"
    measured = "Disk on /srv reached 100% capacity."
    echo = args["reason"]

    run = %{
      "run_id" => run_id,
      "run_url" => source,
      "action_id" => args["action_id"],
      "pack_ref" => args["pack_ref"],
      "runner_ref" => runner,
      "status" => "success",
      "stdout" => measured <> "\n" <> echo,
      "truncated_stdout" => false
    }

    response = fn operation, entry ->
      %{
        "ok" => true,
        "operation_id" => operation,
        "action_id" => args["action_id"],
        "pack_ref" => args["pack_ref"],
        "runs" => [Map.put_new(entry, "operation_id", operation)]
      }
    end

    invalid_runs = [
      %{"operation_id" => "wrong-operation"},
      %{"action_id" => "different.action"},
      %{"runner_ref" => "different-runner"},
      %{"pack_ref" => "different-pack"},
      %{"run_url" => "https://wrong.example/app/example/runs/#{run_id}"},
      %{"status" => "pending_approval"},
      %{"approval" => %{"request_id" => "pending"}},
      %{"next" => %{"tool" => "wait_for_run"}},
      %{"output_complete" => false},
      %{"review" => %{"status" => "pending"}},
      %{"emitted_stdout_bytes" => byte_size(run["stdout"]) + 100},
      %{"local_audit_failed" => true},
      %{"truncated_stdout" => true},
      %{"truncated_stderr" => true}
    ]

    for change <- invalid_runs do
      send(self(), {:inline_observation, &response.(&1, Map.merge(run, change))})
      assert call(options, "run_action", args)["isError"] == false
    end

    send(self(), {:inline_observation, fn _sent -> response.("wrong-outer-operation", run) end})
    assert call(options, "run_action", args)["isError"] == false

    observed = fn turn, src, excerpt ->
      Ryker.StateTools.DiagnosticSources.observed?(turn, %{
        "source_id" => src,
        "source_excerpt" => excerpt
      })
    end

    # An ordinary tool can echo a byte-for-byte copy of the native payload.
    echoed = %{"isError" => false, "structuredContent" => response.("untrusted", run)}
    Ryker.StateTools.CallLog.record(claim, "run_action", args, {:ok, echoed}, Repo.now!())
    refute observed.(claim.turn.id, source, measured)

    send(self(), {:inline_observation, &response.(&1, run)})
    reply = call(options, "run_action", args)
    assert get_in(reply, ["structuredContent", "runs", Access.at(0), "stdout"]) == run["stdout"]
    assert observed.(claim.turn.id, source, measured)
    assert observed.(claim.turn.id, run_id, measured)
    refute observed.(claim.turn.id, run_id, echo)
    refute observed.(Ecto.UUID.generate(), run_id, measured)
    refute observed.(claim.turn.id, run_id, "The remediation succeeded.")
    [latest | _] = Ryker.StateTools.CallLog.list_for_episode(claim.episode.id) |> Enum.reverse()
    assert latest.emisar_run == nil
    refute Jason.encode!(latest.diagnostic_sources) =~ measured

    citation = %{
      "subject" => "Disk usage",
      "source_ref" => source,
      "source_excerpt" => measured,
      "observation" => measured,
      "relation" => "supports",
      "supersedes" => []
    }

    assert %{"isError" => false, "structuredContent" => %{"record_ref" => evidence}} =
             call(options, "cite_source", citation)

    cause = "The service failed to write because its disk was full."

    finding = %{
      "status" => "explained",
      "what" => cause,
      "reason" => nil,
      "scope" => nil,
      "cause_evidence" => [evidence]
    }

    assert %{"isError" => false, "structuredContent" => %{"record_ref" => ref}} =
             call(options, "record_finding", finding)

    document = %{
      "message" => cause,
      "outcome" => %{"state" => "complete", "record_refs" => [ref]}
    }

    accepted = Ryker.Fixtures.Corrections.accept!(claim, document)
    Ryker.Fixtures.Corrections.deliver!(claim, accepted)
    stored = Repo.get_by!(Ryker.Memories.CaseRecord, episode_id: claim.episode.id)
    assert stored.current and stored.cause == cause

    assert {:ok, _} =
             Episodes.apply(
               EpisodeFixtures.admit_input(%{
                 destination: %{
                   transport: claim.episode.destination_transport,
                   conversation_ref: claim.episode.destination_conversation_ref,
                   thread_ref: claim.episode.destination_thread_ref
                 },
                 episode_id: claim.episode.id,
                 episode_key: claim.episode.key,
                 native_input_id: "source:disk-correction",
                 payload: %{"text" => "The disk belonged to a different worker."},
                 turn_ref: "turn:disk-correction"
               })
             )

    assert {:ok, correction} = Custody.claim_next("worker:disk-correction", 60)

    corrected = %{
      citation
      | "supersedes" => [evidence],
        "observation" => "The measurement came from the other worker."
    }

    assert %{"isError" => false} = call(bound_options(correction), "cite_source", corrected)

    refute Repo.exists?(
             Record.Query.supported_explanations(claim.episode.id)
             |> Record.Query.by_id(Repo.get_by!(Record, ref: ref).id)
           )

    refute Repo.get!(Ryker.Memories.CaseRecord, stored.id).current
  end

  # Emisar holds a governed action for review and says so in its answer. The
  # receipt the model registers must be the one Emisar returned, field for
  # field, or Ryker has nothing it can watch and the work never resumes.
  test "a pending-approval result flows to record_emisar_approval, and Ryker watches that run" do
    connect!("https://emisar.dev/api/mcp/rpc")
    claim = claim!("approval", "ops")
    options = bound_options(claim)

    answer = call(options, "run_action", run_arguments())
    # Failed twice under the full suite's load on 2026-09-30 and never alone;
    # the answer says why the next time.
    assert answer["isError"] == false, "run_action answered #{inspect(answer)}"
    assert %{"runs" => [%{"status" => "pending_approval"} = run]} = answer["structuredContent"]

    receipt =
      run
      |> Map.take(~w(action_id operation_id pack_ref run_id runner_ref status))
      |> Map.merge(%{
        "approval_url" => run["approval"]["url"],
        "expires_at" => run["approval"]["expires_at"],
        "request_id" => run["approval"]["request_id"]
      })

    assert %{"isError" => false, "structuredContent" => %{"record_ref" => record_ref}} =
             call(options, "record_emisar_approval", receipt)

    assert %Record{kind: "emisar_approval", status: :open} =
             Repo.get_by!(Record, ref: record_ref)

    assert %Approval{status: :monitoring} =
             approval = Inspectors.emisar_approval("production", run["approval"]["request_id"])

    assert {approval.run_id, approval.operation_id, approval.runner_ref} ==
             {run["run_id"], run["operation_id"], run["runner_ref"]}
  end

  test "the key never appears in anything sent to the model" do
    key = connect!("https://emisar.dev/api/mcp/rpc")
    claim = claim!("secret", "ops")
    options = bound_options(claim)

    initialize = rpc("initialize", %{"protocolVersion" => "2025-11-25"}, options).resp_body
    listed = rpc("tools/list", %{}, options).resp_body

    called =
      for {name, arguments} <- [
            {"find_actions", %{"query" => "disk usage"}},
            {"run_action", run_arguments()},
            {"wait_for_run", %{"run_id" => "019f61cf-59b4-71d9-a78c-4ece74d1e164"}}
          ],
          do: rpc("tools/call", %{"arguments" => arguments, "name" => name}, options).resp_body

    assert {:ok, submission} = Inspectors.submission(claim)

    for sent <- [initialize, listed, Jason.encode!(submission) | called],
        do: refute(sent =~ key)

    # The key did go to Emisar, once for each request.
    assert_received {:emisar_mcp, %{token: ^key}}

    # A key Emisar refuses is no more visible than one it accepts.
    refused = connect!("https://emisar.dev/api/mcp/rpc", "refused-")
    refused_options = bound_options(claim!("refused-secret", "ops"))

    for sent <- [
          rpc("tools/list", %{}, refused_options).resp_body,
          rpc(
            "tools/call",
            %{"arguments" => %{"query" => "disk"}, "name" => "find_actions"},
            refused_options
          ).resp_body
        ],
        do: refute(sent =~ refused)
  end

  defp list(options) do
    assert %{"result" => %{"tools" => tools}} =
             rpc("tools/list", %{}, options).resp_body |> Jason.decode!()

    tools
  end

  defp call(options, name, arguments) do
    response = rpc("tools/call", %{"arguments" => arguments, "name" => name}, options)
    assert response.status == 200
    assert %{"result" => result} = Jason.decode!(response.resp_body)
    result
  end

  defp rpc(method, params, options) do
    conn(
      :post,
      "/mcp",
      Jason.encode!(%{"id" => 1, "jsonrpc" => "2.0", "method" => method, "params" => params})
    )
    |> put_req_header("content-type", "application/json")
    |> Router.call(options)
  end

  defp find_actions, do: "testdata/emisar/find_actions.json" |> File.read!() |> Jason.decode!()

  defp run_arguments do
    %{
      "action_id" => "linux.disk_usage",
      "args" => %{"paths" => ["/srv"]},
      "pack_ref" =>
        "linux-core@0.5.0/sha256:f4f5f29abc2aa8ccef433224da60d01159ba1434d6749172ef3795583d794bcf",
      "reason" => "Check whether /srv filled before the reload storm.",
      "runner_refs" => ["nomad-hst01~f5e3a96782c44bd31186fcaa14ba6efb"]
    }
  end

  # The "ops" environment has Emisar at `rpc_url`; the "plain" one has none.
  # Each call stores a key of its own, because the catalog cache outlives the
  # test's sandbox.
  defp connect!(rpc_url, prefix \\ "emk-") do
    key = prefix <> Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)
    {:ok, snapshot} = Settings.initialize(@actor)

    {:ok, snapshot} =
      Settings.put_emisar_connection(
        %{
          ref: "production",
          display_name: "Production",
          rpc_url: rpc_url,
          account_ref: "key-production",
          account_label: URI.parse(rpc_url).host,
          enabled_for_new_work: true,
          monitoring_enabled: true,
          verified_at: ~U[2026-09-27 12:00:00.000000Z]
        },
        snapshot.installation.revision,
        @actor
      )

    {:ok, snapshot} =
      Settings.put_environment(
        %{ref: "ops", display_name: "Ops", emisar_connection_ref: "production"},
        snapshot.installation.revision,
        @actor
      )

    {:ok, _snapshot} =
      Settings.put_environment(
        %{ref: "plain", display_name: "Plain"},
        snapshot.installation.revision,
        @actor
      )

    {:ok, _metadata} = Credentials.put(:emisar, "production", key, @actor)
    key
  end

  defp claim!(suffix, environment_ref, overrides \\ []) do
    id = Ecto.UUID.generate()

    command =
      EpisodeFixtures.admit_input(
        Map.merge(
          %{
            episode_id: id,
            episode_key: "emisar-tools:#{suffix}:#{id}",
            native_input_id: "source:#{suffix}:#{id}",
            payload: %{"text" => "Is /srv filling up on nomad-hst01?"},
            turn_ref: "turn:#{suffix}:#{id}"
          },
          Map.new(overrides)
        )
      )

    assert {:ok, transition} = Episodes.apply(command)

    assert {:ok, _session} =
             WorkSessions.pin_episode(id, "work-read-only", @policy_digest,
               environment_ref: environment_ref
             )

    Episode
    |> Repo.get!(transition.episode.id)
    |> Ecto.Changeset.change(updated_at: ~U[2000-01-01 00:00:00.000000Z])
    |> Repo.update!()

    assert {:ok, claim} = Custody.claim_next("worker:#{suffix}:#{id}", 60, :work)
    assert claim.episode.id == id
    claim
  end

  defp bound_options(claim) do
    Router.init(
      cursor_secret: Ryker.Secret.new(@cursor_secret),
      binding: %{
        episode: claim.episode,
        session: claim.session,
        state_token: Records.token(claim.turn),
        turn: claim.turn
      }
    )
  end
end
