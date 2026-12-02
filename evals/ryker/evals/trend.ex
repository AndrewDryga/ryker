defmodule Ryker.Evals.Trend do
  @moduledoc "Summarizes saved world reports without starting the application or a database."

  @spec print(Path.t()) :: :ok
  def print(directory) do
    unless File.dir?(directory),
      do: Mix.raise("#{directory} does not exist; no model evaluation has recorded a result yet")

    files =
      directory
      |> File.ls!()
      |> Enum.filter(fn name ->
        path = Path.join(directory, name)

        String.ends_with?(name, ".json") and
          match?({:ok, %File.Stat{type: :regular}}, File.lstat(path))
      end)
      |> Enum.sort()

    if files == [],
      do: Mix.raise("#{directory} holds no results yet; run a model evaluation first")

    {skipped, runs} =
      files
      |> Enum.map(fn file -> {Path.rootname(file), read(Path.join(directory, file))} end)
      |> Enum.split_with(fn {_name, result} -> result == :other end)

    IO.puts("model-world evaluation trend — #{directory}\n")
    groups = Enum.chunk_by(runs, fn {name, _result} -> elem(label_and_stamp(name), 0) end)

    groups
    |> Enum.with_index()
    |> Enum.each(fn {group, index} ->
      if index > 0, do: IO.puts("")
      [{name, _result} | _] = group
      {label, _stamp} = label_and_stamp(name)
      IO.puts(label)
      Enum.reduce(group, {nil, nil}, &print_row/2)
    end)

    if runs == [], do: IO.puts("  no readable world reports")

    IO.puts(
      ~s(\n#{length(runs)} run\(s\). "judge n/a" means no candidate observation of that run was judged;)
    )

    IO.puts("regressions are counted only for a paired run.")

    if skipped != [] do
      names = Enum.map_join(skipped, ", ", &elem(&1, 0))
      IO.puts("#{length(skipped)} file(s) are not world reports: #{names}")
    end

    :ok
  end

  defp read(path) do
    with {:ok, bytes} <- File.read(path), {:ok, document} <- Jason.decode(bytes) do
      summarize(document)
    else
      _error -> :unreadable
    end
  end

  defp summarize(%{} = document) do
    case default(document["summary"], %{}) do
      %{"candidate" => candidate} = summary when is_map(candidate) ->
        passed = default(candidate["passed"], 0)
        total = default(candidate["total"], 0)

        with true <- is_integer(passed) and is_integer(total),
             {:ok, decisions} <- decisions(default(document["results"], [])),
             {:ok, regressions} <- regressions(summary["paired"]) do
          {passed, total, percent(passed, total),
           percent(Enum.count(decisions, & &1), length(decisions)), regressions}
        else
          _invalid -> :unreadable
        end

      %{} ->
        :other

      _invalid ->
        :unreadable
    end
  end

  defp summarize(_document), do: :unreadable

  defp regressions(paired) when is_map(paired) do
    case default(paired["regressions"], 0) do
      n when is_integer(n) -> {:ok, n}
      _invalid -> :unreadable
    end
  end

  defp regressions(_unpaired), do: {:ok, nil}

  defp decisions(results) when is_list(results),
    do: Enum.reduce_while(results, {:ok, []}, &decision/2)

  defp decisions(_invalid), do: :unreadable

  defp decision(%{"lane" => "candidate"} = row, {:ok, acc}) do
    with %{} = quality <- default(row["quality"], %{}),
         %{} = decision <- default(quality["decision"], %{}) do
      case decision["overall_pass"] do
        nil -> {:cont, {:ok, acc}}
        verdict -> {:cont, {:ok, [verdict == true | acc]}}
      end
    else
      _invalid -> {:halt, :unreadable}
    end
  end

  defp decision(%{}, acc), do: {:cont, acc}
  defp decision(_invalid, _acc), do: {:halt, :unreadable}

  defp default(value, fallback) when value in [nil, false, 0, "", [], %{}], do: fallback
  defp default(value, _fallback), do: value
  defp percent(numerator, denominator) when denominator > 0, do: numerator / denominator * 100
  defp percent(_numerator, _denominator), do: nil

  defp label_and_stamp(name) do
    case Regex.run(~r/^(.*)-([^-]*)$/s, name, capture: :all_but_first) do
      [label, stamp] -> {label, stamp}
      nil -> {name, name}
    end
  end

  defp print_row({name, :unreadable}, previous) do
    {_label, stamp} = label_and_stamp(name)
    IO.puts("  #{stamp}  UNREADABLE — this result could not be read as a report")
    previous
  end

  defp print_row({name, {passed, total, rate, judge, regressions}}, {last_rate, last_judge}) do
    {_label, stamp} = label_and_stamp(name)

    counts =
      String.pad_leading(to_string(passed), 4) <> "/" <> String.pad_trailing(to_string(total), 4)

    paired = if is_nil(regressions), do: "", else: "  regressions #{regressions}"

    IO.puts(
      "  #{stamp}  #{counts}  #{format(rate)}  judge #{format(judge)}#{paired}   #{delta(rate, last_rate)} #{delta(judge, last_judge)}"
    )

    {rate || last_rate, judge || last_judge}
  end

  defp format(nil), do: "  n/a"
  defp format(value), do: String.pad_leading(decimal(value), 5) <> "%"

  defp delta(nil, _previous), do: ""
  defp delta(_current, nil), do: ""
  defp delta(current, previous) when abs(current - previous) < 0.05, do: "     ="

  defp delta(current, previous) do
    difference = current - previous
    sign = if difference > 0, do: "+", else: ""
    String.pad_leading(sign <> decimal(difference), 6)
  end

  # The saved reports use round-to-nearest, ties-to-even (1/16 is 6.2%).
  # Work from the float's exact ratio so a value just beside a tie stays there.
  defp decimal(value) do
    {n, d} = Float.ratio(abs(value))
    tenths = div(10 * n, d)
    remainder = rem(10 * n, d) * 2
    up? = remainder > d or (remainder == d and rem(tenths, 2) == 1)
    rounded = if up?, do: tenths + 1, else: tenths
    sign = if value < 0, do: "-", else: ""
    "#{sign}#{div(rounded, 10)}.#{rem(rounded, 10)}"
  end
end
