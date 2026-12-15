defmodule Ryker.GitHub.PushOfferWorker do
  @moduledoc "Deliver one immutable PR offer and poll its own comment for a maintainer's approval."
  use Ryker.PollingWorker, lane: :github_push_offers, interval: :interval_ms
  alias Ryker.Delivery
  alias Ryker.GitHub
  alias Ryker.GitHub.PushOffers
  alias Ryker.Options

  def start_link(options), do: GenServer.start_link(__MODULE__, options, name: __MODULE__)

  def options!(options) do
    options
    |> Options.normalize!(
      [:bindings, :interval_ms, :api],
      [],
      "invalid GitHub push offer options"
    )
    |> Map.put_new(:bindings, %{})
    |> Map.put_new(:interval_ms, 5_000)
    |> Map.put_new(:api, GitHub.Client.PushOffers)
  end

  @impl Ryker.PollingWorker
  def setup(options), do: {:ok, options!(options)}

  @impl Ryker.PollingWorker
  def poll(options) do
    case run_once(options) do
      {:ok, :worked} -> 0
      _idle -> options.interval_ms
    end
  end

  defp run_once(options) do
    case PushOffers.claim(Map.keys(options.bindings)) do
      {:ok, nil} ->
        {:ok, :idle}

      {:ok, offer} ->
        configured = Map.fetch!(options.bindings, offer.binding_ref)

        result =
          if same_binding?(configured.binding, offer),
            do: perform(PushOffers.action(offer), offer, configured, options),
            else: :close

        with {:ok, _saved} <- PushOffers.settle(offer, settle_result(result)), do: {:ok, :worked}

      error ->
        error
    end
  end

  defp same_binding?(binding, offer) do
    binding.repository_id == offer.repository_id and
      binding.installation_id == offer.target["installation_id"] and
      binding.ryker_actor_id == offer.target["app_actor_id"]
  end

  defp perform(:pending, offer, configured, options) do
    with :ok <- options.api.current_head(configured, offer),
         {:ok, receipt} <- post(offer, :question, offer.question, options.bindings),
         "github:issue_comment:" <> id <- receipt["message_ref"],
         {id, ""} <- Integer.parse(id),
         {:ok, at} <- options.api.posted(configured, offer, id) do
      {:posted, id, at}
    else
      {:error, reason} -> {:error, reason}
      _invalid_receipt -> {:error, :invalid_offer_receipt}
    end
  end

  defp perform(:open, offer, configured, options) do
    with {:ok, actor} <- options.api.approver(configured, offer),
         {:ok, _at} <- options.api.posted(configured, offer, offer.comment_id),
         result <- options.api.current_head(configured, offer) do
      approve_reaction(result, offer, actor, options)
    else
      :none -> reschedule_if_current(configured, offer, options)
      {:next_page, page} -> {:poll, page, 60}
      error -> error
    end
  end

  defp perform({:result, message}, offer, _configured, options) do
    with {:ok, _receipt} <- post(offer, :result, message, options.bindings), do: :done
  end

  defp perform(:wait, _offer, _configured, _options), do: {:later, 20}

  defp perform(:close, %{status: status} = offer, configured, options)
       when status in [:open, :approved] do
    with {:ok, _at} <- options.api.posted(configured, offer, offer.comment_id) do
      close_question(
        offer,
        options,
        "This offer is closed because the reviewed change is no longer available to push."
      )
    end
  end

  defp perform(:close, _offer, _configured, _options), do: :close

  # Once the PR moves, its old question would make a new one ambiguous.
  # Check once per full scan even when no maintainer has reacted.
  defp reschedule_if_current(configured, offer, options) do
    with :ok <- options.api.current_head(configured, offer),
         do: {:poll, 1, poll_seconds(offer.offered_at)}
  end

  defp approve_reaction(:ok, offer, actor, _options) do
    with :ok <- PushOffers.decide(offer, :approve, actor), do: {:later, 30}
  end

  defp approve_reaction({:error, :offer_stale}, offer, _actor, options) do
    close_question(
      offer,
      options,
      "The PR changed after I prepared this commit. I stopped before pushing it."
    )
  end

  defp approve_reaction(error, _offer, _actor, _options), do: error

  defp poll_seconds(offered_at) do
    case DateTime.diff(DateTime.utc_now(:second), offered_at, :minute) do
      minutes when minutes < 60 -> 60
      minutes when minutes < 24 * 60 -> 300
      _older -> 3_600
    end
  end

  defp close_question(offer, options, reason) do
    with {:ok, _receipt} <- post(offer, :closed, reason, options.bindings), do: :close
  end

  defp post(offer, kind, message, bindings) do
    adapters = %{
      "github" => %{
        message_publisher: GitHub.Publisher,
        reaction_publisher: GitHub.Publisher,
        binding: %{bindings: bindings}
      }
    }

    with {:ok, request} <- PushOffers.request(offer, kind, message),
         do: Delivery.Adapters.publish(request, adapters)
  end

  defp settle_result({:error, reason}) when reason in [:offer_stale, :offer_unavailable],
    do: :close

  defp settle_result({:error, reason}) do
    case Delivery.Retry.rate_limited(reason) do
      {:ok, seconds} when is_integer(seconds) -> {:later, max(60, seconds)}
      _ordinary -> {:later, 60}
    end
  end

  defp settle_result(result), do: result
end
