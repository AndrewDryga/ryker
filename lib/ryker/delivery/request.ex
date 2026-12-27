defmodule Ryker.Delivery.Request do
  @moduledoc """
  One immutable, host-routed platform delivery.

  A request contains no credentials and cannot choose a destination after it
  enters custody. Platform adapters may only translate this exact intent into
  their own API shape.

  `frozen_at`, when the custody knows it, is when the intent was frozen: no
  copy of it can have been posted before then, so a publisher searching for
  an earlier copy need not look further back.

  `also_answered` names the other places this message answers: a message that
  answers questions from several threads is posted in the newest one's, and
  the publisher points each of the others at it (2026-10-13).

  `upload_refs` are the platform's ids for the artifacts an earlier attempt
  uploaded and has not yet seen shared. A publisher waits for that share
  rather than upload the artifacts again, and answers
  `{:delivery_share_pending, upload_refs}` for an upload of its own that it has
  not seen shared yet, so the custody keeps them for the next attempt.
  """
  alias Ryker.Artifacts
  alias Ryker.CanonicalJSON
  alias Ryker.Crypto
  alias Ryker.Emisar
  alias Ryker.Reference
  alias Ryker.Slack

  @enforce_keys [
    :conversation_ref,
    :document,
    :kind,
    :ref,
    :source_item_ref,
    :thread_ref,
    :transport
  ]
  @optional [also_answered: [], artifacts: [], frozen_at: nil, upload_refs: []]
  @fields @enforce_keys ++ Keyword.keys(@optional)
  @maximum_document_bytes 512 * 1_024
  # The model reply is limited to 20,000; host result links and counts need room too.
  @maximum_message_characters 24_096
  @maximum_records 64
  @maximum_artifacts 5
  @maximum_artifact_bytes 8 * 1_024 * 1_024
  @maximum_also_answered 10
  defstruct @enforce_keys ++ @optional

  @type t :: %__MODULE__{
          also_answered: [map()],
          conversation_ref: String.t(),
          artifacts: [map()],
          document: map(),
          frozen_at: DateTime.t() | nil,
          kind: :message | :reaction,
          ref: String.t(),
          source_item_ref: String.t() | nil,
          thread_ref: String.t() | nil,
          transport: String.t(),
          upload_refs: [String.t()]
        }

  @spec new(map() | keyword()) :: {:ok, t()} | {:error, term()}
  def new(attributes) do
    with {:ok, attributes} <- normalize_attributes(attributes),
         request = struct!(__MODULE__, attributes),
         :ok <- validate(request) do
      {:ok, request}
    end
  end

  defp normalize_attributes(attributes) when is_list(attributes) do
    if Keyword.keyword?(attributes) and
         Enum.uniq(Keyword.keys(attributes)) == Keyword.keys(attributes) do
      attributes |> Map.new() |> normalize_attributes()
    else
      {:error, {:invalid_delivery_request, :fields}}
    end
  end

  # Every required field and nothing unknown; an optional field left out
  # takes its default.
  defp normalize_attributes(%{} = attributes) do
    keys = Map.keys(attributes)

    if Enum.all?(@enforce_keys, &(&1 in keys)) and keys -- @fields == [],
      do: {:ok, Map.merge(Map.new(@optional), attributes)},
      else: {:error, {:invalid_delivery_request, :fields}}
  end

  defp normalize_attributes(_attributes), do: {:error, {:invalid_delivery_request, :fields}}

  defp validate(%__MODULE__{} = request) do
    with :ok <- reference(request.ref, :ref),
         :ok <- transport(request.transport),
         :ok <- reference(request.conversation_ref, :conversation_ref),
         :ok <- optional_reference(request.thread_ref, :thread_ref),
         :ok <- frozen_at(request.frozen_at),
         :ok <- artifacts(request.artifacts),
         :ok <- upload_refs(request.upload_refs, request.artifacts),
         :ok <- also_answered(request),
         :ok <- CanonicalJSON.validate(request.document, max_bytes: @maximum_document_bytes) do
      validate_kind(request)
    else
      {:error, {:invalid_delivery_request, field}} -> {:error, {:invalid_delivery_request, field}}
      {:error, _reason} -> {:error, {:invalid_delivery_request, :document}}
    end
  end

  defp validate_kind(%__MODULE__{
         kind: :message,
         transport: "slack",
         source_item_ref: nil,
         document: %{"emisar_approval_statuses" => statuses} = document
       })
       when map_size(document) == 1 and is_list(statuses) and length(statuses) in 1..64 do
    if Enum.all?(statuses, &match?({:ok, _}, Emisar.ApprovalStatus.prepare(&1))),
      do: :ok,
      else: {:error, {:invalid_delivery_request, :emisar_approval_statuses}}
  end

  defp validate_kind(%__MODULE__{
         document: %{"message" => _message} = document,
         kind: :message,
         source_item_ref: nil
       }),
       do: message_document(document)

  defp validate_kind(%__MODULE__{
         document: %{"emoji_name" => emoji_name} = document,
         kind: :reaction,
         source_item_ref: source_item_ref
       })
       when map_size(document) in 1..2 do
    with :ok <- reference(source_item_ref, :source_item_ref),
         :ok <- reaction_document(document),
         true <- Reference.text?(emoji_name) do
      :ok
    else
      {:error, reason} -> {:error, reason}
      false -> {:error, {:invalid_delivery_request, :emoji_name}}
    end
  end

  defp validate_kind(%__MODULE__{kind: kind}),
    do: {:error, {:invalid_delivery_request, kind}}

  defp reaction_document(%{"emoji_name" => _emoji_name} = document)
       when map_size(document) == 1,
       do: :ok

  defp reaction_document(%{"action" => action, "emoji_name" => _emoji_name} = document)
       when map_size(document) == 2 do
    if(action in ["add", "remove"],
      do: :ok,
      else: {:error, {:invalid_delivery_request, :reaction}}
    )
  end

  defp reaction_document(_document), do: {:error, {:invalid_delivery_request, :reaction}}

  # Each another place in this request's own transport, never the place it is posted in.
  defp also_answered(%__MODULE__{also_answered: []}), do: :ok

  defp also_answered(%__MODULE__{also_answered: places, kind: :message} = request)
       when is_list(places) and length(places) <= @maximum_also_answered do
    if Enum.uniq(places) == places and Enum.all?(places, &other_place?(&1, request)),
      do: :ok,
      else: {:error, {:invalid_delivery_request, :also_answered}}
  end

  defp also_answered(_request), do: {:error, {:invalid_delivery_request, :also_answered}}

  defp other_place?(
         %{
           "conversation_ref" => conversation_ref,
           "thread_ref" => thread_ref,
           "transport" => transport
         } =
           place,
         request
       )
       when map_size(place) == 3 do
    transport == request.transport and reference(conversation_ref, :also_answered) == :ok and
      optional_reference(thread_ref, :also_answered) == :ok and
      {conversation_ref, thread_ref} != {request.conversation_ref, request.thread_ref}
  end

  defp other_place?(_place, _request), do: false

  defp message_document(%{"message" => message} = document) when map_size(document) == 1,
    do: bounded_message(message)

  defp message_document(%{"message" => message, "records" => records} = document)
       when map_size(document) == 2 do
    with :ok <- bounded_message(message), do: validate_records(records)
  end

  defp message_document(_document), do: {:error, {:invalid_delivery_request, :document}}

  defp bounded_message(message) do
    if Reference.text?(message) and String.length(message) <= @maximum_message_characters,
      do: :ok,
      else: {:error, {:invalid_delivery_request, :message}}
  end

  defp validate_records(records) when is_list(records) and length(records) <= @maximum_records do
    if Enum.all?(records, &valid_record?/1),
      do: :ok,
      else: {:error, {:invalid_delivery_request, :records}}
  end

  defp validate_records(_records), do: {:error, {:invalid_delivery_request, :records}}

  defp valid_record?(
         %{"kind" => "slack_post_offer", "status" => "confirmed", "message_url" => url} = record
       )
       when map_size(record) == 5 do
    Slack.Permalink.archive_url?(url) and valid_record?(Map.delete(record, "message_url"))
  end

  defp valid_record?(%{"presentation" => presentation} = record)
       when map_size(record) == 5 and is_map(presentation),
       do: record |> Map.delete("presentation") |> valid_record?()

  defp valid_record?(
         %{"kind" => kind, "payload" => payload, "ref" => ref, "status" => status} = record
       )
       when map_size(record) == 4 and is_map(payload) do
    Reference.valid?(kind, 64) and Reference.valid?(status, 64) and Reference.valid?(ref, 256)
  end

  defp valid_record?(_record), do: false

  defp frozen_at(nil), do: :ok
  defp frozen_at(%DateTime{}), do: :ok
  defp frozen_at(_value), do: {:error, {:invalid_delivery_request, :frozen_at}}

  defp artifacts(values) when is_list(values) and length(values) <= @maximum_artifacts do
    if Enum.sum(Enum.map(values, &artifact_bytes/1)) <= @maximum_artifact_bytes and
         Enum.all?(values, &artifact?/1) and unique_artifacts?(values) do
      :ok
    else
      {:error, {:invalid_delivery_request, :artifacts}}
    end
  end

  defp artifacts(_values), do: {:error, {:invalid_delivery_request, :artifacts}}

  defp artifact?(
         %{
           "bytes" => bytes,
           "data" => data,
           "media_type" => media_type,
           "name" => name,
           "ref" => ref,
           "sha256" => sha256
         } = artifact
       )
       when map_size(artifact) == 6 and is_integer(bytes) and is_binary(data) and
              is_binary(media_type) and is_binary(name) and is_binary(ref) and is_binary(sha256) do
    Enum.all?([
      bytes in 1..@maximum_artifact_bytes,
      bytes == byte_size(data),
      Artifacts.Outputs.valid_name?(name) and String.trim(name) != "",
      Reference.token?(ref),
      Crypto.sha256_hex?(sha256),
      Crypto.sha256_hex(data) == sha256,
      Artifacts.Outputs.image_matches?(media_type, data)
    ])
  end

  defp artifact?(_artifact), do: false

  # One upload at most for each artifact the request carries.
  defp upload_refs(values, artifacts)
       when is_list(values) and length(values) <= length(artifacts) do
    if Enum.uniq(values) == values and Enum.all?(values, &Reference.token?/1),
      do: :ok,
      else: {:error, {:invalid_delivery_request, :upload_refs}}
  end

  defp upload_refs(_values, _artifacts), do: {:error, {:invalid_delivery_request, :upload_refs}}

  defp artifact_bytes(%{"bytes" => bytes}) when is_integer(bytes) and bytes > 0, do: bytes
  defp artifact_bytes(_artifact), do: @maximum_artifact_bytes + 1

  defp unique_artifacts?(artifacts) do
    refs = Enum.map(artifacts, & &1["ref"])
    digests = Enum.map(artifacts, & &1["sha256"])
    Enum.uniq(refs) == refs and Enum.uniq(digests) == digests
  end

  defp transport(value) do
    if is_binary(value) and Regex.match?(~r/\A[a-z][a-z0-9_-]{0,63}\z/, value),
      do: :ok,
      else: {:error, {:invalid_delivery_request, :transport}}
  end

  defp optional_reference(nil, _field), do: :ok
  defp optional_reference(value, field), do: reference(value, field)

  defp reference(value, field) do
    if Reference.valid?(value),
      do: :ok,
      else: {:error, {:invalid_delivery_request, field}}
  end
end
