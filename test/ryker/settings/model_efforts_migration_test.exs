defmodule Ryker.Settings.ModelEffortsMigrationTest do
  use Ryker.MigrationCase
  alias Ecto.Adapters.SQL
  alias Ryker.Settings.Work
  alias Ryker.TestMigrations

  @version 20_261_221_000_200
  @columns ~w(routing_models conversation_models standard_models deep_models code_review_models
              contributor_models schedule_models incident_models learning_models)
  @codex ~w(gpt-5.6-sol gpt-5.6-terra gpt-6-sol gpt-6-astra gpt-6.1-sol gpt-6.1-terra
            gpt-6.2-sol gpt-6.2-astra gpt-6.3-astra)
  @claude ~w(claude-fable-5-2 claude-fable-5-1 claude-opus-5-5 claude-sonnet-5-5 claude-haiku-5-5
             fable opus sonnet haiku)

  # From the pinned worker's internal/agent/testdata/acp-session-new catalog.
  # A client can add an effort for just one model, even within the same family.
  test "each model and alias offers exactly the efforts its client accepts" do
    common = ~w(low medium high xhigh)
    assert Work.efforts("codex:gpt-5.5") == common
    assert Work.efforts("codex:custom") == common
    for model <- @claude, do: assert(Work.efforts("claude:" <> model) == common ++ ["max"])

    for model <- ~w(gpt-5.6-luna gpt-6-luna),
        do: assert(Work.efforts("codex:" <> model) == common ++ ["max"])

    for model <- @codex do
      extra = if model == "gpt-6.3-astra", do: ~w(max ultra persistent), else: ~w(max ultra)
      assert Work.efforts("codex:" <> model) == common ++ extra
    end
  end

  # A worker can offer a stronger review than the database lets the operator
  # save. An upgrade or rollback must never silently lower that effort.
  test "each work list accepts model-specific efforts and preserves its saved order on upgrade" do
    in_scratch_schema("model_efforts", fn repo, prefix ->
      migrate!(repo, prefix, TestMigrations.version_before(@version))

      SQL.query!(repo, """
      INSERT INTO #{prefix}.installation_settings (host_ref, revision, saved_by, saved_at, inserted_at)
      VALUES ('host-models', 1, 'operator:test', now(), now())
      """)

      SQL.query!(repo, "INSERT INTO #{prefix}.work_settings (id) VALUES ('host-models')")
      saved = ["claude:custom.model/high+fast@ops_1", "codex:gpt-6.2-sol/xhigh@default"]
      save_all(repo, prefix, saved)
      assert migrate!(repo, prefix, @version) == [@version]
      assert_all(repo, prefix, saved)

      expanded = [
        "codex:gpt-6.3-astra/persistent+fast@ops_1",
        "claude:claude-opus-5-5/max@ops-2",
        "codex:gpt-6.1-terra/ultra@backup",
        "codex:gpt-5.6-luna/max+fast@default"
      ]

      save_all(repo, prefix, expanded)
      assert_all(repo, prefix, expanded)

      for column <- @columns do
        reject(repo, prefix, column, saved ++ ["codex:gpt-6.2-astra/persistent@default"])
      end

      assert_raise Postgrex.Error, ~r/work_settings_\w+_models_valid/, fn ->
        rollback!(repo, prefix)
      end

      assert_all(repo, prefix, expanded)
      verify_targets(repo, prefix)
      save_all(repo, prefix, saved)
      assert rollback!(repo, prefix) == [@version]
      assert_all(repo, prefix, saved)
      for column <- @columns, do: reject(repo, prefix, column, expanded)
    end)
  end

  defp verify_targets(repo, prefix) do
    for model <- @codex, effort <- ~w(max ultra) do
      save_all(repo, prefix, ["codex:#{model}/#{effort}@ops"])
    end

    for model <- @claude, do: save_all(repo, prefix, ["claude:#{model}/max+fast@ops"])
    save_all(repo, prefix, ["codex:gpt-6-luna/max@ops"])

    target = "codex:gpt-6.3-astra/persistent@ops"
    save_all(repo, prefix, [target <> String.duplicate("x", 61)])

    for invalid <- [
          [],
          [nil],
          [[target]],
          List.duplicate(target, 5),
          ["#{target} #{target}"],
          ["codex:gpt-5.6-luna/ultra@ops"],
          ["codex:gpt-6-luna/ultra@ops"],
          ["codex:gpt-5.5/max@ops"],
          ["codex:gpt-6x3-astra/persistent@ops"],
          ["claude:claude-sonnet-5-5/ultra@ops"],
          ["claude:claude-opus-5/max@ops"],
          ["claude:custom/max@ops"],
          ["codex:opus/max@ops"],
          ["codex:gpt-6.3-astra/persistent+fast+fast@ops"],
          ["codex:gpt-6.3-astra/ultra@bad.account"],
          [target <> String.duplicate("x", 62)]
        ] do
      reject(repo, prefix, "code_review_models", invalid)
    end
  end

  defp save_all(repo, prefix, models) do
    assignments = Enum.map_join(@columns, ", ", &"#{&1} = $1")
    SQL.query!(repo, "UPDATE #{prefix}.work_settings SET #{assignments}", [models])
  end

  defp assert_all(repo, prefix, models) do
    columns = Enum.join(@columns, ", ")

    assert SQL.query!(repo, "SELECT #{columns} FROM #{prefix}.work_settings").rows ==
             [List.duplicate(models, length(@columns))]
  end

  defp reject(repo, prefix, column, models) do
    assert_raise Postgrex.Error, ~r/work_settings_#{column}_valid/, fn ->
      SQL.query!(repo, "UPDATE #{prefix}.work_settings SET #{column} = $1", [models])
    end
  end
end
