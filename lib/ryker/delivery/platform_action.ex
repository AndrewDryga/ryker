defmodule Ryker.Delivery.PlatformAction do
  @moduledoc false
  use Ryker, :schema
  alias Ryker.CanonicalJSON

  schema "platform_actions" do
    belongs_to(:episode, Ryker.Episodes.Episode)
    belongs_to(:turn, Ryker.Work.Turn)
    field(:action_ref, :string)
    field(:host_slot, :string)

    field(:tool, Ecto.Enum,
      values: [
        :set_slack_reaction,
        :post_slack_message,
        :post_slack_update,
        :set_github_reaction,
        :github_blocked_notice,
        :slack_stop_notice
      ]
    )

    field(:kind, Ecto.Enum, values: [:message, :reaction])
    field(:transport, :string)
    field(:conversation_ref, :string)
    field(:thread_ref, :string)
    field(:source_item_ref, :string)
    field(:document, CanonicalJSON.Type)
    field(:intent_fingerprint, :string)

    field(:status, Ecto.Enum,
      values: [:pending, :blocked, :delivered, :held, :retired],
      default: :pending
    )

    field(:authorization_order, :integer, default: 0)
    field(:thread_receipt, CanonicalJSON.Type)
    field(:first_write_started_at, :utc_datetime_usec)
    field(:attempt_count, :integer, default: 0)
    field(:retry_generation, :integer, default: 0)
    field(:lease_ref, :binary_id)
    field(:lease_owner, :string)
    field(:lease_expires_at, :utc_datetime_usec)
    field(:next_attempt_at, :utc_datetime_usec)
    field(:last_error_code, :string)
    field(:last_error_detail, :string)
    field(:external_receipt, CanonicalJSON.Type)
    field(:external_receipt_fingerprint, :string)
    field(:delivered_at, :utc_datetime_usec)
    timestamps()
  end

  @type t :: %__MODULE__{}
end
