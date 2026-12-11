defmodule Ryker.Slack.Event do
  @moduledoc """
  Normalizes authenticated Slack Events API envelopes into generic ingress.

  This module performs no model work and owns no credentials. It accepts only
  supported message lifecycles from the configured workspace and suppresses
  Ryker's own messages before they can enter durable admission.
  """
  alias Ryker.Maps
  alias Ryker.Reference
  alias Ryker.Slack.{Input, PostGrant, Timestamp}

  @supported_message_subtypes [nil, "bot_message", "file_share", "thread_broadcast"]
  @identity_fields [:bot_ref, :bot_user_ref, :workspace_ref]

  @type normalized :: %{
          action_token: String.t() | nil,
          audience: :ambient | :direct | :mention,
          input: Ryker.Ingress.Input.t(),
          platform_thread_ref: String.t() | nil
        }

  @spec from_socket(map(), map()) :: {:ok, normalized()} | :ignore | {:error, term()}
  def from_socket(
        %{
          "payload" => %{
            "event" => event,
            "event_id" => event_ref,
            "team_id" => workspace_ref,
            "type" => "event_callback"
          },
          "type" => "events_api"
        },
        %{workspace_ref: workspace_ref} = identity
      )
      when is_map(event) and is_binary(event_ref) do
    with :ok <- identity(identity),
         :ok <- not_self(event, identity),
         {:ok, details} <- event_details(event),
         {:ok, occurred_at, timestamp_revision} <- timestamp(details.event_timestamp),
         {:ok, input} <-
           Input.new(%{
             actor: details.actor,
             channel_ref: details.channel_ref,
             content: details.content,
             event_kind: details.event_kind,
             event_ref: event_ref,
             message_ref: details.message_ref,
             occurred_at: occurred_at,
             post_destination_refs:
               PostGrant.destination_refs(
                 details.content["text"],
                 workspace_ref,
                 identity.bot_user_ref
               ),
             revision: timestamp_revision * 4 + revision_rank(details.event_kind),
             thread_ref: details.thread_ref,
             workspace_ref: workspace_ref
           }) do
      {:ok,
       %{
         action_token: action_token(event),
         audience: audience(details, identity),
         input: input,
         platform_thread_ref: details.thread_ref,
         # The event object as Slack delivered it, for the input's raw record,
         # minus transport secrets: the action token and signed private file
         # URLs are credentials, not source content, and never reach storage.
         source_envelope: source_envelope(event)
       }}
    else
      :ignore -> :ignore
      {:error, {:invalid_slack_event, field}} -> {:error, {:invalid_slack_event, field}}
      {:error, {:invalid_input, field}} -> {:error, {:invalid_input, field}}
      {:error, {:invalid_input, field, reason}} -> {:error, {:invalid_input, field, reason}}
      {:error, _reason} -> {:error, {:invalid_slack_event, :input}}
    end
  end

  def from_socket(_envelope, _identity), do: :ignore

  defp source_envelope(event) do
    case Map.delete(event, "action_token") do
      %{"files" => files} = event when is_list(files) ->
        Map.put(event, "files", public_files(files))

      event ->
        event
    end
  end

  defp public_file(file) when is_map(file),
    do: Map.reject(file, fn {key, _value} -> private_file_key?(key) end)

  defp public_file(other), do: other

  defp private_file_key?(key) when is_binary(key),
    do: String.starts_with?(key, "url_private") or String.starts_with?(key, "thumb_")

  defp private_file_key?(_key), do: false

  defp event_details(%{"type" => "app_mention"} = event) do
    message_details(event, :mention, :message)
  end

  defp event_details(%{"subtype" => "message_changed", "type" => "message"} = event) do
    case event["message"] do
      %{} = message ->
        edit_details(message, event)

      _invalid ->
        {:error, {:invalid_slack_event, :message}}
    end
  end

  # Slack's copy of the deleted message names it and its author; its words
  # are not kept: a deletion stored them in the message's revisions and its
  # request's events, past the moment the person took them back (2026-10-04
  # review).
  defp event_details(%{"subtype" => "message_deleted", "type" => "message"} = event) do
    previous = if is_map(event["previous_message"]), do: event["previous_message"], else: %{}

    details = %{
      "channel" => event["channel"],
      "event_ts" => event["event_ts"],
      "thread_ts" => previous["thread_ts"],
      "ts" => event["deleted_ts"] || previous["ts"],
      "user" => previous["user"]
    }

    message_details(details, :ambient, :delete)
  end

  defp event_details(%{"type" => "message"} = event) do
    if event["subtype"] in @supported_message_subtypes,
      do: message_details(event, :ambient, :message),
      else: :ignore
  end

  defp event_details(_event), do: :ignore

  # Slack sends a message again as changed whenever anything about it moves,
  # and most of that nobody wrote: the agent session Ryker's own status writes
  # update, whether the reader follows the thread and how far they have read,
  # the reply counts. Admitting such a copy as the person's edit made a status
  # write a new request, and the request's next status write another. Only the
  # session and `subscribed` were left out of the comparison until 2026-12-09,
  # so a copy that differed anywhere else, or whose session had not moved, was
  # still an edit. An update is an edit when what Ryker keeps of the message
  # differs from what Slack says it replaced.
  defp edit_details(message, %{"previous_message" => %{} = previous} = event) do
    if kept(message) == kept(previous),
      do: :ignore,
      else: message_edit(message, event)
  end

  defp edit_details(message, event), do: message_edit(message, event)

  # What an edit can change of the content an input stores, with the signed
  # file URLs left out: Slack signs them again without anyone touching the file.
  defp kept(message) do
    %{
      "attachments" => list_or_empty(message["attachments"]),
      "authors" => Map.take(message, ["app_id", "bot_id", "user"]),
      "blocks" => list_or_empty(message["blocks"]),
      "files" => message["files"] |> list_or_empty() |> files_for_edit_comparison(),
      "subtype" => message["subtype"],
      "text" => text_or_empty(message["text"])
    }
  end

  # Slack can omit the viewer's starred flag and change the user segment of a
  # file's permalink during a status write. The file ID still names the same
  # attachment. Keep the full file metadata on a genuine edit.
  defp files_for_edit_comparison(files) when is_list(files) do
    Enum.map(files, fn
      %{"id" => id} = file when is_binary(id) and id != "" ->
        file |> public_file() |> Map.drop(["is_starred", "permalink"])

      file ->
        public_file(file)
    end)
  end

  defp files_for_edit_comparison(other), do: other

  defp public_files(files) when is_list(files), do: Enum.map(files, &public_file/1)
  defp public_files(other), do: other

  defp message_edit(message, event) do
    edited_at = edited_at(message)
    changed_at = event["event_ts"] || event["ts"] || edited_at

    # Slack emits this revision when retention replaces a file with a tombstone.
    # It can carry an older editor timestamp, but the author did not edit the
    # request this time. A genuine edit can still contain an already-deleted file.
    if (is_nil(edited_at) or edited_at != changed_at) and tombstoned_file?(message["files"]) do
      :ignore
    else
      message
      |> Map.put_new("channel", event["channel"])
      |> Map.put("event_ts", changed_at)
      |> message_details(:ambient, :edit)
    end
  end

  defp edited_at(%{"edited" => %{"ts" => ts}}) when is_binary(ts), do: ts
  defp edited_at(_message), do: nil

  defp tombstoned_file?(files) when is_list(files) do
    Enum.any?(files, fn
      %{"mode" => "tombstone"} -> true
      _file -> false
    end)
  end

  defp tombstoned_file?(_files), do: false

  defp message_details(event, audience, event_kind) do
    with {:ok, actor} <- actor(event),
         :ok <- reference(event["channel"], :channel),
         :ok <- reference(event["ts"], :message_ref),
         :ok <- optional_reference(event["thread_ts"], :thread_ref),
         :ok <- reference(event["event_ts"] || event["ts"], :event_timestamp),
         {:ok, content} <- content(event, event_kind) do
      {:ok,
       %{
         actor: actor,
         audience: audience,
         channel_ref: event["channel"],
         content: content,
         event_kind: event_kind,
         event_timestamp: event["event_ts"] || event["ts"],
         message_ref: event["ts"],
         thread_ref: event["thread_ts"]
       }}
    end
  end

  defp actor(%{"app_id" => ref}) when is_binary(ref), do: {:ok, %{kind: :app, ref: ref}}
  defp actor(%{"bot_id" => ref}) when is_binary(ref), do: {:ok, %{kind: :bot, ref: ref}}
  defp actor(%{"user" => ref}) when is_binary(ref), do: {:ok, %{kind: :user, ref: ref}}
  defp actor(_event), do: {:error, {:invalid_slack_event, :actor}}

  defp content(event, event_kind) do
    content = %{
      "attachments" => list_or_empty(event["attachments"]),
      "blocks" => list_or_empty(event["blocks"]),
      "files" => list_or_empty(event["files"]),
      "slack_event_kind" => Atom.to_string(event_kind),
      "subtype" => event["subtype"],
      "text" => text_or_empty(event["text"])
    }

    # Filters match normalized content. Keep authenticated author IDs so an
    # attachment-only app notification can be selected without matching all bots.
    authors = Map.take(event, ["app_id", "bot_id"])
    content = Map.merge(content, authors)

    if valid_json_collections?(content),
      do: {:ok, content},
      else: {:error, {:invalid_slack_event, :content}}
  end

  defp list_or_empty(nil), do: []
  defp list_or_empty(value), do: value

  defp action_token(%{"action_token" => token})
       when is_binary(token) and byte_size(token) in 1..4_096 do
    if String.valid?(token) and :binary.match(token, <<0>>) == :nomatch,
      do: token,
      else: nil
  end

  defp action_token(_event), do: nil

  defp text_or_empty(nil), do: ""
  defp text_or_empty(value), do: value

  defp valid_json_collections?(content) do
    is_list(content["attachments"]) and is_list(content["blocks"]) and
      is_list(content["files"]) and is_binary(content["text"])
  end

  # Check Slack's authenticated author fields before actor projection chooses
  # app_id. App identity alone is not proof that this bot authored a message.
  defp not_self(%{"type" => "message", "subtype" => "message_changed"} = event, identity),
    do: not_self(event["message"], identity)

  defp not_self(%{"type" => "message", "subtype" => "message_deleted"} = event, identity),
    do: not_self(event["previous_message"], identity)

  defp not_self(%{"user" => ref}, %{bot_user_ref: ref}), do: :ignore
  defp not_self(%{"bot_id" => ref}, %{bot_ref: ref}), do: :ignore
  defp not_self(_event, _identity), do: :ok

  defp audience(%{audience: :mention}, _identity), do: :mention
  defp audience(%{channel_ref: "D" <> _rest}, _identity), do: :direct

  # Slack sends a new message that mentions Ryker as app_mention and as a
  # channel message. The channel message is a mention too, so the input says
  # why Ryker took it up whichever copy arrives first. An edit that names Ryker
  # is a mention as well: Slack sends no app_mention for one, and an edit was
  # always ambient, so adding Ryker to a message went unheard (2026-10-04
  # review).
  defp audience(
         %{event_kind: kind, content: %{"text" => text}},
         %{bot_user_ref: bot_user_ref}
       )
       when kind in [:message, :edit] and is_binary(text) and is_binary(bot_user_ref) do
    if String.contains?(text, ["<@#{bot_user_ref}>", "<@#{bot_user_ref}|"]),
      do: :mention,
      else: :ambient
  end

  defp audience(_details, _identity), do: :ambient

  defp timestamp(value) do
    case Timestamp.to_datetime(value) do
      {:ok, datetime} -> {:ok, datetime, DateTime.to_unix(datetime, :microsecond)}
      :error -> {:error, {:invalid_slack_event, :timestamp}}
    end
  end

  defp revision_rank(:message), do: 0
  defp revision_rank(:edit), do: 1
  defp revision_rank(:delete), do: 2

  defp identity(%{} = identity) do
    if Maps.exact_keys?(identity, @identity_fields) and
         Enum.all?(@identity_fields, &(reference(Map.fetch!(identity, &1), &1) == :ok)),
       do: :ok,
       else: {:error, {:invalid_slack_event, :identity}}
  end

  defp optional_reference(nil, _field), do: :ok
  defp optional_reference(value, field), do: reference(value, field)

  defp reference(value, field), do: Reference.check(value, field, :invalid_slack_event)
end
