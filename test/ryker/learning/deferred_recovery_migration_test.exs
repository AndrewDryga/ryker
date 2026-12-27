defmodule Ryker.Learning.DeferredRecoveryMigrationTest do
  use Ryker.MigrationCase
  alias Ecto.Adapters.SQL
  alias Ryker.Learning.Batch

  @version 20_261_227_000_200

  # Eight exhausted batches held 88 inputs. Migrating must never grant
  # starts before the dispatcher checks their individual receipts.
  test "installing recovery preserves prior stops and budgets without fabricating a decision" do
    assert migrate_down(@version) == :ok
    id = Ecto.UUID.generate()

    SQL.query!(
      Repo,
      """
      INSERT INTO conversation_learning_batches
      (id, scope_key, transport, conversation_ref, execution_mode, policy, policy_digest,
       status, start_count, start_limit, input_count, error_code, inserted_at, updated_at)
      VALUES ($1, 'scope', 'slack', 'conversation', 'live', 'policy', repeat('a', 64),
              'deferred', 3, 3, 16, 'learning_retry_exhausted', now(), now())
      """,
      [Ecto.UUID.dump!(id)]
    )

    assert migrate_up(@version) == :ok

    assert %Batch{
             status: :deferred,
             start_count: 3,
             start_limit: 3,
             budget_version: 0,
             error_code: "learning_retry_exhausted",
             recovery: nil
           } = Repo.get!(Batch, id)
  end
end
