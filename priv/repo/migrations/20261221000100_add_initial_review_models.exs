defmodule Ryker.Repo.Migrations.AddInitialReviewModels do
  use Ecto.Migration

  @target "(codex|claude):[a-z0-9][a-z0-9._-]{0,63}/(low|medium|high|xhigh)(\\+fast)?@[a-z0-9][a-z0-9_-]{0,63}"

  def up do
    alter table(:work_settings) do
      add(:code_review_models, {:array, :text})
    end

    # Existing workers may predate Astra support. Reuse Deep unless the
    # operator chose a preset. Pending preset jobs include Standard models
    # in their settings digest, so preserve those targets and their order.
    execute("""
    UPDATE work_settings
    SET code_review_models = CASE
      WHEN code_review_preset IS NULL THEN deep_models
      ELSE standard_models
    END
    """)

    alter table(:work_settings) do
      modify(:code_review_models, {:array, :text},
        null: false,
        default: ["codex:gpt-6.3-astra/high@default"]
      )
    end

    create(
      constraint(:work_settings, :work_settings_code_review_models_valid,
        check: """
        array_ndims(code_review_models) = 1 AND cardinality(code_review_models) BETWEEN 1 AND 4 AND
        array_position(code_review_models, NULL) IS NULL AND
        array_to_string(code_review_models, ' ') ~ '^#{@target}( #{@target})*$'
        """
      )
    )

    execute("""
    INSERT INTO pricing_rates
      (id, execution_target, input_usd_per_million, cached_input_usd_per_million,
       output_usd_per_million, effective_from, revision, provenance, inserted_at)
    SELECT gen_random_uuid(), 'codex:gpt-6.3-astra', 8, 0.40, 40, DATE '2026-12-21',
           1, 'https://developers.openai.com/api/docs/pricing', now()
    WHERE NOT EXISTS (SELECT 1 FROM pricing_rates WHERE execution_target = 'codex:gpt-6.3-astra')
    """)
  end
end
