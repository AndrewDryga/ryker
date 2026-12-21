defmodule Ryker.Settings.WorkerPricesMigrationTest do
  use Ryker.MigrationCase
  alias Ecto.Adapters.SQL
  alias Ryker.TestMigrations

  @version 20_261_221_000_300

  # The model picker uses the price table, so a missing rate also hides
  # a model the worker offers. An upgrade must preserve custom prices.
  test "upgrades fill in the missing worker price from its verification day" do
    in_scratch_schema("worker_prices", fn repo, prefix ->
      migrate!(repo, prefix, TestMigrations.version_before(@version))
      assert [@version] = migrate!(repo, prefix, @version)
      assert rates(repo, prefix) == [["5", "0.50", "30", ~D[2026-12-21]]]
    end)
  end

  test "upgrades preserve the operator's own rate" do
    in_scratch_schema("custom_worker_prices", fn repo, prefix ->
      migrate!(repo, prefix, TestMigrations.version_before(@version))

      SQL.query!(repo, """
      INSERT INTO #{prefix}.pricing_rates
        (id, execution_target, input_usd_per_million, cached_input_usd_per_million,
         output_usd_per_million, effective_from, revision, provenance, inserted_at)
      VALUES (gen_random_uuid(), 'codex:gpt-5.5', 1, 0.2, 3, '2026-12-01', 2, 'Custom rate', now())
      """)

      assert [@version] = migrate!(repo, prefix, @version)
      assert rates(repo, prefix) == [["1", "0.2", "3", ~D[2026-12-01]]]
    end)
  end

  defp rates(repo, prefix) do
    SQL.query!(repo, """
    SELECT input_usd_per_million::text, cached_input_usd_per_million::text, output_usd_per_million::text, effective_from
    FROM #{prefix}.pricing_rates WHERE execution_target = 'codex:gpt-5.5'
    """).rows
  end
end
