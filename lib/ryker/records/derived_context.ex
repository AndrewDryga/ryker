defmodule Ryker.Records.DerivedContext do
  @moduledoc "Source custody for model-facing episode records and historical answers."
  alias Ryker.{CanonicalJSON, ErrorDetail, Maps, Repo}
  alias Ryker.Episodes
  alias Ryker.Knowledge
  alias Ryker.Learning
  alias Ryker.Records.Outcomes
  alias Ryker.Records.Record
  alias Ryker.Work

  @kinds ~w(episode_record episode_delivery episode_outcome completion_review)
  @record_bytes 2_048
  @delivery_bytes 2_048

  def derived?(document), do: document["kind"] in @kinds
  def record(document), do: %{"kind" => "episode_record", "document" => document}
  def outcome(document), do: %{"kind" => "episode_outcome", "document" => document}
  def delivery(document), do: %{"kind" => "episode_delivery", "document" => document}

  @doc """
  A record's payload as a briefing keeps it and this module checks it: whole,
  or bounded (`Ryker.CanonicalJSON.bounded/2`) to one limit both share.
  """
  def record_payload(payload), do: CanonicalJSON.bounded(payload, @record_bytes)

  def delivery_document(%Work.Turn{} = turn) do
    %{
      "delivery" => CanonicalJSON.bounded(turn.delivery_document, @delivery_bytes),
      "submission_ref" => turn.submission_fingerprint,
      "source_turn_ref" => turn.id
    }
  end

  def submission_documents(context, rechecking_turn_id) do
    previous = continuation_delivery(context)

    # Only the bound turn can recheck its own frozen inputs after correcting
    # one of them. Never carry this exception into outcomes or new disclosures.
    records =
      Enum.map(
        (context["records"] || []) ++
          Enum.flat_map(context["current_goals"] || [], &goal_documents/1),
        &Maps.put_present(record(&1), :rechecking_turn_id, rechecking_turn_id)
      )

    records ++
      Enum.map(context["related_outcomes"] || [], &outcome/1) ++
      Enum.map(Enum.reject([context["prior_outcome"], previous], &is_nil/1), &delivery/1) ++
      Enum.map(List.wrap(context["completion_review_feedback"]), fn feedback ->
        %{"kind" => "completion_review", "document" => feedback}
      end)
  end

  # Reconstruct the exact immutable documents behind a recheck's goal text.
  # A lifecycle without a visible update must never introduce detail or citations.
  defp goal_documents(%{"state_ref" => ref} = goal) when is_binary(ref) do
    {update, definition} = Map.split(goal, ~w(state_ref state detail evidence_refs))
    payload = update |> Map.delete("state_ref") |> Map.put("goal_id", goal["id"])
    [goal_definition(definition), %{"kind" => "goal_state", "ref" => ref, "payload" => payload}]
  end

  defp goal_documents(goal), do: [goal_definition(goal)]

  defp goal_definition(goal) do
    payload = Map.drop(goal, ~w(goal_ref state successor_id))
    %{"kind" => "goal", "ref" => goal["goal_ref"], "payload" => payload}
  end

  defp continuation_delivery(context) do
    case get_in(context, ["continuity", "previous_delivery"]) do
      nil ->
        nil

      previous ->
        %{
          "delivery" => previous,
          "submission_ref" => context["parent_submission_ref"],
          "source_turn_ref" => get_in(context, ["continuity", "previous_turn_ref"])
        }
    end
  end

  @doc "Filter optional history without changing its retained audit representation."
  def filter(documents, %Episodes.Episode{} = destination, repository, receiver)
      when is_struct(receiver, Work.Session) or is_nil(receiver) do
    # This checks the same retained sources as authorizing a saved session.
    # A lost connection at commit can return a rollback instead of raising.
    # Let the dispatcher retry before it freezes a partial briefing.
    select = fn ->
      {proofs, sessions} = context(documents, destination, repository, receiver)

      proofs
      |> Enum.filter(fn {_document, proof} ->
        eligible?(proof, sessions, destination, repository)
      end)
      |> Enum.map(&elem(&1, 0))
    end

    case Repo.transaction(select, timeout: Knowledge.KnowledgeSnapshot.authorization_timeout()) do
      {:ok, selected} -> selected
      {:error, :rollback} -> raise DBConnection.ConnectionError, "history check rolled back"
      {:error, reason} -> raise "history check failed: #{ErrorDetail.code(reason, :unknown)}"
    end
  end

  def filter(_documents, _destination, _repository, _receiver), do: []

  @doc "Resolve only exact host-owned projections; references never authorize arbitrary prose."
  def resolve([], %Episodes.Episode{}, _repository, receiver)
      when is_struct(receiver, Work.Session) or is_nil(receiver),
      do: {:ok, %{sources: [], session_ids: []}}

  def resolve(documents, %Episodes.Episode{} = destination, repository, receiver)
      when is_struct(receiver, Work.Session) or is_nil(receiver) do
    {proofs, sessions} = context(documents, destination, repository, receiver)

    if Enum.any?(sessions, fn {_, session} ->
         session.sources == {:error, :work_derived_context_busy}
       end) do
      {:error, :work_derived_context_busy}
    else
      with :ok <- authorize_proofs(proofs, sessions, destination, repository) do
        merged_context(proofs, sessions)
      end
    end
  end

  def resolve(_documents, _destination, _repository, _receiver),
    do: stale(:derived_context_arguments, %{})

  defp authorize_proofs(proofs, sessions, destination, repository) do
    Enum.reduce_while(proofs, :ok, fn {document, proof}, :ok ->
      case authorize_proof(proof, sessions, destination, repository, document) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp authorize_proof(nil, _sessions, _destination, _repository, document),
    do: stale(:derived_document_projection, document)

  defp authorize_proof(proof, sessions, destination, repository, document) do
    environment_ref = Work.EnvironmentContext.ref(destination)

    with :ok <- authorize_producers(proof.turn_ids, sessions, environment_ref, document) do
      authorize_roots(proof.sources, destination, repository, document)
    end
  end

  defp authorize_producers(turn_ids, sessions, environment_ref, document) do
    Enum.reduce_while(turn_ids, :ok, fn id, :ok ->
      producer = producer_for_turn(sessions, id)

      case producer do
        %{environment_ref: ^environment_ref, sources: sources} when is_list(sources) ->
          {:cont, :ok}

        %{environment_ref: ^environment_ref, sources: {:error, reason}} ->
          {:halt, {:error, reason}}

        _ ->
          {:halt, stale(:derived_document_producer, document)}
      end
    end)
  end

  defp producer_for_turn(sessions, id) do
    Enum.find_value(sessions, fn {_, session} ->
      if id in session.turn_ids, do: session
    end)
  end

  defp authorize_roots([], _destination, _repository, _document), do: :ok

  defp authorize_roots(sources, destination, repository, document) do
    with {:ok, scope} <- Learning.Observations.fetch_and_lock_scope(destination, repository),
         {:ok, _} <- Learning.LearningSources.validated_roots(sources, scope) do
      :ok
    else
      {:error, {:source_receipt_invalid, origin, facts}} ->
        {:error, {:work_knowledge_context_stale, origin, facts}}

      _ ->
        stale(:derived_document_sources, document)
    end
  end

  defp stale(site, document) do
    id =
      Enum.find_value(~w(source_turn_ref review_ref ref), fn key ->
        case Ecto.UUID.cast(get_in(document, ["document", key])) do
          {:ok, id} -> id
          :error -> nil
        end
      end)

    {:error, {:work_knowledge_context_stale, {__MODULE__, site}, %{source_id: id}}}
  end

  @doc "Check a delivered reply for read-only display after source edits or evidence corrections."
  def visible_for_repaint?(documents, %Episodes.Episode{} = destination, repository, receiver)
      when is_struct(receiver, Work.Session) do
    {proofs, sessions} =
      context(
        documents,
        destination,
        repository,
        receiver,
        {&repaint_proof/2, &repaint_sources/3}
      )

    Enum.all?(proofs, fn {_, proof} -> eligible?(proof, sessions, destination, repository) end)
  end

  def visible_for_repaint?(_documents, _destination, _repository, _receiver), do: false

  # A later measurement invalidates the old citation for new work. The original
  # reply may still show it with the changed-source notice. Check the exact
  # record and every contributing session, even for indirect citations.
  defp repaint_proof(%{"kind" => "episode_record", "document" => document}, destination) do
    record_proof(Record.Query.by_ref(document["ref"]), document, destination)
  end

  defp repaint_proof(input, destination), do: proof(input, destination)

  defp repaint_sources(destination, producer, receiver) do
    case Knowledge.KnowledgeSnapshot.producer_sources(destination, producer, receiver) do
      failure
      when is_nil(failure) or
             (is_tuple(failure) and elem(failure, 0) == :error and
                elem(failure, 1) != :work_derived_context_busy) ->
        # Display-only proof, never returned as model context or a reusable receipt.
        if Knowledge.KnowledgeSnapshot.edited_sources_visible?(destination, producer),
          do: [],
          else: nil

      result ->
        result
    end
  end

  defp merged_context(proofs, sessions) do
    # This native transcript already owns its records and their complete
    # disclosure ledger. Re-reading them must not turn its raw inputs into
    # recalled memory. A different receiver inherits strictly checked roots.
    inherited = Map.reject(sessions, fn {_id, context} -> context.receiving end)

    groups =
      Enum.map(inherited, fn {_, session} -> session.sources end) ++
        Enum.map(proofs, fn {_, proof} -> proof.sources end)

    case Learning.LearningSources.merge(groups) do
      sources when is_list(sources) ->
        {:ok, %{sources: sources, session_ids: Map.keys(inherited)}}

      _ ->
        {:error, :work_memory_source_capacity_exceeded}
    end
  end

  defp context(
         documents,
         destination,
         repository,
         receiver,
         readers \\ {&proof/2, &Knowledge.KnowledgeSnapshot.producer_sources/3}
       )

  defp context(documents, %Episodes.Episode{} = destination, repository, receiver, readers)
       when is_struct(receiver, Work.Session) or is_nil(receiver) do
    {proof_reader, source_reader} = readers
    proofs = Enum.map(documents, &{&1, proof_reader.(&1, destination)})

    ids =
      proofs
      |> Enum.flat_map(fn {_, proof} -> if proof, do: proof.turn_ids, else: [] end)
      |> Enum.uniq()

    owners = ids |> Work.Turn.Query.by_ids() |> Work.Turn.Query.select_sessions() |> Repo.all()
    session_ids = owners |> Enum.map(&elem(&1, 1)) |> Enum.uniq()
    sessions = session_ids |> Work.Session.Query.by_ids() |> Repo.all()

    contexts =
      Map.new(sessions, fn session ->
        # Exposure rows are accumulated for the whole native transcript. Taking
        # that union is conservative: later disclosures may invalidate an older
        # record, but must never make its old roots source-free or younger.
        receiving_session = %{session | repository_ref: repository}

        sources =
          if verification_visible?(destination, session, receiver) do
            source_reader.(destination, receiving_session, receiver)
          end

        turn_ids = for {id, sid} <- owners, sid == session.id, do: id

        receiving =
          session.episode_id == destination.id and Work.Session.same_identity?(session, receiver)

        {session.id,
         %{
           id: session.id,
           turn_ids: turn_ids,
           sources: sources,
           receiving: receiving,
           environment_ref: session.environment_ref
         }}
      end)

    {proofs, contexts}
  end

  defp context(_documents, _destination, _repository, _receiver, _readers) do
    {:error, reason} = stale(:derived_context_arguments, %{})
    Repo.rollback(reason)
  end

  # A child runs with its own repository grant. Its observations can return only to
  # the requesting episode while that repository is mounted in the receiving session.
  defp verification_visible?(
         destination,
         %{workspace_task: %{"return_to_incident" => true}} = producer,
         receiver
       ) do
    destination.id == producer.episode_id or
      (match?(%Work.Session{}, receiver) and
         mounts_visible?(producer, receiver) and
         match?(
           %Record{episode_id: id} when id == destination.id,
           Repo.peek(Record.Query.task_offer_confirming(producer.episode_id))
         ))
  end

  defp verification_visible?(_destination, _producer, _receiver), do: true

  defp mounts_visible?(producer, receiver) do
    mounted = Work.RepositoryContext.readable_repositories(producer)
    readable = Work.RepositoryContext.readable_repositories(receiver)
    mounted != [] and Enum.all?(mounted, &(&1 in readable))
  end

  defp eligible?(proof, sessions, destination, repository),
    do: authorize_proof(proof, sessions, destination, repository, %{}) == :ok

  defp record_proof(query, document, destination) do
    with {:ok, %Record{} = record} <- Repo.fetch(query),
         true <- record.episode_id == destination.id,
         true <- record_projection?(document, record) do
      %{turn_ids: [record.turn_id], sources: []}
    else
      _ -> nil
    end
  end

  defp proof(%{"kind" => "episode_record", "document" => document} = input, destination) do
    document["ref"]
    |> Record.Query.by_ref()
    |> Record.Query.without_corrected_evidence(input[:rechecking_turn_id])
    |> record_proof(document, destination)
  end

  defp proof(%{"kind" => "episode_delivery", "document" => document}, destination) do
    with %Work.Turn{operational_pruned_at: nil} = turn <-
           get_uuid(&Work.Turn.Query.by_id/1, document["source_turn_ref"]),
         true <- turn.episode_id == destination.id,
         true <- not is_nil(turn.result_ref),
         true <- document == delivery_document(turn) do
      %{turn_ids: [turn.id], sources: []}
    else
      _ -> nil
    end
  end

  defp proof(%{"kind" => "episode_outcome", "document" => document}, destination) do
    with %Episodes.Episode{} = episode <-
           get_uuid(&Episodes.Episode.Query.by_id/1, document["episode_ref"]),
         true <- same_conversation?(episode, destination),
         %Work.Turn{episode_id: turn_episode_id, operational_pruned_at: nil} = turn <-
           get_uuid(&Work.Turn.Query.by_id/1, document["source_turn_ref"]),
         true <- turn_episode_id == episode.id,
         true <- outcome_state?(turn, document["state"]),
         true <- answer_current?(turn),
         %Episodes.Event{episode_id: episode_id, kind: :input_admitted} = event <-
           get_uuid(&Episodes.Event.Query.by_id/1, document["source_event_ref"]),
         true <- episode_id == episode.id,
         records when is_list(records) and length(records) <= 12 <- document["records"],
         proofs <- Enum.map(records, &proof(record(&1), episode)),
         true <- Enum.all?(proofs, &is_map/1),
         ^document <- Outcomes.projection(turn, event, records, document["state"]) do
      %{
        turn_ids: [document["source_turn_ref"] | Enum.flat_map(proofs, & &1.turn_ids)],
        sources: Learning.LearningSources.for_work_input(event.payload["payload"])
      }
    else
      _ -> nil
    end
  end

  defp proof(%{"kind" => "completion_review", "document" => document}, destination) do
    with true <- Maps.exact_keys?(document, ~w(review_ref judgment)),
         %Work.CompletionReview.Run{status: :applied, pruned_at: nil} = run <-
           get_uuid(&Work.CompletionReview.Run.Query.by_id/1, document["review_ref"]),
         {:ok, judgment} <- Work.CompletionReview.Result.parse(run.result),
         true <- judgment == document["judgment"],
         %Work.Turn{operational_pruned_at: nil} = turn <-
           get_uuid(&Work.Turn.Query.by_id/1, run.turn_id),
         true <- turn.episode_id == destination.id,
         {:ok, %{"snapshot" => %{"records" => records}}} <- Jason.decode(run.prompt || ""),
         true <- is_list(records),
         proofs <- Enum.map(records, &proof(record(&1), destination)),
         true <- Enum.all?(proofs, &is_map/1) do
      # Work inputs and tool observations belong to the parent's transcript.
      # Historical records reviewed separately must bring their own producers'
      # complete custody. A truncated/pruned ledger cannot authorize new prose.
      %{turn_ids: [turn.id | Enum.flat_map(proofs, & &1.turn_ids)], sources: []}
    else
      _ -> nil
    end
  end

  defp proof(_, _), do: nil

  # The accepted words may repeat a corrected cause even after its record is filtered out.
  defp answer_current?(turn) do
    answer = turn.delivery_document || %{}
    refs = get_in(answer, ["outcome", "record_refs"]) || []

    query =
      turn.episode_id
      |> Record.Query.by_episode_id()
      |> Record.Query.retired_case_findings(refs, answer["message"] || "")

    not Repo.exists?(query)
  end

  defp outcome_state?(%Work.Turn{result_ref: result} = turn, "complete"),
    do: is_binary(result) and Outcomes.settled_state(turn) == "complete"

  defp outcome_state?(
         %Work.Turn{cancellation_intent: %{"action" => "block"}, cancellation_receipt: receipt},
         "blocked"
       ),
       do: is_map(receipt)

  defp outcome_state?(
         %Work.Turn{
           accepted_at: %DateTime{},
           delivery_document: %{"outcome" => %{"state" => "blocked"}}
         },
         "blocked"
       ),
       do: true

  defp outcome_state?(_, _), do: false

  defp record_projection?(document, record) do
    # Status is host lifecycle state and may advance after the briefing freezes;
    # only immutable identity/content defines this source-backed projection.
    payload = Record.public_payload(record.kind, record.payload)

    Maps.only_keys?(document, ~w(kind payload ref status)) and
      document["kind"] == record.kind and
      document["status"] in [nil | ~w(open confirmed answered dismissed superseded)] and
      is_map(payload) and
      document["payload"] in [payload, record_payload(payload)]
  end

  defp same_conversation?(left, right) do
    left.destination_transport == right.destination_transport and
      left.destination_conversation_ref == right.destination_conversation_ref
  end

  # The row `by_id` finds for `id`, or nil when there is none or `id` is no UUID.
  defp get_uuid(by_id, id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> Repo.peek(by_id.(id))
      _ -> nil
    end
  end
end
