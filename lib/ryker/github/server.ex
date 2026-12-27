defmodule Ryker.GitHub.Server do
  @moduledoc """
  Optional Bandit listener for authenticated GitHub App webhooks.
  """
  alias Ryker.GitHub
  alias Ryker.GitHub.{Binding, Confirmations, Router}
  alias Ryker.Options
  alias Ryker.Secret

  @default_ip {127, 0, 0, 1}
  @fields [
    :bindings,
    :bot_login,
    :confirmations,
    :ip,
    :port,
    :repository_access,
    :review_reply,
    :review_verdict,
    :outstanding_review,
    :push_offer_reply,
    :superseding_review,
    :admission_review,
    :request_feedback,
    :secret
  ]

  @spec child_spec(keyword() | map()) :: Supervisor.child_spec()
  def child_spec(configuration) do
    options = options!(configuration)

    Bandit.child_spec(
      ip: options.ip,
      plug: {Router, router_options(options)},
      port: options.port,
      startup_log: false
    )
    |> Map.put(:id, __MODULE__)
  end

  @doc """
  The `Ryker.GitHub.Router` options for normalized server options: what the
  listener serves, and what `Ryker.GitHub.DeliveryPoller` hands deliveries to.
  """
  @spec router_options(map()) :: keyword()
  def router_options(options) do
    router_options = [
      bindings: options.bindings,
      bot_login: options.bot_login,
      repository_access: options.repository_access,
      review_reply: options.review_reply,
      review_verdict: options.review_verdict,
      outstanding_review: options.outstanding_review,
      push_offer_reply: options.push_offer_reply,
      request_feedback: options.request_feedback,
      secret: options.secret
    ]

    if options.confirmations,
      do: Keyword.put(router_options, :confirmations, options.confirmations),
      else: router_options
  end

  @doc false
  @spec options!(keyword() | map()) :: %{
          bindings: %{String.t() => Binding.t()},
          bot_login: String.t(),
          confirmations: Confirmations.options() | nil,
          ip: :inet.ip_address(),
          port: pos_integer(),
          repository_access: (Binding.t(), map() -> :ok | {:error, term()}),
          review_reply: (Binding.t(), map() -> Ryker.GitHub.ReviewReply.result()),
          secret: Secret.t()
        }
  def options!(configuration) do
    configuration = normalize_configuration!(configuration)
    port = Map.fetch!(configuration, :port)
    ip = Map.get(configuration, :ip, @default_ip)
    bindings = configuration |> Map.fetch!(:bindings) |> normalize_bindings!()
    bot_login = Map.fetch!(configuration, :bot_login)

    repository_access =
      Map.get(configuration, :repository_access, &unconfigured_repository_access/2)

    review_reply = review_reply!(configuration)

    confirmations =
      case Map.get(configuration, :confirmations) do
        nil -> nil
        configured -> Confirmations.options!(configured)
      end

    secret = Map.fetch!(configuration, :secret)

    unless is_integer(port) and port in 1..65_535,
      do: raise(ArgumentError, "GitHub port must be between 1 and 65535")

    unless :inet.is_ip_address(ip),
      do: raise(ArgumentError, "GitHub IP must be an IPv4 or IPv6 tuple")

    unless GitHub.webhook_secret?(secret),
      do: raise(ArgumentError, "GitHub webhook secret is invalid")

    unless GitHub.login?(bot_login), do: raise(ArgumentError, "GitHub bot login is invalid")

    unless is_function(repository_access, 2),
      do: raise(ArgumentError, "GitHub repository access checker is invalid")

    %{
      bindings: bindings,
      bot_login: bot_login,
      confirmations: confirmations,
      ip: ip,
      port: port,
      repository_access: repository_access,
      review_reply: review_reply,
      review_verdict: Map.get(configuration, :review_verdict, fn _, _, _ -> :not_found end),
      push_offer_reply: Map.get(configuration, :push_offer_reply, fn _, _ -> :none end),
      outstanding_review:
        Map.get(configuration, :outstanding_review, fn _, _, _ -> {:ok, nil} end),
      superseding_review: Map.get(configuration, :superseding_review),
      admission_review: Map.get(configuration, :admission_review),
      request_feedback:
        Map.get(configuration, :request_feedback, &unconfigured_request_feedback/3),
      secret: secret
    }
  end

  defp review_reply!(configuration) do
    checker = Map.get(configuration, :review_reply, &unconfigured_review_reply/2)

    if is_function(checker, 2),
      do: checker,
      else: raise(ArgumentError, "GitHub review reply checker is invalid")
  end

  defp normalize_configuration!(configuration) do
    Options.normalize!(configuration, @fields, [:bindings, :bot_login, :port, :secret],
      list: "GitHub server configuration must use unique known fields",
      map: "GitHub server configuration must include port, secret, and bindings",
      other: "GitHub server configuration must be a map or keyword list"
    )
  end

  # An empty map is a verified App with no repository added yet.
  defp normalize_bindings!(bindings) when is_map(bindings) do
    Map.new(bindings, fn
      {name, %Binding{} = binding} when is_binary(name) ->
        if binding.name == name,
          do: {name, binding},
          else: raise(ArgumentError, "GitHub binding key and configured name must match")

      {name, attributes} when is_binary(name) and is_map(attributes) ->
        attributes = Map.put_new(attributes, :name, name)

        case Binding.new(attributes) do
          {:ok, binding} ->
            {name, binding}

          {:error, reason} ->
            raise ArgumentError, "invalid GitHub binding #{inspect(name)}: #{inspect(reason)}"
        end

      {name, _attributes} ->
        raise ArgumentError, "invalid GitHub binding name or configuration: #{inspect(name)}"
    end)
  end

  defp normalize_bindings!(_bindings),
    do: raise(ArgumentError, "GitHub bindings must be a map")

  defp unconfigured_repository_access(_binding, _payload),
    do: {:error, {:github_repository_access_unavailable, :not_configured}}

  defp unconfigured_request_feedback(_binding, _input, _outcome),
    do: {:error, :github_request_feedback_not_configured}

  defp unconfigured_review_reply(_binding, _payload),
    do: {:error, {:github_review_reply_unavailable, :not_configured}}
end
