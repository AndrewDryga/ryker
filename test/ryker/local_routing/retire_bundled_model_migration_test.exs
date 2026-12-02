defmodule Ryker.LocalRouting.RetireBundledModelMigrationTest do
  use Ryker.MigrationCase
  alias Ecto.Adapters.SQL
  alias Ryker.TestMigrations

  @version 20_261_202_211_500

  test "upgrading disables the former Compose endpoint and preserves an operator's endpoint" do
    in_scratch_schema("retire_bundled_model", fn repo, prefix ->
      migrate!(repo, prefix, TestMigrations.version_before(@version))

      SQL.query!(
        repo,
        """
        INSERT INTO #{prefix}.installation_settings (host_ref, revision, saved_by, saved_at, inserted_at)
        VALUES ('host-routing', 1, 'operator:test', now(), now())
        """,
        []
      )

      SQL.query!(repo, "INSERT INTO #{prefix}.work_settings (id) VALUES ('host-routing')", [])

      input = Ecto.UUID.generate()

      SQL.query!(
        repo,
        """
        INSERT INTO #{prefix}.ingress_inbox_entries (
          id, dedupe_key, event_fingerprint, source_kind, source_ref, event_ref, event_kind,
          native_input_id, actor_kind, actor_ref, destination_transport, destination_conversation_ref,
          revision, occurred_at, content, status, inserted_at, updated_at, source_capabilities
        ) VALUES ($1::text::uuid, 'dedupe:routing', repeat('a',64), 'slack', 'workspace', 'event', 'message',
          'input', 'user', 'person', 'slack', 'conversation', 1, now(), '{}', 'pending', now(), now(), '{}')
        """,
        [input]
      )

      for {endpoint, expected} <- [
            {"http://routing-model:8080/v1", ["off", nil, nil]},
            {"https://routing-model.example.org/v1",
             ["shadow", "https://routing-model.example.org/v1", "local-instruct"]}
          ] do
        SQL.query!(
          repo,
          """
          UPDATE #{prefix}.work_settings
          SET local_routing_mode = 'shadow', local_routing_endpoint = $1, local_routing_model = 'local-instruct'
          """,
          [endpoint]
        )

        # A claimed attempt is still pending, fenced until next_attempt_at.
        SQL.query!(
          repo,
          """
          INSERT INTO #{prefix}.local_routing_comparisons (
            id, input_id, generation, source_identity, execution_mode, status, local_model,
            attempt_count, next_attempt_at, last_error, inserted_at, updated_at
          ) VALUES
            (gen_random_uuid(), $1::text::uuid, 1, repeat('b',64), 'live', 'pending', 'local-instruct', 1, now(), NULL, now(), now()),
            (gen_random_uuid(), $1::text::uuid, 2, repeat('b',64), 'live', 'failed', 'local-instruct', 1, NULL, 'Earlier outcome', now(), now())
          """,
          [input]
        )

        assert @version in migrate!(repo, prefix, @version)

        assert %{rows: [^expected]} =
                 SQL.query!(
                   repo,
                   """
                   SELECT local_routing_mode, local_routing_endpoint, local_routing_model FROM #{prefix}.work_settings
                   """,
                   []
                 )

        pending =
          if hd(expected) == "off",
            do: ["failed", true, "Bundled comparison server retired."],
            else: ["pending", false, nil]

        assert %{rows: [^pending, ["failed", true, "Earlier outcome"]]} =
                 SQL.query!(
                   repo,
                   """
                   SELECT status, next_attempt_at IS NULL, last_error FROM #{prefix}.local_routing_comparisons ORDER BY generation
                   """,
                   []
                 )

        SQL.query!(repo, "DELETE FROM #{prefix}.local_routing_comparisons", [])
        assert rollback!(repo, prefix) == [@version]
      end
    end)
  end
end
