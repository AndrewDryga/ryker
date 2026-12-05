defmodule Ryker.Knowledge.ReviewedTopicMigrationTest do
  use Ryker.MigrationCase
  alias Ryker.Episodes.Episode
  alias Ryker.Fixtures.Knowledge, as: Fixtures
  alias Ryker.Knowledge.ConversationKnowledge

  @history 20_261_205_000_100
  @usage 20_261_205_000_200

  test "an existing topic remains eligible until its revision is reviewed" do
    destination = %Episode{
      destination_transport: "github",
      destination_conversation_ref: "github:fixture:issues:91"
    }

    {_, topic} = Fixtures.learn!(destination)
    id = String.replace_prefix(topic["source_ref"], "knowledge:", "")
    assert migrate_down(@history) == :ok
    assert migrate_up(@history) == :ok

    assert %ConversationKnowledge{history_only: false, version: 1} =
             Repo.get!(ConversationKnowledge, id)
  end

  test "the Work session count index can be built and removed while the table is in use" do
    in_scratch_schema("knowledge_usage", fn repo, prefix ->
      repo.query!(
        "CREATE TABLE #{prefix}.episode_work_knowledge_exposures(knowledge_id uuid, session_id uuid)"
      )

      opts = [prefix: prefix, log: false]
      assert Ecto.Migrator.up(repo, @usage, migration(@usage), opts) == :ok

      table = "#{prefix}.episode_work_knowledge_exposures"

      valid =
        repo.query!("SELECT indisvalid FROM pg_index WHERE indrelid = $1::text::regclass", [table])

      assert valid.rows == [[true]]

      assert Ecto.Migrator.down(repo, @usage, migration(@usage), opts) == :ok

      remaining =
        repo.query!("SELECT count(*) FROM pg_index WHERE indrelid = $1::text::regclass", [table])

      assert remaining.rows == [[0]]
    end)
  end
end
