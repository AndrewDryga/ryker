defmodule Ryker.Slack.TaskCardWorker do
  @moduledoc """
  Repairs and refreshes one Slack engineering-task card at a time.

  A task that is confirmed, a card that is rearmed and any change to a request
  are announced, and each wakes the worker at once: a task that starts working
  again is due then. Otherwise it sleeps until the next card's check
  (`Ryker.Slack.TaskCards.next_due_at/2`), retry or unrenewed lease falls due,
  or for its safety-net interval.
  """
  use Ryker.PollingWorker, lane: :slack_task_cards, interval: :interval_ms
  alias Ryker.Backoff
  alias Ryker.Delivery
  alias Ryker.Episodes
  alias Ryker.ErrorDetail
  alias Ryker.Observability
  alias Ryker.Options
  alias Ryker.PollingWorker
  alias Ryker.Records
  alias Ryker.Slack.Client.Messages
  alias Ryker.Slack.{Publisher, TaskCard, TaskCardProjection, TaskCards}
  require Logger

  @default_interval_ms 1_000
  @default_max_attempts 8

  def start_link(options) do
    options = options!(options)
    GenServer.start_link(__MODULE__, options, name: options.name)
  end

  @impl PollingWorker
  def wake_on(_options),
    do: [
      &Records.subscribe_records/0,
      &TaskCards.subscribe_task_cards/0,
      &Episodes.subscribe_episodes/0
    ]

  # A card is due by the clock, so an announced change to its task waits for
  # the card's next check unless it is made due now: a pull request merged on
  # GitHub reached its finished task's card up to a minute late (2026-10-04
  # review). A card's own change is announced on its task too, and comes back
  # here once more to find the card unchanged.
  @impl PollingWorker
  def woken({:episode_updated, episode_id}, _options), do: TaskCards.check_soon(episode_id)
  def woken({:record_updated, record_id}, _options), do: TaskCards.check_offer_soon(record_id)
  def woken(_message, _options), do: :ok

  # Offers whose card this worker could not build: passed over until it restarts.
  @unbuildable {__MODULE__, :unbuildable}

  @impl PollingWorker
  def poll(options) do
    delay =
      case run_once(options) do
        {:ok, :idle} ->
          PollingWorker.idle_delay(
            &TaskCards.next_due_at(&1, options.check_interval_seconds),
            Map.get(options, :idle_interval_ms, PollingWorker.idle_interval_ms())
          )

        {:ok, _result} ->
          0

        {:error, reason} ->
          Logger.warning("Slack task-card worker failed: #{inspect(reason)}")
          options.interval_ms
      end

    _ = Observability.Progress.beat(:slack_task_cards)
    delay
  end

  @spec run_once(map() | keyword()) ::
          {:ok, :idle | {:blocked | :created | :deferred | :retired | :updated, String.t()}}
          | {:error, term()}
  def run_once(options) do
    options = options!(options)
    unbuildable = Process.get(@unbuildable, MapSet.new())

    case TaskCards.ensure_one(MapSet.to_list(unbuildable)) do
      {:ok, nil} ->
        claim_and_refresh(options)

      {:ok, created} ->
        {:ok, {:created, created.ref}}

      # Cards are made oldest offer first, before any refresh, and one offer
      # whose card could not be built failed every run before a single card
      # was refreshed (2026-10-04 review). It is logged once and passed over
      # for the life of this worker.
      {:error, {:task_card_unbuildable, record_id, reason}} ->
        Logger.warning(
          "Slack task card could not be created for #{record_id}: #{ErrorDetail.detail(reason)}"
        )

        # The records this worker has already logged as unbuildable, so each is logged once.
        unbuildable = MapSet.put(unbuildable, record_id)
        # credo:disable-for-next-line Ryker.Checks.NoProcessDictionary
        Process.put(@unbuildable, unbuildable)
        claim_and_refresh(options)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp claim_and_refresh(options) do
    case TaskCards.claim_next(
           options.worker_ref,
           options.lease_seconds,
           options.check_interval_seconds
         ) do
      {:ok, nil} -> {:ok, :idle}
      {:ok, card} -> refresh(card, options)
      {:error, reason} -> {:error, reason}
    end
  end

  defp refresh(card, options) do
    with {:ok, projection} <- build(card),
         {:ok, message_ref} <- maybe_update(card, projection, options),
         {:ok, marked} <-
           TaskCards.mark(
             card.id,
             card.lease_ref,
             projection.fingerprint,
             projection.ui_revision,
             message_ref,
             Map.has_key?(projection.document, "task_offer")
           ) do
      {:ok, {:updated, marked.ref}}
    else
      {:retired, ref} -> {:ok, {:retired, ref}}
      {:error, reason} -> settle(card, reason, options)
    end
  end

  # A build that raised took the worker down with it, and the card's next claim
  # raised again, every lease for good, the card never on Failures (2026-10-04
  # review). It spends an attempt like a refusal and is logged with its stack.
  # A database that refused a read is the poller's to back off from.
  defp build(card) do
    TaskCardProjection.build(card)
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      reraise error, __STACKTRACE__

    error ->
      Logger.error(
        "Slack task card #{card.ref} could not be built: " <>
          Exception.format(:error, error, __STACKTRACE__)
      )

      {:error, {:task_card_build_failed, Exception.message(error)}}
  end

  # A refresh Slack refused is retried with growing waits until the card has
  # spent its attempts, then blocked for a person: a card once retried hourly
  # for as long as its task existed, editing a message Slack had already said
  # was gone. Slack saying the message or its channel is gone, or the task's
  # own record being gone, blocks at once.
  #
  # Slack asking Ryker to slow down is no failed refresh: the card waits as long
  # as Slack asked, 30 seconds when it named no time, and keeps its attempts.
  defp settle(card, :work_derived_context_busy = reason, options) do
    # Source-row contention is normal while work advances. It must neither
    # erase the published card nor exhaust its refreshes and leave it stuck.
    case TaskCards.defer(card.id, card.lease_ref, options.retry_base_seconds, reason,
           counted: false
         ) do
      {:ok, deferred} -> {:ok, {:deferred, deferred.ref}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp settle(card, :withdrawn_card_awaiting_receipt = reason, options) do
    # Slack may expose its accepted post later. No new post is eligible while this waits.
    case TaskCards.defer(card.id, card.lease_ref, max(options.retry_base_seconds, 60), reason,
           counted: false
         ) do
      {:ok, deferred} -> {:ok, {:deferred, deferred.ref}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp settle(card, reason, options) do
    case Delivery.Retry.rate_limited(reason) do
      {:ok, seconds} ->
        case TaskCards.defer(card.id, card.lease_ref, seconds || 30, reason, counted: false) do
          {:ok, deferred} -> {:ok, {:deferred, deferred.ref}}
          {:error, reason} -> {:error, reason}
        end

      :error ->
        retry_or_block(card, reason, options)
    end
  end

  defp retry_or_block(card, reason, options) do
    if permanent?(reason) or card.attempt_count >= options.max_attempts do
      case TaskCards.block(card.id, card.lease_ref, reason) do
        {:ok, blocked} -> {:ok, {:blocked, blocked.ref}}
        {:error, reason} -> {:error, reason}
      end
    else
      defer(card, reason, options)
    end
  end

  @permanent_refusals ~w(message_not_found cant_update_message edit_window_closed channel_not_found is_archived)

  defp permanent?(:task_card_source_not_found), do: true
  defp permanent?({:slack_api_error, code}), do: code in @permanent_refusals
  defp permanent?(_reason), do: false

  defp maybe_update(
         %{message_ref: message_ref, card_fingerprint: fingerprint, card_ui_revision: revision},
         %{fingerprint: fingerprint, ui_revision: revision},
         _options
       ),
       do: {:ok, message_ref}

  defp maybe_update(%{message_ref: nil} = card, projection, options) do
    case Messages.find_delivery(
           options.api,
           options.client,
           card.channel_ref,
           card.thread_ref,
           TaskCard.delivery_ref(card),
           card.inserted_at
         ) do
      {:ok, message_ref} ->
        # A response-lost post may contain an older offer; update it before marking
        # the current projection as delivered.
        with :ok <-
               options.api.update_message(
                 options.client,
                 card.channel_ref,
                 message_ref,
                 projection.document,
                 TaskCard.delivery_ref(card)
               ),
             do: {:ok, message_ref}

      :not_found ->
        case TaskCards.before_first_post(card.id, card.lease_ref) do
          {:ok, :post} ->
            post_reserved(card, projection, options)

          {:ok, :await_withdrawn_receipt} ->
            {:error, :withdrawn_card_awaiting_receipt}

          {:ok, :await_receipt} ->
            {:error, :slack_task_card_awaiting_receipt}

          {:ok, %TaskCard{status: :retired} = retired} ->
            {:retired, retired.ref}

          {:error, reason} ->
            {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp maybe_update(card, projection, options) do
    with :ok <-
           options.api.update_message(
             options.client,
             card.channel_ref,
             card.message_ref,
             projection.document,
             TaskCard.delivery_ref(card)
           ),
         do: {:ok, card.message_ref}
  end

  defp post_reserved(card, projection, options) do
    result =
      options.api.post_message(
        options.client,
        card.channel_ref,
        card.thread_ref,
        projection.document,
        TaskCard.delivery_ref(card)
      )

    case Publisher.classify_write_result(result) do
      {:error, {:delivery_uncertain, reason}} ->
        {:error, {:delivery_uncertain, reason}}

      {:error, reason} ->
        with {:ok, _card} <- TaskCards.release_refused_first_post(card.id, card.lease_ref),
             do: {:error, reason}

      accepted ->
        accepted
    end
  end

  defp defer(card, reason, options) do
    retry_seconds = Backoff.delay(card.attempt_count, options.retry_base_seconds, 3_600, 8)

    case TaskCards.defer(card.id, card.lease_ref, retry_seconds, reason) do
      {:ok, deferred} -> {:ok, {:deferred, deferred.ref}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc false
  def options!(options) do
    required = [:api, :client, :lease_seconds, :retry_base_seconds, :worker_ref]
    optional = [:check_interval_seconds, :idle_interval_ms, :interval_ms, :max_attempts, :name]

    options =
      Options.normalize!(options, required ++ optional, required,
        list: "task-card worker requires unique options",
        map: "invalid task-card worker options",
        other: "invalid task-card worker options"
      )

    prepared =
      options
      |> Map.put_new(:check_interval_seconds, 2)
      |> Map.put_new(:interval_ms, @default_interval_ms)
      |> Map.put_new(:max_attempts, @default_max_attempts)
      |> Map.put_new(:name, nil)

    if valid_options?(prepared) do
      prepared
    else
      raise ArgumentError, "invalid task-card worker options"
    end
  end

  defp valid_options?(options) do
    Enum.all?([
      Map.get(options, :lease_seconds) in 5..3_600,
      Map.get(options, :retry_base_seconds) in 1..3_600,
      Map.get(options, :check_interval_seconds) in 1..86_400,
      Map.get(options, :interval_ms) in 50..3_600_000,
      Map.get(options, :idle_interval_ms, 50) in 50..3_600_000,
      Map.get(options, :max_attempts) in 1..100,
      is_binary(Map.get(options, :worker_ref)),
      Map.get(options, :worker_ref) != ""
    ])
  end
end
