defmodule Ryker.Records.TaskInstruction do
  @moduledoc "The current source instruction behind an automatic task start."
  alias Ryker.Behaviors
  alias Ryker.Episodes
  alias Ryker.GitHub
  alias Ryker.Ingress
  alias Ryker.Memories
  alias Ryker.Records.{IncidentInstruction, Record}
  alias Ryker.Repo
  alias Ryker.RoutingExamples
  alias Ryker.Slack
  alias Ryker.Waits
  alias Ryker.Work

  @doc "Resolve a frozen current input to its authenticated ingress and task grant."
  def fetch(binding, payload, offer_ref) do
    with {:ok, event} <- current_event(binding, payload["instruction_ref"]) do
      resolve_event(binding, event, payload, offer_ref)
    end
  end

  defp resolve_event(binding, event, payload, offer_ref) do
    if is_nil(offer_ref) and is_nil(payload["assignment_ref"]) and
         payload["return_to_incident"] == true and
         payload["purpose"] == "verification" and timer?(event) do
      with {:ok, original} <- timer_origin(binding.episode.id, event),
           {:ok, entry} <- source(binding, original),
           true <- Slack.TaskAccess.proactive?(entry) do
        {:ok, {entry, "system:proactive:" <> entry.destination_conversation_ref, original.id}}
      else
        _ -> {:error, :task_instruction_not_authorized}
      end
    else
      implementation =
        is_nil(offer_ref) and Map.get(payload, "purpose", "implementation") == "implementation"

      with {:ok, {entry, actor}} <-
             task_authority(
               binding,
               event,
               payload["assignment_ref"],
               payload["repository"],
               implementation
             ),
           do: {:ok, {entry, actor, event.id}}
    end
  end

  # A timer carries no grant. Walk only the host's answered wait and its one
  # frozen current input, then reauthorize the original Slack source. Repeated
  # wakeups share the original task identity even when the check is retried.
  defp timer?(%{payload: %{"actor_ref" => "system:system:event-wait-" <> kind}}),
    do: kind in ~w(timer deadline poll_fallback)

  defp timer?(_event), do: false

  defp timer_origin(episode_id, event) do
    with {:ok, _record, previous} <- timer_source(episode_id, event) do
      if timer?(previous), do: timer_origin(episode_id, previous), else: {:ok, previous}
    end
  end

  @doc "The answered wait and the single frozen source behind one host wakeup."
  def timer_source(episode_id, event) do
    with true <- timer?(event),
         %{
           "payload" => %{
             "source" => %{"kind" => "system", "ref" => "ryker"},
             "content" => %{"event_wait_ref" => ref}
           }
         }
         when is_binary(ref) <- event.payload,
         true <- event.payload["native_input_id"] == "state-event-wait:" <> ref,
         {:ok, %{episode_id: ^episode_id, kind: "event_wait", status: :answered} = record} <-
           Repo.fetch(Record.Query.by_ref(ref)),
         {:ok, %{episode_id: ^episode_id, accepted_at: at} = turn} when not is_nil(at) <-
           Repo.fetch(Work.Turn.Query.by_id(record.turn_id)),
         [%{"source_event_id" => id}] <- current_inputs(%{turn: turn}),
         {:ok, source_id} <- Ecto.UUID.cast(id),
         {:ok, %{kind: :input_admitted, episode_id: ^episode_id} = previous} <-
           Repo.fetch(Episodes.Event.Query.by_id(source_id)),
         true <- previous.sequence < event.sequence do
      {:ok, record, previous}
    else
      _ -> {:error, :task_instruction_not_authorized}
    end
  end

  defp task_authority(
         binding,
         %{payload: %{"payload" => %{"incident_verification" => _}}} = event,
         nil,
         repository,
         true
       ) do
    with {:ok, original} <-
           Ryker.Records.IncidentVerification.instruction(binding, event, repository),
         {:ok, entry} <- source(binding, original),
         true <- Slack.TaskAccess.proactive?(entry) do
      {:ok, {entry, "system:proactive:" <> entry.destination_conversation_ref}}
    else
      _invalid -> {:error, :task_instruction_not_authorized}
    end
  end

  defp task_authority(_, %{payload: %{"payload" => %{"incident_verification" => _}}}, _, _, _),
    do: {:error, :task_instruction_not_authorized}

  defp task_authority(binding, event, assignment_ref, repository, _) do
    with {:ok, entry} <- source(binding, event),
         do: authority(binding, entry, event, assignment_ref, repository)
  end

  @doc "Resolve a current frozen input without granting repository writes."
  def fetch_source(binding, reference) do
    with {:ok, event} <- current_event(binding, reference),
         {:ok, entry} <- source(binding, event),
         do: {:ok, {entry, event}}
  end

  defp current_event(binding, reference) do
    inputs = current_inputs(binding)

    with true <- binding.episode.execution_mode == :live,
         {:ok, ^reference} <- Ecto.UUID.cast(reference),
         true <- Enum.any?(inputs, &(&1["source_event_id"] == reference)),
         {:ok, %Episodes.Event{kind: :input_admitted} = event} <-
           Repo.fetch(Episodes.Event.Query.by_id(reference)),
         true <- event.episode_id == binding.episode.id,
         true <- event.dedupe_key in binding.episode.active_input_refs do
      {:ok, event}
    else
      _ -> {:error, :task_instruction_not_authorized}
    end
  end

  @doc "The frozen inputs that can authorize this turn, excluding historical context."
  def current_inputs(binding) do
    context = (binding.turn.submission || %{})["context"] || %{}

    case context["mode"] do
      "continuation" -> get_in(context, ["current_inputs", "items"]) || []
      _ -> Enum.filter(get_in(context, ["inputs", "items"]) || [], & &1["current"])
    end
  end

  defp source(
         binding,
         %Episodes.Event{
           payload: %{"payload" => %{"source" => %{}, "event_ref" => _}}
         } = event
       ) do
    with {:ok, entry} <- Ingress.Inbox.fetch_admitted_source(binding.episode, event),
         true <-
           entry.execution_mode == :live and is_nil(entry.operational_pruned_at) and
             is_nil(entry.github_withdrawn_at),
         true <- entry.destination_transport == binding.episode.destination_transport,
         true <-
           entry.destination_conversation_ref == binding.episode.destination_conversation_ref,
         false <-
           Enum.any?(
             Repo.all(Ingress.Inbox.Entry.Query.later_revisions_of(entry)),
             &RoutingExamples.takes_back_words?/1
           ) do
      {:ok, entry}
    else
      _ -> {:error, :task_instruction_not_authorized}
    end
  end

  defp source(binding, event), do: IncidentInstruction.fetch(binding, event)

  @doc "Lock the authenticated source and any incident relationship before the episode."
  def lock_source(%Ingress.Inbox.Entry{} = entry) do
    with :ok <- Memories.lock_answer_source_in_transaction(entry),
         do: IncidentInstruction.lock_room_in_transaction(entry.destination_conversation_ref)
  end

  def lock_source(%IncidentInstruction{} = source),
    do: IncidentInstruction.lock_in_transaction(source)

  def lock_source(_source), do: {:error, :task_instruction_not_authorized}

  @doc "Whether reauthorization still names the same authenticated instruction."
  def same_source?(%Ingress.Inbox.Entry{} = first, %Ingress.Inbox.Entry{} = second),
    do: Ingress.Inbox.Entry.same_source?(first, second)

  def same_source?(%IncidentInstruction{} = first, %IncidentInstruction{} = second),
    do: first == second

  def same_source?(_first, _second), do: false

  defp authority(
         _binding,
         %Ingress.Inbox.Entry{content: %{"event_name" => "ryker_ci_repair"}} = entry,
         _event,
         _assignment,
         repository
       ),
       do: GitHub.CIRepairAuthority.instruction(entry, repository)

  defp authority(
         _binding,
         %Ingress.Inbox.Entry{
           content: %{"event_name" => "ryker_action", "payload" => %{"action" => kind}}
         },
         _event,
         _assignment,
         _repository
       )
       when kind in ["make_plan", "triage_issue"],
       do: {:error, :planning_is_read_only}

  defp authority(_binding, entry, event, nil, _repository) do
    if Slack.TaskAccess.proactive?(entry),
      do: {:ok, {entry, "system:proactive:" <> entry.destination_conversation_ref}},
      else: human_authority(entry, event)
  end

  defp authority(binding, %Ingress.Inbox.Entry{} = entry, _event, assignment_ref, repository)
       when is_binary(assignment_ref) do
    assignments =
      get_in(binding.turn.submission, ["context", "operator_context", "standing_assignments"]) ||
        []

    frozen = Enum.find(assignments, &(&1["assignment_ref"] == assignment_ref))

    run =
      Behaviors.StandingAssignmentRun.Query.decided_for_source(
        binding.episode.id,
        assignment_ref,
        Ingress.Inbox.ref(entry),
        entry.event_ref
      )
      |> Repo.fetch()

    with %{
           "authority_ceiling" => "repository_write",
           "repository" => ^repository,
           "revision" => revision
         } <- frozen,
         {:ok, {_run, %Behaviors.Behavior{status: :active, revision: ^revision} = assignment}} <-
           run,
         true <-
           assignment.payload["start_tasks"] == true and
             assignment.payload["repository"] == repository,
         true <- assignment.payload["source_kind"] == entry.source_kind,
         true <- Waits.SourceEventMatcher.matches?(assignment.payload["filter"], entry.content),
         true <-
           assignment.scope_kind == :conversation and
             assignment.scope_ref == entry.destination_conversation_ref,
         true <-
           is_nil(assignment.expires_at) or
             DateTime.compare(assignment.expires_at, Repo.now!()) == :gt do
      {:ok, {entry, "system:assignment:" <> assignment.ref}}
    else
      _ -> {:error, :task_instruction_not_authorized}
    end
  end

  defp authority(_binding, _entry, _event, _assignment_ref, _repository),
    do: {:error, :task_instruction_not_authorized}

  defp human_authority(%{actor_kind: :user, event_kind: kind} = entry, event)
       when kind in [:message, :edit],
       do: {:ok, {entry, event.payload["actor_ref"]}}

  defp human_authority(_entry, _event), do: {:error, :task_instruction_not_authorized}

  @doc "Fence a saved assignment against revocation before starting work."
  def lock_assignment(nil), do: :ok

  def lock_assignment(reference) do
    reference
    |> Behaviors.Behavior.Query.by_ref()
    |> Behaviors.Behavior.Query.lock_for_update()
    |> Repo.all()

    :ok
  end
end
