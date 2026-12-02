defmodule Ryker.Charts.Title do
  @moduledoc false
  @width 48

  # Keep whitespace within a line. A hyphen in a compound word or a run of
  # dashes between words also offers a break, as in the original chart layout.
  @breaks ~r/( +|(?<=[^\d\W]{2}-)(?=[^\d\W]-?[^\d\W])|(?<=[^\d\W]-[^\d\W]-)(?=[^\d\W]-?[^\d\W])|(?<=[\w!"'&.,?])--+(?=\w))/u

  def lines(text) do
    {expanded, _column} =
      text
      |> String.to_charlist()
      |> Enum.map_reduce(0, fn
        ?\t, column ->
          spaces = 8 - rem(column, 8)
          {List.duplicate(32, spaces), column + spaces}

        c, _column when c in [?\n, ?\r] ->
          {32, 0}

        c, column when c in [11, 12] ->
          {32, column + 1}

        c, column ->
          {c, column + 1}
      end)

    chunks =
      @breaks
      |> Regex.split(IO.chardata_to_string(expanded), include_captures: true, trim: true)
      |> Enum.map(&String.to_charlist/1)

    next_line(chunks, [])
  end

  defp next_line([], lines), do: Enum.reverse(lines)

  defp next_line([chunk | rest] = chunks, lines) do
    remaining = if lines != [] and whitespace?(chunk), do: rest, else: chunks
    fill(remaining, [], @width, lines)
  end

  defp fill([], parts, _available, lines), do: finish([], parts, lines)

  defp fill([chunk | rest] = chunks, parts, available, lines) do
    size = length(chunk)

    cond do
      size <= available ->
        fill(rest, [chunk | parts], available - size, lines)

      size > @width and available > 0 ->
        {head, tail} = split_long(chunk, available)
        finish([tail | rest], [head | parts], lines)

      true ->
        finish(chunks, parts, lines)
    end
  end

  defp finish(remaining, [last | rest] = parts, lines) do
    case if(whitespace?(last), do: rest, else: parts) do
      [] -> next_line(remaining, lines)
      words -> next_line(remaining, [words |> Enum.reverse() |> IO.chardata_to_string() | lines])
    end
  end

  defp finish(remaining, [], lines), do: next_line(remaining, lines)
  defp whitespace?(chunk), do: chunk |> List.to_string() |> String.trim() == ""

  defp split_long(chunk, available) do
    {prefix, _suffix} = Enum.split(chunk, available)
    last_hyphen = Enum.find_index(Enum.reverse(prefix), &(&1 == ?-))

    if last_hyphen && Enum.any?(Enum.take(prefix, available - last_hyphen - 1), &(&1 != ?-)),
      do: Enum.split(chunk, available - last_hyphen),
      else: Enum.split(chunk, available)
  end
end
