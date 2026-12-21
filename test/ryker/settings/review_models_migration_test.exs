defmodule Ryker.Settings.ReviewModelsMigrationTest do
  use Ryker.MigrationCase
  alias Ecto.Adapters.SQL
  alias Ryker.TestMigrations

  @version 20_261_221_000_100

  # One pull request took five rounds of review. Give the first pass its
  # own models without losing the accounts, fallbacks or prices of an upgrade.
  test "upgrades start with the operator's deep models and respect a saved Astra price" do
    in_scratch_schema("review_models", fn repo, prefix ->
      migrate!(repo, prefix, TestMigrations.version_before(@version))

      SQL.query!(repo, """
      INSERT INTO #{prefix}.installation_settings (host_ref, revision, saved_by, saved_at, inserted_at)
      VALUES ('host-models', 1, 'operator:test', now(), now())
      """)

      models = ["codex:gpt-6.2-astra/high+fast@work", "claude:claude-opus-5-5/high@backup"]

      SQL.query!(
        repo,
        """
        INSERT INTO #{prefix}.work_settings (id, model_accounts, deep_models)
        VALUES ('host-models', ARRAY['codex@work', 'claude@backup', 'codex@default'], $1)
        """,
        [models]
      )

      SQL.query!(repo, """
      INSERT INTO #{prefix}.pricing_rates
        (id, execution_target, input_usd_per_million, cached_input_usd_per_million,
         output_usd_per_million, effective_from, revision, provenance, inserted_at)
      VALUES (gen_random_uuid(), 'codex:gpt-6.3-astra', 3, 0.3, 12, '2026-12-20', 2, 'Custom rate', now())
      """)

      assert @version in migrate!(repo, prefix, @version)

      assert SQL.query!(
               repo,
               "SELECT code_review_models, deep_models FROM #{prefix}.work_settings"
             ).rows ==
               [[models, models]]

      assert SQL.query!(repo, """
             SELECT provenance FROM #{prefix}.pricing_rates WHERE execution_target = 'codex:gpt-6.3-astra'
             """).rows == [["Custom rate"]]
    end)
  end

  # An admitted review can still be waiting for its worker at upgrade time.
  # Changing the models under its preset changes the job digest and blocks it.
  test "upgrades keep the Standard models used to admit reviews with a preset" do
    in_scratch_schema("preset_review_models", fn repo, prefix ->
      migrate!(repo, prefix, TestMigrations.version_before(@version))

      SQL.query!(repo, """
      INSERT INTO #{prefix}.installation_settings (host_ref, revision, saved_by, saved_at, inserted_at)
      VALUES ('host-preset', 1, 'operator:test', now(), now())
      """)

      standard = ["claude:claude-opus-5-5/high@backup", "codex:gpt-6.2-astra/high+fast@work"]
      deep = ["codex:gpt-6.2-astra/xhigh@work"]

      SQL.query!(
        repo,
        """
        INSERT INTO #{prefix}.work_settings
          (id, model_accounts, standard_models, deep_models, code_review_preset)
        VALUES ('host-preset', ARRAY['codex@work', 'claude@backup', 'codex@default'], $1, $2, 'review')
        """,
        [standard, deep]
      )

      assert @version in migrate!(repo, prefix, @version)

      assert SQL.query!(repo, """
             SELECT code_review_models, code_review_preset, standard_models, deep_models
             FROM #{prefix}.work_settings
             """).rows == [[standard, "review", standard, deep]]
    end)
  end

  test "a fresh installation can choose the worker's Astra model for the first pass" do
    in_scratch_schema("initial_review_models", fn repo, prefix ->
      migrate!(repo, prefix, @version)

      assert SQL.query!(repo, """
             SELECT input_usd_per_million::text, cached_input_usd_per_million::text, output_usd_per_million::text
             FROM #{prefix}.pricing_rates WHERE execution_target = 'codex:gpt-6.3-astra'
             """).rows == [["8", "0.40", "40"]]
    end)
  end
end
