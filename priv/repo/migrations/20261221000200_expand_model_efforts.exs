defmodule Ryker.Repo.Migrations.ExpandModelEfforts do
  use Ecto.Migration

  @lists [
    routing_models: :work_settings_routing_models_valid,
    conversation_models: :work_settings_conversation_models_valid,
    standard_models: :work_settings_standard_models_valid,
    deep_models: :work_settings_deep_models_valid,
    code_review_models: :work_settings_code_review_models_valid,
    contributor_models: :work_settings_contributor_models_valid,
    schedule_models: :work_settings_schedule_models_valid,
    incident_models: :work_settings_incident_models_valid,
    learning_models: :work_settings_learning_models_valid
  ]

  # Keep ordinary efforts open to custom models. The higher efforts are
  # specific to these provider and model pairs at the time of the migration.
  @ordinary "(codex|claude):[a-z0-9][a-z0-9._-]{0,63}/(low|medium|high|xhigh)"
  @codex "codex:gpt-(5[.]6-(sol|terra)|6-(astra|sol)|6[.]1-(sol|terra)|6[.]2-(sol|astra)|6[.]3-astra)/(max|ultra)"
  @luna "codex:gpt-(5[.]6|6)-luna/max"
  @persistent "codex:gpt-6[.]3-astra/persistent"
  @claude "claude:(claude-fable-5-[12]|claude-(opus|sonnet|haiku)-5-5|fable|opus|sonnet|haiku)/max"
  @expanded Enum.join([@ordinary, @codex, @luna, @persistent, @claude], "|")
  @account "([+]fast)?@[a-z0-9][a-z0-9_-]{0,63}"

  def up, do: recheck("(#{@expanded})" <> @account)

  # A rollback fails until the operator changes any saved higher efforts.
  def down, do: recheck(@ordinary <> @account)

  defp recheck(entry) do
    for {column, name} <- @lists do
      drop(constraint(:work_settings, name))
      create(constraint(:work_settings, name, check: list_check(column, entry)))
    end
  end

  # Reject spaces inside an element before using them to separate targets.
  defp list_check(column, entry) do
    """
    array_ndims(#{column}) = 1 AND cardinality(#{column}) BETWEEN 1 AND 4 AND
    array_position(#{column}, NULL) IS NULL AND
    array_to_string(#{column}, '') !~ ' ' AND
    array_to_string(#{column}, ' ') ~ '^#{entry}( #{entry})*$'
    """
  end
end
