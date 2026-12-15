defmodule Ryker.Ingress.Input do
  @moduledoc """
  One source-neutral event at Ryker's trusted ingress boundary.

  Adapters own source identity, actor identity, capabilities, and destination.
  Arbitrary source content remains bounded JSON for the model to interpret; it
  cannot choose routing or authority by smuggling fields into that content.
  """
  alias Ryker.CanonicalJSON
  alias Ryker.Episodes
  alias Ryker.Maps
  alias Ryker.Publication
  alias Ryker.Reference
  alias Ryker.Text
  alias Ryker.Transcription
  alias Ryker.UTCDateTime

  @content_limit 49_152
  @maximum_revision 9_223_372_036_854_775_807
  @envelope_episode_id "00000000-0000-0000-0000-000000000001"
  @model_content_limit 12_288
  @fields [
    :actor,
    :content,
    :destination,
    :event_kind,
    :event_ref,
    :native_input_id,
    :occurred_at,
    :occurred_at_source,
    :revision,
    :source,
    :source_capabilities,
    :source_item_ref
  ]
  @event_kinds [:message, :edit, :delete, :event]
  @occurred_at_sources [:source, :ingress]
  @actor_kinds [:user, :app, :bot, :system]
  @source_kind_regex ~r/\A[a-z][a-z0-9_-]{0,63}\z/
  @emoji_name_regex ~r/\A[a-z0-9_+\-]+\z/
  @slack_post_destination_regex ~r/\Aslack-source:v1:[A-Z0-9]+:[A-Z0-9]+:(?:channel|thread:[0-9]{10,}\.[0-9]{1,6})\z/
  @maximum_post_destinations 8

  @enforce_keys @fields
  defstruct @fields

  @type actor :: %{kind: :user | :app | :bot | :system, ref: String.t()}
  @type source :: %{kind: String.t(), ref: String.t()}
  @type source_capabilities :: %{
          optional(String.t()) => %{String.t() => [String.t()] | nil}
        }
  @type destination :: %{
          transport: String.t(),
          conversation_ref: String.t(),
          thread_ref: String.t() | nil
        }
  @type t :: %__MODULE__{
          actor: actor(),
          content: map(),
          destination: destination(),
          event_kind: :message | :edit | :delete | :event,
          event_ref: String.t(),
          native_input_id: String.t(),
          occurred_at: DateTime.t(),
          occurred_at_source: :source | :ingress,
          revision: pos_integer(),
          source: source(),
          source_capabilities: source_capabilities(),
          source_item_ref: String.t() | nil
        }

  @spec new(keyword() | map()) :: {:ok, t()} | {:error, term()}
  def new(attributes) do
    with {:ok, attributes} <- normalize_attributes(attributes),
         input <- struct!(__MODULE__, attributes),
         input <- normalize(input),
         :ok <- validate(input) do
      {:ok, input}
    end
  end

  @spec prepare(t()) :: {:ok, t()} | {:error, term()}
  def prepare(%__MODULE__{} = input) do
    input
    |> Map.from_struct()
    |> new()
  end

  def prepare(_input), do: {:error, {:invalid_input, :type}}

  @spec dedupe_key(t()) :: String.t()
  def dedupe_key(%__MODULE__{} = input) do
    digest =
      CanonicalJSON.digest([input.source.kind, input.source.ref, input.event_ref])

    "ingress-event:#{digest}"
  end

  @spec fingerprint(t()) :: String.t()
  def fingerprint(%__MODULE__{} = input) do
    input
    |> fingerprint_document()
    |> without_transcripts()
    |> CanonicalJSON.digest()
  end

  @spec document(t()) :: map()
  def document(%__MODULE__{} = input) do
    %{
      "actor" => %{"kind" => Atom.to_string(input.actor.kind), "ref" => input.actor.ref},
      "content" => input.content,
      "event_kind" => Atom.to_string(input.event_kind),
      "event_ref" => input.event_ref,
      "native_input_id" => input.native_input_id,
      "occurred_at" => DateTime.to_iso8601(input.occurred_at),
      "occurred_at_source" => Atom.to_string(input.occurred_at_source),
      "revision" => input.revision,
      "source" => %{"kind" => input.source.kind, "ref" => input.source.ref},
      "source_capabilities" => input.source_capabilities,
      "source_item_ref" => input.source_item_ref,
      "destination" => %{
        "conversation_ref" => input.destination.conversation_ref,
        "thread_ref" => input.destination.thread_ref,
        "transport" => input.destination.transport
      }
    }
  end

  @spec model_document(t()) :: map()
  # What the source can do reaches the router as the actions and reactions its
  # response format offers; a capability map named after one transport's tools
  # repeated that, and misnamed a Chat source as Slack.
  def model_document(%__MODULE__{} = input) do
    %{
      "actor" => %{"kind" => Atom.to_string(input.actor.kind), "ref" => input.actor.ref},
      "content" => input.content |> model_content() |> trim_text(),
      "event_kind" => Atom.to_string(input.event_kind),
      "occurred_at" => input.occurred_at |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
      "source" => %{"kind" => input.source.kind, "ref" => input.source.ref}
    }
  end

  @doc """
  What routing may do with this input. Every input may start or join work,
  or be left alone; a source that can take a reaction may get one; and a
  person writing in Slack or Chat may get a quick reply, a sentence or two
  routing writes itself instead of starting work. A deletion withdraws a
  message, so it can only reach the work that owns that message, or be left
  alone: nothing answers, reacts to or starts work for a message that is gone.
  """
  @spec allowed_actions(t()) :: [
          :start_episode | :continue_episode | :reply | :ask | :quick_reply | :react | :ignore
        ]
  def allowed_actions(%__MODULE__{event_kind: :delete}), do: [:continue_episode, :ignore]

  def allowed_actions(%__MODULE__{} = input) do
    [:start_episode, :continue_episode, :reply] ++
      if(clarification?(input), do: [:ask], else: []) ++
      if(quick_reply?(input), do: [:quick_reply], else: []) ++
      if(Map.has_key?(input.source_capabilities, "react"), do: [:react], else: []) ++
      [:ignore]
  end

  defp quick_reply?(%__MODULE__{actor: %{kind: :user}, source: %{kind: kind}}),
    do: kind in ["slack", "control_plane"]

  defp quick_reply?(_input), do: false

  defp clarification?(%__MODULE__{event_kind: :message} = input), do: quick_reply?(input)
  defp clarification?(_input), do: false

  @spec reaction_names(t()) :: :any | [String.t()] | nil
  def reaction_names(%__MODULE__{
        source_capabilities: %{"react" => %{"emoji_names" => nil}}
      }),
      do: :any

  def reaction_names(%__MODULE__{
        source_capabilities: %{"react" => %{"emoji_names" => names}}
      }),
      do: names

  def reaction_names(%__MODULE__{}), do: nil

  @spec actor_ref(t()) :: String.t()
  def actor_ref(%__MODULE__{} = input) do
    "#{input.source.kind}:#{input.actor.kind}:#{input.actor.ref}"
  end

  defp trim_text(%{"text" => text} = content) when is_binary(text),
    do: %{content | "text" => text |> String.replace("\r\n", "\n") |> String.trim()}

  defp trim_text(content), do: content

  @doc "Keep a verified review parent's words as context without changing the signed comment."
  def with_review_parent(%__MODULE__{source: %{kind: "github"}} = input, %{
        "id" => id,
        "body" => body
      }) do
    content = Map.put(input.content, "review_parent", %{"id" => id, "body" => ""})
    available = @content_limit - byte_size(CanonicalJSON.encode!(content))
    # An escaped JSON character takes at most six bytes. Leave the payload
    # intact even when the signed webhook already used its entire budget.
    limit = min(4_096, div(available, 6))

    if limit >= 3,
      do: %{input | content: put_in(content, ["review_parent", "body"], Text.cut(body, limit))},
      else: input
  end

  # Keep both sides of a short follow-up ahead of a potentially very long
  # PR description. The original payload stays available to Work.
  defp model_content(%{
         "event_name" => "pull_request_review_comment",
         "review_parent" => parent,
         "payload" => %{"pull_request" => pull, "comment" => comment}
       }) do
    preview = %{
      "event_name" => "pull_request_review_comment",
      "number" => pull["number"],
      "review_parent" => parent,
      "text" => comment["body"],
      "path" => comment["path"]
    }

    case Ryker.GitHub.Payload.fit(preview, @model_content_limit) do
      {:ok, fitted} -> fitted
      {:error, :too_large} -> model_content(preview)
    end
  end

  # A large GitHub issue description can take the entire preview. Keep the matched
  # question, intervening discussion and actual human reply together for routing.
  defp model_content(%{
         "event_name" => "issue_comment",
         "push_offer" => offer,
         "payload" => %{"comment" => %{"body" => text}, "issue" => %{"number" => number}}
       }) do
    %{
      "event_name" => "issue_comment",
      "number" => number,
      "push_offer" => offer,
      "text" => text
    }
  end

  defp model_content(content) do
    encoded = CanonicalJSON.encode!(content)

    if byte_size(encoded) <= @model_content_limit do
      content
    else
      %{
        "json_preview" => String.byte_slice(encoded, 0, @model_content_limit),
        "original_bytes" => byte_size(encoded),
        "truncated" => true
      }
    end
  end

  defp normalize_attributes(attributes) when is_list(attributes) do
    if Keyword.keyword?(attributes) and
         Enum.uniq(Keyword.keys(attributes)) == Keyword.keys(attributes) do
      attributes |> Map.new() |> normalize_attributes()
    else
      {:error, {:invalid_input, :fields}}
    end
  end

  defp normalize_attributes(%{} = attributes) do
    if Maps.exact_keys?(attributes, @fields),
      do: {:ok, attributes},
      else: {:error, {:invalid_input, :fields}}
  end

  defp normalize_attributes(_attributes), do: {:error, {:invalid_input, :fields}}

  defp normalize(%__MODULE__{occurred_at: %DateTime{} = occurred_at} = input),
    do: %{input | occurred_at: UTCDateTime.to_usec(occurred_at)}

  defp normalize(input), do: input

  defp validate(%__MODULE__{} = input) do
    validations = [
      {valid_actor?(input.actor), :actor},
      {valid_destination?(input.destination), :destination},
      {input.event_kind in @event_kinds, :event_kind},
      {Reference.valid?(input.event_ref), :event_ref},
      {Reference.valid?(input.native_input_id), :native_input_id},
      {input.occurred_at_source in @occurred_at_sources, :occurred_at_source},
      {is_integer(input.revision) and input.revision > 0 and
         input.revision <= @maximum_revision, :revision},
      {valid_source?(input.source), :source},
      {valid_source_capabilities?(input.source_capabilities), :source_capabilities},
      {optional_reference?(input.source_item_ref), :source_item_ref},
      {not Map.has_key?(input.source_capabilities, "react") or
         not is_nil(input.source_item_ref), :source_item_ref},
      {not Map.has_key?(input.source_capabilities, "post_slack_message") or
         (input.source.kind in ["slack", "control_plane"] and input.actor.kind == :user and
            not is_nil(input.source_item_ref)), :source_capabilities},
      {not Map.has_key?(input.source_capabilities, "publication_lifecycle") or
         (input.source.kind == "webhook" and input.actor.kind == :system), :source_capabilities},
      {post_capability_matches_source?(input), :source_capabilities},
      {UTCDateTime.utc?(input.occurred_at), :occurred_at}
    ]

    with :ok <- validate_fields(validations),
         :ok <- validate_content(input.content) do
      validate_episode_envelope(input)
    end
  end

  defp validate_content(content) when is_map(content) do
    case CanonicalJSON.validate(content, max_bytes: @content_limit) do
      :ok -> :ok
      {:error, reason} -> {:error, {:invalid_input, :content, reason}}
    end
  end

  defp validate_content(_content), do: {:error, {:invalid_input, :content}}

  defp validate_episode_envelope(input) do
    command = %Episodes.Command.AdmitInput{
      actor_ref: actor_ref(input),
      destination: input.destination,
      episode_id: @envelope_episode_id,
      episode_key: "ingress-input-envelope",
      linked_episode_id: nil,
      native_input_id: input.native_input_id,
      occurred_at: input.occurred_at,
      payload: document(input),
      revision: input.revision,
      turn_ref: "ingress-input-envelope-turn"
    }

    case Episodes.Command.prepare(command) do
      {:ok, _command} -> :ok
      {:error, {:invalid_command, field}} -> {:error, {:invalid_input, :episode_envelope, field}}
    end
  end

  # Ingress-assigned occurrence time changes when an authenticated delivery is
  # reconstructed on retry. It is receipt metadata, not sender identity. The
  # stable event id, revision, actor, content, source, and destination still
  # conflict if a sender reuses an event id for different work.
  defp fingerprint_document(%__MODULE__{occurred_at_source: :ingress} = input) do
    input |> document() |> Map.delete("occurred_at")
  end

  # GitHub authenticates the raw request body, not the delivery header. Keep
  # the first observed header for audit without letting a rewritten header
  # turn one captured signed body into a second event. The verified parent
  # was read separately, and a retry must keep its first observed text.
  defp fingerprint_document(%__MODULE__{source: %{kind: "github"}} = input) do
    update_in(document(input), ["content"], &Map.drop(&1, ~w(delivery_ref review_parent)))
  end

  defp fingerprint_document(input), do: document(input)

  # A recording's transcript, or why it has none, is what Ryker made of it,
  # not what the sender sent, and a Slack voice message's words are filled in
  # after it is recorded. Slack's redelivery and routing's commit both compare
  # fingerprints, so they read one before the words and after. The recording
  # itself, its artifact and digest, still counts.
  defp without_transcripts(%{"content" => %{"files" => files} = content} = document)
       when is_list(files) do
    %{
      document
      | "content" => %{content | "files" => Enum.map(files, &Transcription.without_outcome/1)}
    }
  end

  defp without_transcripts(document), do: document

  defp validate_fields(fields) do
    Enum.reduce_while(fields, :ok, fn
      {true, _field}, :ok -> {:cont, :ok}
      {false, field}, :ok -> {:halt, {:error, {:invalid_input, field}}}
    end)
  end

  defp valid_actor?(%{kind: kind, ref: ref} = actor) when kind in @actor_kinds,
    do: map_size(actor) == 2 and Reference.valid?(ref)

  defp valid_actor?(_actor), do: false

  defp valid_source?(%{kind: kind, ref: ref} = source) do
    map_size(source) == 2 and is_binary(kind) and Regex.match?(@source_kind_regex, kind) and
      Reference.valid?(ref)
  end

  defp valid_source?(_source), do: false

  defp valid_source_capabilities?(%{} = capabilities) do
    allowed = ["post_slack_message", "publication_lifecycle", "react"]

    Maps.only_keys?(capabilities, allowed) and
      (not Map.has_key?(capabilities, "react") or
         valid_reaction_capability?(capabilities["react"])) and
      (not Map.has_key?(capabilities, "post_slack_message") or
         valid_post_capability?(capabilities["post_slack_message"])) and
      (not Map.has_key?(capabilities, "publication_lifecycle") or
         valid_publication_lifecycle_capability?(capabilities["publication_lifecycle"]))
  end

  defp valid_source_capabilities?(_capabilities), do: false

  defp valid_reaction_capability?(%{"emoji_names" => nil} = capability),
    do: map_size(capability) == 1

  defp valid_reaction_capability?(%{"emoji_names" => names} = capability)
       when is_list(names) and names != [] and length(names) <= 64 do
    map_size(capability) == 1 and names == Enum.sort(Enum.uniq(names)) and
      Enum.all?(names, &emoji_name?/1)
  end

  defp valid_reaction_capability?(_capability), do: false

  defp valid_post_capability?(%{"destination_refs" => refs} = capability)
       when is_list(refs) and refs != [] and length(refs) <= @maximum_post_destinations do
    map_size(capability) == 1 and refs == Enum.sort(Enum.uniq(refs)) and
      Enum.all?(refs, &Reference.valid?/1)
  end

  defp valid_post_capability?(_capability), do: false

  defp valid_publication_lifecycle_capability?(
         %{
           "environments" => environments,
           "kinds" => kinds,
           "repositories" => repositories,
           "targets" => targets
         } = capability
       ) do
    map_size(capability) == 4 and scope_references?(environments) and scope_references?(kinds) and
      Enum.all?(kinds, &(&1 in Publication.DeploymentSignal.kinds())) and
      scope_references?(repositories) and scope_references?(targets)
  end

  defp valid_publication_lifecycle_capability?(_capability), do: false

  defp scope_references?(values) when is_list(values) and values != [] and length(values) <= 64 do
    values == Enum.sort(Enum.uniq(values)) and Enum.all?(values, &Reference.valid?/1)
  end

  defp scope_references?(_values), do: false

  defp post_capability_matches_source?(%__MODULE__{
         source: %{kind: "slack", ref: workspace_ref},
         source_capabilities: %{
           "post_slack_message" => %{"destination_refs" => destination_refs}
         }
       }) do
    workspace_prefix = "slack-source:v1:#{workspace_ref}:"

    Enum.all?(destination_refs, fn destination_ref ->
      String.starts_with?(destination_ref, workspace_prefix) and
        Regex.match?(@slack_post_destination_regex, destination_ref)
    end)
  end

  defp post_capability_matches_source?(%__MODULE__{
         destination: %{
           conversation_ref: conversation_ref,
           thread_ref: conversation_ref,
           transport: "control_plane"
         },
         source: %{kind: "control_plane", ref: "local"},
         source_capabilities: %{
           "post_slack_message" => %{"destination_refs" => [conversation_ref]}
         }
       }),
       do: String.starts_with?(conversation_ref, "control-plane:lab:")

  defp post_capability_matches_source?(%__MODULE__{
         source_capabilities: %{"post_slack_message" => _capability}
       }),
       do: false

  defp post_capability_matches_source?(%__MODULE__{}), do: true

  defp emoji_name?(value) do
    is_binary(value) and byte_size(value) <= 80 and Regex.match?(@emoji_name_regex, value)
  end

  defp valid_destination?(
         %{transport: transport, conversation_ref: conversation, thread_ref: thread} = destination
       ) do
    map_size(destination) == 3 and Reference.valid?(transport) and Reference.valid?(conversation) and
      optional_reference?(thread)
  end

  defp valid_destination?(_destination), do: false

  defp optional_reference?(nil), do: true
  defp optional_reference?(value), do: Reference.valid?(value)
end
