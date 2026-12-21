defmodule Ryker.Repo.Migrations.CompleteWorkerModelPrices do
  use Ecto.Migration

  def up do
    # Models are offered by saved price. Only fill the gap for installations
    # without a rate of their own, starting on the day we verified the price.
    execute("""
    INSERT INTO pricing_rates
      (id, execution_target, input_usd_per_million, cached_input_usd_per_million,
       output_usd_per_million, effective_from, revision, provenance, inserted_at)
    SELECT gen_random_uuid(), 'codex:gpt-5.5', 5, 0.50, 30, DATE '2026-12-21',
           1, 'https://developers.openai.com/api/docs/models/gpt-5.5', now()
    WHERE NOT EXISTS (SELECT 1 FROM pricing_rates WHERE execution_target = 'codex:gpt-5.5')
    """)
  end
end
