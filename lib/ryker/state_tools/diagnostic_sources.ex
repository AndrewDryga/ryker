defmodule Ryker.StateTools.DiagnosticSources do
  @moduledoc "Binds an observation to bytes actually returned by a diagnostic read on its own turn."
  alias Ryker.{Crypto, Emisar, GitHub, GitObject, Repo}
  alias Ryker.StateTools.CallRecord

  # Persist fingerprints, never another copy of source text. The current tool page
  # may be quite large. Keep a bounded prefix and tail so the diagnostic at the end fits.
  @lines_per_source 128
  @max_sources 32
  @max_inline_runners div(@max_sources, 2)

  def annotate_files(
        %{"repository" => repo, "subject" => %{"number" => number}, "items" => items} = doc
      ) do
    items = Enum.map(items, &annotate_file(&1, repo, number))
    %{doc | "items" => items}
  end

  def annotate_files(doc), do: doc

  defp annotate_file(%{"patch" => patch, "filename" => path} = item, repo, number)
       when is_binary(patch) and is_binary(path) do
    id = Crypto.sha256_hex([repo, 0, to_string(number), 0, path, 0, patch])
    Map.put(item, "source_ref", "github-patch:" <> id)
  end

  defp annotate_file(item, _repo, _number), do: item

  def from_result(
        "wait_for_run",
        _arguments,
        {:emisar, %{"structuredContent" => %{"run" => run}}},
        %{} = state
      ) do
    output = [run["stdout"], run["stderr"], state["error_message"] | stream_text(run["output"])]
    fingerprints([{state["run_id"], output}, {state["run_url"], output}])
  end

  def from_result(
        tool,
        %{"section" => "files"},
        {:ok, %{"section" => "files", "items" => items}},
        _run
      )
      when tool in ["read_github_pull_request", "read_github_conversation"] do
    fingerprints(Enum.map(items, &{&1["source_ref"], [&1["patch"]]}))
  end

  def from_result(
        "find_github_ci",
        %{"head_sha" => sha},
        {:ok, %{"head_sha" => sha, "runs" => runs}},
        _run
      )
      when is_list(runs), do: fingerprints(ci_lines(runs))

  def from_result("read_github_ci", _arguments, {:ok, %{"jobs" => jobs} = answer}, _run) do
    logs =
      for %{"url" => url, "log" => %{"state" => "available", "text" => text}} <- jobs,
          do: {url, [text]}

    fingerprints(ci_lines([answer["run"]]) ++ logs)
  end

  def from_result(_tool, _arguments, _result, _run), do: nil

  defp ci_lines(runs) do
    for %{
          "status" => "completed",
          "conclusion" => "success",
          "url" => url,
          "source_ref" => url,
          "source_excerpt" => text
        } <- runs,
        do: {url, [text]}
  end

  # An old attempt can still be read after a rerun. Only the most recent
  # listing for this commit can corroborate the attempt as current.
  def successful_ci?(
        %{
          directly_observed: true,
          turn_id: turn_id,
          payload: %{
            "relation" => "supports",
            "source_id" => url,
            "source_excerpt_digest" => digest
          }
        },
        repo,
        sha
      )
      when is_binary(url) and is_binary(digest) do
    with true <- GitHub.repository_name?(repo) and GitObject.id?(sha),
         true <- String.starts_with?(url, GitHub.repository_url(repo) <> "/actions/runs/"),
         %{^url => hashes} <- Repo.peek(CallRecord.Query.latest_ci_listing(turn_id, sha)) do
      digest in hashes
    else
      _ -> false
    end
  end

  def successful_ci?(_row, _repo, _sha), do: false

  @doc "Complete output of the exact governed dispatch. This does not issue a run or an approval receipt."
  def inline_run(
        %{"action_id" => action, "pack_ref" => pack, "runner_refs" => runners} = arguments,
        %{
          "isError" => false,
          "structuredContent" =>
            %{
              "ok" => true,
              "operation_id" => operation,
              "action_id" => action,
              "pack_ref" => pack,
              "runs" => runs
            } = result
        },
        operation,
        origin
      )
      when is_binary(operation) and is_binary(origin) and is_list(runners) and is_list(runs) do
    with true <-
           length(runs) in 1..@max_inline_runners and is_nil(result["next"]) and
             is_nil(result["next_cursor"]),
         true <- Enum.all?(runs, &is_map/1),
         ids = Enum.map(runs, & &1["run_id"]),
         true <- Enum.uniq(ids) == ids,
         true <- Enum.sort(Enum.map(runs, & &1["runner_ref"])) == Enum.sort(Enum.uniq(runners)) do
      requested = request_strings(arguments) |> Enum.join("\n")

      runs
      |> Enum.flat_map(&inline_streams(&1, action, pack, operation, origin))
      |> fingerprints(requested)
    else
      _invalid -> nil
    end
  end

  def inline_run(_arguments, _response, _operation, _origin), do: nil

  defp inline_streams(
         %{
           "operation_id" => operation,
           "action_id" => action,
           "pack_ref" => pack,
           "status" => "success",
           "run_id" => id
         } = run,
         action,
         pack,
         operation,
         origin
       ) do
    with true <- is_nil(run["approval"]) and is_nil(run["next"]),
         true <-
           run["output_complete"] in [nil, true] and run["local_audit_failed"] in [nil, false],
         true <- run["exit_code"] in [nil, 0],
         true <- complete_stream?(run, "stdout") and complete_stream?(run, "stderr"),
         {:ok, %{run_url: url}} when is_binary(url) <-
           Emisar.Client.run_state(%{"ok" => true, "run" => run}, origin),
         true <- is_nil(run["review"]) or run["review"]["status"] == "approved",
         ["app", _account, "runs", ^id] <-
           String.split(URI.parse(url).path || "", "/", trim: true) do
      streams = [run["stdout"], run["stderr"]]
      [{id, streams}, {url, streams}]
    else
      _partial -> []
    end
  end

  defp inline_streams(_run, _action, _pack, _operation, _origin), do: []

  defp complete_stream?(run, stream) do
    output = Map.get(run, stream, "")

    is_binary(output) and run["truncated_" <> stream] in [nil, false] and
      run["emitted_" <> stream <> "_bytes"] in [nil, byte_size(output)]
  end

  # An action may print its arguments or rationale back to its caller.
  defp request_strings(map) when is_map(map),
    do: Enum.flat_map(map, fn {key, value} -> [key | request_strings(value)] end)

  defp request_strings(list) when is_list(list), do: Enum.flat_map(list, &request_strings/1)
  defp request_strings(value) when is_binary(value), do: [value]
  defp request_strings(_value), do: []

  defp stream_text(lines) when is_list(lines) do
    for %{"stream" => stream, "text" => text} <- lines, stream in ["stdout", "stderr"], do: text
  end

  defp stream_text(_absent), do: []

  defp fingerprints(sources, requested \\ nil) do
    result =
      for {source, output} <- Enum.take(sources, @max_sources),
          is_binary(source),
          hashes = Enum.flat_map(output, &line_digests(&1, requested)) |> Enum.uniq(),
          hashes != [],
          into: %{},
          do: {source, take_ends(hashes)}

    unless result == %{}, do: result
  end

  defp line_digests(text, requested) when is_binary(text) do
    text
    |> String.split("\n", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.filter(&(byte_size(&1) in 8..4_000))
    |> take_ends()
    |> Enum.reject(&(is_binary(requested) and String.contains?(requested, &1)))
    |> Enum.map(&Crypto.sha256_hex/1)
  end

  defp line_digests(_absent, _requested), do: []

  defp take_ends(lines) do
    half = div(@lines_per_source, 2)
    Enum.uniq(Enum.take(lines, half) ++ Enum.take(lines, -half))
  end

  def fingerprint_excerpt(%{"source_excerpt" => excerpt} = payload) when is_binary(excerpt) do
    payload
    |> Map.delete("source_excerpt")
    |> Map.put("source_excerpt_digest", Crypto.sha256_hex(String.trim(excerpt)))
  end

  def fingerprint_excerpt(payload), do: Map.delete(payload, "source_excerpt")

  def observed?(turn_id, payload) do
    source = payload["source_id"]

    digest =
      payload["source_excerpt_digest"] ||
        Crypto.sha256_hex(String.trim(payload["source_excerpt"] || payload["observation"] || ""))

    is_binary(source) and
      Repo.exists?(CallRecord.Query.matching_observation(turn_id, source, digest))
  end
end
