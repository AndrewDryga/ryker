defmodule Ryker.Slack.Publisher do
  @moduledoc """
  Translates host-routed delivery intents into Slack message and reaction API calls.

  Message retries search for the stable delivery metadata before posting. A
  response loss therefore returns to durable custody and reconciles the
  already-visible message instead of posting a duplicate.
  """
  @behaviour Ryker.Delivery.Platform
  @behaviour Ryker.Delivery.MessagePublisher
  @behaviour Ryker.Delivery.ReactionPublisher
  alias Ryker.Adapter
  alias Ryker.Crypto
  alias Ryker.Delivery
  alias Ryker.Slack.Client.Messages
  alias Ryker.Slack.{Mentions, Permalink, Target}
  alias Ryker.Work
  require Logger

  @impl true
  def transport, do: "slack"

  @impl true
  def publish_message(%Delivery.Request{kind: :message} = request, binding) do
    with {:ok, request} <- materialize_mentions(request, binding),
         {:ok, target} <- Target.parse(request),
         :ok <- destination_allowed(binding, target),
         {:ok, api, client} <- client(binding, target.workspace_ref),
         {:ok, message_ref} <-
           reconcile_message(api, client, request, target, fn ->
             before_message_write(binding, request.ref)
           end),
         :ok <- point_other_threads(binding, request, target, message_ref) do
      Work.DeliveryReceipt.new(
        request.ref,
        request.transport,
        request.conversation_ref,
        request.thread_ref,
        message_ref
      )
    end
  end

  def publish_message(_request, _binding),
    do: {:error, {:invalid_slack_delivery, :message}}

  @impl true
  def publish_message(request, binding, before_write) do
    publish_message(request, Map.put(binding, :before_message_write, before_write))
  end

  @impl Ryker.Delivery.MessagePublisher
  def reconcile_message(%Delivery.Request{kind: :message, artifacts: []} = request, binding) do
    with {:ok, target} <- Target.parse(request),
         :ok <- destination_allowed(binding, target),
         {:ok, api, client} <- client(binding, target.workspace_ref) do
      case find_message(api, client, request, target) do
        {:ok, message_ref} ->
          Work.DeliveryReceipt.new(
            request.ref,
            request.transport,
            request.conversation_ref,
            request.thread_ref,
            message_ref
          )

        :not_found ->
          :not_found

        {:error, reason} ->
          {:error, {:delivery_reconciliation_failed, reason}}
      end
    end
  end

  defp materialize_mentions(
         %Delivery.Request{document: %{"emisar_approval_statuses" => _}} = request,
         _binding
       ),
       do: {:ok, request}

  defp materialize_mentions(
         %Delivery.Request{document: %{"message" => message}} = request,
         binding
       ) do
    if Mentions.typed?(message) do
      with %{mention_authority: callback} when is_function(callback, 1) <- binding,
           {:ok, authority} <- callback.(request.ref),
           {:ok, _prepared} <- Mentions.prepare_authority(authority),
           [] <- Mentions.violations(message, authority) do
        {:ok, %{request | document: Map.put(request.document, "slack_mentions", authority)}}
      else
        %{} -> {:error, {:slack_mention_authority_not_configured, :delivery}}
        [_first | _rest] -> {:error, {:invalid_slack_mentions, :unauthorized}}
        {:error, reason} -> {:error, reason}
        _invalid -> {:error, {:slack_mention_authority_not_configured, :delivery}}
      end
    else
      {:ok, request}
    end
  end

  @impl Ryker.Delivery.MessagePublisher
  def update_message(%Delivery.Request{kind: :message} = request, message_ref, document, binding) do
    with {:ok, target} <- Target.parse(request),
         :ok <- destination_allowed(binding, target),
         {:ok, api, client} <- client(binding, target.workspace_ref) do
      api.update_message(client, target.channel_ref, message_ref, document, request.ref)
    end
  end

  def update_message(_request, _message_ref, _document, _binding),
    do: {:error, {:invalid_slack_delivery, :message_update}}

  @impl true
  def publish_reaction(%Delivery.Request{kind: :reaction} = request, binding) do
    with {:ok, target} <- Target.parse(request),
         :ok <- destination_allowed(binding, target),
         {:ok, api, client} <- client(binding, target.workspace_ref),
         :ok <- publish_reaction_action(api, client, target, request.document) do
      Work.DeliveryReceipt.new(
        request.ref,
        request.transport,
        request.conversation_ref,
        request.thread_ref,
        target.message_ref
      )
    end
  end

  def publish_reaction(_request, _binding),
    do: {:error, {:invalid_slack_delivery, :reaction}}

  @impl true
  def publish_reaction(%Delivery.Request{kind: :reaction} = request, binding, check) do
    with {:ok, target} <- Target.parse(request),
         :ok <- destination_allowed(binding, target),
         {:ok, api, client} <- client(binding, target.workspace_ref),
         {:ok, _} <- fenced_reaction(api, client, target, request, binding, check) do
      Work.DeliveryReceipt.new(
        request.ref,
        request.transport,
        request.conversation_ref,
        request.thread_ref,
        target.message_ref
      )
    end
  end

  defp fenced_reaction(api, client, target, request, binding, check) do
    result =
      Delivery.MessagePublisher.with_reservation(fn -> check.(request.ref) end, fn ->
        case publish_reaction_action(api, client, target, request.document) do
          :ok -> {:ok, target.message_ref}
          {:error, reason} -> classify_write_result({:error, reason})
        end
      end)

    case result do
      {:error, :slack_write_awaiting_receipt} ->
        confirm_existing_reaction(api, client, target, request.document, binding)

      settled ->
        settled
    end
  end

  defp confirm_existing_reaction(api, client, target, document, binding) do
    expected = Map.get(document, "action", "add") == "add"

    with bot when is_binary(bot) <-
           get_in(binding, [:workspaces, target.workspace_ref, :bot_user_ref]),
         true <- function_exported?(api, :reaction_present?, 5),
         {:ok, ^expected} <-
           api.reaction_present?(
             client,
             target.channel_ref,
             target.message_ref,
             document["emoji_name"],
             bot
           ) do
      {:ok, target.message_ref}
    else
      {:error, reason} -> {:error, {:delivery_reconciliation_failed, reason}}
      _ -> {:error, :slack_write_awaiting_receipt}
    end
  end

  defp publish_reaction_action(api, client, target, document) do
    case Map.get(document, "action", "add") do
      "add" ->
        api.add_reaction(client, target.channel_ref, target.message_ref, document["emoji_name"])

      "remove" ->
        if function_exported?(api, :remove_reaction, 4) do
          api.remove_reaction(
            client,
            target.channel_ref,
            target.message_ref,
            document["emoji_name"]
          )
        else
          {:error, {:slack_reaction_removal_not_supported, :adapter}}
        end
    end
  end

  defp before_message_write(%{before_message_write: check}, ref), do: check.(ref)

  defp before_message_write(_binding, _ref), do: :ok

  defp reconcile_message(api, client, request, target, before_write) do
    if request.artifacts == [],
      do: reconcile_plain_message(api, client, request, target, before_write),
      else: reconcile_file_message(api, client, request, target, before_write)
  end

  defp reconcile_plain_message(api, client, request, target, before_write) do
    case find_message(api, client, request, target) do
      {:ok, message_ref} ->
        {:ok, message_ref}

      :not_found ->
        Delivery.MessagePublisher.with_reservation(before_write, fn ->
          post_message(api, client, request, target)
        end)

      {:error, reason} ->
        {:error, {:delivery_reconciliation_failed, reason}}
    end
  end

  # A request its custody froze at a known moment cannot have been posted
  # before then, so the walk for an earlier copy starts an hour before it,
  # a margin for Slack's clock, instead of at the channel's first message.
  defp find_message(
         api,
         client,
         %Delivery.Request{frozen_at: %DateTime{} = frozen_at} = request,
         target
       ) do
    if function_exported?(api, :find_message, 5) do
      api.find_message(
        client,
        target.channel_ref,
        target.thread_ref,
        request.ref,
        Messages.oldest(frozen_at)
      )
    else
      api.find_message(client, target.channel_ref, target.thread_ref, request.ref)
    end
  end

  defp find_message(api, client, request, target),
    do: api.find_message(client, target.channel_ref, target.thread_ref, request.ref)

  # Slack shares uploaded files a moment after the upload completes. An
  # attempt that uploaded them without seeing the share yet left their ids in
  # the request, so this one waits for that share: a retry that found no share
  # uploaded the images a second time (2026-10-04 review).
  defp reconcile_file_message(api, client, request, target, before_write) do
    files = prepare_files(request)
    filenames = Enum.map(files, & &1.filename)

    oldest = if request.frozen_at, do: Messages.oldest(request.frozen_at)

    case api.find_files(client, target.channel_ref, target.thread_ref, filenames, oldest) do
      {:ok, message_ref} ->
        {:ok, message_ref}

      :not_found when request.upload_refs != [] ->
        {:error, {:delivery_share_pending, request.upload_refs}}

      :not_found ->
        Delivery.MessagePublisher.with_reservation(before_write, fn ->
          upload_files(api, client, request, target, files)
        end)

      {:error, reason} ->
        {:error, {:delivery_reconciliation_failed, reason}}
    end
  end

  defp upload_files(api, client, request, target, files) do
    client
    |> api.upload_files(
      target.channel_ref,
      target.thread_ref,
      request.document,
      request.ref,
      files
    )
    |> classify_write_result()
  end

  defp prepare_files(request) do
    suffix = request.ref |> digest() |> binary_part(0, 12)
    # Slack bounds a file's description at 1,000 bytes and its title at 200.
    alt_text = Ryker.Text.cut("Rendered output for: " <> request.document["message"], 1_000)

    request.artifacts
    |> Enum.with_index(1)
    |> Enum.map(fn {artifact, index} ->
      extension = extension(artifact["media_type"])
      base = artifact["name"] |> Path.rootname() |> safe_base()
      ordinal = index |> Integer.to_string() |> String.pad_leading(2, "0")
      fixed = "--#{suffix}-#{ordinal}.#{extension}"
      maximum_base = 255 - byte_size(fixed)
      filename = binary_part(base, 0, min(byte_size(base), maximum_base)) <> fixed

      %{
        alt_text: alt_text,
        data: artifact["data"],
        filename: filename,
        media_type: artifact["media_type"],
        title: Ryker.Text.cut(artifact["name"], 200)
      }
    end)
  end

  defp safe_base(value) do
    value =
      value
      |> String.replace(~r/[^A-Za-z0-9_-]+/u, "-")
      |> String.downcase()
      |> String.trim("-")

    if value == "", do: "generated-image", else: value
  end

  defp extension("image/png"), do: "png"
  defp extension("image/jpeg"), do: "jpg"
  defp extension("image/gif"), do: "gif"
  defp extension("image/webp"), do: "webp"

  defp digest(value),
    do: value |> Crypto.sha256_hex()

  # Each other thread this answer answers gets a short note linking to it, under a reference of
  # its own, so a retry finds a note it already posted (2026-10-13: a question answered only in
  # a later question's thread read as ignored). A note Slack refuses, such as one for a channel
  # Ryker has left, never holds the answer back; one Slack may not have taken is tried again.
  defp point_other_threads(_binding, %Delivery.Request{also_answered: []}, _target, _message_ref),
    do: :ok

  defp point_other_threads(binding, request, target, message_ref) do
    workspace = Map.fetch!(binding.workspaces, target.workspace_ref)

    link =
      Permalink.archive_url(
        workspace[:workspace_url],
        target.channel_ref,
        message_ref,
        target.thread_ref
      )

    point_threads(binding, request, link)
  end

  defp point_threads(binding, request, link) do
    Enum.reduce_while(request.also_answered, :ok, fn place, :ok ->
      case point(binding, request, place, link) do
        {:ok, _message_ref} -> {:cont, :ok}
        {:error, reason} -> settle_note(reason)
      end
    end)
  end

  defp settle_note(reason) do
    if retry_note?(reason) do
      {:halt, {:error, reason}}
    else
      Logger.warning("a note pointing at an answer was not posted: #{inspect(reason, limit: 5)}")
      {:cont, :ok}
    end
  end

  defp retry_note?({kind, _reason})
       when kind in [:delivery_uncertain, :delivery_reconciliation_failed],
       do: true

  defp retry_note?({:delivery_rate_limited, _delay, _error}), do: true
  defp retry_note?(_reason), do: false

  defp point(binding, request, place, link) do
    with {:ok, note} <- note_request(request, place, link),
         {:ok, target} <- Target.parse(note),
         :ok <- destination_allowed(binding, target),
         {:ok, api, client} <- client(binding, target.workspace_ref) do
      reconcile_plain_message(api, client, note, target, fn ->
        before_note(binding, request.ref)
      end)
    end
  end

  defp before_note(binding, ref) do
    case before_message_write(binding, ref) do
      {:reserved, _release} -> :ok
      other -> other
    end
  end

  defp note_request(request, place, link) do
    Delivery.Request.new(%{
      conversation_ref: place["conversation_ref"],
      document: %{"message" => note(link)},
      frozen_at: request.frozen_at,
      kind: :message,
      ref:
        request.ref <>
          ":also:" <>
          binary_part(digest([place["conversation_ref"], " ", place["thread_ref"] || ""]), 0, 16),
      source_item_ref: nil,
      thread_ref: place["thread_ref"],
      transport: request.transport
    })
  end

  defp note(nil), do: "I answered this together with a related message, in its thread."

  defp note(link),
    do: "I answered this together with a related message: [see the answer](#{link})"

  defp post_message(api, client, request, target) do
    client
    |> api.post_message(target.channel_ref, target.thread_ref, request.document, request.ref)
    |> classify_write_result()
  end

  # Slack documents that internal and fatal errors can follow a partial success.
  # A lost connection, timeout, or ambiguous provider failure must retain its reservation.
  @doc "Classify a Slack write response by whether it could already have reached Slack."
  def classify_write_result({:ok, message_ref}), do: {:ok, message_ref}

  def classify_write_result({:error, {:slack_file_share_pending, [_ | _] = upload_refs}}),
    do: {:error, {:delivery_share_pending, upload_refs}}

  def classify_write_result({:error, {:delivery_rate_limited, delay, error}}),
    do: {:error, {:delivery_rate_limited, delay, error}}

  def classify_write_result({:error, {:slack_api_error, code}})
      when code in ["fatal_error", "internal_error", "request_timeout"],
      do: {:error, {:delivery_uncertain, {:slack_api_error, code}}}

  def classify_write_result({:error, {:slack_http_error, 408, body}}),
    do: {:error, {:delivery_uncertain, {:slack_http_error, 408, body}}}

  def classify_write_result({:error, {:invalid_slack_render, field}}),
    do: {:error, {:invalid_slack_render, field}}

  def classify_write_result({:error, {:slack_api_error, error}}),
    do: {:error, {:slack_api_error, error}}

  def classify_write_result({:error, {:invalid_slack_api_request, field}}),
    do: {:error, {:invalid_slack_api_request, field}}

  def classify_write_result({:error, {:slack_upload_unavailable, reason}}),
    do: {:error, {:slack_upload_unavailable, reason}}

  def classify_write_result({:error, {:slack_http_error, status, error}})
      when is_integer(status) and status < 500,
      do: {:error, {:slack_http_error, status, error}}

  def classify_write_result({:error, reason}), do: {:error, {:delivery_uncertain, reason}}

  defp client(%{workspaces: workspaces}, workspace_ref) when is_map(workspaces) do
    with {:ok, %{api: api, client: client}} <- Map.fetch(workspaces, workspace_ref),
         true <- valid_api?(api) do
      {:ok, api, client}
    else
      _invalid -> {:error, {:slack_workspace_not_configured, workspace_ref}}
    end
  end

  defp client(_binding, workspace_ref),
    do: {:error, {:slack_workspace_not_configured, workspace_ref}}

  defp destination_allowed(%{destination_allowed: callback}, target)
       when is_function(callback, 2),
       do: callback.(target.workspace_ref, target.channel_ref)

  defp destination_allowed(_binding, _target), do: :ok

  defp valid_api?(api) do
    Adapter.implements?(api,
      find_message: 4,
      post_message: 5,
      find_files: 5,
      upload_files: 6,
      add_reaction: 4,
      update_message: 5
    )
  end
end
