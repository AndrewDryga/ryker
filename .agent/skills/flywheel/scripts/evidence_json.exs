defmodule Ryker.FlywheelEvidence.JSONBytes do
  @moduledoc """
  The byte format of saved evidence versions, page cursors and size limits.
  Old runs used sorted JSON keys and Python's shortest decimal representation.
  Changing those bytes would make unchanged evidence appear new on the next page.
  """

  def sha256(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
  def digest(value), do: value |> encode(:compact) |> sha256()
  def size(value), do: value |> encode(:spaced) |> IO.iodata_length()
  def text(value, format), do: value |> encode(format) |> IO.iodata_to_binary()

  defp encode(value, format) when is_map(value) do
    colon = if format == :spaced, do: ": ", else: ":"

    entries =
      for {key, item} <- Enum.sort(value), do: [encode(key, format), colon, encode(item, format)]

    ["{", Enum.intersperse(entries, comma(format)), "}"]
  end

  defp encode(value, format) when is_list(value) do
    ["[", Enum.map_intersperse(value, comma(format), &encode(&1, format)), "]"]
  end

  defp encode(value, format) when is_binary(value) do
    data =
      if format == :compact,
        do: :json.encode_binary(value),
        else: :json.encode_binary_escape_all(value)

    # Match whole JSON escapes, including a pair of escaped backslashes. A
    # literal backslash followed by "u00AB" is ordinary source text.
    Regex.replace(~r/\\(?:u[0-9A-Fa-f]{4}|.)|\x7F/, IO.iodata_to_binary(data), fn
      "\\u" <> hex -> "\\u" <> String.downcase(hex)
      <<127>> when format != :compact -> "\\u007f"
      other -> other
    end)
  end

  defp encode(value, _) when is_float(value) do
    text = Float.to_string(value)

    if value == 0.0 do
      text
    else
      sign = if value < 0, do: "-", else: ""
      [mantissa | power] = text |> String.trim_leading("-") |> String.split("e")
      [whole, fraction] = String.split(mantissa, ".")
      all = whole <> fraction
      nonzero = String.trim_leading(all, "0")
      digits = String.trim_trailing(nonzero, "0")

      exponent =
        byte_size(whole) - (byte_size(all) - byte_size(nonzero)) - 1 +
          String.to_integer(List.first(power) || "0")

      point = exponent + 1

      cond do
        exponent < -4 or exponent >= 16 ->
          <<first, rest::binary>> = digits

          [
            sign,
            first,
            if(rest == "", do: "", else: [".", rest]),
            "e",
            if(exponent < 0, do: "-", else: "+"),
            String.pad_leading(Integer.to_string(abs(exponent)), 2, "0")
          ]

        point <= 0 ->
          [sign, "0.", String.duplicate("0", -point), digits]

        point >= byte_size(digits) ->
          [sign, String.pad_trailing(digits, point, "0"), ".0"]

        true ->
          [
            sign,
            binary_part(digits, 0, point),
            ".",
            binary_part(digits, point, byte_size(digits) - point)
          ]
      end
    end
  end

  defp encode(value, _format), do: JSON.encode!(value)
  defp comma(:spaced), do: ", "
  defp comma(_format), do: ","
end
