defmodule Ryker.GitHub.PublicRepositories do
  @moduledoc """
  Whether a GitHub repository Ryker was never given is public, and its id.

  A repository Ryker works on may vendor code from a repository outside every
  organization its GitHub App is installed in: tenantcorp/tenant-core vendors
  skypjack/entt (2026-10-03). Anyone may read a public repository, so its code
  is fetched without credentials. GitHub is asked for its id and visibility
  with the installation token of the repository that vendors it, since any
  token may read a public repository.
  """
  alias Ryker.Config
  alias Ryker.CoopFleet
  alias Ryker.Crypto
  alias Ryker.Delivery
  alias Ryker.LookupCache

  @failure_ttl_ms 30_000
  @probe_wait_retries 8

  @headers [
    {"accept", "application/vnd.github+json"},
    {"user-agent", "ryker"},
    {"x-github-api-version", "2022-11-28"}
  ]

  @doc """
  The public repository `slug` names, as GitHub spells it. One GitHub does
  not show, or shows as private, is `:not_public`: no retry fetches it. Any
  other failure is GitHub not answering, which a later attempt may get past.
  """
  @spec lookup(String.t(), String.t(), String.t(), module()) ::
          {:ok, %{full_name: String.t(), id: pos_integer()}}
          | {:error, :not_public}
          | {:error, term()}
  def lookup(api_url, slug, token, requester \\ requester()) do
    with true <- CoopFleet.JobSpec.github_repository?(slug),
         {:ok, client} <-
           Delivery.JSONClient.new(%{
             base_url: api_url,
             finch: Ryker.CoopFinch,
             receive_timeout: 30_000,
             token_provider: fn -> {:ok, token} end
           }) do
      key = {client.base_url, slug, Crypto.sha256_hex(token)}

      request = fn -> check_public(client, slug, key, requester) end
      cached_or(key, fn -> probe(key, request) end)
    else
      false -> {:error, :not_public}
      {:error, reason} -> {:error, reason}
    end
  end

  defp cached_or(key, request) do
    case LookupCache.get(__MODULE__, key) do
      {:ok, reason} -> {:error, reason}
      :miss -> request.()
    end
  end

  # Only the first caller holds a local lock over HTTP. Contenders wait for
  # that probe (or its owner's death), then verify their own grants in parallel.
  # Neither a fresh grant nor the credential itself is shared.
  defp probe(key, request) do
    lock = {{__MODULE__, key}, self()}
    check = fn -> cached_or(key, request) end

    case :global.trans(lock, check, [node()], 0) do
      :aborted -> after_probe(lock, check)
      result -> result
    end
  end

  defp after_probe(lock, check) do
    case :global.trans(lock, fn -> :released end, [node()], @probe_wait_retries) do
      :released -> check.()
      :aborted -> {:error, {:delivery_transport_unavailable, :backoff}}
    end
  end

  # A broken companion can be looked up by every task using its parent.
  # Only back off failures. Never cache a grant, token, redirect or response body.
  defp check_public(client, slug, key, requester) do
    with {:ok, response} <- requester.request(client, :get, "/repos/" <> slug, nil, @headers),
         {:ok, repository} <- resolve(client, response, requester) do
      {:ok, repository}
    else
      {:error, {:github_api_error, status} = reason} when is_integer(status) ->
        :ok = LookupCache.put(__MODULE__, key, reason, @failure_ttl_ms)
        {:error, reason}

      {:error, {:delivery_transport_unavailable, _} = reason} ->
        backoff = {:delivery_transport_unavailable, :backoff}
        :ok = LookupCache.put(__MODULE__, key, backoff, @failure_ttl_ms)
        {:error, reason}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # GitHub sends moved names to its immutable numeric repository endpoint.
  # Build the second request on the original API client and recheck visibility there.
  defp resolve(client, %{status: 301, headers: headers}, requester) do
    prefix = client.base_url <> "/repositories/"

    with [location] <-
           for({name, value} <- headers, String.downcase(name) == "location", do: value),
         true <- String.starts_with?(location, prefix),
         digits = String.replace_prefix(location, prefix, ""),
         true <- Regex.match?(~r/\A[1-9][0-9]{0,18}\z/, digits),
         id = String.to_integer(digits),
         true <- Ryker.GitHub.id?(id),
         {:ok, %{status: status, body: body}} <-
           requester.request(client, :get, "/repositories/" <> digits, nil, @headers),
         {:ok, %{id: ^id}} = result <- public(status, body) do
      result
    else
      {:error, reason} -> {:error, reason}
      {:ok, _other_repository} -> {:error, {:github_protocol_error, :repository}}
      _invalid_redirect -> {:error, {:github_api_error, 301}}
    end
  end

  defp resolve(_client, %{status: status, body: body}, _requester), do: public(status, body)

  defp public(200, %{"full_name" => name, "id" => id, "private" => false})
       when is_binary(name) and is_integer(id) and id > 0 do
    if CoopFleet.JobSpec.github_repository?(name),
      do: {:ok, %{full_name: name, id: id}},
      else: {:error, {:github_protocol_error, :repository}}
  end

  defp public(status, _body) when status in [200, 404], do: {:error, :not_public}
  defp public(status, _body), do: {:error, {:github_api_error, status}}

  # GitHub itself; in tests, the replies each test records.
  defp requester, do: Config.get_env(:github_public_requester, Delivery.JSONClient)
end
