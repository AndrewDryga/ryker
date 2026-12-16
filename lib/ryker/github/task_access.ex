defmodule Ryker.GitHub.TaskAccess do
  @moduledoc "Authorizes a human GitHub instruction against current repository task access."
  alias Ryker.CoopFleet
  alias Ryker.GitHub.{Binding, CIRepairAuthority, Client}
  alias Ryker.GitObject
  alias Ryker.Ingress
  alias Ryker.Maps
  alias Ryker.Settings

  @doc "The saved authority an applied GitHub task grant depends on."
  def authority_configuration(snapshot) do
    %{
      github: Map.take(snapshot.github, [:enabled, :app_id, :api_url, :bot_actor_id]),
      bindings:
        Enum.map(
          snapshot.github_bindings,
          &Map.take(&1, [
            :name,
            :installation_id,
            :repository_id,
            :repository_ref,
            :ryker_actor_id
          ])
        ),
      repositories:
        Enum.map(
          snapshot.repositories,
          &Map.take(&1, [
            :ref,
            :github_repository,
            :github_access,
            :base_branch,
            :github_ci_repair
          ])
        ),
      environments:
        Enum.map(snapshot.environments, fn environment ->
          {environment.ref, Settings.Environment.repository_refs(environment),
           Settings.Environment.writable_refs(environment), environment.parallel_goal_limit}
        end),
      policies:
        for template <- CoopFleet.JobTemplates.from_settings(snapshot),
            template.purpose == :contributor do
          {template.policy_name, template.policy_digest}
        end
    }
  end

  @doc "Recheck the sender's write access before starting work in the event's own repository."
  def authorize(
        %Ingress.Inbox.Entry{content: %{"event_name" => "ryker_ci_repair"}} = entry,
        repository,
        options
      ),
      do: policy(entry, repository, options)

  def authorize(entry, repository, options) do
    with {:ok, _policy} <- policy(entry, repository, options),
         %{binding: binding} = configured <- Map.fetch!(options.bindings, entry.source_ref),
         :ok <- options.repository_access.(binding, entry.content["payload"]),
         {:ok, pull} <- comment_target(entry, configured),
         {:ok, policy} <- policy(entry, repository, options) do
      {:ok, Maps.put_present(policy, :publication_pull, pull)}
    end
  end

  # An untracked PR can start a new task. A top-level comment identifies the
  # PR but carries no branch or head. Read them after checking Write, before
  # taking the task locks. A failed lookup must never become a new draft.
  defp comment_target(%{event_kind: kind, content: content}, configured)
       when kind in [:message, :edit] do
    case content do
      %{
        "event_name" => "issue_comment",
        "payload" => %{"issue" => %{"pull_request" => %{}} = issue}
      } ->
        own_pull(issue, configured, :current)

      %{"event_name" => name, "payload" => %{"pull_request" => pull}}
      when name in ["pull_request_review_comment", "pull_request_review"] ->
        own_pull(pull, configured, get_in(pull, ["head", "sha"]))

      _other ->
        {:ok, nil}
    end
  end

  defp comment_target(_entry, _configured), do: {:ok, nil}

  defp own_pull(
         %{"user" => %{"type" => "Bot", "id" => actor}} = signed,
         %{binding: %{ryker_actor_id: actor} = binding} = configured,
         expected
       ) do
    with true <- signed["state"] == "open",
         true <- expected == :current or GitObject.id?(expected),
         %{read_client: %Client{} = client, base_branch: base} when is_binary(base) <- configured,
         {:ok, pull} <-
           Client.CIRepair.identity(
             client,
             binding.repository_full_name,
             binding.repository_id,
             signed["number"]
           ),
         true <- pull["state"] == "open" and not pull["merged"],
         true <- pull["author_type"] == "Bot" and pull["author_id"] == actor,
         true <- pull["head_repository_id"] == binding.repository_id,
         true <- pull["base_branch"] == String.replace_prefix(base, "refs/heads/", ""),
         true <- pull["branch"] != pull["base_branch"],
         true <- expected == :current or expected == pull["head"] do
      {:ok, pull}
    else
      {:error, {:github_protocol_error, _}} -> {:error, :task_instruction_not_authorized}
      {:error, reason} -> {:error, {:github_repository_access_unavailable, reason}}
      _unverified -> {:error, :task_instruction_not_authorized}
    end
  end

  defp own_pull(_other, _configured, _expected), do: {:ok, nil}

  @doc "Resolve the unchanged local grant, also under the task-start settings fence."
  def policy(
        %Ingress.Inbox.Entry{content: %{"event_name" => "ryker_ci_repair"}} = entry,
        repository,
        options
      ) do
    with {:ok, {_entry, _actor}} <- CIRepairAuthority.instruction(entry, repository),
         %{binding: binding, repository: ^repository, policy: policy} <-
           Map.get(options.bindings, entry.source_ref),
         :ok <- Binding.authorize_payload(binding, entry.content["payload"]),
         {:ok, snapshot} <- Settings.fetch(),
         true <- authority_configuration(snapshot) == options.configuration do
      {:ok,
       Map.take(policy, [:name, :digest, :environment_ref, :repository_ref, :repository_context])}
    else
      _revoked -> {:error, :task_instruction_not_authorized}
    end
  end

  def policy(
        %Ingress.Inbox.Entry{
          execution_mode: :live,
          source_kind: "github",
          source_ref: source,
          destination_transport: "github",
          actor_kind: :user,
          actor_ref: actor,
          content: %{"payload" => payload}
        },
        repository,
        options
      ) do
    with %{binding: binding, repository: ^repository, policy: %{} = policy} <-
           Map.get(options.bindings, source),
         %{"sender" => %{"id" => sender, "type" => "User"}} <- payload,
         true <- actor == "github-user:#{sender}",
         :ok <- Binding.authorize_payload(binding, payload),
         {:ok, snapshot} <- Settings.fetch(),
         true <- snapshot.github.enabled,
         true <- authority_configuration(snapshot) == options.configuration do
      {:ok,
       Map.take(policy, [
         :name,
         :digest,
         :environment_ref,
         :repository_ref,
         :repository_context
       ])}
    else
      _invalid -> {:error, :task_instruction_not_authorized}
    end
  end

  def policy(_entry, _repository, _options),
    do: {:error, :task_instruction_not_authorized}
end
