defmodule Ryker.ModelBuilds do
  @moduledoc """
  Decides which Compose models need a build from their recipes, local inputs
  and installed image labels. Runs with the Elixir already in the controller
  image. The host performs the storage check and all Docker operations.
  """
  @pin "deploy/compose/models/whisper-source.sh"
  @download "deploy/compose/models/download-whisper-model.sh"

  def print_plan!(directory) do
    %{"services" => services} =
      directory |> Path.join("compose.json") |> File.read!() |> JSON.decode!()

    installed =
      directory
      |> Path.join("images")
      |> File.stream!()
      |> Map.new(fn line ->
        [image, label] = line |> String.trim_trailing("\n") |> String.split("\t", parts: 2)
        {image, label}
      end)

    names = directory |> Path.join("enabled") |> File.read!() |> String.split()

    for name <- names do
      try do
        service = Map.fetch!(services, name)
        image = Map.fetch!(service, "image")
        true = Regex.match?(~r/\A[a-zA-Z0-9_.:\/@-]+\z/, image)
        expected = fingerprint!(service, directory)
        action = if installed[image] == expected, do: "reuse", else: "build"
        IO.puts(Enum.join([action, name, expected], "\t"))
      rescue
        _ in [ArgumentError, File.Error, KeyError, MatchError] -> IO.puts("error\t#{name}")
      end
    end
  end

  def fingerprint!(%{"build" => build} = service, directory) do
    {".", build} = Map.pop!(build, "context")
    {file, build} = Map.pop(build, "dockerfile", "Dockerfile")
    # The planner writes this output label after it has hashed the other inputs.
    labels = Map.delete(Map.get(build, "labels", %{}), "dev.emisar.ryker.model-build")

    build =
      if labels == %{}, do: Map.delete(build, "labels"), else: Map.put(build, "labels", labels)

    recipe = File.read!(Path.join(directory, file))

    inputs =
      Enum.reduce(
        String.split(recipe, "\n"),
        %{},
        &source(&1, &2, directory, build["args"] || %{})
      )

    ignore = Path.join(directory, ".dockerignore")

    material = %{
      "build" => build,
      "dockerfile" => hex(recipe),
      "dockerignore" => if(File.exists?(ignore), do: hex(File.read!(ignore)), else: ""),
      "platform" => service["platform"]
    }

    material =
      if map_size(inputs) == 0, do: material, else: Map.put(material, "local_inputs", inputs)

    material |> :json.encode(&sorted/2) |> sha256()
  end

  # Keep the serialized key order of already-qualified Docker image labels.
  defp sorted(map, encoder) when is_map(map),
    do: :json.encode_key_value_list(Enum.sort(map), encoder)

  defp sorted(nil, _encoder), do: "null"
  defp sorted(value, encoder), do: :json.encode_value(value, encoder)

  defp source(line, inputs, directory, args) do
    case Regex.run(~r/^\s*(COPY|ADD)\s+(.+)$/i, line, capture: :all_but_first) do
      [instruction, arguments] ->
        fields = OptionParser.split(arguments)
        qualify(String.upcase(instruction), fields, inputs, directory, args)

      _ ->
        inputs
    end
  end

  defp qualify("COPY", [file, destination], inputs, directory, _args)
       when {file, destination} in [
              {@pin, "/tmp/whisper-source.sh"},
              {@download, "/tmp/download-whisper-model.sh"}
            ] do
    Map.put(inputs, file, directory |> Path.join(file) |> File.read!() |> sha256())
  end

  defp qualify("COPY", ["--from=" <> _ | _], inputs, _directory, _args), do: inputs

  defp qualify("ADD", fields, inputs, _directory, args) do
    expanded = Enum.map(fields, &expand(&1, args))
    {options, paths} = Enum.split_while(expanded, &String.starts_with?(&1, "--"))
    sources = Enum.drop(paths, -1)
    pinned = Enum.any?(options, &Regex.match?(~r/\A--checksum=sha256:[0-9a-f]{64}\z/, &1))

    if pinned and sources != [] and Enum.all?(sources, &String.starts_with?(&1, "https://")),
      do: inputs,
      else: raise(ArgumentError, "unqualified model source")
  end

  defp qualify(_, _, _, _, _), do: raise(ArgumentError, "unqualified model source")

  defp expand(field, args) do
    Regex.replace(~r/\$\{([A-Za-z_]\w*)\}|\$([A-Za-z_]\w*)/, field, fn match, braced, bare ->
      Map.get(args, if(braced == "", do: bare, else: braced), match)
    end)
  end

  defp sha256(bytes), do: :crypto.hash(:sha256, bytes) |> hex()
  defp hex(bytes), do: Base.encode16(bytes, case: :lower)
end
