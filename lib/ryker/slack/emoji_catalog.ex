defmodule Ryker.Slack.EmojiCatalog do
  @moduledoc "Bounded custom emoji names and aliases for conversation context; image URLs stay out."
  alias Ryker.CanonicalJSON

  @maximum_names 256
  @maximum_bytes 8192
  @name ~r/\A[a-z0-9_+\-]{1,80}\z/

  @doc "The model's bounded vocabulary from an emoji.list name-to-image-or-alias map."
  @spec document(map()) :: map()
  def document(emoji) when is_map(emoji) do
    valid = Enum.filter(emoji, fn {name, value} -> valid_name?(name) and is_binary(value) end)

    entries = valid |> Enum.sort_by(&elem(&1, 0)) |> Enum.take(@maximum_names)
    selected = catalog(entries)

    # Most catalogs fit on the first pass. Adding a name can only increase
    # the encoded size, so find the longest fitting prefix of a large one.
    fitted =
      if CanonicalJSON.encoded_size(selected) <= @maximum_bytes,
        do: selected,
        else: fit(entries, 0, length(entries) - 1)

    %{fitted | "truncated" => length(valid) > length(fitted["names"])}
  end

  defp fit(entries, count, count), do: catalog(Enum.take(entries, count))

  defp fit(entries, lower, upper) do
    count = div(lower + upper + 1, 2)

    if CanonicalJSON.encoded_size(catalog(Enum.take(entries, count))) <= @maximum_bytes,
      do: fit(entries, count, upper),
      else: fit(entries, lower, count - 1)
  end

  defp catalog(entries) do
    aliases =
      for {name, "alias:" <> target} <- entries,
          valid_name?(target),
          into: %{},
          do: {name, target}

    %{"names" => Enum.map(entries, &elem(&1, 0)), "aliases" => aliases, "truncated" => false}
  end

  defp valid_name?(value), do: is_binary(value) and Regex.match?(@name, value)
end
