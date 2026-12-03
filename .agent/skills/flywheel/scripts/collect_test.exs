Code.require_file("collect.exs", __DIR__)
ExUnit.start()

defmodule Ryker.FlywheelEvidenceTest do
  use ExUnit.Case, async: true
  alias Ryker.FlywheelEvidence, as: Evidence
  alias Ryker.FlywheelEvidence.JSONBytes
  @window %{"from" => "2026-10-01T00:00:00Z", "until" => "2026-10-02T00:00:00Z", "cursor" => nil}

  test "existing evidence versions and byte limits survive the contributor runtime change" do
    # Measured with the previous collector. A changed digest would reread old evidence
    # and refuse a saved Prometheus page midway through a pass.
    data = %{
      "control" => "\u000e/é🐳\\u00AB\u007f",
      "float" => [1.0e-6, 0.0001, -0.0, 1.0e15, 1.0e16, -1.25e20, 1.0, 123.45]
    }

    assert JSONBytes.digest(data) ==
             "eb11e00fe5e2a045f5dbadc4ed4b27eb88fb3bc14d2ad54be9ac7bfe61775849"

    assert JSONBytes.size(data) == 136

    assert JSONBytes.text(%{"line" => 100, "sha256" => "f"}, :spaced) ==
             ~s({"line": 100, "sha256": "f"})
  end

  test "Sentry includes resolved issues and extracts only the next cursor" do
    fetch = fn _, "/api/0/organizations/example/issues/", params ->
      assert {"query", ""} in params
      assert {"project", 42} in params

      {[%{"id" => "issue", "status" => "resolved", "count" => "8"}],
       [{"link", ~s(<https://sentry.example/api?cursor=next>; rel="next"; results="true")}]}
    end

    page =
      Evidence.collect(
        %{"kind" => "sentry", "organization" => "example", "projects" => [42]},
        @window,
        fetch
      )

    assert page["next_cursor"] == "next"
    refute page["complete"]
    assert hd(page["records"])["data"]["status"] == "resolved"
  end

  test "metrics chunks cover the half-open UTC window and refuse partial results" do
    cfg = %{"kind" => "prometheus", "queries" => ["up"]}

    fetch = fn _, _, params ->
      assert {"end", "2026-10-01T05:59:59.999999Z"} in params
      {matrix([]), []}
    end

    page = Evidence.collect(cfg, @window, fetch)
    assert JSON.decode!(page["next_cursor"])["from"] == "2026-10-01T06:00:00Z"

    assert_raise RuntimeError, ~r/incomplete/, fn ->
      Evidence.collect(cfg, @window, fn _, _, _ ->
        {Map.put(matrix([]), "warnings", ["partial"]), []}
      end)
    end
  end

  test "metrics resume over reordered series but reject changed samples" do
    series = for i <- 0..100, do: %{"metric" => %{"id" => to_string(i)}, "values" => [[1, "1"]]}
    cfg = %{"kind" => "prometheus", "queries" => ["up"]}

    run = fn window, rows ->
      Evidence.collect(cfg, window, fn _, _, _ -> {matrix(rows), []} end)
    end

    first = run.(@window, series)
    next = Map.put(@window, "cursor", first["next_cursor"])
    second = run.(next, Enum.reverse(series))
    assert length(Enum.uniq_by(first["records"] ++ second["records"], & &1["ref"])) == 101

    assert_raise RuntimeError, ~r/changed/, fn ->
      run.(next, [Map.put(hd(series), "values", [[1, "2"]]) | tl(series)])
    end
  end

  @tag :tmp_dir
  test "a JSONL page resumes the same frozen snapshot and carries coverage gaps", %{tmp_dir: tmp} do
    path = Path.join(tmp, "original.jsonl")

    rows =
      for i <- 0..100,
          do: %{"ref" => to_string(i), "at" => "2026-10-01T12:30Z", "data" => %{"index" => i}}

    File.write!(
      path,
      [
        <<0xEF, 0xBB, 0xBF>>,
        Enum.map_join([%{hd(rows) | "at" => "20260930T120000Z"} | rows], "\n", &JSON.encode!/1)
      ]
    )

    cfg = %{
      "kind" => "jsonl",
      "path" => path,
      "coverage_description" => "All exported records",
      "available_from" => @window["from"]
    }

    first = Evidence.collect(cfg, @window)
    assert length(first["records"]) == 100
    assert hd(first["records"])["ref"] == "0"
    assert first["coverage"] == "partial"
    next = Map.put(@window, "cursor", first["next_cursor"])
    last = Evidence.collect(Map.put(cfg, "available_until", @window["until"]), next)
    assert last["complete"] and last["coverage"] == nil
    assert [%{"ref" => "100"}] = last["records"]
    File.write!(path, "\n{}", [:append])
    assert_raise RuntimeError, ~r/changed/, fn -> Evidence.collect(cfg, next) end
  end

  @tag :tmp_dir
  test "the contributor HTTP client collects an authenticated page and refuses redirects", %{
    tmp_dir: tmp
  } do
    {:ok, server} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    on_exit(fn -> :gen_tcp.close(server) end)
    {:ok, port} = :inet.port(server)

    config = %{
      "kind" => "sentry",
      "url" => "http://127.0.0.1:#{port}",
      "organization" => "example",
      "projects" => [42],
      "token_env" => "RYKER_TEST_FLYWHEEL_HTTP_TOKEN"
    }

    variables = [
      config["token_env"],
      "no_proxy",
      "http_proxy",
      "ALL_PROXY",
      "BASH_ENV",
      "SHELLOPTS"
    ]

    previous = Map.take(System.get_env(), variables)
    hook = Path.join(tmp, "startup")
    marker = Path.join(tmp, "unexpected-trace")
    File.write!(hook, "touch " <> marker)
    System.put_env("BASH_ENV", hook)
    System.put_env("SHELLOPTS", "xtrace")
    System.put_env("ALL_PROXY", "http://127.0.0.1:1")

    on_exit(fn ->
      Enum.each(variables, &System.delete_env/1)
      System.put_env(previous)
    end)

    System.put_env(config["token_env"], "local-fixture-token")
    System.put_env("http_proxy", "http://127.0.0.1:1")
    System.put_env("no_proxy", "127.0.0.1:#{port}")

    serve = fn response ->
      Task.async(fn ->
        {:ok, socket} = :gen_tcp.accept(server, 5_000)
        {:ok, request} = :gen_tcp.recv(socket, 0, 5_000)
        :ok = :gen_tcp.send(socket, response)
        :gen_tcp.close(socket)
        request
      end)
    end

    task = serve.("HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\n[]")
    assert Evidence.collect(config, @window)["complete"]
    request = Task.await(task)
    assert request =~ "GET /api/0/organizations/example/issues/?project=42"
    assert String.downcase(request) =~ "authorization: bearer local-fixture-token"

    # The source itself is unreachable. Only the configured loopback proxy serves this page.
    System.put_env("http_proxy", config["url"])
    System.put_env("no_proxy", "")

    task =
      serve.(
        "HTTP/1.1 200 OK\r\ncontent-length: 5\r\nconnection: close\r\n\r\n" <>
          <<0xEF, 0xBB, 0xBF>> <> "[]"
      )

    assert Evidence.collect(%{config | "url" => "http://localhost:1"}, @window)["complete"]
    assert Task.await(task) =~ "GET http://localhost:1/api/"
    System.put_env("no_proxy", "127.0.0.1:#{port}")

    task =
      serve.(
        "HTTP/1.1 302 Found\r\nlocation: /elsewhere\r\nconnection: close\r\ncontent-length: 0\r\n\r\n"
      )

    assert_raise RuntimeError, ~r/redirected/, fn -> Evidence.collect(config, @window) end
    Task.await(task)
    refute File.exists?(marker)
  end

  test "only a proxy for the request scheme can receive contributor traffic" do
    alias Ryker.FlywheelEvidence.Proxy
    http = URI.parse("http://localhost:1234")
    never = fn _ -> flunk("system proxy consulted despite explicit environment") end
    assert Proxy.route(http, %{"ALL_PROXY" => "http://unused"}, never) == nil

    assert Proxy.route(http, %{"HTTP_PROXY" => "http://unused", "REQUEST_METHOD" => "GET"}, never) ==
             nil

    assert Proxy.route(
             http,
             %{"HTTP_PROXY" => "http://proxy", "NO_PROXY" => "localhost:1234"},
             never
           ) == nil

    assert Proxy.route(
             http,
             %{"HTTP_PROXY" => "http://proxy", "NO_PROXY" => "localhost:4321"},
             never
           ) == "http://proxy"

    settings = """
    <dictionary> {
      HTTPSEnable : 1
      HTTPSProxy : proxy.example
      HTTPSPort : 3128
      ExcludeSimpleHostnames : 1
      ExceptionsList : <array> {
        0 : *.local
        1 : 10.0/16
      }
    }
    """

    for host <- ~w(machine machine.local 10.0.8.4),
        do: assert(Proxy.from_system(URI.parse("https://#{host}"), settings) == nil)

    assert Proxy.from_system(URI.parse("https://sentry.example"), settings) ==
             "http://proxy.example:3128"
  end

  test "external collection refuses plaintext origins and credentials in URLs" do
    for url <- [
          "http://sentry.example",
          "https://user:secret@sentry.example",
          "https://sentry.example/?token=x"
        ] do
      assert_raise RuntimeError, ~r/HTTPS origin/, fn ->
        Evidence.collect(
          %{"kind" => "sentry", "url" => url, "projects" => [1], "organization" => "example"},
          @window
        )
      end
    end
  end

  defp matrix(series),
    do: %{"status" => "success", "data" => %{"resultType" => "matrix", "result" => series}}
end
