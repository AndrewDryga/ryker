defmodule Ryker.GitHub.Payload do
  @moduledoc """
  A GitHub webhook payload cut to fit the input it becomes.

  GitHub attaches every repository, user and app object's API links, about
  forty to a repository, and no reader follows them. A comment also carries
  the whole pull request it was left on, description included. Past 40,000
  bytes the router refused such a delivery for good, so a comment on a pull
  request with a long description never reached Ryker (2026-10-04 review).
  The API links go first, and a push's lists of the files each commit
  touched; then the longest text is cut until the payload fits. The same
  payload is always cut the same way.
  """
  alias Ryker.{CanonicalJSON, GitHub, Text}

  # Text this short is left whole; a payload that still does not fit is refused.
  @shortest_cut 1_024

  @spec fit(map(), pos_integer()) :: {:ok, map()} | {:error, :too_large}
  def fit(payload, budget) when is_map(payload) and is_integer(budget) and budget > 0,
    do: payload |> without_file_lists() |> without_api_links() |> cut_to(budget)

  defp without_api_links(%{} = map) do
    for {key, value} <- map, not api_link?(key, value), into: %{} do
      {key, without_api_links(value)}
    end
  end

  defp without_api_links(list) when is_list(list), do: Enum.map(list, &without_api_links/1)
  defp without_api_links(value), do: value

  defp api_link?(key, value) when is_binary(key) and is_binary(value) do
    (key == "url" or String.ends_with?(key, "_url")) and
      String.starts_with?(value, GitHub.api_url())
  end

  defp api_link?(_key, _value), do: false

  # No reader looks at the files a push's commits touched. A push that touched
  # a few thousand files is all short paths, which cutting text never fits, and
  # GitHub does not send a refused delivery again.
  defp without_file_lists(payload) do
    payload
    |> Map.replace_lazy("head_commit", &without_files/1)
    |> Map.replace_lazy("commits", fn
      commits when is_list(commits) -> Enum.map(commits, &without_files/1)
      other -> other
    end)
  end

  defp without_files(%{} = commit), do: Map.drop(commit, ~w(added modified removed))
  defp without_files(other), do: other

  # A cut either covers the excess or reaches the minimum. Escaping can
  # only increase the savings, so no field ever needs a second cut.
  defp cut_to(payload, budget) do
    excess = CanonicalJSON.encoded_size(payload) - budget

    if excess > 0,
      do: fit_texts(long_texts(payload, []), payload, budget, excess),
      else: {:ok, payload}
  end

  # Cutting at a UTF-8 boundary can save at most three more bytes. If even
  # these strings alone cannot fit, avoid rebuilding the list for every cut.
  defp fit_texts(texts, _payload, budget, _excess)
       when length(texts) * (@shortest_cut - 3) > budget,
       do: {:error, :too_large}

  defp fit_texts(texts, payload, _budget, excess) do
    texts
    |> Enum.sort_by(fn {_path, text} -> byte_size(text) end, :desc)
    |> cut_texts(payload, excess)
  end

  defp cut_texts(_texts, payload, excess) when excess <= 0, do: {:ok, payload}
  defp cut_texts([], _payload, _excess), do: {:error, :too_large}

  defp cut_texts([{path, text} | rest], payload, excess) do
    cut = Text.cut(text, max(@shortest_cut, byte_size(text) - excess))
    saved = CanonicalJSON.encoded_size(text) - CanonicalJSON.encoded_size(cut)
    cut_texts(rest, put_in(payload, Enum.reverse(path), cut), excess - saved)
  end

  # Stable size ties follow the original key and array order.
  defp long_texts(%{} = map, path) do
    map
    |> Enum.sort()
    |> Enum.flat_map(fn {key, value} -> long_texts(value, [Access.key(key) | path]) end)
  end

  defp long_texts(list, path) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.flat_map(fn {value, index} -> long_texts(value, [Access.at(index) | path]) end)
  end

  defp long_texts(text, path) when is_binary(text) and byte_size(text) > @shortest_cut,
    do: [{path, text}]

  defp long_texts(_value, _path), do: []
end
