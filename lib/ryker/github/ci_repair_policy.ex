defmodule Ryker.GitHub.CIRepairPolicy do
  @moduledoc "Standing repository and task-scoped CI repair authority."
  alias Ryker.GitHub.CIRepairRound
  alias Ryker.Publication
  alias Ryker.Repo

  def eligibility(repository, binding, pull) do
    eligibility_for(scope(repository, binding, pull), repository, binding, pull)
  end

  def round_eligibility(%{"task_actor" => actor}, repository, binding, pull) do
    if task_actor(repository, binding, pull) == actor,
      do: eligibility_for(:task, repository, binding, pull),
      else: {:error, :head_changed}
  end

  def round_eligibility(_snapshot, repository, binding, pull) do
    eligibility_for(repository.github_ci_repair, repository, binding, pull)
  end

  defp eligibility_for(:off, _repository, _binding, _pull), do: {:error, :disabled}

  defp eligibility_for(scope, repository, binding, pull),
    do: eligible(scope, repository, binding, pull)

  def scope(repository, binding, pull) do
    case task_actor(repository, binding, pull) do
      %{} -> :task
      nil -> repository.github_ci_repair
    end
  end

  def task_actor(repository, binding, %{"branch" => branch, "base_branch" => base} = pull)
      when is_binary(branch) and is_binary(base) do
    repository
    |> task_targets(binding, pull["head"])
    |> Enum.find_value(fn {target, actor} ->
      if target["number"] == pull["number"] and target["head_ref"] == "refs/heads/" <> branch and
           target["base_ref"] == "refs/heads/" <> base,
         do: actor
    end)
  end

  def task_actor(_repository, _binding, _pull), do: nil

  def task_numbers(repository, binding, head) do
    repository
    |> task_targets(binding, head)
    |> Enum.map(fn {target, _actor} -> target["number"] end)
    |> Enum.uniq()
  end

  defp task_targets(%{ref: repository, github_repository: name}, binding, head)
       when is_binary(repository) and is_binary(name) and is_binary(head) do
    Publication.Publication.Query.ci_only_targets(repository, name, head)
    |> Repo.all()
    |> Enum.filter(&same_target_binding?(&1, repository, binding))
    |> Enum.flat_map(fn target ->
      case source_actor(target) do
        %{} = actor -> [{target, actor}]
        nil -> []
      end
    end)
  end

  defp task_targets(_repository, _binding, _head), do: []

  defp same_target_binding?(target, repository, binding) do
    target["kind"] == "existing_pull_request" and target["binding_ref"] == binding.name and
      target["repository_ref"] == repository and target["repository_id"] == binding.repository_id and
      target["installation_id"] == binding.installation_id and
      target["app_actor_id"] == binding.ryker_actor_id
  end

  defp source_actor(%{"authorization" => %{"kind" => "github_user"} = actor}), do: actor

  defp source_actor(
         %{"authorization" => %{"kind" => "repository_ci_policy", "round_id" => id}} = target
       ) do
    case Repo.fetch(CIRepairRound.Query.by_id(id)) do
      {:ok, %{snapshot: %{"target" => ^target, "task_actor" => actor}}} -> actor
      _ordinary_ci_repair -> nil
    end
  end

  defp source_actor(_target), do: nil

  defp eligible(_scope, %{github_access: access}, _binding, _pull) when access != :available,
    do: {:error, :repository_unavailable}

  defp eligible(scope, repository, binding, pull) do
    cond do
      "ryker:no-ci-fix" in pull["labels"] ->
        {:error, :skipped}

      pull["state"] != "open" or pull["merged"] ->
        {:error, :closed}

      pull["repository_id"] != binding.repository_id or
          pull["head_repository_id"] != binding.repository_id ->
        {:error, :fork}

      pull["branch"] in [Map.get(repository, :base_branch), pull["base_branch"]] ->
        {:error, :default_branch}

      true ->
        ownership(scope, binding, pull)
    end
  end

  defp ownership(:all, _binding, _pull), do: :ok
  defp ownership(:task, _binding, _pull), do: :ok

  defp ownership(:own, binding, pull) do
    if pull["author_id"] == binding.ryker_actor_id and pull["author_type"] == "Bot",
      do: :ok,
      else: {:error, :not_owned}
  end
end
