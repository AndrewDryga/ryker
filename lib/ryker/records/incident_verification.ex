defmodule Ryker.Records.IncidentVerification do
  @moduledoc "Returns a verified task reference to the incident which requested it."
  alias Ryker.Episodes
  alias Ryker.Publication
  alias Ryker.Records.{DerivedContext, Outcomes, Record}
  alias Ryker.{Repo, Work}

  @actor "system:incident-verification"

  @doc "Admit a reference exactly once while accepting the linked task's answer."
  def return_in_transaction(
        %{linked_episode_id: parent_id, destination_transport: "slack"} = child,
        %{workspace_task: %{"purpose" => "verification", "return_to_incident" => true}},
        %{accepted_at: at} = turn
      )
      when is_binary(parent_id) and not is_nil(at) do
    with {:ok, %{state: state}} when state in [:complete, :blocked] <- final_answer(turn),
         {:ok, offer} <- Repo.fetch(Record.Query.task_offer_confirming(child.id)),
         true <- offer.episode_id == parent_id and offer.status == :confirmed,
         parent_query =
           parent_id |> Episodes.Episode.Query.by_id() |> Episodes.Episode.Query.lock_for_update(),
         {:ok, parent} <- Repo.fetch(parent_query),
         true <- parent.state != :cancelled and is_nil(parent.history_pruned_at),
         identity = "incident-verification:#{offer.id}:#{state}",
         false <- Map.has_key?(parent.input_revisions, identity) do
      command = return_command(parent, offer, turn, state, identity)

      with {:ok, [transition]} <- Episodes.apply_batch_in_transaction([command]) do
        Publication.Completion.resume_verification(
          Repo.peek(Work.Turn.Query.by_id(offer.turn_id)),
          transition,
          command
        )
      end
    else
      _no_return -> :ok
    end
  end

  def return_in_transaction(_child, _session, _turn), do: :ok

  @doc "Rebuild a completed verification return from its confirmed offer and accepted child."
  def completed_admission(parent, event, session) do
    case verified_result(parent, event, session) do
      {:ok, %{kind: "task_offer"} = offer, %{status: :settled} = turn, :complete, _refs} ->
        identity = "incident-verification:#{offer.id}:complete"

        {:ok, offer.payload["instruction_ref"], offer,
         return_command(parent, offer, turn, :complete, identity)}

      _ ->
        :unverified
    end
  end

  defp return_command(parent, offer, turn, state, identity) do
    %Episodes.Command.AdmitInput{
      actor_ref: @actor,
      destination: %{
        transport: parent.destination_transport,
        conversation_ref: parent.destination_conversation_ref,
        thread_ref: parent.destination_thread_ref
      },
      episode_id: parent.id,
      episode_key: parent.key,
      linked_episode_id: parent.linked_episode_id,
      execution_mode: parent.execution_mode,
      native_input_id: identity,
      occurred_at: turn.accepted_at,
      payload: %{
        "text" =>
          if(state == :complete,
            do: "Incident verification completed.",
            else: "Incident verification is blocked."
          ),
        "incident_verification" => %{
          "offer_ref" => offer.ref,
          "turn_id" => turn.id,
          "state" => Atom.to_string(state)
        }
      },
      revision: 1,
      turn_ref: "turn:#{identity}"
    }
  end

  defp final_answer(%{candidate: raw}) when is_binary(raw) do
    with {:ok, document} <- Jason.decode(raw), do: Work.Final.parse(document)
  end

  defp final_answer(_turn), do: {:error, :no_final_answer}

  @doc "Place current returns within the ordinary source-checked, bounded related outcomes."
  def put_outcomes(context, parent, session, events) do
    outcomes =
      for event <- events,
          {:ok, _offer, outcome} <- [returned_outcome(parent, event, session)],
          visible <-
            DerivedContext.filter(
              [DerivedContext.outcome(outcome)],
              parent,
              session.repository_ref,
              session
            ),
          do: visible["document"]

    case outcomes do
      [] ->
        context

      _ ->
        Map.update(
          context,
          "related_outcomes",
          outcomes,
          &Enum.uniq_by(outcomes ++ &1, fn item -> item["source_turn_ref"] end)
        )
    end
  end

  @doc "Bind a supported measurement shown to this turn to the original incident instruction."
  def instruction(binding, event, repository) do
    with {:ok, offer, %{"state" => "complete"} = outcome} <-
           returned_outcome(binding.episode, event, binding.session),
         ^repository <- offer.payload["repository"],
         true <-
           outcome in (get_in(binding.turn.submission, ["context", "related_outcomes"]) || []),
         [_visible] <-
           DerivedContext.filter(
             [DerivedContext.outcome(outcome)],
             binding.episode,
             binding.session.repository_ref,
             binding.session
           ),
         true <- supported?(outcome),
         {:ok, source_id} <- Ecto.UUID.cast(offer.payload["instruction_ref"]),
         {:ok, source} <- Repo.fetch(Episodes.Event.Query.by_id(source_id)),
         true <- source.kind == :input_admitted and source.episode_id == binding.episode.id do
      {:ok, source}
    else
      _invalid -> {:error, :task_instruction_not_authorized}
    end
  end

  defp returned_outcome(parent, event, session) do
    with {:ok, offer, turn, state, refs} <- verified_result(parent, event, session) do
      findings = current_records(turn.episode_id, "finding", refs)
      cause_refs = Enum.flat_map(findings, &Map.get(&1.payload, "cause_evidence", []))
      evidence = current_records(turn.episode_id, "evidence", Enum.uniq(refs ++ cause_refs))

      {:ok, offer,
       Outcomes.verification(turn, Enum.take(findings ++ evidence, 12), Atom.to_string(state))}
    end
  end

  defp verified_result(parent, event, session) do
    with %{"actor_ref" => @actor, "payload" => %{"incident_verification" => result}} <-
           event.payload,
         %{"state" => state, "offer_ref" => ref, "turn_id" => turn_id}
         when state in ["complete", "blocked"] and is_binary(ref) <-
           result,
         {:ok, offer} <- Repo.fetch(Record.Query.by_ref(ref)),
         true <- offer.episode_id == parent.id and offer.status == :confirmed,
         true <- event.payload["native_input_id"] == "incident-verification:#{offer.id}:#{state}",
         %{
           "kind" => "engineering",
           "purpose" => "verification",
           "return_to_incident" => true,
           "repository" => repository
         } <- offer.payload,
         true <- repository in Work.RepositoryContext.readable_repositories(session),
         {:ok, id} <- Ecto.UUID.cast(turn_id),
         {:ok, turn} <- Repo.fetch(Work.Turn.Query.by_id(id)),
         true <- turn.episode_id == offer.confirmed_episode_id and not is_nil(turn.accepted_at),
         {:ok, %{state: final_state, record_refs: refs}} <- final_answer(turn),
         true <- Atom.to_string(final_state) == state do
      {:ok, offer, turn, final_state, refs}
    else
      _ -> :no_result
    end
  end

  defp current_records(episode, kind, refs) do
    episode
    |> Record.Query.by_episode_id()
    |> Record.Query.by_refs(refs)
    |> Record.Query.by_kind(kind)
    |> Record.Query.in_use()
    |> Repo.all()
    |> Enum.sort_by(& &1.ref)
  end

  defp supported?(%{"records" => records, "episode_ref" => episode}) do
    supporting =
      for %{"kind" => "evidence"} = record <- records,
          is_map(record["payload"]) and record["payload"]["relation"] != "contradicts",
          do: record["ref"]

    Enum.any?(records, fn
      %{
        "kind" => "finding",
        "payload" => %{"status" => "explained", "cause_evidence" => [_ | _] = refs}
      } ->
        Enum.all?(refs, &(&1 in supporting)) and
          not Repo.exists?(Record.Query.superseding_evidence(episode, refs))

      _ ->
        false
    end)
  end
end
