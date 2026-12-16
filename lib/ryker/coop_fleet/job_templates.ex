defmodule Ryker.CoopFleet.JobTemplates do
  @moduledoc "Controller-owned execution settings, independent of worker advertisements."
  alias Ryker.CanonicalJSON
  alias Ryker.CoopFleet.JobSetup
  alias Ryker.Settings

  @installation [
    :admission,
    :conversational,
    :incident,
    :learning,
    :weekly_review,
    :schedule_governed,
    :schedule_read_only
  ]
  @repository [
    :code_review,
    :conversational,
    :contributor,
    :deep,
    :knowledge,
    :schedule,
    :standard
  ]
  @environment [:code_review, :conversational, :contributor, :deep, :standard]
  @models %{
    admission: :routing_models,
    conversational: :conversation_models,
    code_review: :standard_models,
    standard: :standard_models,
    # Reading a repository to write its RYKER.md is an ordinary task there.
    knowledge: :standard_models,
    deep: :deep_models,
    contributor: :contributor_models,
    schedule: :schedule_models,
    schedule_governed: :schedule_models,
    schedule_read_only: :schedule_models,
    incident: :incident_models,
    learning: :learning_models,
    weekly_review: :learning_models
  }

  # How long Coop keeps an agent running between turns. Only routing sessions
  # are prepared ahead of any message (`Ryker.Admission.ReadyPool`); every other
  # job starts its agent on its first turn and stops it after each, so none
  # holds one of the worker's runtime slots while it idles. A session kept
  # ready is handed out for five minutes less than this
  # (`Ryker.Admission.ReadySessions`), so the agent a message claims is still
  # running when its turn arrives. Coop allows at most an hour.
  @routing_warm_idle_timeout_ms 35 * 60 * 1_000

  # A routing turn that never finished held its conversation for up to the
  # hour every job shared, since a waiting routing turn gives its attempt
  # back (2026-10-04 review). Over 14 days to 2026-10-05 routing attempts took
  # 15 s at the median and 66 s at most.
  @routing_turn_timeout_ms 5 * 60 * 1_000
  @turn_timeout_ms 60 * 60 * 1_000

  defp model_field(purpose), do: Map.get(@models, purpose)

  @doc "The Models setting behind a retained policy name, even after its repository is removed."
  def model_field_for_policy(policy) when is_binary(policy) do
    Enum.find_value(@models, fn {purpose, field} ->
      installation? = purpose in @installation and policy == name(purpose, :installation, "", "")
      repository? = purpose in @repository and String.starts_with?(policy, "ryker-repo-")
      environment? = purpose in @environment and String.starts_with?(policy, "ryker-env-")

      if installation? or
           ((repository? or environment?) and String.ends_with?(policy, "-" <> suffix(purpose))),
         do: field
    end)
  end

  def model_field_for_policy(_missing), do: nil

  @spec warm_idle_timeout_ms(atom()) :: non_neg_integer()
  def warm_idle_timeout_ms(:admission), do: @routing_warm_idle_timeout_ms
  def warm_idle_timeout_ms(_purpose), do: 0

  defp turn_timeout_ms(:admission), do: @routing_turn_timeout_ms
  defp turn_timeout_ms(_purpose), do: @turn_timeout_ms

  def from_settings(snapshot) do
    repositories =
      Enum.filter(snapshot.repositories, &source_available?(&1, snapshot.github_bindings))

    available = MapSet.new(repositories, & &1.ref)

    installation =
      Enum.map(@installation, &template(snapshot.work, &1, :installation, "", "", []))

    repository =
      for repository <- repositories,
          purpose <- @repository,
          purpose != :code_review or is_binary(Map.get(snapshot.work, :code_review_preset)),
          do: template(snapshot.work, purpose, :repository, repository.ref, "", [repository.ref])

    # Work in an environment may change any of its read and write
    # repositories, so each one is a working copy with every other repository
    # mounted read-only beside it. A repository the environment only reads
    # (Andrew, 2026-09-27: "can we here limit read or read/write access per
    # repo?") is never a working copy: it is only ever such a companion.
    environment =
      for environment <- snapshot.environments,
          refs = Settings.Environment.repository_refs(environment),
          length(refs) > 1 and Enum.all?(refs, &MapSet.member?(available, &1)),
          primary <- Settings.Environment.writable_refs(environment),
          purpose <- @environment,
          purpose != :code_review or is_binary(Map.get(snapshot.work, :code_review_preset)) do
        template(snapshot.work, purpose, :environment, environment.ref, primary, [
          primary | List.delete(refs, primary)
        ])
      end

    installation ++ repository ++ environment
  end

  # Runtime provisioning is applied when the exact job is frozen. The policy
  # execution retains its resource field so admitted policy digests still match.
  @resources %{"cpu_millis" => 1_500, "memory_bytes" => 2 * 1_073_741_824, "pids" => 4_096}
  # Coop reserves the same cap for each Compose sidecar. Two reservations
  # need 5.5 GiB, within the usable budget of a stock 8 GiB guest.
  @repository_resources Map.put(@resources, "memory_bytes", 2_816 * 1_048_576)

  @doc "Runtime resources requested for a job, per container."
  def resources(repository? \\ false)
  def resources(true), do: @repository_resources
  def resources(false), do: @resources

  # The template starts without repository setup. JobAuthority resolves a
  # writable source's box and services at its comparison base and the check
  # at the authenticated default branch tip before the job is frozen.
  def execution(work, purpose, repository?) do
    %{
      "model_credentials" => "controller",
      "targets" => Map.fetch!(work, model_field(purpose)),
      "mode" => "normal",
      "environment" => %{},
      "check" => JobSetup.no_check(),
      "resources" => @resources,
      "repository_read_only" => not repository? or purpose != :contributor,
      "egress" => egress(purpose),
      "limits" => %{
        "max_turns" => 100,
        "max_queued_turns" => 20,
        "max_queued_bytes" => 1_048_576,
        "turn_timeout_ms" => turn_timeout_ms(purpose),
        "warm_idle_timeout_ms" => warm_idle_timeout_ms(purpose),
        "max_patch_bytes" => 1_048_576
      }
    }
    |> preset_selection(work, purpose)
  end

  defp preset_selection(execution, %{contributor_preset: name}, :contributor)
       when is_binary(name), do: Map.put(execution, "preset_name", name)

  defp preset_selection(execution, %{code_review_preset: name}, :code_review)
       when is_binary(name), do: Map.put(execution, "preset_name", name)

  defp preset_selection(execution, _work, _purpose), do: execution

  # A knowledge run reads a whole repository with nobody watching, and any
  # file in it can tell the model to fetch or send something, which the open
  # network let it do (2026-10-04 review). It reaches its model provider and
  # nothing else. Coop runs a filtered job only on a worker `coop net setup`
  # qualified, never on the open network instead
  # (deploy/compose/coop/entrypoint.sh).
  defp egress(purpose) when purpose in [:knowledge, :weekly_review],
    do: %{"mode" => "filtered", "rules" => [], "export_destinations" => false}

  defp egress(_purpose), do: %{"mode" => "open", "rules" => [], "export_destinations" => false}

  defp template(work, purpose, scope, scope_ref, repository_ref, refs) do
    document = %{
      "version" => 1,
      "scope" => %{"kind" => Atom.to_string(scope), "ref" => scope_ref, "repositories" => refs},
      "execution" => execution(work, purpose, refs != [])
    }

    # Moving between conversation, standard and deep changes the model, not
    # the allowed work. The WorkProfile admission check compares these rights.
    authority =
      update_in(document, ["execution"], fn execution ->
        execution
        |> Map.delete("targets")
        |> Map.put("credentials", Enum.map(execution["targets"], &Settings.Work.account/1))
      end)

    %{
      purpose: purpose,
      scope_kind: scope,
      scope_ref: scope_ref,
      repository_ref: repository_ref,
      repositories: refs,
      policy_name: name(purpose, scope, scope_ref, repository_ref),
      policy_digest: CanonicalJSON.digest(document),
      authority_digest: CanonicalJSON.digest(authority)
    }
  end

  defp name(:conversational, :installation, _, _), do: "ryker-chat"
  defp name(purpose, :installation, _, _), do: "ryker-" <> suffix(purpose)
  defp name(purpose, :repository, ref, _), do: "ryker-repo-#{ref}-#{suffix(purpose)}"

  defp name(purpose, :environment, ref, repository),
    do: "ryker-env-#{ref}-#{repository}-#{suffix(purpose)}"

  defp suffix(:conversational), do: "conversation"
  defp suffix(purpose), do: purpose |> Atom.to_string() |> String.replace("_", "-")

  defp source_available?(repository, bindings) do
    repository.github_access == :available and is_binary(repository.source_commit) and
      Regex.match?(~r/\A[0-9a-f]{40}\z/, repository.source_commit) and
      Enum.any?(bindings, &(&1.repository_ref == repository.ref))
  end
end
