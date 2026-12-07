defmodule Ryker.InspectionRedactor.Container do
  @moduledoc "Removes container environment values from complete and paged diagnostic results."

  @withheld "[container output withheld]"
  @action "docker.inspect"

  def protect(result), do: walk(result, 0)

  # ACP journals the result and the display content separately. Use the same
  # identified run to protect a partial duplicate before either field is read.
  def protect_display(%{"output" => output} = payload) do
    if inspection_run?(output, 0), do: walk(payload, 0), else: payload
  end

  def protect_display(payload), do: payload

  defp walk(_value, depth) when depth > 40, do: @withheld

  defp walk(%{"action_id" => @action} = run, depth) do
    Map.new(run, fn
      {stream, body} when stream in ["stdout", "stderr", "structured_output"] ->
        {stream, inspection(body, depth + 1)}

      {"output", chunks} when is_list(chunks) ->
        {"output", Enum.map(chunks, &chunk(&1, depth + 1))}

      {"output", opaque} ->
        {"output", inspection(opaque, depth + 1)}

      {key, value} ->
        {key, walk(value, depth + 1)}
    end)
  end

  defp walk(%{"content" => blocks} = result, depth) when is_list(blocks) do
    inspect? =
      inspection_run?(result["structuredContent"], depth) or
        inspection_run?(result["output"], depth) or
        Enum.any?(blocks, &inspection_run?(&1, depth))

    Map.new(result, fn
      {"content", items} when inspect? -> {"content", Enum.map(items, &mirror(&1, depth + 1))}
      {key, value} -> {key, walk(value, depth + 1)}
    end)
  end

  # Native inspect documents also occur in older text-only MCP replies.
  defp walk(%{} = value, depth) do
    if native?(value),
      do: container(value, depth),
      else: Map.new(value, fn {k, v} -> {k, walk(v, depth + 1)} end)
  end

  defp walk(values, depth) when is_list(values), do: Enum.map(values, &walk(&1, depth + 1))

  defp walk(text, depth) when is_binary(text) do
    case decoded(text) do
      {:ok, value} ->
        safe = walk(value, depth + 1)

        if safe == value and not inspection_run?(value, depth),
          do: text,
          else: Jason.encode!(safe)

      :error ->
        text
    end
  end

  defp walk(other, _depth), do: other

  defp inspection_run?(_value, depth) when depth > 40, do: false
  defp inspection_run?(%{"action_id" => @action}, _depth), do: true
  defp inspection_run?(%{"result" => result}, depth), do: inspection_run?(result, depth + 1)

  defp inspection_run?(%{"structuredContent" => value}, depth),
    do: inspection_run?(value, depth + 1)

  defp inspection_run?(%{"content" => blocks}, depth) when is_list(blocks),
    do: Enum.any?(blocks, &inspection_run?(&1, depth + 1))

  defp inspection_run?(%{"run" => run}, depth), do: inspection_run?(run, depth + 1)

  defp inspection_run?(%{"runs" => runs}, depth) when is_list(runs),
    do: Enum.any?(runs, &inspection_run?(&1, depth + 1))

  defp inspection_run?(%{"type" => "text", "text" => text}, depth),
    do: inspection_run?(text, depth + 1)

  defp inspection_run?(text, depth) when is_binary(text) do
    case decoded(text) do
      {:ok, value} -> inspection_run?(value, depth + 1)
      :error -> false
    end
  end

  defp inspection_run?(_other, _depth), do: false

  # The structured result identifies these parallel content blocks. A differently
  # chunked or unparseable copy can begin halfway through an arbitrary env value.
  defp mirror(%{"type" => "text", "text" => text} = block, depth) when is_binary(text) do
    safe = if inspection_run?(text, depth), do: walk(text, depth), else: inspection(text, depth)
    Map.put(block, "text", safe)
  end

  defp mirror(_opaque_block, _depth), do: %{"type" => "text", "text" => @withheld}

  defp chunk(%{"text" => text} = chunk, depth),
    do: Map.put(chunk, "text", inspection(text, depth))

  defp chunk(_partial, _depth), do: @withheld

  defp inspection(_value, depth) when depth > 40, do: @withheld

  defp inspection(empty, _depth) when empty in [nil, ""], do: empty

  defp inspection(text, depth) when is_binary(text) do
    case decoded(text) do
      {:ok, value} -> Jason.encode!(inspection(value, depth + 1))
      :error -> @withheld
    end
  end

  defp inspection(values, depth) when is_list(values),
    do: Enum.map(values, &inspection(&1, depth + 1))

  defp inspection(%{} = value, depth) do
    if native?(value), do: container(value, depth), else: @withheld
  end

  defp inspection(_partial, _depth), do: @withheld

  defp native?(value) do
    (Map.has_key?(value, "Id") or Map.has_key?(value, "State") or Map.has_key?(value, "RepoTags")) and
      (is_map(value["Config"]) or is_map(value["ContainerConfig"]))
  end

  defp container(value, depth) do
    Map.new(value, fn
      {key, %{"Env" => env} = config} when key in ["Config", "ContainerConfig"] ->
        {key, config |> Map.put("Env", names(env)) |> walk(depth + 1)}

      {key, nested} ->
        {key, walk(nested, depth + 1)}
    end)
  end

  # A bare item can be a partial value. Keep only the identifier preceding '='.
  defp names(values) when is_list(values) do
    for entry when is_binary(entry) <- values,
        [name, _value] <- [String.split(entry, "=", parts: 2)],
        String.match?(name, ~r/\A[A-Za-z_][A-Za-z0-9_]{0,127}\z/),
        do: name <> "=[redacted]"
  end

  defp names(_malformed), do: @withheld

  defp decoded(text) do
    case String.trim_leading(text) do
      <<first, _::binary>> when first in [?{, ?[, ?"] ->
        case Jason.decode(text) do
          {:ok, value} -> {:ok, value}
          _ -> :error
        end

      _ ->
        :error
    end
  end
end
