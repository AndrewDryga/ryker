defmodule Ryker.InspectionRedactor do
  @moduledoc "Sanitized inspection artifacts. Original bytes never cross the browser boundary."
  alias Ryker.CanonicalJSON
  alias Ryker.Config
  alias Ryker.Crypto
  alias Ryker.InspectionRedactor.Container

  @marker "[redacted]"
  @withheld "[partial structured content withheld]"
  @secret_key ~r/(?:^|[_-])(?:authorization|cookie|password|passwd|secret|secrets|token|api[_-]?key|private[_-]?key|checkpoint[_-]?key|signing[_-]?key|userinfo|credential|credentials)(?:$|[_-])/i
  @maximum_source_bytes 2 * 1_024 * 1_024
  @secrets_memo {__MODULE__, :configured_secrets}

  @doc """
  A retained value as the console may show it: `%{state, text, sha256, bytes,
  redacted, truncated}`. Configured secrets and credential-shaped keys are
  redacted from `text`; a body nobody opened (`disclosed: false`) is
  collapsed unread; text past `max_bytes` (512 KiB) is cut, and a source past
  2 MiB is not read at all. A nil value is `:expired` or `:not_recorded`.
  """
  def artifact(value, options \\ [])

  def artifact(nil, options) do
    %{
      state: if(options[:expired], do: :expired, else: :not_recorded),
      text: nil,
      sha256: nil,
      bytes: nil,
      redacted: false,
      truncated: false
    }
  end

  def artifact(value, options) do
    original = if is_binary(value), do: value, else: CanonicalJSON.wire_encode!(value)
    base = %{state: :retained, sha256: Crypto.sha256_hex(original), bytes: byte_size(original)}

    cond do
      collapsed?(Keyword.get(options, :disclosed, true), base.bytes) ->
        # Nobody has opened this body, so nothing sanitizes, re-encodes or
        # renders it. Collapsing the rendered HTML alone still paid for every
        # byte of every unopened artifact on every refresh.
        Map.merge(base, %{
          state: :collapsed,
          text: nil,
          redacted: false,
          truncated: false
        })

      byte_size(original) > @maximum_source_bytes ->
        Map.merge(base, %{
          text: "Artifact exceeds the inspection safety bound.",
          redacted: false,
          truncated: true
        })

      true ->
        disclosed_artifact(value, original, base, options)
    end
  end

  # Short items can be displayed immediately while a long, closed source keeps
  # only its fingerprint and size. Both use the same immutable bytes.
  defp collapsed?(false, _bytes), do: true
  defp collapsed?({:up_to, limit}, bytes) when is_integer(limit), do: bytes > limit
  defp collapsed?(_open, _bytes), do: false

  defp disclosed_artifact(value, original, base, options) do
    secrets = Keyword.get_lazy(options, :secrets, &configured_secrets/0)
    # A prompt is read in the order it was sent, so removing a secret changes
    # only the secret. Other documents are re-encoded as maps.
    protected = Container.protect(value)

    document =
      if options[:preserve_format], do: decode_ordered(protected), else: decode(protected)

    sanitized = sanitize(document, secrets, 0)
    changed? = protected != value or sanitized != document

    text =
      cond do
        options[:preserve_format] && not changed? && unique_keys?(original) ->
          original

        is_binary(sanitized) ->
          sanitized

        true ->
          Jason.encode!(sanitized, pretty: true)
      end

    # A plain command output can contain NUL. Render it after redaction and
    # before bounding the displayed bytes. Its fingerprint still covers the source.
    text = String.replace(text, <<0>>, "␀")
    maximum = Keyword.get(options, :max_bytes, 512 * 1_024)
    truncated = byte_size(text) > maximum
    text = if truncated, do: utf8_prefix(text, maximum) <> "\n[display truncated]", else: text

    Map.merge(base, %{
      text: text,
      redacted: changed?,
      truncated: truncated
    })
  end

  @doc """
  A retained JSON document as a map, redacted the way `artifact/2` redacts it.

  Anything that is not a readable object after redaction, including an absent
  or expired value, is an empty map: a page reads its fields and shows what
  is there rather than failing on what is not.
  """
  @spec document(term(), [String.t()]) :: map()
  def document(value, secrets) do
    case Jason.decode(artifact(value, secrets: secrets).text || "{}") do
      {:ok, %{} = document} -> document
      _unreadable -> %{}
    end
  end

  @doc """
  A value with what `artifact/2` withholds removed, returned as the value
  itself rather than display text: a key that names a credential keeps only
  the marker, a `secrets` value is replaced wherever it appears, and tokens,
  private keys and the query of every link are scrubbed from text. A string
  holding JSON is redacted as the document it holds and encoded again.
  """
  @spec redact(term(), [String.t()]) :: term()
  def redact(value, secrets) when is_list(secrets),
    do: value |> Container.protect() |> sanitize(secrets, 0)

  @doc "Protects a worker display copy using the run identity in the same tool event."
  def tool_display(payload), do: Container.protect_display(payload)

  @doc "Protects diagnostic output before it can reach the model or the worker journal."
  def tool_result(result) do
    result |> Container.protect() |> sanitize({:tool, configured_secrets()}, 0)
  end

  @doc "Whether a proposed memory contains credential material. Ordinary source links may be retained."
  @spec contains_credentials?(term()) :: boolean()
  def contains_credentials?(value), do: contains_credentials?(value, configured_secrets())

  defp contains_credentials?(value, secrets) when is_map(value) do
    Enum.any?(value, fn {key, nested} ->
      sensitive?(key) or contains_credentials?(to_string(key), secrets) or
        contains_credentials?(nested, secrets)
    end)
  end

  defp contains_credentials?(values, secrets) when is_list(values),
    do: Enum.any?(values, &contains_credentials?(&1, secrets))

  defp contains_credentials?(text, secrets) when is_binary(text) do
    replace_secret_values(text, secrets) != text or scrub_credentials(text) != text or
      Regex.match?(
        ~r{https?://(?:hooks\.slack\.com/services/|(?:[a-z0-9-]+\.)?discord(?:app)?\.com/api/webhooks/)\S+}i,
        text
      ) or
      Regex.match?(
        ~r/[?&](?:x-amz-signature|x-goog-signature|signature|sig|access_token)=[^&\s]+/i,
        text
      ) or
      Regex.match?(~r/\b[a-zA-Z][a-zA-Z0-9+.-]*:\/\/[^\s\/@:]+:[^\s\/@]+@/, text)
  end

  defp contains_credentials?(_other, _secrets), do: false

  @doc """
  The secret values in the application's configuration and the credentials
  the runtime last read, longest first and at least 8 bytes each: what an
  inspection artifact redacts. Within `with_configured_secrets/1` they are
  worked out once.
  """
  def configured_secrets do
    case Process.get(@secrets_memo) do
      nil -> collect_configured_secrets()
      secrets -> secrets
    end
  end

  @doc """
  Every configured secret and the value of every saved credential read from
  the database now, longest first: what a copy that outlives its source
  redacts (training examples, an analysis's evidence). The values the runtime
  last read can miss a credential saved since.
  """
  @spec current_secrets() :: [String.t()]
  def current_secrets do
    (configured_secrets() ++
       Enum.filter(Ryker.Credentials.redaction_values(), &(byte_size(&1) >= 8)))
    |> Enum.uniq()
    |> Enum.sort_by(&byte_size/1, :desc)
  end

  @doc """
  Runs `fun` with the configured secrets worked out once, for every artifact
  it builds. Each artifact asked again, and each time walked the whole
  application environment: 182 times for one timeline, 1.4 of its 1.6
  seconds (2026-10-04). Nothing a page read shows changes the configuration
  within the read.
  """
  @spec with_configured_secrets((-> result)) :: result when result: term()
  def with_configured_secrets(fun) do
    case Process.get(@secrets_memo) do
      nil ->
        # A read's memo of the configured secrets; it ends with the read.
        # credo:disable-for-next-line Ryker.Checks.NoProcessDictionary
        Process.put(@secrets_memo, collect_configured_secrets())

        try do
          fun.()
        after
          Process.delete(@secrets_memo)
        end

      _secrets ->
        fun.()
    end
  end

  # The configuration's own secrets and the value of every saved credential,
  # which the configuration no longer carries, as the runtime last read them.
  defp collect_configured_secrets do
    (bootstrap_key_values() ++
       secret_values(Config.get_all_env()) ++
       Ryker.Credentials.remembered_redaction_values())
    |> Enum.filter(&(byte_size(&1) >= 8))
    |> Enum.uniq()
    |> Enum.sort_by(&byte_size/1, :desc)
  end

  # The runtime seals decoded keys, while a container inspection can quote the encoded form.
  defp bootstrap_key_values do
    for name <- ~w(RYKER_CHECKPOINT_KEY RYKER_CREDENTIAL_KEY),
        value = System.get_env(name),
        is_binary(value),
        do: value
  end

  @doc """
  Internal — every secret in a configuration value: what a `Ryker.Secret`
  holds and what sits under a key that names a credential.
  `configured_secrets/0` collects them; the module's tests read it directly.
  """
  def secret_values(value), do: secret_values(value, false)

  defp secret_values(%Ryker.Secret{value: value}, _inherited), do: secret_values(value, true)

  defp secret_values(value, inherited) when is_struct(value),
    do: secret_values(Map.from_struct(value), inherited)

  defp secret_values(value, inherited) when is_map(value),
    do: Enum.flat_map(value, &secret_values(&1, inherited))

  defp secret_values({key, value}, inherited),
    do: secret_values(value, inherited or sensitive?(key))

  defp secret_values(value, inherited) when is_list(value),
    do: Enum.flat_map(value, &secret_values(&1, inherited))

  defp secret_values(value, true) when is_binary(value), do: [value]
  defp secret_values(_value, _inherited), do: []

  defp sanitize(_value, _secrets, depth) when depth > 32, do: "[inspection depth limit]"

  # A provider-cut JSON string cannot be safely inspected as a structured document.
  defp sanitize(%{"truncated" => true, "preview" => _} = value, secrets, depth) do
    value
    |> Map.delete("preview")
    |> sanitize(secrets, depth)
    |> Map.put("preview", @withheld)
  end

  # A prompt's object, member by member in the order it was sent, by the rules
  # a map follows.
  defp sanitize(%Jason.OrderedObject{values: values}, secrets, depth) do
    withheld? = {"truncated", true} in values and List.keymember?(values, "preview", 0)

    %Jason.OrderedObject{
      values:
        Enum.map(values, fn
          {"preview", _preview} when withheld? ->
            {"preview", @withheld}

          {key, nested} ->
            {scrub(key, secrets),
             if(sensitive?(key), do: @marker, else: sanitize(nested, secrets, depth + 1))}
        end)
    }
  end

  defp sanitize(value, secrets, depth) when is_map(value) do
    Map.new(value, fn {key, nested} ->
      {scrub(to_string(key), secrets),
       if(sensitive?(key), do: @marker, else: sanitize(nested, secrets, depth + 1))}
    end)
  end

  defp sanitize(value, secrets, depth) when is_list(value),
    do: Enum.map(value, &sanitize(&1, secrets, depth + 1))

  # Older workers can quote structured JSON more than once. Preserve the original
  # text and spacing when no protected field inside the document changed.
  defp sanitize(text, {:tool, _secrets} = policy, depth) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, value} when is_list(value) or is_map(value) or is_binary(value) ->
        safe = sanitize(value, policy, depth + 1)
        if safe == value and unique_keys?(text), do: text, else: Jason.encode!(safe)

      _plain ->
        scrub(text, policy)
    end
  end

  defp sanitize(value, secrets, depth) when is_binary(value) do
    case decode(value) do
      decoded when is_map(decoded) or is_list(decoded) ->
        decoded |> sanitize(secrets, depth + 1) |> Jason.encode!()

      _text ->
        scrub(value, secrets)
    end
  end

  defp sanitize(value, _secrets, _depth), do: value

  defp decode(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, parsed} when is_map(parsed) or is_list(parsed) -> parsed
      _other -> value
    end
  end

  defp decode(value), do: value

  defp decode_ordered(value) when is_binary(value) do
    case Jason.decode(value, objects: :ordered_objects) do
      {:ok, parsed} when is_map(parsed) or is_list(parsed) -> parsed
      _other -> value
    end
  end

  defp decode_ordered(value), do: value

  defp unique_keys?(text) do
    case Jason.decode(text, objects: :ordered_objects) do
      {:ok, value} -> unique_object?(value)
      _ -> true
    end
  end

  defp unique_object?(%Jason.OrderedObject{values: values}) do
    keys = Enum.map(values, &elem(&1, 0))

    length(keys) == MapSet.size(MapSet.new(keys)) &&
      Enum.all?(values, &unique_object?(elem(&1, 1)))
  end

  defp unique_object?(values) when is_list(values), do: Enum.all?(values, &unique_object?/1)
  defp unique_object?(_), do: true

  defp sensitive?(key) when is_atom(key) or is_binary(key) do
    snake_case = key |> to_string() |> String.replace(~r/([a-z0-9])([A-Z])/, "\\1_\\2")
    snake_case == "source_excerpt" or Regex.match?(@secret_key, snake_case)
  end

  defp sensitive?(_key), do: false

  # An MCP result can contain a usable continuation or receipt URL. Strip its
  # query only when it carries credentials; ordinary URLs keep their semantics.
  defp scrub(value, {:tool, secrets}) do
    if contains_credentials?(value, secrets), do: scrub(value, secrets), else: value
  end

  defp scrub(value, secrets),
    do: value |> replace_secret_values(secrets) |> scrub_urls() |> scrub_credentials()

  defp replace_secret_values(value, secrets) do
    Enum.reduce(secrets, value, fn secret, text ->
      if is_binary(secret) and secret != "",
        do: String.replace(text, secret, @marker),
        else: text
    end)
  end

  defp scrub_credentials(value) do
    value
    |> String.replace(
      ~r/-----BEGIN (?:[A-Z ]+ )?PRIVATE KEY-----.*?-----END (?:[A-Z ]+ )?PRIVATE KEY-----/s,
      @marker
    )
    |> String.replace(~r/(?i)\bBearer\s+[A-Za-z0-9._~+\/-]+/, "Bearer [redacted]")
    |> scrub_basic()
    |> String.replace(
      ~r/\b(?:xox[baprs]-|xapp-|xoxe[.-]|gh[pousr]_|github_pat_|sk-|[sr]k_(?:live|test)_|glpat-)[A-Za-z0-9_-]+/,
      @marker
    )
    |> String.replace(~r/\b(?:AKIA[0-9A-Z]{16}\b|AIza[0-9A-Za-z_-]{35})/, @marker)
    |> String.replace(
      ~r/(?i)\b((?:[a-zA-Z][a-zA-Z0-9]*[_-])*(?:password|passwd|token|secret|api[_-]?key|checkpoint[_-]?key|credential[_-]?key|private[_-]?key|signing[_-]?key))["']?\s*[:=]\s*(?:"[^"\n]*"|'[^'\n]*'|[^\s,;]+)/,
      "\\1=[redacted]"
    )
  end

  # Basic authorization is base64 of user:password; a word after "Basic"
  # that does not decode to that is prose.
  defp scrub_basic(value) do
    Regex.replace(~r/\bBasic\s+([A-Za-z0-9+\/]{4,}={0,2})/, value, fn match, encoded ->
      if credential_pair?(Base.decode64(encoded)), do: "Basic " <> @marker, else: match
    end)
  end

  defp credential_pair?({:ok, decoded}),
    do: String.valid?(decoded) and String.printable?(decoded) and String.contains?(decoded, ":")

  defp credential_pair?(:error), do: false

  # Any scheme: a database or cache URL carries its password as userinfo.
  defp scrub_urls(value) do
    Regex.replace(
      ~r/(?<=<)https?:\/\/[^\s<>"'|]+(?=\|[^<>\r\n]*>)|\b[a-zA-Z][a-zA-Z0-9+.-]*:\/\/[^\s<>"']+/,
      value,
      fn url ->
        # Prose and Markdown delimiters are not part of a signed URL. Scrub the
        # complete URL before generic token assignments can consume its closing ).
        resource = String.replace(url, ~r/[).,;!?]+$/, "")
        suffix = binary_part(url, byte_size(resource), byte_size(url) - byte_size(resource))
        uri = URI.parse(resource)
        # Signed links and opaque query parameters are not inspection credentials.
        # Preserve the useful resource path; omit query and fragment wholesale.
        path = secret_path(uri.host, uri.path)
        URI.to_string(%{uri | userinfo: nil, path: path, query: nil, fragment: nil}) <> suffix
      end
    )
  end

  # Incoming webhooks whose path is itself the credential keep only the part
  # that says what they are.
  defp secret_path(host, "/" <> _rest = path) when is_binary(host) do
    cond do
      String.downcase(host) == "hooks.slack.com" ->
        Regex.replace(~r/\A(\/[^\/]+\/).+\z/s, path, "\\1" <> @marker)

      Regex.match?(~r/\A(?:[a-z0-9-]+\.)?discord(?:app)?\.com\z/i, host) ->
        Regex.replace(~r/\A(\/api\/webhooks\/).+\z/s, path, "\\1" <> @marker)

      true ->
        path
    end
  end

  defp secret_path(_host, path), do: path

  defp utf8_prefix(text, maximum), do: text |> binary_part(0, maximum) |> valid_prefix()

  defp valid_prefix(text) do
    if String.valid?(text),
      do: text,
      else: text |> binary_part(0, byte_size(text) - 1) |> valid_prefix()
  end
end
