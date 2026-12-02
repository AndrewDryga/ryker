defmodule Ryker.Charts.Local do
  @moduledoc "Runs the pinned renderer with bounded input, output and execution time."
  alias Ryker.Artifacts
  alias Ryker.Charts.Title
  alias Ryker.ChildEnvironment
  alias Ryker.ChildProcess

  @maximum_bytes 8 * 1_024 * 1_024

  @spec render(map(), keyword()) :: {:ok, binary()} | {:error, term()}
  def render(spec, options) do
    renderer =
      Keyword.get(
        options,
        :renderer,
        System.get_env("RYKER_CHART_RENDERER", "/usr/local/bin/vl-convert")
      )

    case spec do
      %{"data" => %{"values" => _} = data} when map_size(data) == 1 ->
        cond do
          contains_url?(spec) ->
            {:error, :chart_render_failed}

          byte_size(Jason.encode!(spec)) > 256 * 1_024 ->
            {:error, {:invalid_chart, "/data", "encoded chart exceeds 256 KiB"}}

          true ->
            input = spec |> update_in(["title", "text"], &Title.lines/1) |> Jason.encode!()
            render_one(renderer, input, Keyword.get(options, :timeout_ms, 15_000))
        end

      _invalid ->
        {:error, :chart_render_failed}
    end
  end

  # Vega can load a file URL without going through its HTTP allowlist.
  # The five Ryker chart types use inline observations exclusively.
  defp contains_url?(%{"url" => _url}), do: true
  defp contains_url?(%{} = map), do: Enum.any?(map, fn {_key, value} -> contains_url?(value) end)
  defp contains_url?(list) when is_list(list), do: Enum.any?(list, &contains_url?/1)
  defp contains_url?(_scalar), do: false

  # Native runtimes consume memory before producing bytes. One process per
  # controller bounds that cost even when a model issues parallel tool calls.
  defp render_one(renderer, input, timeout) do
    lock = {__MODULE__, self()}

    if :global.set_lock(lock, [node()], 0) do
      try do
        run(renderer, input, timeout)
      after
        :global.del_lock(lock, [node()])
      end
    else
      {:error, :chart_renderer_busy}
    end
  end

  # The CLI reads to EOF. A here-document supplies one bounded JSON line
  # as a complete file descriptor. exec keeps the timeout attached to the CLI.
  # Data stays out of argv, named files and diagnostic logs.
  @launch """
  IFS= read -r spec || exit 1
  exec "$@" 2>/dev/null <<SPEC
  $spec
  SPEC
  """

  defp run(renderer, input, timeout) do
    if File.regular?(renderer) do
      launch(renderer, input, timeout)
    else
      {:error, :chart_renderer_unavailable}
    end
  end

  defp launch(renderer, input, timeout) do
    # vl-convert compares the normalized absolute URL against each prefix.
    # An absolute URL starts with its scheme, so "/" admits no external URL.
    args = [
      "-c",
      @launch,
      "chart",
      renderer,
      "vl2png",
      "-i",
      "/dev/stdin",
      "-o",
      "/dev/stdout",
      "-v",
      "6.4",
      "--scale",
      "2",
      "--allowed-base-url",
      "/",
      "--font-dir",
      Application.app_dir(:ryker, "priv/charts/fonts")
    ]

    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        :exit_status,
        :hide,
        args: args,
        env: ChildEnvironment.port([{"HOME", "/nonexistent"}])
      ])

    {:os_pid, os_pid} = Port.info(port, :os_pid)

    try do
      true = Port.command(port, input <> "\n")
      await(port, System.monotonic_time(:millisecond) + timeout, [], 0)
    after
      # Closing a port alone does not stop a renderer still computing.
      if Port.info(port) != nil, do: ChildProcess.signal(os_pid, "KILL")
      ChildProcess.close(port)
    end
  rescue
    _error in [ArgumentError, ErlangError] -> {:error, :chart_render_failed}
  end

  defp await(port, deadline, chunks, size) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, chunk}} when size + byte_size(chunk) <= @maximum_bytes ->
        await(port, deadline, [chunk | chunks], size + byte_size(chunk))

      {^port, {:data, _chunk}} ->
        {:error, :chart_render_failed}

      {^port, {:exit_status, 0}} ->
        bytes = chunks |> Enum.reverse() |> IO.iodata_to_binary()

        if Artifacts.Outputs.image_matches?("image/png", bytes),
          do: {:ok, bytes},
          else: {:error, :chart_render_failed}

      {^port, {:exit_status, _status}} ->
        {:error, :chart_render_failed}
    after
      remaining -> {:error, :chart_render_timeout}
    end
  end
end
