defmodule Ryker.Text do
  @moduledoc """
  Measuring and cutting text in the unit its limit counts.

  Slack, GitHub and the database enforce their limits in bytes, so a value cut
  to fit one is cut in bytes. A cut counted in characters and checked in bytes
  failed on any multi-byte text and on the "…" it added: a task card stopped
  refreshing on a long check reason (2026-10-04 review). The cut never splits a
  character.

  A limit in characters is JSON Schema's `maxLength` or PostgreSQL's
  `char_length`, and both count code points, not what a reader sees as one
  character: a flag is two, an accent typed after its letter makes two.
  """

  @ellipsis "…"

  @doc "`text` within `max_bytes`, ending in \"…\" when it had to be cut."
  @spec cut(String.t(), pos_integer()) :: String.t()
  def cut(text, max_bytes)
      when is_binary(text) and is_integer(max_bytes) and max_bytes >= byte_size(@ellipsis) do
    if byte_size(text) <= max_bytes,
      do: text,
      else: String.byte_slice(text, 0, max_bytes - byte_size(@ellipsis)) <> @ellipsis
  end

  @doc """
  `text` within `count` characters as a reader sees them (graphemes), ending
  in "…" when it had to be cut: a line shown in a narrow place, where nothing
  counts the bytes. A limit something enforces is cut in its own unit
  (`cut/2`, `characters/2`).
  """
  @spec shorten(String.t(), pos_integer()) :: String.t()
  def shorten(text, count) when is_binary(text) and is_integer(count) and count > 0 do
    {prefix, rest} = String.split_at(text, count - 1)

    case String.next_grapheme_size(rest) do
      nil -> text
      {_size, ""} -> text
      _more -> prefix <> @ellipsis
    end
  end

  @doc """
  `text` within `count` characters as a reader sees them (graphemes), cut back
  to its last whole word and ending in "…" when it had to be cut: a quote or a
  list row, where a word cut in half reads as a typo. A word longer than the
  whole limit is cut where the limit falls.
  """
  @spec shorten_to_word(String.t(), pos_integer()) :: String.t()
  def shorten_to_word(text, count) when is_binary(text) and is_integer(count) and count > 0 do
    case String.split_at(text, count) do
      {_whole, ""} -> text
      {prefix, _rest} -> String.replace(prefix, ~r/\s+\S*\z/u, "") <> @ellipsis
    end
  end

  @doc """
  The start of `text` within `max_bytes`, never splitting what a reader sees as
  one character, and with nothing added.
  """
  @spec bytes(String.t(), non_neg_integer()) :: String.t()
  def bytes(text, max_bytes) when is_binary(text) and is_integer(max_bytes) and max_bytes >= 0 do
    prefix(text, max_bytes, &byte_size/1)
  end

  @doc """
  How many characters `text` has as JSON Schema's `maxLength` and PostgreSQL's
  `char_length` count them: code points.
  """
  @spec char_length(String.t()) :: non_neg_integer()
  def char_length(text) when is_binary(text), do: count_codepoints(text, 0)

  defp count_codepoints(<<_::utf8, rest::binary>>, count), do: count_codepoints(rest, count + 1)
  # String.codepoints/1 treats each malformed byte as one character.
  defp count_codepoints(<<_, rest::binary>>, count), do: count_codepoints(rest, count + 1)
  defp count_codepoints("", count), do: count

  @doc """
  The start of `text` within `count` characters as PostgreSQL's `char_length`
  counts them (code points), never splitting what a reader sees as one
  character.
  """
  @spec characters(String.t(), non_neg_integer()) :: String.t()
  def characters(text, count) when is_binary(text) and is_integer(count) and count >= 0 do
    prefix(text, count, &char_length/1)
  end

  # The byte count bounds both measures.
  defp prefix(text, limit, _measure) when byte_size(text) <= limit, do: text

  defp prefix(text, limit, measure) do
    kept = prefix_bytes(text, limit, measure, 0)
    # A retained preview must not keep a large source binary alive.
    text |> binary_part(0, kept) |> :binary.copy()
  end

  defp prefix_bytes("", _remaining, _measure, kept), do: kept
  defp prefix_bytes(_text, 0, _measure, kept), do: kept

  defp prefix_bytes(text, remaining, measure, kept) do
    {grapheme, rest} = String.next_grapheme(text)
    cost = measure.(grapheme)

    if cost <= remaining,
      do: prefix_bytes(rest, remaining - cost, measure, kept + byte_size(grapheme)),
      else: kept
  end
end
