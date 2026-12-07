defmodule Ryker.Evals.RuntimeTest do
  # An evaluation runs beside a production installation on the same host. The
  # whole point of this module is that it builds its world from the evaluation
  # environment and shipped defaults alone, so a run can never pick up the
  # installation's repositories, destinations or reviewed grants.
  use Ryker.DataCase, async: false
  alias Ryker.CoopFleet.Router, as: FleetRouter
  alias Ryker.CoopFleet.Server, as: FleetServer
  alias Ryker.Defaults
  alias Ryker.Evals.{Runtime, WorldCase, WorldCassette, WorldTools}
  alias Ryker.Fixtures.{Knowledge, Learning, WorkSessions}
  alias Ryker.Work.{Custody, StateBinding}

  @certificates Path.join(System.tmp_dir!(), "ryker-eval-runtime-certificates")
  @files %{
    "RYKER_WORKER_CA_FILE" => "ca.pem",
    "RYKER_WORKER_CA_KEY_FILE" => "ca-key.pem",
    "RYKER_WORKER_CERT_FILE" => "cert.pem",
    "RYKER_WORKER_KEY_FILE" => "key.pem"
  }

  setup do
    File.mkdir_p!(@certificates)
    Enum.each(@files, fn {_name, file} -> File.write!(Path.join(@certificates, file), "x") end)
    on_exit(fn -> File.rm_rf!(@certificates) end)

    Enum.each(environment(), fn {name, value} -> put_variable(name, value) end)
    :ok
  end

  test "an evaluation world is built from the evaluation environment alone" do
    assert {:ok, world} = Runtime.world()

    assert world.state_tools_endpoint == "https://eval-worker.example/v1/state-tools/mcp"
    assert Ryker.Secret.reveal(world.state_tools_secret) == "eval-state-tools-token-long-enough"
    assert world.state_tools.token_secret == world.state_tools_secret
    refute Map.has_key?(world.state_tools, :port)
    assert byte_size(Ryker.Secret.reveal(world.gateway.checkpoint_key)) == 32
    assert world.gateway.public_url == "https://eval-worker.example"

    # The capability set is the shipped one the recorded catalogs were generated
    # against, never a list an installation happens to be running with.
    assert world.state_tools.capabilities == [:event_waits, :publication, :schedules]
    refute :emisar_approvals in world.state_tools.capabilities

    # Nothing an operator saved can reach the world, because the world carries
    # no place to put it: no repositories, destinations, policies or workspace.
    assert Enum.sort(Map.keys(world)) ==
             [:gateway, :state_tools, :state_tools_endpoint, :state_tools_secret]

    refute Map.has_key?(world.gateway, :work_profile)
    refute Map.has_key?(world.state_tools, :answer_authorizer)
    refute Map.has_key?(world.state_tools, :additional_tools)

    # An evaluation checkpoint is never scanned against deployment secrets,
    # because an isolated world holds none of them.
    refute Map.has_key?(world.gateway, :checkpoint_secrets)
  end

  # 2026-10-04 review: the world read the whole installation bootstrap, so an eval needed
  # DATABASE_URL, RYKER_CREDENTIAL_KEY and a console listener it never used, none of which
  # docs/testing.md listed. It reads the worker gateway, the state tools' secret, the
  # checkpoint key and the state directory, and nothing else.
  test "an evaluation world needs only the settings it uses" do
    for unused <- ~w(DATABASE_URL RYKER_CREDENTIAL_KEY RYKER_CONTROL_BIND RYKER_CONTAINER),
        do: put_variable(unused, nil)

    assert {:ok, world} = Runtime.world()
    assert world.gateway.public_url == "https://eval-worker.example"
  end

  # No eval had run since the v2 worker protocol, which gave the gateway a body
  # store for transferred request and response bodies; the eval world never got
  # one, and every observation of the first run (2026-09-29) stopped with "Coop
  # worker gateway configuration is incomplete" before a model was called.
  test "the evaluation gateway is one the worker gateway accepts" do
    state = Path.join(System.tmp_dir!(), "ryker-eval-runtime-state")
    put_variable("RYKER_STATE_DIR", state)
    assert {:ok, world} = Runtime.world()

    options =
      FleetServer.options!(Map.put(world.gateway, :state_tools, world.state_tools))

    assert String.starts_with?(options.body_root, state)
  end

  test "a leased world turn can search only its own saved memory over the evaluation gateway" do
    assert {:ok, world} = Runtime.world()
    assert {:ok, scenario} = WorldCase.fetch("missing-project-review-asks-for-context")
    cassette = start_supervised!({WorldCassette, scenario})
    assert {:ok, prepared} = WorldTools.prepare(world.state_tools, scenario, cassette)
    options = FleetServer.options!(Map.put(world.gateway, :state_tools, prepared.state_tools))

    listener =
      start_supervised!(
        {Bandit,
         plug: {FleetRouter, [state_tools: options.state_tools]},
         ip: :loopback,
         port: 0,
         startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(listener)

    [entry | _] = Learning.inputs!()

    {:ok, session} =
      WorkSessions.pin_episode(entry.episode_id, "world-review", String.duplicate("a", 64),
        repository_ref: entry.repository_ref
      )

    {:ok, claim} = Custody.claim_next("world-memory-test", 300)
    assert claim.session.id == session.id

    {:ok, binding} =
      StateBinding.derive(
        session,
        claim.turn,
        StateBinding.local_scope(session),
        world.state_tools_endpoint,
        world.state_tools_secret
      )

    {:ok, _turn} =
      Custody.bind_state_tools(
        claim.episode.id,
        claim.turn.turn_ref,
        claim.lease_ref,
        binding.endpoint,
        binding.token_sha256
      )

    assert %{"isError" => false, "structuredContent" => %{"memories" => []}} =
             search(port, binding.token)

    topic = "world-lookup-probe"
    foreign = %{claim.episode | destination_conversation_ref: "slack:TOTHER:COTHER"}
    foreign_topic = topic <> "-foreign"
    assert {_, %{"topic_key" => ^foreign_topic}} = Knowledge.learn!(foreign, nil, foreign_topic)

    assert {_, %{"topic_key" => ^topic}} =
             Knowledge.learn!(claim.episode, session.repository_ref, topic)

    assert %{"isError" => false, "structuredContent" => %{"memories" => [found]}} =
             search(port, binding.token)

    assert found["topic_key"] == topic

    assert %{"isError" => true, "structuredContent" => %{"error" => "invalid_memory_cursor"}} =
             search(port, binding.token, "invalid-cursor")
  end

  defp search(port, token, cursor \\ nil) do
    arguments = %{
      "query" => "world-lookup-probe",
      "scope" => "workspace",
      "kinds" => ["continuity"],
      "limit" => 10,
      "cursor" => cursor,
      "after" => nil,
      "before" => nil,
      "time_basis" => "changed"
    }

    body =
      Jason.encode!(%{
        jsonrpc: "2.0",
        id: 1,
        method: "tools/call",
        params: %{name: "search_memory", arguments: arguments}
      })

    url = ~c"http://127.0.0.1:#{port}/v1/state-tools/mcp"
    request = {url, [{~c"authorization", ~c"Bearer #{token}"}], ~c"application/json", body}

    assert {:ok, {{_, 200, _}, _headers, response}} =
             :httpc.request(:post, request, [timeout: 5000], body_format: :binary)

    Jason.decode!(response)["result"]
  end

  test "an evaluation without a worker gateway is named rather than half-started" do
    Enum.each(Map.keys(@files), &System.delete_env/1)
    System.delete_env("RYKER_WORKER_PUBLIC_URL")

    assert Runtime.world() == {:error, :model_world_gateway_not_configured}
  end

  test "an unusable evaluation environment is reported with the input that is wrong" do
    System.put_env("RYKER_CHECKPOINT_KEY", "not-base64-for-thirty-two-bytes")

    assert {:error, {:model_eval_environment_invalid, message}} = Runtime.world()
    assert message =~ "RYKER_CHECKPOINT_KEY"
    refute message =~ "not-base64-for-thirty-two-bytes"
  end

  test "an evaluation Coop client waits exactly as long as the shipped default" do
    assert Runtime.receive_timeout_ms() == Defaults.fetch!(:coop).receive_timeout_ms
  end

  defp environment do
    Map.merge(
      %{
        "DATABASE_URL" => "ecto://ryker:eval@127.0.0.1/ryker_eval_test",
        "RYKER_CHECKPOINT_KEY" => Base.encode64(:crypto.strong_rand_bytes(32)),
        "RYKER_CREDENTIAL_KEY" => Base.encode64(:crypto.strong_rand_bytes(32)),
        "RYKER_STATE_TOOLS_TOKEN" => "eval-state-tools-token-long-enough",
        "RYKER_WORKER_PUBLIC_URL" => "https://eval-worker.example"
      },
      Map.new(@files, fn {name, file} -> {name, Path.join(@certificates, file)} end)
    )
  end

  defp put_variable(name, value) do
    previous = System.get_env(name)
    if value, do: System.put_env(name, value), else: System.delete_env(name)
    on_exit(fn -> restore_variable(name, previous) end)
  end

  defp restore_variable(name, nil), do: System.delete_env(name)
  defp restore_variable(name, previous), do: System.put_env(name, previous)
end
