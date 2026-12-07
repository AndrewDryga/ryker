defmodule Ryker.StateTools.DiagnosticSources do
  @moduledoc "Binds an observation to bytes actually returned by a diagnostic read on its own turn."
  alias Ryker.{Crypto, Repo}
  alias Ryker.StateTools.CallRecord

  # Persist fingerprints, never another copy of source text. The current tool page
  # may be quite large. Keep a bounded prefix and tail so the diagnostic at the end fits.
  @lines_per_source 128
  @max_sources 32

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

  def from_result("read_github_ci", _arguments, {:ok, %{"jobs" => jobs}}, _run) do
    fingerprints(Enum.map(jobs, &{&1["url"], [get_in(&1, ["log", "text"])]}))
  end

  def from_result(_tool, _arguments, _result, _run), do: nil

  defp stream_text(lines) when is_list(lines) do
    for %{"stream" => stream, "text" => text} <- lines, stream in ["stdout", "stderr"], do: text
  end

  defp stream_text(_absent), do: []

  defp fingerprints(sources) do
    result =
      for {source, output} <- Enum.take(sources, @max_sources),
          is_binary(source),
          hashes = Enum.flat_map(output, &line_digests/1) |> Enum.uniq(),
          hashes != [],
          into: %{},
          do: {source, take_ends(hashes)}

    unless result == %{}, do: result
  end

  defp line_digests(text) when is_binary(text) do
    text
    |> String.split("\n", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.filter(&(byte_size(&1) in 8..4_000))
    |> take_ends()
    |> Enum.map(&Crypto.sha256_hex/1)
  end

  defp line_digests(_absent), do: []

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
