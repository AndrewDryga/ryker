defmodule Ryker.Operator.FailureDetail do
  @moduledoc """
  Payload-free projection of stored diagnostics.

  Failure details may contain provider bodies, source content, or credentials.
  Operator surfaces expose presence, a stable digest for log correlation, and
  finite allowlisted protocol facts, never the raw diagnostic.
  """
  alias Ryker.CanonicalJSON

  @origin_header ~r/\A(?:[a-z_]{1,64}: )?Ryker failure origin (\{[^\r\n]{1,1024}\})\n/
  @origin_modules ~w(
    Elixir.Ryker.Admission
    Elixir.Ryker.Behaviors.GuidanceSnapshot
    Elixir.Ryker.Delivery.Dispatcher
    Elixir.Ryker.Knowledge.KnowledgeSnapshot
    Elixir.Ryker.Learning.LearningSources
    Elixir.Ryker.Records.DerivedContext
    Elixir.Ryker.Work.Dispatcher
    Elixir.Ryker.Work.PersonalizationSnapshot
  )
  @origin_ids ~w(input_id source_id knowledge_id episode_id session_id)
  @origin_numbers ~w(saved_revision current_revision version saved_generation current_generation)

  @coop_codes ~w(invalid_session_state session_cleanup_error revision_conflict session_not_found operation_not_found operation_uncertain idempotency_conflict budget_exhausted unauthorized forbidden internal_error)
  @cleanup_operation_codes @coop_codes ++ ~w(storage_unavailable invalid_request)
  @cleanup_operation ~r/\A\{:coop_cleanup_operation_failed,\s*"[0-9a-f-]{36}",\s*"([a-z_]{1,80})"\}\z/

  @doc "Allowlisted protocol facts only; never copies diagnostic payload text."
  def facts(detail) when is_binary(detail) and byte_size(detail) <= 4_096 do
    detail = if origin(detail), do: Regex.replace(@origin_header, detail, ""), else: detail

    case Regex.run(~r/\A\{:coop_error,\s*([1-5]\d{2}),\s*"([a-z_]{1,80})",/, detail) do
      [_, status, code] when code in @coop_codes ->
        %{http_status: String.to_integer(status), code: code}

      _unrecognized ->
        admission_facts(detail) || cleanup_operation_facts(detail) ||
          Ryker.PublicationRetry.facts(detail) ||
          closed_pull_request_facts(detail)
    end
  end

  def facts(_detail), do: nil

  defp admission_facts("{:admission_rejected, :occurrence_claimed, " <> _),
    do: %{code: "occurrence_claimed"}

  defp admission_facts(_detail), do: nil

  defp cleanup_operation_facts(detail) do
    case Regex.run(@cleanup_operation, detail) do
      [_, code] when code in @cleanup_operation_codes -> %{code: code}
      _unrecognized -> nil
    end
  end

  defp closed_pull_request_facts(detail) do
    case closed_pull_request(detail) do
      nil -> nil
      closed -> %{closed_pull_request: closed}
    end
  end

  # Coop's `closed_pull_request`, as `Ryker.CoopFleet.Client` saved it: a number and a GitHub
  # pull request URL, both checked before they were saved, and checked again here because the
  # detail is free text.
  @closed_pull_request ~r<\A\{:publication_branch_has_closed_pull_request, ([1-9][0-9]{0,9}), (?:"(https://[A-Za-z0-9.-]+/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+/pull/[0-9]+)"|nil)\}\z>

  @doc "The closed pull request a `publication_branch_has_closed_pull_request` refusal named, or nil."
  @spec closed_pull_request(String.t() | nil) ::
          %{number: pos_integer(), url: String.t() | nil} | nil
  def closed_pull_request(detail) when is_binary(detail) and byte_size(detail) <= 1_200 do
    case Regex.run(@closed_pull_request, detail) do
      [_, number] -> %{number: String.to_integer(number), url: nil}
      [_, number, url] -> %{number: String.to_integer(number), url: url}
      nil -> nil
    end
  end

  def closed_pull_request(_detail), do: nil

  @doc "The saved check and safe identifiers. Free-form text stays in the stored diagnostic."
  def origin(detail) when is_binary(detail) and byte_size(detail) <= 4_096 do
    with [_, json] <- Regex.run(@origin_header, detail),
         {:ok, %{"module" => module, "check" => check} = fields} <- Jason.decode(json),
         true <- module in @origin_modules,
         true <- is_binary(check) and Regex.match?(~r/\A[a-z][a-z_]{0,63}\z/, check) do
      facts = safe_location(fields["location"]) ++ origin_facts(fields)
      Enum.join([String.replace_prefix(module, "Elixir.", "") <> "." <> check | facts], " · ")
    else
      _ -> nil
    end
  end

  def origin(_detail), do: nil

  defp origin_facts(fields) do
    ids = Enum.flat_map(@origin_ids, &origin_id(&1, fields[&1]))

    numbers =
      for key <- @origin_numbers,
          value = fields[key],
          is_integer(value) and value >= 0 and value <= 9_223_372_036_854_775_807,
          do: "#{key}=#{value}"

    ids ++ numbers
  end

  defp origin_id(key, value) do
    case Ecto.UUID.cast(value) do
      {:ok, id} -> ["#{key}=#{id}"]
      :error -> []
    end
  end

  defp safe_location(location) when is_binary(location) do
    case Regex.run(
           ~r/(?:^| )((?:lib|test)\/ryker\/[a-z0-9_\/]+\.exs?:[1-9][0-9]{0,5})[: ]/,
           location
         ) do
      [_, path] -> [path]
      _ -> []
    end
  end

  defp safe_location(_location), do: []

  @spec project(String.t() | nil) :: String.t() | nil
  def project(nil), do: nil

  def project(detail) when is_binary(detail) do
    digest = "stored diagnostic sha256:" <> CanonicalJSON.digest(detail)
    if check = origin(detail), do: check <> " · " <> digest, else: digest
  end
end
