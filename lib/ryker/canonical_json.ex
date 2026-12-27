defmodule Ryker.CanonicalJSON do
  @moduledoc """
  Produces one stable JSON representation for durable identities.

  Stable encoding lets a retry prove it is the same command without exposing a
  caller-supplied idempotency token.
  """
  alias Ryker.Crypto

  @doc """
  The SHA-256, in lowercase hex, of `value`'s canonical JSON (`encode!/1`);
  raises for a value canonical JSON cannot hold.
  """
  @spec digest(Jason.Encoder.t()) :: String.t()
  def digest(value) do
    value
    |> encode_iodata!(&jsonb_string?/1)
    |> Crypto.sha256_hex()
  end

  @doc """
  SHA-256 over the sorted-key JSON representation used by Go's encoding/json.

  Go writes the float 1.0 as `1` where Jason writes `1.0` (2026-10-04 review),
  so each float is written here as Go writes it. Refusing floats instead
  stopped every Work turn of a task whose webhook JSON held one (2026-10-09).
  """
  @spec worker_digest(Jason.Encoder.t()) :: String.t()
  def worker_digest(value), do: value |> worker_encode!() |> Crypto.sha256_hex()

  @doc """
  `value` as the worker holds it: the bytes `worker_digest/1` hashes, which
  are the bytes a worker puts in a prompt when it quotes the value.
  """
  @spec worker_encode!(Jason.Encoder.t()) :: String.t()
  def worker_encode!(value) do
    case order(value, [], &jsonb_string?/1) do
      {:ok, ordered} ->
        ordered
        |> go_floats()
        |> Jason.encode!()
        |> String.replace("&", "\\u0026")
        |> String.replace("<", "\\u003c")
        |> String.replace(">", "\\u003e")
        |> String.replace(<<0x2028::utf8>>, "\\u2028")
        |> String.replace(<<0x2029::utf8>>, "\\u2029")

      {:error, reason} ->
        raise ArgumentError, format_error(reason)
    end
  end

  defp go_floats(%Jason.OrderedObject{values: values} = object),
    do: %{object | values: Enum.map(values, fn {key, value} -> {key, go_floats(value)} end)}

  defp go_floats(values) when is_list(values), do: Enum.map(values, &go_floats/1)
  defp go_floats(value) when is_float(value), do: Jason.Fragment.new(go_float(value))
  defp go_floats(value), do: value

  # Go writes a float as ECMAScript does: its shortest digits that read back as
  # the same float, positional from 1e-6 up to 1e21 and with an exponent
  # (`1e-7`, `1.5e+21`) outside that, and a negative zero as `-0`.
  defp go_float(float) when float == 0.0 do
    <<sign::1, _rest::63>> = <<float::float>>
    if sign == 1, do: "-0", else: "0"
  end

  defp go_float(float) do
    {digits, exponent} = shortest_digits(abs(float))
    count = byte_size(digits)

    text =
      cond do
        count <= exponent and exponent <= 21 ->
          digits <> String.duplicate("0", exponent - count)

        exponent > 0 and exponent <= 21 ->
          binary_part(digits, 0, exponent) <>
            "." <> binary_part(digits, exponent, count - exponent)

        exponent > -6 and exponent <= 0 ->
          "0." <> String.duplicate("0", -exponent) <> digits

        true ->
          scientific(digits, exponent - 1)
      end

    if float < 0, do: "-" <> text, else: text
  end

  # The float as 0.`digits` x 10^exponent, `digits` with no leading or
  # trailing zero, from Erlang's shortest round-trip text ("1.25e-7").
  defp shortest_digits(float) do
    {mantissa, power} =
      case String.split(:erlang.float_to_binary(float, [:short]), "e") do
        [mantissa, power] -> {mantissa, String.to_integer(power)}
        [mantissa] -> {mantissa, 0}
      end

    [whole, fraction] = String.split(mantissa, ".")
    all = whole <> fraction
    trimmed = String.trim_leading(all, "0")
    leading = byte_size(all) - byte_size(trimmed)
    {String.trim_trailing(trimmed, "0"), byte_size(whole) + power - leading}
  end

  defp scientific(<<first::binary-size(1)>>, power), do: first <> "e" <> signed(power)

  defp scientific(<<first::binary-size(1), rest::binary>>, power),
    do: first <> "." <> rest <> "e" <> signed(power)

  defp signed(power) when power < 0, do: Integer.to_string(power)
  defp signed(power), do: "+" <> Integer.to_string(power)

  @truncation_marker "...<truncated>..."

  @doc """
  `value` itself when its encoding fits in `maximum` bytes, else the head and
  tail of that encoding around a marker, with its size and digest.

  A briefing keeps a long record this way and the record's check rebuilds the
  same preview to compare, so both use this one function: the rule was copied
  three times, and a drift would have marked every briefing with a long record
  stale (2026-10-04 review). The slices drop a character they would split, so
  a preview can be a few bytes short; the digest is its identity.
  """
  @spec bounded(term(), pos_integer()) :: term()
  def bounded(nil, _maximum), do: nil

  def bounded(value, maximum) do
    encoded = encode!(value)

    if byte_size(encoded) <= maximum do
      value
    else
      available = maximum - byte_size(@truncation_marker)
      head_bytes = div(available, 2)
      tail_bytes = available - head_bytes

      %{
        "json_preview" =>
          String.byte_slice(encoded, 0, head_bytes) <>
            @truncation_marker <> String.byte_slice(encoded, -tail_bytes, tail_bytes),
        "original_bytes" => byte_size(encoded),
        "sha256" => Crypto.sha256_hex(encoded),
        "truncated" => true
      }
    end
  end

  @doc """
  `value` as canonical JSON: keys sorted, one spelling for each value. Raises
  for a duplicate or non-string key, or a value JSON cannot hold.
  """
  @spec encode!(Jason.Encoder.t()) :: String.t()
  def encode!(value), do: value |> encode_iodata!(&jsonb_string?/1) |> IO.iodata_to_binary()

  @doc """
  Canonical JSON bytes for wire evidence. JSON escapes U+0000, which may occur in
  a command's output even though PostgreSQL cannot store it in a JSONB string.
  All previously storable values retain exactly the same bytes and digest.
  """
  @spec wire_encode!(Jason.Encoder.t()) :: binary()
  def wire_encode!(value), do: value |> encode_iodata!(&String.valid?/1) |> IO.iodata_to_binary()

  defp encode_iodata!(value, valid_string?) do
    case encode_iodata(value, valid_string?) do
      {:ok, encoded} -> encoded
      {:error, reason} -> raise ArgumentError, format_error(reason)
    end
  end

  @doc "The number of bytes in this value’s canonical JSON representation."
  def encoded_size(value), do: value |> encode_iodata!(&jsonb_string?/1) |> IO.iodata_length()

  @doc """
  Whether `value` encodes as canonical JSON within `max_bytes` when given:
  `:ok`, `{:error, {:too_large, bytes, max_bytes}}`, or `{:error, reason}`
  naming the key or value that cannot be encoded.
  """
  @spec validate(term(), keyword()) :: :ok | {:error, term()}
  def validate(value, options \\ []) do
    max_bytes = Keyword.get(options, :max_bytes)

    with {:ok, encoded} <- encode_iodata(value, &jsonb_string?/1) do
      within_limit(encoded, max_bytes)
    end
  end

  @doc "Encode once when the caller needs both validation and the canonical bytes."
  @spec encode(term(), keyword()) :: {:ok, binary()} | {:error, term()}
  def encode(value, options \\ []) do
    with {:ok, encoded} <- encode_iodata(value, &jsonb_string?/1),
         :ok <- within_limit(encoded, Keyword.get(options, :max_bytes)) do
      {:ok, IO.iodata_to_binary(encoded)}
    end
  end

  defp encode_iodata(value, valid_string?) do
    with {:ok, ordered} <- order(value, [], valid_string?),
         {:ok, encoded} <- Jason.encode_to_iodata(ordered) do
      {:ok, encoded}
    else
      {:error, %Jason.EncodeError{} = error} ->
        {:error, {:encoding_failed, Exception.message(error)}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Keep the path as a stack. Only an error needs its text.
  defp order(%{} = value, path, valid_string?) do
    keys = Map.keys(value)

    case Enum.find(keys, &invalid_object_key?(&1, valid_string?)) do
      nil ->
        with {:ok, sorted} <- sorted_keys(keys, path) do
          order_entries(sorted, value, path, valid_string?, [])
        end

      invalid_key ->
        {:error, {:invalid_json_key, format_path(path), kind(invalid_key)}}
    end
  end

  defp order(value, path, valid_string?) when is_list(value),
    do: order_list(value, path, valid_string?, 0, [])

  defp order(value, path, valid_string?) when is_binary(value) do
    if valid_string?.(value),
      do: {:ok, value},
      else: {:error, {:invalid_json_value, format_path(path), kind(value)}}
  end

  defp order(value, _path, _valid_string?)
       when is_integer(value) or is_float(value) or is_boolean(value) or is_nil(value),
       do: {:ok, value}

  defp order(value, path, _valid_string?),
    do: {:error, {:invalid_json_value, format_path(path), kind(value)}}

  # An error says what kind of value it refused, never the value: one carried
  # it, and the raised message printed it, so a secret with a NUL byte or
  # invalid UTF-8 in it reached the logs whole (2026-10-04 review).
  defp kind(value) when is_binary(value),
    do: if(String.valid?(value), do: :string_with_nul, else: :invalid_utf8)

  defp kind(value) when is_atom(value), do: :atom
  defp kind(value) when is_tuple(value), do: :tuple
  defp kind(value) when is_pid(value), do: :pid
  defp kind(value) when is_reference(value), do: :reference
  defp kind(value) when is_function(value), do: :function
  defp kind(_value), do: :unsupported

  defp order_list([], _path, _valid_string?, _index, values), do: {:ok, Enum.reverse(values)}

  defp order_list([head | tail], path, valid_string?, index, values) do
    with {:ok, item} <- order(head, [index | path], valid_string?) do
      order_list(tail, path, valid_string?, index + 1, [item | values])
    end
  end

  # A map already has unique keys. Only an atom can collide with a string
  # in its JSON spelling. Report that collision before rejecting the atom.
  defp sorted_keys(keys, path) do
    if Enum.any?(keys, &is_atom/1) do
      counts = Enum.frequencies_by(keys, &to_string/1)
      duplicate = Enum.find(counts, fn {_key, count} -> count > 1 end)

      case duplicate do
        nil -> {:ok, Enum.sort_by(keys, &to_string/1)}
        {key, _count} -> {:error, {:duplicate_key, format_path(path), key}}
      end
    else
      {:ok, Enum.sort(keys)}
    end
  end

  defp order_entries([], _map, _path, _valid_string?, values),
    do: {:ok, values |> Enum.reverse() |> Jason.OrderedObject.new()}

  defp order_entries([key | rest], map, path, valid_string?, values) when is_binary(key) do
    with {:ok, item} <- order(Map.fetch!(map, key), [key | path], valid_string?) do
      order_entries(rest, map, path, valid_string?, [{key, item} | values])
    end
  end

  defp order_entries([key | _rest], _map, path, _valid_string?, _values),
    do: {:error, {:invalid_json_key, format_path(path), kind(key)}}

  defp format_path(path) do
    "$" <>
      Enum.map_join(Enum.reverse(path), fn
        index when is_integer(index) -> "[#{index}]"
        key -> "." <> key
      end)
  end

  defp invalid_object_key?(key, valid_string?) when is_binary(key), do: not valid_string?.(key)
  defp invalid_object_key?(key, _valid_string?) when is_atom(key), do: false
  defp invalid_object_key?(_key, _valid_string?), do: true

  defp jsonb_string?(value) do
    String.valid?(value) and :binary.match(value, <<0>>) == :nomatch
  end

  defp within_limit(_encoded, nil), do: :ok

  defp within_limit(encoded, max_bytes) do
    bytes = IO.iodata_length(encoded)
    if bytes <= max_bytes, do: :ok, else: {:error, {:too_large, bytes, max_bytes}}
  end

  defp format_error({:duplicate_key, path, key}),
    do: "duplicate JSON key #{inspect(key)} at #{path}"

  defp format_error({:invalid_json_key, path, kind}),
    do: "invalid JSON key (#{described(kind)}) at #{path}"

  defp format_error({:invalid_json_value, path, kind}),
    do: "invalid JSON value (#{described(kind)}) at #{path}"

  defp format_error({:encoding_failed, message}), do: "JSON encoding failed: #{message}"

  defp described(:string_with_nul), do: "a string with a NUL byte"
  defp described(:invalid_utf8), do: "a string that is not UTF-8"
  defp described(:atom), do: "an atom"
  defp described(:unsupported), do: "a value JSON has no form for"
  defp described(kind), do: "a #{kind}"
end
