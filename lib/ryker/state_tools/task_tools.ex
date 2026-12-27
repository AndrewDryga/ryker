defmodule Ryker.StateTools.TaskTools do
  @moduledoc false
  alias Ryker.GitHub
  alias Ryker.GitHubActions
  alias Ryker.Maps
  alias Ryker.Records
  alias Ryker.StateTools.RecordWriter
  alias Ryker.Work

  @spec request_task(map(), map()) :: {:ok, map()} | {:error, term()}
  def request_task(arguments, binding) do
    kind = Map.get(arguments, "kind", "engineering")
    arguments = Map.put(arguments, "kind", kind)

    with :ok <- GitHubActions.IssueInstructions.task_allowed(binding),
         :ok <- task_repository(kind, arguments["repository"]),
         {:ok, repository_source} <-
           task_repository_source(arguments["repository"], arguments["repository_source"]),
         {:ok, instruction_ref} <- task_instruction_ref(arguments, binding) do
      payload =
        %{
          "authority_limits" => arguments["authority_limits"],
          "instruction_ref" => instruction_ref,
          "kind" => kind,
          "prompt" => task_prompt(arguments, instruction_ref),
          "repository" => arguments["repository"],
          "repository_source" => repository_source,
          "source_refs" => arguments["source_refs"],
          "success_checks" => arguments["success_checks"],
          "title" => arguments["title"]
        }
        |> Maps.put_present("assignment_ref", arguments["assignment_ref"])
        |> Maps.put_present("purpose", arguments["purpose"])
        |> Maps.put_present("return_to_incident", arguments["return_to_incident"])

      if arguments["start"] == true do
        Records.TaskOffers.start(
          binding,
          payload,
          binding.task_authorizer,
          arguments["offer_ref"]
        )
      else
        RecordWriter.create_record(binding, "request_task", arguments, "task_offer", payload)
      end
    end
  end

  @spec plan_goal(map(), map()) :: {:ok, map()} | {:error, term()}
  def plan_goal(arguments, binding) do
    with :ok <- pr_implementation_scope(arguments, binding),
         :ok <- goal_repository_scope(arguments, binding.session) do
      RecordWriter.create_record(binding, "plan_goal", arguments, "goal", arguments)
    end
  end

  @spec update_goal(map(), map()) :: {:ok, map()} | {:error, term()}
  def update_goal(arguments, binding) do
    with :ok <- Work.Recheck.check_goal(binding, arguments) do
      RecordWriter.create_record(binding, "update_goal", arguments, "goal_state", arguments)
    end
  end

  defp pr_implementation_scope(
         %{"kind" => "engineering", "required" => true},
         %{episode: %{destination_transport: "github"} = episode, session: session}
       ) do
    with nil <- Work.RepositoryContext.working_copy(session),
         {:ok, %{thread: %{kind: kind}}} when kind in ["pull", "review_thread"] <-
           GitHub.Target.destination(
             episode.destination_conversation_ref,
             episode.destination_thread_ref
           ) do
      {:error, :implementation_requires_working_copy}
    else
      _other_scope -> :ok
    end
  end

  defp pr_implementation_scope(_arguments, _binding), do: :ok

  # Feedback may name the one open task offer it is refining. Keep the original
  # trusted instruction as the task identity so the new record supersedes the
  # pending proposal instead of creating a second task. Cross-episode,
  # cross-repository, terminal, and non-task refs never grant this authority.
  defp task_instruction_ref(
         %{
           "instruction_ref" => "record:task_offer:" <> _suffix = record_ref,
           "kind" => requested_kind,
           "repository" => requested_repository
         },
         binding
       ) do
    case Records.fetch_for_episode(binding.episode.id, [record_ref]) do
      {:ok,
       [
         %Records.Record{
           kind: "task_offer",
           payload: %{
             "instruction_ref" => instruction_ref,
             "kind" => kind,
             "repository" => repository
           },
           status: :open
         }
       ]}
      when kind == requested_kind and repository == requested_repository and
             is_binary(instruction_ref) and
             byte_size(instruction_ref) > 0 ->
        {:ok, instruction_ref}

      _invalid ->
        {:error, {:invalid_state_record, :instruction_ref}}
    end
  end

  defp task_instruction_ref(%{"instruction_ref" => instruction_ref}, _binding),
    do: {:ok, instruction_ref}

  defp task_repository("engineering", value) when is_binary(value), do: :ok
  defp task_repository("engineering", nil), do: {:error, :task_repository_required}
  defp task_repository("incident", value) when is_nil(value) or is_binary(value), do: :ok
  defp task_repository(_kind, _repository), do: {:error, {:invalid_state_record, :repository}}

  # The selector names a source inside the proposed task's own repository. It is
  # carried into the new linked session after confirmation; it never rebinds the
  # current workspace and never turns a read-only companion into a writable one.
  defp task_repository_source(_repository, nil), do: {:ok, nil}
  defp task_repository_source(nil, _source), do: {:error, :task_repository_source_unscoped}

  defp task_repository_source(_repository, source) do
    case Work.RepositorySource.parse(source) do
      {:ok, source} -> {:ok, source}
      {:error, _reason} -> {:error, :invalid_arguments}
    end
  end

  defp goal_repository_scope(arguments, session) do
    writable = arguments["writable_repository"]
    read_only = arguments["read_only_repositories"]

    expected_read_only =
      case session.repository_context do
        %{"read_only_repositories" => repositories} when is_list(repositories) -> repositories
        _none -> []
      end

    working_copy = Work.RepositoryContext.working_copy(session)
    expected_read_only = [working_copy | expected_read_only] |> Enum.reject(&is_nil/1)

    writable_valid =
      arguments["authority"] != "repository_write" or writable == working_copy

    read_only_valid =
      is_list(read_only) and Enum.all?(read_only, &(&1 in expected_read_only))

    if writable_valid and read_only_valid,
      do: :ok,
      else: {:error, :unauthorized}
  end

  @doc """
  What the person asked for in a task's prompt: `task_prompt/2` appends the
  work's success checks, authority limits and the references it came from,
  which the Work needs and a reader does not.
  """
  @spec request(String.t() | nil) :: String.t() | nil
  def request(prompt) when is_binary(prompt),
    do: prompt |> String.split("\n\nSuccess checks: ", parts: 2) |> hd()

  def request(prompt), do: prompt

  defp task_prompt(arguments, instruction_ref) do
    [
      arguments["prompt"],
      "Success checks: " <> Enum.join(arguments["success_checks"], "; "),
      "Authority limits: " <> Enum.join(arguments["authority_limits"], "; "),
      "Instruction: " <> instruction_ref,
      "Sources: " <> Enum.join(arguments["source_refs"], ", ")
    ]
    |> Enum.join("\n\n")
  end
end
