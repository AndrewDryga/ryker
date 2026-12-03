defmodule Ryker.Admission.ClarificationsMigrationTest do
  use Ryker.MigrationCase
  alias Ecto.Adapters.SQL
  alias Ryker.Admission.Decision
  alias Ryker.Ingress
  alias Ryker.Slack

  @version 20_261_203_100_000

  test "allowing tracked routing questions preserves retained decisions and their fingerprints" do
    in_scratch_schema("routing_questions", fn repo, prefix ->
      migrate!(repo, prefix, Ryker.TestMigrations.version_before(@version))

      assert {:ok, input} =
               Slack.Input.new(%{
                 actor: %{kind: :user, ref: "UASKER"},
                 channel_ref: "CCLARIFY",
                 content: %{"text" => "Thanks"},
                 event_kind: :message,
                 event_ref: "migration-question",
                 message_ref: "1792900000.000001",
                 occurred_at: ~U[2026-10-25 12:00:00.000000Z],
                 revision: 1,
                 thread_ref: nil,
                 workspace_ref: "TCLARIFY"
               })

      id = Ecto.UUID.generate()

      entry =
        repo.insert!(
          Ingress.Inbox.Entry.Changeset.insert(input, id, :live, nil, %{
            audience: nil,
            bot_user_ref: nil
          }),
          prefix: prefix
        )

      assert {:ok, decision} =
               Decision.parse(%{
                 "action" => "ignore",
                 "episode_ref" => nil,
                 "messages" => nil,
                 "reactions" => nil,
                 "reason" => "No response is needed.",
                 "relation" => "unrelated",
                 "repository" => nil,
                 "repository_source" => nil,
                 "work_class" => nil
               })

      entry =
        repo.update!(
          Ingress.Inbox.Entry.Changeset.decide(entry, decision, "migration-question", nil),
          prefix: prefix
        )

      assert migrate!(repo, prefix, @version) == [@version]

      assert %{rows: [[document, fingerprint]]} =
               SQL.query!(
                 repo,
                 "SELECT decision_document, decision_fingerprint FROM #{prefix}.ingress_inbox_entries WHERE id = $1",
                 [Ecto.UUID.dump!(id)]
               )

      assert Jason.decode!(document) == entry.decision_document
      assert fingerprint == entry.decision_fingerprint

      for {table, name} <- [
            {"ingress_inbox_entries", "ingress_inbox_decision_matches_status"},
            {"standing_assignment_runs", "standing_assignment_run_valid"}
          ] do
        assert %{rows: [[definition, true]]} =
                 SQL.query!(
                   repo,
                   "SELECT pg_get_constraintdef(oid), convalidated FROM pg_constraint WHERE conrelid = $1::text::regclass AND conname = $2",
                   ["#{prefix}.#{table}", name]
                 )

        assert definition =~ "'ask'::text"
      end
    end)
  end
end
