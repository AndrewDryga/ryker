defmodule Ryker.Ingress.Inbox.Entry do
  @moduledoc """
  One immutable source input plus its eventual admission decision.

  The input columns never change, with one exception: a voice message
  recorded before its transcript has the words, or why there are none, filled
  into its content once, while `awaiting_transcript_until` holds routing off
  (`Ryker.Transcription`). Admission fills the decision columns and optional
  episode link exactly once in a later transaction.
  """
  use Ryker, :schema
  alias Ryker.CanonicalJSON
  alias Ryker.Episodes

  @source_identity_fields ~w(id destination_transport destination_conversation_ref source_item_ref native_input_id revision)a

  schema "ingress_inbox_entries" do
    field(:dedupe_key, :string)
    field(:event_fingerprint, :string)
    field(:source_kind, :string)
    field(:source_ref, :string)
    field(:github_withdrawn_at, :utc_datetime_usec)
    field(:event_ref, :string)
    field(:event_kind, Ecto.Enum, values: [:message, :edit, :delete, :event])
    field(:native_input_id, :string)
    field(:source_item_ref, :string)
    field(:slack_audience, Ecto.Enum, values: [:ambient, :direct, :mention])
    field(:slack_bot_user_ref, :string)
    field(:actor_kind, Ecto.Enum, values: [:user, :app, :bot, :system])
    field(:actor_ref, :string)
    field(:github_actor_login, :string)
    field(:source_capabilities, CanonicalJSON.Type)
    field(:destination_transport, :string)
    field(:destination_conversation_ref, :string)
    field(:destination_thread_ref, :string)
    field(:revision, :integer)
    field(:occurred_at, :utc_datetime_usec)
    field(:occurred_at_source, Ecto.Enum, values: [:source, :ingress])
    field(:content, CanonicalJSON.Type)
    field(:source_envelope, CanonicalJSON.Type)
    field(:engagement_receipt, CanonicalJSON.Type)
    field(:admission_context, CanonicalJSON.Type)
    field(:admission_context_fingerprint, :string)
    field(:execution_mode, Ecto.Enum, values: [:live, :shadow], default: :live)
    field(:work_profile, CanonicalJSON.Type)
    field(:work_policy, :string)
    field(:work_policy_digest, :string)
    field(:repository_ref, :string)

    field(:status, Ecto.Enum,
      values: [:pending, :blocked, :decided, :superseded],
      default: :pending
    )

    field(:decision_ref, :string)
    field(:decision_fingerprint, :string)

    field(:decision_action, Ecto.Enum,
      values: [:start_episode, :continue_episode, :reply, :ask, :quick_reply, :react, :ignore]
    )

    field(:decision_document, CanonicalJSON.Type)
    field(:attempt_count, :integer, default: 0)
    field(:execution_generation, :integer, default: 1)
    field(:validation_generation, :integer, default: 1)
    field(:lease_ref, :string)
    field(:lease_owner, :string)
    field(:lease_expires_at, :utc_datetime_usec)
    field(:routing_batch_ref, :binary_id)
    field(:next_attempt_at, :utc_datetime_usec)
    field(:awaiting_transcript_until, :utc_datetime_usec)
    field(:last_error_code, :string)
    field(:last_error_detail, :string)
    field(:operational_pruned_at, :utc_datetime_usec)
    belongs_to(:episode, Episodes.Episode)

    timestamps()
  end

  @type t :: %__MODULE__{}

  @doc "Whether a source reloaded under locks is the exact input used to acquire them."
  def same_source?(%__MODULE__{} = entry, %__MODULE__{} = other) do
    Map.take(entry, @source_identity_fields) == Map.take(other, @source_identity_fields)
  end
end
