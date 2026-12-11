defmodule Ryker.GitHub.Confirmations do
  @moduledoc """
  Applies an authenticated GitHub comment command to one exact delivered offer.

  The command is deliberately textual so it works in issue and pull-request
  discussions without granting the model a write credential. The host derives
  the actor and discussion from the signed webhook, reloads the original
  delivery target, and delegates the durable transition to the same state
  services used by Slack and Chat.
  """
  alias Ryker.Behaviors
  alias Ryker.CanonicalJSON
  alias Ryker.Crypto
  alias Ryker.Episodes
  alias Ryker.GitHub.ReviewResolutions
  alias Ryker.Ingress
  alias Ryker.Maps
  alias Ryker.Memories
  alias Ryker.Options
  alias Ryker.Records
  alias Ryker.Reference
  alias Ryker.Repo
  alias Ryker.Schedules
  alias Ryker.Work
  require Logger

  @command_prefix "/ryker confirm"
  @command ~r/\A\/ryker confirm ([A-Za-z0-9_.:-]{1,256})\z/
  @supported_kinds ~w(task_offer schedule_offer automation_change_offer memory_offer preference_offer guidance_offer standing_assignment_offer)

  @type options :: %{repositories: %{String.t() => %{name: String.t(), digest: String.t()}}}

  @doc "Loads one delivered engineering offer for a repository-scoped approval page."
  def engineering_offer(record_ref) do
    with {:ok, %{kind: "task_offer", payload: %{"kind" => "engineering"}} = record, episode, turn} <-
           offer(record_ref),
         {:ok, target} <- delivered_target(episode, turn),
         ["github", binding, "repository", repository_id] <-
           String.split(episode.destination_conversation_ref, ":"),
         {repository_id, ""} when repository_id > 0 <- Integer.parse(repository_id) do
      {:ok,
       %{
         record: record,
         binding: binding,
         repository_id: repository_id,
         target: target,
         fingerprint: CanonicalJSON.digest(record.payload)
       }}
    else
      _invalid -> {:error, :offer_unavailable}
    end
  end

  @doc "Confirms the exact delivered brief using the existing task-offer transition."
  def confirm_engineering(record_ref, expected, actor_ref, access, %{repositories: policies}) do
    with {:ok, offer} <- engineering_offer(record_ref),
         true <- offer.fingerprint == expected,
         true <-
           offer.binding == access.binding.name and
             offer.repository_id == access.binding.repository_id,
         true <- offer.record.payload["repository"] == access.repository.ref,
         {:ok, policy} <- Map.fetch(policies, access.repository.ref) do
      Records.TaskOffers.confirm(%{
        actor_ref: actor_ref,
        confirmation_ref:
          "github-button:" <> CanonicalJSON.digest(%{"offer" => record_ref, "brief" => expected}),
        occurred_at: Repo.now!(),
        record_ref: record_ref,
        target: offer.target,
        policy: policy
      })
    else
      _invalid -> {:error, :offer_unavailable}
    end
  end

  def confirm_engineering(_ref, _expected, _actor, _access, _options),
    do: {:error, :offer_unavailable}

  @doc "The current repository role needed for a newly created comment command."
  @spec required_repository_role(map()) :: :maintain | :write
  def required_repository_role(%{"action" => "created", "comment" => %{"body" => body}} = payload)
      when is_binary(body) do
    if command_body(body) == :not_confirmation and
         not ReviewResolutions.acceptance_reply?(payload),
       do: :write,
       else: :maintain
  end

  def required_repository_role(_payload), do: :write

  @spec options!(keyword() | map()) :: options()
  def options!(options) do
    options = exact_options!(options)
    repositories = Map.fetch!(options, :repositories)

    unless is_map(repositories) and map_size(repositories) > 0 do
      raise ArgumentError, "GitHub confirmation repositories must be a non-empty map"
    end

    %{repositories: Map.new(repositories, &repository!/1)}
  end

  @spec apply(Ingress.Input.t(), options() | nil) ::
          {:ok, :not_confirmation | map()} | {:error, term()}
  def apply(%Ingress.Input{} = input, %{repositories: repositories}) when is_map(repositories) do
    case command(input) do
      :not_confirmation ->
        {:ok, :not_confirmation}

      :invalid ->
        invalid()

      {:ok, record_ref} ->
        apply_record(input, record_ref, repositories)
    end
  rescue
    # Every raise used to answer "temporarily unavailable" and leave no trace,
    # host bugs included. Only a database the host cannot reach is that, and
    # the log names it; any other raise is a bug and crashes loudly.
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.warning(
        "GitHub confirmation unavailable: #{inspect(error.__struct__)}#{code(error)}"
      )

      {:error, :github_confirmation_unavailable}
  end

  def apply(%Ingress.Input{} = input, nil) do
    case command(input) do
      :not_confirmation -> {:ok, :not_confirmation}
      _confirmation_command -> invalid()
    end
  end

  def apply(_input, _options), do: {:error, :invalid_github_confirmation_options}

  defp code(%Postgrex.Error{postgres: %{code: code}}) when is_atom(code) and not is_nil(code),
    do: " (#{code})"

  defp code(_error), do: ""

  defp command(%Ingress.Input{
         content: %{
           "event_name" => event_name,
           "payload" => %{"comment" => %{"body" => body}}
         },
         event_kind: :message
       })
       when event_name in ["issue_comment", "pull_request_review_comment"] and is_binary(body) do
    command_body(body)
  end

  defp command(%Ingress.Input{}), do: :not_confirmation

  defp command_body(body) do
    body = String.trim(body)

    case Regex.run(@command, body, capture: :all_but_first) do
      [record_ref] -> {:ok, record_ref}
      nil -> if String.starts_with?(body, @command_prefix), do: :invalid, else: :not_confirmation
    end
  end

  defp apply_record(input, record_ref, repositories) do
    with {:ok, record, episode, turn} <- offer(record_ref),
         true <- record.kind in @supported_kinds,
         :ok <- exact_discussion(input, episode),
         {:ok, target} <- delivered_target(episode, turn),
         {:ok, confirmation} <-
           confirm(record, input, target, repositories),
         {:ok, resource_ref, status} <- resource(confirmation) do
      {:ok,
       %{
         "kind" => record.kind,
         "record_ref" => record.ref,
         "resource_ref" => resource_ref,
         "status" => Atom.to_string(status)
       }}
    else
      _invalid -> invalid()
    end
  end

  defp offer(record_ref) do
    query =
      record_ref |> Records.Record.Query.by_ref() |> Records.Record.Query.with_joined_origin()

    with {:ok, {%Records.Record{} = record, %Episodes.Episode{} = episode, %Work.Turn{} = turn}} <-
           Repo.fetch(query),
         do: {:ok, record, episode, turn}
  end

  defp exact_discussion(
         %Ingress.Input{
           destination: %{
             conversation_ref: conversation_ref,
             thread_ref: thread_ref,
             transport: "github"
           }
         },
         %Episodes.Episode{
           destination_conversation_ref: conversation_ref,
           destination_thread_ref: thread_ref,
           destination_transport: "github"
         }
       ),
       do: :ok

  defp exact_discussion(_input, _episode), do: {:error, :discussion_mismatch}

  defp delivered_target(
         %Episodes.Episode{} = episode,
         %Work.Turn{status: :settled, external_receipt: %{"message_ref" => message_ref} = receipt}
       )
       when is_binary(message_ref) do
    if receipt["conversation_ref"] == episode.destination_conversation_ref and
         receipt["thread_ref"] == episode.destination_thread_ref and
         receipt["transport"] == episode.destination_transport do
      {:ok,
       %{
         conversation_ref: episode.destination_conversation_ref,
         message_ref: message_ref,
         thread_ref: episode.destination_thread_ref,
         transport: episode.destination_transport
       }}
    else
      {:error, :delivery_mismatch}
    end
  end

  defp delivered_target(_episode, _turn), do: {:error, :not_delivered}

  defp confirm(
         %Records.Record{kind: "task_offer", payload: %{"kind" => "engineering"} = payload} =
           record,
         input,
         target,
         repositories
       ) do
    with repository when is_binary(repository) <- payload["repository"],
         {:ok, policy} <- Map.fetch(repositories, repository) do
      Records.TaskOffers.confirm(attributes(record, input, target) |> Map.put(:policy, policy))
    else
      _invalid -> {:error, :task_policy_not_configured}
    end
  end

  defp confirm(%Records.Record{kind: "task_offer"}, _input, _target, _repositories),
    do: {:error, :unsupported_task_offer}

  defp confirm(%Records.Record{kind: "memory_offer"} = record, input, target, _repositories),
    do: Memories.confirm(attributes(record, input, target))

  defp confirm(%Records.Record{kind: kind} = record, input, target, _repositories)
       when kind in ["preference_offer", "guidance_offer", "standing_assignment_offer"],
       do: Behaviors.confirm(attributes(record, input, target))

  defp confirm(%Records.Record{kind: "schedule_offer"} = record, input, target, _repositories),
    do: Schedules.confirm(attributes(record, input, target))

  defp confirm(
         %Records.Record{kind: "automation_change_offer"} = record,
         input,
         target,
         _repositories
       ),
       do: Behaviors.Automations.confirm(attributes(record, input, target))

  defp confirm(_record, _input, _target, _repositories), do: {:error, :unsupported_offer}

  defp attributes(record, input, target) do
    %{
      actor_ref: Ingress.Input.actor_ref(input),
      confirmation_ref: input.event_ref,
      occurred_at: input.occurred_at,
      record_ref: record.ref,
      target: target
    }
  end

  defp resource(%{episode: %Episodes.Episode{id: id}, status: status})
       when is_binary(id) and status in [:confirmed, :duplicate],
       do: {:ok, id, status}

  defp resource(%{memory: %{ref: ref}, status: status})
       when is_binary(ref) and status in [:confirmed, :duplicate],
       do: {:ok, ref, status}

  defp resource(%{behavior: %{ref: ref}, status: status})
       when is_binary(ref) and status in [:confirmed, :duplicate],
       do: {:ok, ref, status}

  defp resource(%{schedule: %{ref: ref}, status: status})
       when is_binary(ref) and status in [:confirmed, :duplicate],
       do: {:ok, ref, status}

  defp resource(%{automation: %{"automation_id" => ref}, status: status})
       when is_binary(ref) and status in [:confirmed, :duplicate],
       do: {:ok, ref, status}

  defp resource(_confirmation), do: {:error, :invalid_confirmation_result}

  defp exact_options!(options) do
    Options.normalize!(options, [:repositories], [:repositories],
      list: "GitHub confirmation options must use unique known fields",
      map: "GitHub confirmation options must contain repositories",
      other: "GitHub confirmation options must be a map or keyword list"
    )
  end

  defp repository!({repository, %{contributor_policy: policy}}) when is_binary(repository) do
    unless Reference.token?(repository),
      do: raise(ArgumentError, "GitHub confirmation repository is invalid")

    {repository, policy!(policy)}
  end

  defp repository!({repository, %{name: _name, digest: _digest} = policy})
       when is_binary(repository) do
    unless Reference.token?(repository),
      do: raise(ArgumentError, "GitHub confirmation repository is invalid")

    {repository, policy!(policy)}
  end

  defp repository!(_entry),
    do: raise(ArgumentError, "GitHub confirmation repository policy is invalid")

  defp policy!(%{name: name, digest: digest} = source)
       when is_binary(name) and is_binary(digest) do
    if Reference.token?(name) and Crypto.sha256_hex?(digest) do
      %{name: name, digest: digest}
      |> Maps.put_present(:environment_ref, Map.get(source, :environment_ref))
      |> Maps.put_present(:repository_ref, Map.get(source, :repository_ref))
      |> Maps.put_present(:repository_context, Map.get(source, :repository_context))
    else
      raise ArgumentError, "GitHub confirmation contributor policy is invalid"
    end
  end

  defp policy!(_policy),
    do: raise(ArgumentError, "GitHub confirmation contributor policy is invalid")

  defp invalid, do: {:ok, %{"status" => "invalid"}}
end
