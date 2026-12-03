defmodule Ryker.Repo.Migrations.RememberPublishedQuestionIdentities do
  use Ecto.Migration

  def up do
    create table(:delivery_routing_question_receipts, primary_key: false) do
      add(:id, :uuid, primary_key: true)
      add(:transport, :text, null: false)
      add(:conversation_ref, :text, null: false)
      add(:message_ref, :text, null: false)
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create(
      unique_index(
        :delivery_routing_question_receipts,
        [:transport, :conversation_ref, :message_ref],
        name: :delivery_routing_question_receipts_identity
      )
    )

    create(
      constraint(
        :delivery_routing_question_receipts,
        :delivery_routing_question_receipt_identity_valid,
        check:
          "char_length(transport) BETWEEN 1 AND 1024 AND char_length(conversation_ref) BETWEEN 1 AND 1024 AND char_length(message_ref) BETWEEN 1 AND 1024"
      )
    )
  end

  def down do
    raise "question recognition prevents forgotten prose returning through provider history; restore the pre-deploy backup instead"
  end
end
