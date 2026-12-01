defmodule Ryker.Ingress.KeepGithubActorLoginsMigrationTest do
  use Ryker.MigrationCase
  alias Ecto.Adapters.SQL

  @previous 20_261_128_120_000
  @version 20_261_201_000_100

  # The Usage table needs the login from historical entries before retention
  # removes the bodies. A payload about a different account cannot name the actor.
  test "only the matching GitHub sender is backfilled on existing entries" do
    in_scratch_schema("github_actor_logins", fn repo, prefix ->
      assert migrate!(repo, prefix, @previous) |> List.last() == @previous

      for {case_ref, source, sender} <- [
            {"sender", "github", %{"id" => 42, "login" => "example-user"}},
            {"bot", "github", %{"id" => 42, "login" => "example-app[bot]"}},
            {"managed", "github", %{"id" => 42, "login" => "example-user_org"}},
            {"mismatch", "github", %{"id" => 43, "login" => "other-user"}},
            {"pruned", "github", nil},
            {"invalid", "github", %{"id" => 42, "login" => "not a login"}},
            {"webhook", "webhook", %{"id" => 42, "login" => "other-source"}}
          ] do
        content =
          if sender, do: %{"payload" => %{"sender" => sender}}, else: %{"retention" => "pruned"}

        SQL.query!(
          repo,
          """
          INSERT INTO ingress_inbox_entries (
            id, source_kind, source_ref, event_ref, event_kind, native_input_id,
            actor_kind, actor_ref, destination_transport, destination_conversation_ref,
            revision, occurred_at, content, status, inserted_at, updated_at,
            source_capabilities, dedupe_key, event_fingerprint
          ) VALUES (
            $1::text::uuid, $2, 'demo', $3, 'message', $3,
            'user', 'github-user:42', $2, 'demo', 1, now(), $4, 'pending',
            now(), now(), '{}', $3, $5
          )
          """,
          [
            Ecto.UUID.generate(),
            source,
            case_ref,
            Jason.encode!(content),
            String.duplicate("a", 64)
          ]
        )
      end

      assert migrate!(repo, prefix, @version) == [@version]

      assert SQL.query!(
               repo,
               "SELECT event_ref, github_actor_login FROM ingress_inbox_entries ORDER BY event_ref",
               []
             ).rows == [
               ["bot", "example-app[bot]"],
               ["invalid", nil],
               ["managed", "example-user_org"],
               ["mismatch", nil],
               ["pruned", nil],
               ["sender", "example-user"],
               ["webhook", nil]
             ]
    end)
  end
end
