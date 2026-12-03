defmodule Ryker.Admission.RoutingQuestionDeliveryMigrationsTest do
  use Ryker.MigrationCase
  alias Ecto.Adapters.SQL
  alias Ryker.Admission.Decision
  alias Ryker.CanonicalJSON
  alias Ryker.Delivery
  alias Ryker.Ingress
  alias Ryker.Slack

  @cancellation 20_261_203_100_100
  @recognition 20_261_203_100_200

  test "cancellation preserves pending and delivered custody without manufacturing a delivery" do
    in_scratch_schema("question_cancellation", fn repo, prefix ->
      migrate!(repo, prefix, Ryker.TestMigrations.version_before(@cancellation))
      {_entry, pending} = response!(repo, prefix, :pending)
      {_entry, delivered} = response!(repo, prefix, :delivered)
      assert migrate!(repo, prefix, @cancellation) == [@cancellation]

      assert repo.get!(Delivery.RoutingResponse, pending.id, prefix: prefix).document ==
               pending.document

      assert repo.get!(Delivery.RoutingResponse, delivered.id, prefix: prefix).external_receipt ==
               delivered.external_receipt

      cancelled = repo.update!(Delivery.RoutingResponse.Changeset.cancel(pending), prefix: prefix)
      assert cancelled.status == :cancelled
      assert cancelled.document_fingerprint == pending.document_fingerprint
      assert cancelled.external_receipt == nil
      assert cancelled.delivered_at == nil

      assert_raise Postgrex.Error, fn ->
        SQL.query!(
          repo,
          "UPDATE #{prefix}.delivery_routing_responses SET external_receipt = '{}' WHERE id = $1",
          [Ecto.UUID.dump!(pending.id)]
        )
      end

      assert repo.get!(Delivery.RoutingResponse, delivered.id, prefix: prefix).status ==
               :delivered
    end)
  end

  test "content-free question identities are scoped unique and independent of pruned input history" do
    in_scratch_schema("question_recognition", fn repo, prefix ->
      migrate!(repo, prefix, Ryker.TestMigrations.version_before(@recognition))
      {entry, delivered} = response!(repo, prefix, :delivered)
      assert migrate!(repo, prefix, @recognition) == [@recognition]

      assert repo.get!(Delivery.RoutingResponse, delivered.id, prefix: prefix).document ==
               delivered.document

      attributes = %{
        id: Ecto.UUID.generate(),
        transport: delivered.transport,
        conversation_ref: delivered.conversation_ref,
        message_ref: delivered.external_receipt["message_ref"],
        inserted_at: ~U[2026-10-25 12:00:00.000000Z]
      }

      assert repo.insert_all(Delivery.RoutingQuestionReceipt, [attributes], prefix: prefix) ==
               {1, nil}

      assert_raise Postgrex.Error, fn ->
        repo.insert_all(
          Delivery.RoutingQuestionReceipt,
          [%{attributes | id: Ecto.UUID.generate()}],
          prefix: prefix
        )
      end

      assert repo.insert_all(
               Delivery.RoutingQuestionReceipt,
               [
                 %{
                   attributes
                   | id: Ecto.UUID.generate(),
                     conversation_ref: "slack:TCLARIFY:COTHER"
                 }
               ],
               prefix: prefix
             ) == {1, nil}

      # Audit cleanup deletes the delivery before its input; recognition has
      # no FK to either and must outlive both, not rely on a delivery cascade.
      repo.delete!(delivered, prefix: prefix)
      repo.delete!(entry, prefix: prefix)
      assert repo.aggregate(Delivery.RoutingQuestionReceipt, :count, :id, prefix: prefix) == 2

      assert %{rows: columns} =
               SQL.query!(
                 repo,
                 "SELECT column_name FROM information_schema.columns WHERE table_schema = $1 AND table_name = 'delivery_routing_question_receipts' ORDER BY column_name",
                 [prefix]
               )

      assert List.flatten(columns) == ~w(conversation_ref id inserted_at message_ref transport)
    end)
  end

  defp response!(repo, prefix, status) do
    identity = Ecto.UUID.generate()

    assert {:ok, input} =
             Slack.Input.new(%{
               actor: %{kind: :user, ref: "UASKER"},
               channel_ref: "CCLARIFY",
               content: %{"text" => "Investigate why this service keeps restarting."},
               event_kind: :message,
               event_ref: identity,
               message_ref: "1792900000.#{System.unique_integer([:positive])}",
               occurred_at: ~U[2026-10-25 12:00:00.000000Z],
               revision: 1,
               thread_ref: nil,
               workspace_ref: "TCLARIFY"
             })

    entry =
      repo.insert!(
        Ingress.Inbox.Entry.Changeset.insert(input, identity, :live, nil, %{
          audience: nil,
          bot_user_ref: nil
        }),
        prefix: prefix
      )

    assert {:ok, decision} =
             Decision.parse(%{
               "action" => "quick_reply",
               "episode_ref" => nil,
               "messages" => ["The source is not identified."],
               "reactions" => nil,
               "reason" => "No tools are needed for this response.",
               "relation" => "unrelated",
               "repository" => nil,
               "repository_source" => nil,
               "work_class" => nil
             })

    entry =
      repo.update!(
        Ingress.Inbox.Entry.Changeset.decide(entry, decision, "migration:#{identity}", nil),
        prefix: prefix
      )

    document = %{"message" => "The source is not identified."}

    response =
      repo.insert!(
        Delivery.RoutingResponse.Changeset.insert(
          entry,
          Ecto.UUID.generate(),
          1,
          :message,
          document,
          CanonicalJSON.digest(document)
        ),
        prefix: prefix
      )

    if status == :pending do
      {entry, response}
    else
      receipt = %{
        "delivery_ref" => response.delivery_ref,
        "transport" => response.transport,
        "conversation_ref" => response.conversation_ref,
        "thread_ref" => response.thread_ref,
        "message_ref" => "1792900001.000001"
      }

      delivered =
        repo.update!(
          Delivery.RoutingResponse.Changeset.deliver(
            response,
            receipt,
            CanonicalJSON.digest(receipt),
            ~U[2026-10-25 12:00:01.000000Z]
          ),
          prefix: prefix
        )

      {entry, delivered}
    end
  end
end
