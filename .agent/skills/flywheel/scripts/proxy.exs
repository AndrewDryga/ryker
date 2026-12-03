defmodule Ryker.FlywheelEvidence.Proxy do
  @moduledoc "The contributor's per-scheme proxies and bypass list, including macOS system settings."
  import Bitwise, only: [bsr: 2]

  def route(uri, env \\ System.get_env(), system \\ &system_proxy/1) do
    scheme = uri.scheme <> "_proxy"
    # A CGI request's HTTP_PROXY can come from a user's Proxy header.
    upper = if scheme != "http_proxy" or !env["REQUEST_METHOD"], do: env[String.upcase(scheme)]
    proxy = Map.get(env, scheme, upper)
    bypass = Map.get(env, "no_proxy", env["NO_PROXY"]) || ""
    host = if String.contains?(uri.host, ":"), do: "[#{uri.host}]", else: uri.host
    host = String.downcase(host)
    authority = "#{host}:#{uri.port}"

    if Enum.any?(env, fn {k, v} -> String.ends_with?(String.downcase(k), "_proxy") and v != "" end) do
      direct =
        bypass
        |> String.downcase()
        |> String.split(",", trim: true)
        |> Enum.any?(fn rule ->
          name = rule |> String.trim() |> String.trim_leading(".")

          name == "*" or
            Enum.any?([host, authority], &(&1 == name or String.ends_with?(&1, "." <> name)))
        end)

      if direct, do: nil, else: proxy
    else
      system.(uri)
    end
  end

  defp system_proxy(uri) do
    if :os.type() == {:unix, :darwin} do
      case System.cmd("/usr/sbin/scutil", ["--proxy"], stderr_to_stdout: true) do
        {settings, 0} ->
          from_system(uri, settings)

        _ ->
          raise "Could not read system proxy settings; set the contributor HTTP or HTTPS proxy explicitly"
      end
    end
  end

  @doc false
  def from_system(uri, settings) do
    # scutil reads the same SystemConfiguration dictionary as the previous host collector.
    entries =
      for [_, k, v] <- Regex.scan(~r/^\s*(\w+)\s+:\s+(.+)$/m, settings),
          into: %{},
          do: {k, String.trim(v)}

    prefix = String.upcase(uri.scheme)
    host = entries[prefix <> "Proxy"]
    port = entries[prefix <> "Port"]

    exceptions =
      case Regex.run(~r/ExceptionsList\s*:\s*<array>\s*\{([^}]*)\}/, settings) do
        [_, list] ->
          for [_, glob] <- Regex.scan(~r/^\s*\d+\s+:\s+(.+)$/m, list), do: String.trim(glob)

        _ ->
          []
      end

    direct =
      (entries["ExcludeSimpleHostnames"] == "1" and !String.contains?(uri.host, ".")) or
        Enum.any?(exceptions, &system_exception?(uri, &1))

    if entries[prefix <> "Enable"] == "1" and is_binary(host) and not direct do
      URI.to_string(%URI{scheme: "http", host: host, port: if(port, do: String.to_integer(port))})
    end
  end

  defp system_exception?(uri, glob) do
    with [ip | bits] <- String.split(glob, "/"),
         octets when length(octets) in 1..4 <- String.split(ip, "."),
         true <- Enum.all?(octets, &Regex.match?(~r/^\d{1,3}$/, &1)),
         {:ok, {a, b, c, d}} <- :inet.parse_strict_address(String.to_charlist(uri.host)),
         width = Enum.at(bits, 0, to_string(8 * length(octets))),
         {prefix, ""} when prefix in 0..32 <- Integer.parse(width),
         parts = Enum.map(octets, &String.to_integer/1),
         true <- Enum.all?(parts, &(&1 <= 255)) do
      network = :binary.decode_unsigned(:binary.list_to_bin(Enum.take(parts ++ [0, 0, 0], 4)))
      bsr(:binary.decode_unsigned(<<a, b, c, d>>), 32 - prefix) == bsr(network, 32 - prefix)
    else
      _ ->
        # Bash matches shell wildcards and bracket classes. Values stay arguments.
        {_, status} =
          System.cmd("bash", ["-p", "-c", ~S([[ $1 == $2 ]]), "proxy-bypass", uri.authority, glob])

        status == 0
    end
  end
end
