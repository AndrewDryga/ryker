Code.require_file("evidence_json.exs", __DIR__)
Code.require_file("proxy.exs", __DIR__)

defmodule Ryker.FlywheelEvidence do
  @moduledoc "Collect one external page on the contributor machine using the installed run's cursor."
  alias Ryker.FlywheelEvidence.JSONBytes

  @sentry_fields ~w(id shortId title culprit level status count userCount firstSeen lastSeen permalink project)
  @partial "The source's retained history has not been verified for the whole requested period."

  def main([directory | argv]) do
    File.cd!(directory)

    {opts, []} =
      OptionParser.parse!(argv, strict: [config: :string, source: :string, window: :string])

    config =
      opts
      |> Keyword.fetch!(:config)
      |> File.read!()
      |> decode!()
      |> Map.fetch!(Keyword.fetch!(opts, :source))

    window = opts |> Keyword.fetch!(:window) |> File.read!() |> decode!()
    IO.puts(JSON.encode!(collect(config, window)))
  rescue
    e in RuntimeError ->
      IO.puts(:stderr, Exception.message(e))
      System.halt(1)

    _ ->
      IO.puts(:stderr, "Could not read the evidence configuration, window or source data.")
      System.halt(1)
  end

  def collect(config, window, fetch \\ &fetch/3) do
    start = utc!(window["from"])
    stop = utc!(window["until"])
    if DateTime.compare(start, stop) != :lt, do: raise("The source window must be nonempty")

    page =
      case config["kind"] do
        "sentry" -> sentry(config, window, fetch)
        "prometheus" -> prometheus(config, window, stop, fetch)
        "jsonl" -> jsonl(config, window, start, stop)
      end

    if Enum.any?(page["records"], &(JSONBytes.size(&1["data"]) > 65_536)),
      do: raise("An evidence record exceeds 64 KB; split it explicitly")

    first = config["available_from"]
    last = config["available_until"]

    if first && DateTime.compare(utc!(first), start) != :gt &&
         if(last, do: DateTime.compare(utc!(last), stop) != :lt, else: config["kind"] != "jsonl") do
      page
    else
      Map.merge(page, %{"coverage" => "partial", "limitation" => @partial})
    end
  end

  defp fetch(config, path, parameters) do
    base = URI.new!(config["url"])

    unless is_binary(base.host) and base.userinfo == nil and base.query == nil and
             base.fragment == nil and
             (base.scheme == "https" or
                (base.scheme == "http" and base.host in ~w(localhost 127.0.0.1 ::1))) do
      raise "Use an HTTPS origin or loopback HTTP and a separate credential environment variable"
    end

    token = if name = config["token_env"], do: System.get_env(name), else: ""

    if is_nil(token) or (config["token_env"] && token == ""),
      do: raise("The configured source credential is unavailable")

    if String.contains?(token, ["\r", "\n"]), do: raise("Invalid source credential")
    header = if token == "", do: "", else: "Authorization: Bearer " <> token

    url =
      String.trim_trailing(URI.to_string(base), "/") <>
        path <> "?" <> URI.encode_query(parameters)

    # Curl uses the contributor's proxy and trust settings. The header goes down a pipe,
    # never in a command argument or temporary file. The reader also bounds chunked responses
    # on older curl versions where --max-filesize only checks Content-Length.
    script = ~S"""
    set -o pipefail
    header=$RYKER_EVIDENCE_HEADER
    unset RYKER_EVIDENCE_HEADER
    printf '%s\n' "$header" | curl -q --silent --include --suppress-connect-headers \
      --max-time 30 --max-filesize 8000000 --proto '=http,https' \
      --header 'Accept: application/json' --header @- -- "$1" | head -c 8065537
    """

    # Ignore curl's catch-all proxy. The old transport used only the origin's scheme.
    env = [
      {"all_proxy", nil},
      {"ALL_PROXY", nil},
      {"no_proxy", nil},
      {"NO_PROXY", nil},
      {String.upcase(base.scheme) <> "_PROXY", nil},
      {base.scheme <> "_proxy", Ryker.FlywheelEvidence.Proxy.route(base)},
      {"RYKER_EVIDENCE_HEADER", header}
    ]

    env = if config["token_env"], do: [{config["token_env"], nil} | env], else: env

    case System.cmd("bash", ["-p", "-c", script, "flywheel-collect", url], env: env) do
      {response, 0} when byte_size(response) <= 8_065_536 -> read_response(response)
      _ -> raise "External evidence request failed or exceeded 8 MB; retain the coverage gap"
    end
  end

  defp read_response(response) do
    with [head, body] <- :binary.split(response, "\r\n\r\n"),
         true <- byte_size(head) <= 65_536,
         [status | fields] <- String.split(head, "\r\n"),
         [_, raw] <- Regex.run(~r/^HTTP\/\d+(?:\.\d+)? (\d{3})\b/, status) do
      case String.to_integer(raw) do
        n when n in 100..199 ->
          read_response(body)

        n when n in 200..299 and byte_size(body) <= 8_000_000 ->
          headers =
            for field <- fields,
                [name, value] <- [:binary.split(field, ":")],
                do: {String.downcase(name), String.trim(value)}

          {decode!(body), headers}

        n when n in 300..399 ->
          raise "Source redirected; configure its final origin explicitly"

        n when n >= 400 ->
          raise "Source HTTP failure: #{n}; retain the coverage gap"

        _ ->
          raise "External evidence response exceeds 8 MB"
      end
    else
      _ -> raise "Invalid source HTTP response"
    end
  end

  defp decode!(<<0xEF, 0xBB, 0xBF, data::binary>>), do: JSON.decode!(data)
  defp decode!(data), do: JSON.decode!(data)

  defp sentry(config, window, fetch) do
    projects = config["projects"]

    unless is_list(projects) and projects != [],
      do: raise("Configure the Ryker Sentry project IDs explicitly")

    path =
      "/api/0/organizations/" <>
        URI.encode(config["organization"], &URI.char_unreserved?/1) <> "/issues/"

    params =
      Enum.map(projects, &{"project", &1}) ++
        [{"query", ""}, {"start", window["from"]}, {"end", window["until"]}, {"limit", 100}]

    params = if window["cursor"], do: params ++ [{"cursor", window["cursor"]}], else: params
    {issues, headers} = fetch.(config, path, params)
    unless is_list(issues) and length(issues) <= 100, do: raise("Unexpected Sentry issue page")

    records =
      for issue <- issues do
        data = Map.new(@sentry_fields, &{&1, issue[&1]})
        record(to_string(Map.fetch!(issue, "id")), data)
      end

    links = for {"link", value} <- headers, part <- String.split(value, ","), do: part

    link =
      Enum.find(
        links,
        &(String.contains?(&1, ~s(rel="next")) and String.contains?(&1, ~s(results="true")))
      )

    following =
      if link do
        with [_, target] <- Regex.run(~r/<([^>]+)>/, link),
             %URI{query: query} when is_binary(query) <- URI.new!(target),
             cursor when is_binary(cursor) and cursor != "" <- URI.decode_query(query)["cursor"] do
          cursor
        else
          _ -> raise "Sentry omitted its next cursor"
        end
      end

    description =
      "Sentry issue inventory; all statuses; projects=#{Enum.join(projects, ",")}; [#{window["from"]},#{window["until"]}). Open issue events for stack traces; counts may be lifetime totals."

    page(records, window, following, description)
  end

  defp prometheus(config, window, stop, fetch) do
    queries = config["queries"]

    unless is_list(queries) and queries != [],
      do: raise("Configure explicit PromQL queries for Ryker")

    cursor = cursor(window, %{"query" => 0, "from" => window["from"], "offset" => 0})
    %{"query" => index, "offset" => offset, "from" => raw_start} = cursor

    unless is_integer(index) and index >= 0 and index < length(queries) and is_integer(offset) and
             offset >= 0,
           do: raise("Invalid metrics page")

    query = Enum.fetch!(queries, index)
    start = utc!(raw_start)
    finish = Enum.min([DateTime.add(start, 6, :hour), stop], DateTime)
    step = Map.get(config, "step_seconds", 60)

    unless is_integer(step) and step >= 30,
      do: raise("Choose a sampling step of at least 30 seconds")

    {body, _} =
      fetch.(config, "/api/v1/query_range", [
        {"query", query},
        {"start", iso(start)},
        {"end", iso(DateTime.add(finish, -1, :microsecond))},
        {"step", step}
      ])

    unless body["status"] == "success" and body["warnings"] in [nil, []] and
             body["infos"] in [nil, []],
           do: raise("Prometheus returned an error or an incomplete/annotated result")

    unless body["data"]["resultType"] == "matrix", do: raise("Expected a Prometheus range matrix")
    series = Enum.sort_by(body["data"]["result"], &JSONBytes.digest(Map.fetch!(&1, "metric")))
    fingerprint = JSONBytes.digest(series)

    if offset > 0 and cursor["series_digest"] != fingerprint,
      do:
        raise(
          "Prometheus series changed during pagination; retain the coverage gap and retry the window"
        )

    scope = %{"query" => query, "from" => iso(start), "until" => iso(finish)}

    records =
      for result <- Enum.slice(series, offset, 100) do
        ref = JSONBytes.digest(Map.put(scope, "metric", result["metric"]))
        record(ref, Map.merge(scope, %{"step_seconds" => step, "series" => result}))
      end

    next =
      cond do
        offset + 100 < length(series) ->
          Map.merge(cursor, %{"offset" => offset + 100, "series_digest" => fingerprint})

        DateTime.compare(finish, stop) == :lt ->
          %{"query" => index, "from" => iso(finish), "offset" => 0}

        index + 1 < length(queries) ->
          %{"query" => index + 1, "from" => window["from"], "offset" => 0}

        true ->
          nil
      end

    page(
      records,
      window,
      next && JSONBytes.text(next, :spaced),
      "Prometheus queries=#{JSONBytes.text(queries, :ascii)}; 6-hour chunks, step=#{step}s; missing samples are unknown, not healthy."
    )
  end

  defp jsonl(config, window, start, stop) do
    bytes = config["path"] |> Path.expand() |> File.read!()
    fingerprint = JSONBytes.sha256(bytes)

    %{"sha256" => saved, "line" => offset} =
      cursor(window, %{"sha256" => fingerprint, "line" => 0})

    if saved != fingerprint,
      do:
        raise(
          "The source file changed during pagination; restore the snapshot or start a fresh source pass"
        )

    unless is_integer(offset) and offset >= 0, do: raise("Invalid snapshot cursor")
    lines = String.split(bytes, ~r/\r\n|\r|\n/)
    lines = if List.last(lines) == "", do: Enum.drop(lines, -1), else: lines

    {records, following} =
      lines
      |> Enum.drop(offset)
      |> Enum.with_index(offset + 1)
      |> Enum.reduce_while({[], nil}, fn {line, position}, {records, _} ->
        records =
          if String.trim(line) == "" do
            records
          else
            item = decode!(line)
            time = utc!(item["at"])

            if DateTime.compare(start, time) != :gt and DateTime.compare(time, stop) == :lt,
              do: [record(Map.fetch!(item, "ref"), Map.fetch!(item, "data")) | records],
              else: records
          end

        if length(records) == 100, do: {:halt, {records, position}}, else: {:cont, {records, nil}}
      end)

    next =
      if following && following < length(lines),
        do: JSONBytes.text(%{"sha256" => fingerprint, "line" => following}, :spaced)

    page(Enum.reverse(records), window, next, Map.fetch!(config, "coverage_description"))
  end

  defp record(ref, data), do: %{"ref" => ref, "version" => JSONBytes.digest(data), "data" => data}

  defp page(records, window, next, query),
    do: %{
      "records" => records,
      "cursor" => window["cursor"],
      "next_cursor" => next,
      "complete" => is_nil(next),
      "query" => query
    }

  defp cursor(%{"cursor" => raw}, _) when is_binary(raw) and raw != "", do: decode!(raw)
  defp cursor(_, initial), do: initial

  defp utc!(text) do
    # Frozen exports also used compact ISO dates and clock times without seconds.
    pattern =
      ~r/\A(\d{4})-?(\d{2})-?(\d{2}).(\d{2})(?::?(\d{2}))?(?::?(\d{2}))?([.,]\d+)?(?:Z|[+-]00(?::?00){0,2})\z/u

    case Regex.run(pattern, text, capture: :all_but_first) do
      [y, m, d, h | rest] ->
        [minute, second, fraction] = Enum.take(rest ++ ["", "", ""], 3)

        normalized =
          "#{y}-#{m}-#{d}T#{h}:#{pad_time(minute)}:#{pad_time(second)}#{String.replace(fraction, ",", ".")}Z"

        case DateTime.from_iso8601(normalized) do
          {:ok, time, 0} -> time
          _ -> raise "The window must use UTC timestamps"
        end

      _ ->
        raise "The window must use UTC timestamps"
    end
  end

  defp pad_time(""), do: "00"
  defp pad_time(value), do: value

  defp iso(%DateTime{microsecond: {us, _}} = time),
    do: DateTime.to_iso8601(%{time | microsecond: {us, if(us == 0, do: 0, else: 6)}})
end
