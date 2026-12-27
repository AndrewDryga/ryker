defmodule Ryker.Knowledge.KnowledgeSnapshot do
  @moduledoc "Reauthorize the sources of an exact retained knowledge revision used by Work."
  alias Ryker.Behaviors
  alias Ryker.Episodes
  alias Ryker.Knowledge.ConversationKnowledge
  alias Ryker.Knowledge.KnowledgeExposure
  alias Ryker.Knowledge.KnowledgeRevision
  alias Ryker.Knowledge.KnowledgeSource
  alias Ryker.Learning
  alias Ryker.Records
  alias Ryker.Repo
  alias Ryker.Work

  defp stale(check, facts \\ %{}),
    do: {:error, {:work_knowledge_context_stale, {__MODULE__, check}, facts}}

  defp check(true, _site), do: :ok
  defp check(false, site), do: stale(site)

  defp checked(:ok, _site), do: :ok
  defp checked({:ok, value}, _site), do: {:ok, value}

  defp checked({:error, :work_derived_context_busy}, _site),
    do: {:error, :work_derived_context_busy}

  defp checked({:error, {:work_knowledge_context_stale, origin, facts}}, _site),
    do: {:error, {:work_knowledge_context_stale, origin, facts}}

  defp checked({:error, {:source_receipt_invalid, origin, facts}}, _site),
    do: {:error, {:work_knowledge_context_stale, origin, facts}}

  defp checked({:error, reason}, site) when is_atom(reason),
    do: stale(site, %{reason: reason})

  defp checked(_, site), do: stale(site)

  defp stale!(site, facts \\ %{}) do
    {:error, reason} = stale(site, facts)
    Repo.rollback(reason)
  end

  # Topic versions whose sources one statement expands and checks together.
  @exposure_batch 200

  @doc """
  How long a transaction that reauthorizes Work's retained context may hold its
  connection. The cost follows how much the session, and every producer its
  briefing quotes, has seen; under the default 15 seconds the tenant install's
  alerts channel had its answers fail the same way on every retry (2026-11-03).
  """
  @spec authorization_timeout() :: pos_integer()
  def authorization_timeout, do: :timer.minutes(1)

  def authorize_session(%Episodes.Episode{} = destination, %Work.Session{} = session) do
    case Repo.transaction(fn -> authorize_retained_session(destination, session) end,
           timeout: authorization_timeout()
         ) do
      {:ok, result} -> checked(result, :authorize_retained_session)
      {:error, _} = error -> checked(error, :retained_session_transaction)
    end
  end

  def authorize_session(_destination, _session), do: stale(:authorize_session_arguments)

  @doc "A source edit may annotate an existing reply; it never makes old context reusable."
  def edited_sources_visible?(%Episodes.Episode{} = destination, %Work.Session{} = session) do
    with true <- Repo.in_transaction?(),
         true <- exposure_counts_attested?(session),
         true <- session.environment_ref == Work.EnvironmentContext.ref(destination),
         :ok <- Behaviors.GuidanceSnapshot.authorize_session(destination, session),
         :ok <- Work.PersonalizationSnapshot.authorize_session(destination, session),
         {:ok, scope} <-
           Learning.Observations.fetch_and_lock_scope(destination, session.repository_ref) do
      sources = session_sources(session.id)
      Learning.LearningSources.edited_sources_visible?(sources, scope)
    else
      _ -> false
    end
  end

  def edited_sources_visible?(_destination, _session), do: false

  @doc "Record an explicit read's source custody for this exact native session, without copying its text."
  def expose(claim, documents), do: expose_documents(claim, documents, :explicit)

  defp expose_documents(
         %{
           episode: %Episodes.Episode{} = destination,
           session: %Work.Session{} = session,
           turn: %Work.Turn{} = turn
         },
         documents,
         kind
       ) do
    # Disclosure reauthorizes the entire retained transcript under the
    # session lock, just as submission and result acceptance do.
    case Repo.transaction(
           fn -> expose_locked(destination, session, turn, documents, kind) end,
           timeout: authorization_timeout()
         ) do
      {:ok, :ok} ->
        :ok

      {:error, :work_derived_context_busy} ->
        {:error, :work_derived_context_busy}

      {:error, :work_memory_source_capacity_exceeded} ->
        {:error, :work_memory_source_capacity_exceeded}

      {:error, _} = error ->
        checked(error, :expose_documents_transaction)
    end
  end

  defp expose_documents(_claim, _documents, _kind), do: stale(:exposure_claim)

  defp expose_locked(
         %Episodes.Episode{} = destination,
         %Work.Session{} = session,
         %Work.Turn{} = turn,
         documents,
         kind
       ) do
    # Serialize tool disclosure with result acceptance and session replacement,
    # and leave the key lock free for the turn's own activity rows (`Binding`).
    current =
      session.id
      |> Work.Session.Query.by_id()
      |> Work.Session.Query.lock_for_no_key_update()
      |> Repo.fetch!()

    unless exposure_counts_consistent?(current),
      do: stale!(:exposure_counts, %{session_id: session.id})

    context = document_context!(destination, current, documents)

    # Each search page is bounded, but all pages share one retained transcript.
    # Check its union under the same session lock before disclosing new text.
    # Re-reading an existing root costs no extra capacity or retained lifetime.
    if is_list(context.sources) and
         is_nil(Learning.LearningSources.merge([session_sources(session.id), context.sources])),
       do: Repo.rollback(:work_memory_source_capacity_exceeded)

    with :ok <- check(turn.session_id == session.id, :exposure_turn_session),
         :ok <- authorize_retained_session(destination, session),
         :ok <- still_valid(destination, session.repository_ref, context.knowledge),
         references <- fetch_and_lock_dependency_heads!(context.sources),
         {:ok, custody} <-
           validated_disclosures(destination, session.repository_ref, context),
         {:ok, automatic} <-
           checked(automatic_sources(context, current, kind), :exposure_automatic_sources),
         {:ok, guidance} <-
           checked(
             Behaviors.GuidanceSnapshot.authorize(context.guidance, destination, current, kind),
             :exposure_guidance
           ),
         {:ok, personalization} <-
           checked(
             Work.PersonalizationSnapshot.authorize(turn.submission, destination, current, kind),
             :exposure_personalization
           ) do
      record_knowledge(references, session, turn)
      record_inherited_knowledge(context.inherited, session, turn)
      record_sources(custody, session, automatic)
      inherit_automatic_sources(context.inherited, current)
      Behaviors.GuidanceSnapshot.retain!(current, guidance, context.inherited)
      Work.PersonalizationSnapshot.retain!(current, personalization, context.inherited)
      attest_exposure_counts(current)
      # What a run was shown is part of its request's record.
      Ryker.Episodes.broadcast_episode_updated(session.episode_id)
      Enum.each(references, &Ryker.Knowledge.broadcast_knowledge_updated(&1["knowledge_id"]))
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp expose_locked(_destination, _session, _turn, _documents, _kind),
    do: stale!(:exposure_arguments)

  @doc """
  Within the owning transaction, resolve proven disclosure custody for an
  exact receiver. Own-session records use its already authorized transcript;
  another receiver, including nil for a historical read, requires unforgotten roots.
  """
  def producer_sources(%Episodes.Episode{} = destination, %Work.Session{} = session, receiver)
      when is_struct(receiver, Work.Session) or is_nil(receiver) do
    if Repo.in_transaction?(), do: fetch_and_lock_producer_sources(destination, session, receiver)
  end

  def producer_sources(_destination, _session, _receiver), do: nil

  defp fetch_and_lock_producer_sources(
         %Episodes.Episode{} = destination,
         %Work.Session{} = session,
         receiver
       )
       when is_struct(receiver, Work.Session) or is_nil(receiver) do
    # The receiver may already hold its UPDATE lock. Never wait on another
    # producer here: reciprocal historical reads must yield, not deadlock.
    current =
      session.id
      |> Work.Session.Query.by_id()
      |> Work.Session.Query.lock_for_share_skip_locked()
      |> Repo.fetch()

    case current do
      {:error, :not_found} ->
        if Repo.exists?(Work.Session.Query.by_id(session.id)),
          do: {:error, :work_derived_context_busy}

      {:ok, current} ->
        authorized_producer_sources(destination, current, session.repository_ref, receiver)
    end
  end

  defp fetch_and_lock_producer_sources(_destination, _session, _receiver), do: nil

  defp authorized_producer_sources(
         %Episodes.Episode{} = destination,
         %Work.Session{} = session,
         repository,
         receiver
       )
       when is_struct(receiver, Work.Session) or is_nil(receiver) do
    receiving_scope = %{session | repository_ref: repository}
    sources = session_sources(session.id)

    receiving =
      session.episode_id == destination.id and Work.Session.same_identity?(session, receiver)

    with :ok <- check(exposure_counts_attested?(session), :producer_exposure_counts),
         :ok <- authorize_retained_session(destination, receiving_scope),
         :ok <- authorize_producer_roots(receiving, destination, repository, sources) do
      sources
    end
  end

  defp authorized_producer_sources(_destination, _session, _repository, _receiver),
    do: stale(:producer_session_arguments)

  defp authorize_producer_roots(true, _destination, _repository, _sources), do: :ok
  defp authorize_producer_roots(false, _destination, _repository, []), do: :ok

  defp authorize_producer_roots(false, destination, repository, sources) do
    with {:ok, scope} <-
           checked(
             Learning.Observations.fetch_and_lock_scope(destination, repository),
             :producer_source_scope
           ),
         {:ok, _} <-
           checked(
             Learning.LearningSources.validated_roots(sources, scope),
             :producer_source_roots
           ) do
      :ok
    end
  end

  # A session created before exposure counts were attested carries none; a
  # disclosure or a validity check tolerates that, a handover or a source read
  # does not.
  defp exposure_counts_consistent?(%{source_exposure_count: nil, knowledge_exposure_count: nil}),
    do: true

  defp exposure_counts_consistent?(session), do: exposure_counts_attested?(session)

  defp exposure_counts_attested?(%{source_exposure_count: nil, knowledge_exposure_count: nil}),
    do: false

  defp exposure_counts_attested?(session) do
    exposure_counts(session.id) ==
      {session.source_exposure_count, session.knowledge_exposure_count}
  end

  defp exposure_counts(id) do
    {
      Repo.aggregate(Learning.SourceExposure.Query.by_session_id(id), :count),
      Repo.aggregate(KnowledgeExposure.Query.by_session_id(id), :count)
    }
  end

  defp attest_exposure_counts(session) do
    if not is_nil(session.source_exposure_count) or fresh_disclosure_custody?(session.id) do
      {sources, knowledge} = exposure_counts(session.id)

      session
      |> Ecto.Changeset.change(
        source_exposure_count: sources,
        knowledge_exposure_count: knowledge
      )
      |> Repo.update!()
    end
  end

  defp fresh_disclosure_custody?(session_id) do
    # A new read cannot retrospectively attest a pre-custody native transcript.
    # Fresh Work initializes this before submit; old sessions remain unproven.
    begun = session_id |> Work.Turn.Query.by_session_id() |> Work.Turn.Query.begun()
    not Repo.exists?(begun) and not Repo.exists?(Records.Record.Query.by_session_id(session_id))
  end

  defp document_context!(%Episodes.Episode{} = destination, %Work.Session{} = session, documents) do
    {derived, ordinary} = Enum.split_with(documents, &Records.DerivedContext.derived?/1)
    {guidance, ordinary} = Enum.split_with(ordinary, &(&1["kind"] == "guidance"))
    {updates, ordinary} = Enum.split_with(ordinary, &(&1["kind"] == "thread_update"))
    {inputs, memory_documents} = Enum.split_with(ordinary, &(&1["kind"] == "work_input"))

    thread_updates =
      updates
      |> Enum.map(&Work.ThreadUpdates.sources(&1["update"], destination))
      |> Learning.LearningSources.merge()

    case Records.DerivedContext.resolve(derived, destination, session.repository_ref, session) do
      {:ok, inherited} ->
        inputs =
          inputs
          |> Enum.map(&Learning.LearningSources.document_sources/1)
          |> Learning.LearningSources.merge()

        direct_memories =
          memory_documents
          |> Enum.map(&Learning.LearningSources.document_sources/1)
          |> Learning.LearningSources.merge()

        recalled = merge_checked(inherited.sources, direct_memories)
        memories = merge_checked(recalled, thread_updates)
        sources = merge_checked(inputs, memories)

        knowledge =
          Enum.filter(
            ordinary,
            &(&1["kind"] == "conversation_knowledge" or
                match?(%{"source_ref" => "knowledge:" <> _}, &1))
          )

        %{
          guidance: guidance,
          knowledge: knowledge,
          sources: sources,
          inherited: inherited.session_ids,
          inputs: inputs,
          memories: memories,
          recalled: recalled,
          thread_updates: thread_updates,
          memory_documents: memory_documents,
          direct_memories: direct_memories
        }

      {:error, _} = error ->
        {:error, reason} = checked(error, :derived_history)
        Repo.rollback(reason)
    end
  end

  defp document_context!(_destination, _session, _documents),
    do: stale!(:document_context_arguments)

  # Each group above already passed through LearningSources.merge/1.
  # Only a union needs new bounds and expansion. Preserve invalid groups
  # as nil so the disclosure check still refuses them.
  defp merge_checked([], sources), do: sources
  defp merge_checked(sources, []), do: sources
  defp merge_checked(left, right), do: Learning.LearningSources.merge([left, right])

  defp record_inherited_knowledge([], _session, _turn), do: :ok

  defp record_inherited_knowledge(ids, session, turn) do
    query = KnowledgeExposure.Query.inherited_by(ids, session.id, turn.id)
    Repo.insert_all(KnowledgeExposure, query, on_conflict: :nothing)
  end

  defp inherit_automatic_sources([], %Work.Session{}), do: :ok

  defp inherit_automatic_sources(ids, %Work.Session{} = session) do
    # The receiver holds UPDATE and its producers SHARE. Copy only the role
    # onto roots already validated and retained, never renew their receipts.
    query =
      session.id
      |> Learning.SourceExposure.Query.by_session_id()
      |> Learning.SourceExposure.Query.with_joined_automatic_sources(ids)

    Repo.update_all(query,
      set: [automatic_context: true, input_only: false, thread_update: false]
    )

    :ok
  end

  defp fetch_and_lock_dependency_heads!(sources) when is_list(sources) do
    references = Enum.filter(sources, &Map.has_key?(&1, "knowledge_id"))
    ids = references |> Enum.map(& &1["knowledge_id"]) |> Enum.uniq() |> Enum.sort()
    heads = fetch_and_lock_dependency_heads(ids)

    case Enum.find(references, &(heads[&1["knowledge_id"]] != &1["generation"])) do
      nil ->
        references

      reference ->
        id = reference["knowledge_id"]

        stale!(:dependency_generation, %{
          knowledge_id: id,
          saved_generation: reference["generation"],
          current_generation: heads[id]
        })
    end
  end

  defp fetch_and_lock_dependency_heads!(_), do: stale!(:dependency_receipts)

  defp fetch_and_lock_dependency_heads([]), do: %{}

  defp fetch_and_lock_dependency_heads(ids) do
    # Summaries and rollups can inherit a topic without showing its document.
    # Retain that generation boundary as well as the expanded raw roots. Do not
    # wait while holding earlier session/topic locks: a concurrent rebuild yields.
    heads =
      ids
      |> ConversationKnowledge.Query.by_ids()
      |> ConversationKnowledge.Query.ordered_by_id()
      |> ConversationKnowledge.Query.select_id_generations()
      |> ConversationKnowledge.Query.lock_for_share_skip_locked()
      |> Repo.all()
      |> Map.new(&{&1.id, &1.source_generation})

    missing = Enum.reject(ids, &Map.has_key?(heads, &1))

    if missing != [] do
      if Repo.exists?(ConversationKnowledge.Query.by_ids(missing)),
        do: Repo.rollback(:work_derived_context_busy),
        else: stale!(:dependency_heads_missing, %{knowledge_id: hd(missing)})
    end

    heads
  end

  defp record_knowledge([], _session, _turn), do: :ok

  defp record_knowledge(references, session, turn) do
    now = Repo.now!()

    rows =
      for reference <- references do
        %{
          session_id: session.id,
          turn_id: turn.id,
          knowledge_id: reference["knowledge_id"],
          version: reference["through_version"],
          inserted_at: now
        }
      end

    Repo.insert_all(KnowledgeExposure, rows, on_conflict: :nothing)
  end

  defp record_sources(%{roots: []}, %Work.Session{}, %MapSet{}), do: :ok

  defp record_sources(
         %{roots: receipts, input_only: input_only, thread_updates: thread_updates},
         %Work.Session{} = session,
         %MapSet{} = automatic
       ) do
    ids = receipts |> Enum.map(& &1["observation_id"]) |> Enum.uniq()

    existing =
      session.id
      |> Learning.SourceExposure.Query.by_session_id()
      |> Learning.SourceExposure.Query.by_observation_ids(ids)
      |> Repo.all()
      |> Map.new(&{{&1.observation_id, &1.source_input_id}, &1})

    # The parent session is locked. Preserve earliest custody, skip unchanged
    # rows, and batch writes instead of making two network round trips per root.
    rows =
      Enum.flat_map(receipts, fn receipt ->
        identity = {receipt["observation_id"], receipt["source_input_id"]}
        previous = existing[identity]
        previous_receipt = if previous, do: previous.receipt
        earliest = earliest_receipt!(previous_receipt, receipt)

        input_source = MapSet.member?(input_only, identity)
        automatic_source = MapSet.member?(automatic, identity)
        {only_input, automatic_context} = exposure_roles(previous, input_source, automatic_source)

        thread_update =
          not automatic_context and
            (MapSet.member?(thread_updates, receipt["source_input_id"]) or
               match?(%Learning.SourceExposure{thread_update: true}, previous))

        if not is_nil(previous) and earliest == previous.receipt and
             only_input == previous.input_only and automatic_context == previous.automatic_context and
             thread_update == previous.thread_update,
           do: [],
           else: [
             %{
               session_id: session.id,
               observation_id: elem(identity, 0),
               source_input_id: elem(identity, 1),
               receipt: earliest,
               input_only: only_input,
               automatic_context: automatic_context,
               thread_update: thread_update
             }
           ]
      end)

    rows
    |> Enum.chunk_every(500)
    |> Enum.each(fn chunk ->
      Repo.insert_all(Learning.SourceExposure, chunk,
        on_conflict: {:replace, [:receipt, :input_only, :automatic_context, :thread_update]},
        conflict_target: [:session_id, :observation_id, :source_input_id]
      )
    end)
  end

  defp record_sources(_custody, _session, _automatic),
    do: stale!(:record_source_arguments)

  defp exposure_roles(nil, input_source, automatic_source),
    do: {input_source and not automatic_source, automatic_source}

  defp exposure_roles(%Learning.SourceExposure{} = exposure, input_source, automatic_source) do
    automatic_context = automatic_source or exposure.automatic_context
    {input_source and exposure.input_only and not automatic_context, automatic_context}
  end

  defp exposure_roles(_exposure, _input_source, _automatic_source), do: {false, true}

  defp earliest_receipt!(nil, receipt), do: receipt

  defp earliest_receipt!(previous, receipt) do
    case Learning.LearningSources.merge([[previous], [receipt]]) do
      [value] -> value
      _ -> stale!(:conflicting_retained_receipts, %{input_id: receipt["source_input_id"]})
    end
  end

  @doc """
  The sources work in session `session_id` was shown, merged, or nil when
  they are more than one context may carry.
  """
  def session_sources(session_id) do
    sources =
      session_id
      |> Learning.SourceExposure.Query.by_session_id()
      |> Learning.SourceExposure.Query.select_receipts()
      |> Learning.SourceExposure.Query.limit_to(10_001)
      |> Repo.all()

    Learning.LearningSources.merge([sources])
  end

  @doc "Retain a handover's exact raw and topic-generation custody within result acceptance."
  def summary_sources(session_id) do
    session = Repo.peek(Work.Session.Query.by_id(session_id))

    if (Repo.in_transaction?() and session) && exposure_counts_attested?(session),
      do: retained_summary_sources(session_id),
      else: {:error, "source_unavailable"}
  end

  defp retained_summary_sources(session_id) do
    with {:ok, references} <- summary_knowledge_references(session_id),
         raw when is_list(raw) <- session_sources(session_id),
         covered when is_list(covered) <- Learning.LearningSources.expand(references),
         # Keep compact generations without charging identical raw roots twice.
         # An earlier raw lifetime is not identical and must remain explicit.
         covered = MapSet.new(covered),
         remaining = Enum.reject(raw, &MapSet.member?(covered, &1)),
         sources when is_list(sources) <- Learning.LearningSources.merge([references, remaining]) do
      {:ok, sources}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, "source_capacity"}
    end
  end

  defp summary_knowledge_references(session_id) do
    rows =
      session_id
      |> KnowledgeExposure.Query.generations_by_session_id()
      |> KnowledgeExposure.Query.limit_to(10_001)
      |> Repo.all()

    cond do
      length(rows) > 10_000 ->
        {:error, "source_capacity"}

      Enum.any?(rows, fn {_id, generation, _version} -> is_nil(generation) end) ->
        {:error, "source_unavailable"}

      true ->
        {:ok,
         Enum.map(rows, fn {id, generation, version} ->
           Learning.LearningSources.knowledge_reference(id, generation, version)
         end)}
    end
  end

  @doc "Authorize and retain automatic frozen context before disclosing it to a native session."
  def expose_submission(claim) do
    with :ok <-
           authorize_submission(
             claim.episode,
             claim.session,
             claim.turn.submission
           ) do
      documents = submission_documents(claim.turn.submission)
      expose_documents(claim, documents, :submission)
    end
  end

  defp authorize_retained_session(%Episodes.Episode{} = destination, %Work.Session{} = session) do
    query = Work.Session.Query.by_id(session.id)

    with {:ok, %Work.Session{} = current} <- checked(Repo.fetch(query), :retained_session_row),
         :ok <- check(exposure_counts_consistent?(current), :retained_exposure_counts),
         receiving_session = %{current | repository_ref: session.repository_ref},
         :ok <-
           checked(
             Behaviors.GuidanceSnapshot.authorize_session(destination, receiving_session),
             :retained_guidance
           ),
         :ok <-
           checked(
             Work.PersonalizationSnapshot.authorize_session(destination, receiving_session),
             :retained_personalization
           ) do
      authorize_retained_sources(destination, receiving_session)
    end
  end

  defp authorize_retained_session(_destination, _session), do: stale(:retained_session_arguments)

  defp authorize_retained_sources(destination, session) do
    query =
      session.id
      |> KnowledgeExposure.Query.by_session_id()
      |> KnowledgeExposure.Query.ordered_by_knowledge_and_version()

    empty? =
      not Repo.exists?(query) and
        not Repo.exists?(Learning.SourceExposure.Query.by_session_id(session.id))

    if empty?, do: :ok, else: authorize_session_sources(destination, session, query)
  end

  defp authorize_session_sources(destination, session, query) do
    with {:ok, scope} <-
           checked(
             Learning.Observations.fetch_and_lock_scope(destination, session.repository_ref),
             :retained_destination_scope
           ),
         :ok <- authorize_exposure_batches(query, scope) do
      authorize_source_batches(session, scope, destination.id == session.episode_id)
    end
  end

  defp authorize_exposure_batches(query, scope) do
    query
    |> Repo.stream(max_rows: @exposure_batch)
    |> Stream.chunk_every(@exposure_batch)
    |> Enum.reduce_while(:ok, fn batch, :ok ->
      case authorize_knowledge_exposures(batch, scope) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp authorize_source_batches(session, scope, same_episode?) do
    session.id
    |> Learning.SourceExposure.Query.by_session_id()
    |> Learning.SourceExposure.Query.ordered_by_observation()
    |> Repo.stream(max_rows: 500)
    # Even maximum-size receipts fit the 8 MiB validation budget in these batches.
    |> Stream.chunk_every(500)
    |> Enum.reduce_while(:ok, fn batch, :ok ->
      case authorize_exposure_batch(batch, scope, session.environment_ref, same_episode?) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp authorize_exposure_batch(exposures, scope, environment_ref, same_episode?) do
    {inputs, memories} =
      Enum.split_with(exposures, &(&1.input_only and not &1.automatic_context))

    inputs = Enum.map(inputs, & &1.receipt)
    memories = Enum.map(memories, & &1.receipt)

    automatic =
      exposures
      |> Enum.filter(& &1.automatic_context)
      |> Enum.map(& &1.receipt)

    thread_updates =
      for exposure <- exposures,
          same_episode? and exposure.thread_update and not exposure.automatic_context,
          do: exposure.source_input_id

    scope = Map.put(scope, :observed_thread_updates, thread_updates)

    with {:ok, _} <-
           checked(
             Learning.LearningSources.validated_disclosures(inputs, memories, scope),
             :retained_source_receipts
           ) do
      check(automatic_environment?(automatic, environment_ref), :retained_automatic_environment)
    end
  end

  defp automatic_environment?([], _environment_ref), do: true

  defp automatic_environment?(sources, environment_ref),
    do: Learning.LearningSources.in_environment?(sources, environment_ref)

  defp automatic_sources(_context, %Work.Session{}, :explicit),
    do: {:ok, MapSet.new()}

  defp automatic_sources(%{memory_documents: []}, %Work.Session{}, :submission),
    do: {:ok, MapSet.new()}

  defp automatic_sources(context, %Work.Session{} = session, :submission) do
    with true <-
           Enum.all?(context.memory_documents, &automatic_document?(&1, session.environment_ref)),
         true <-
           Learning.LearningSources.in_environment?(
             context.direct_memories,
             session.environment_ref
           ),
         roots when is_list(roots) <- Learning.LearningSources.expand(context.direct_memories) do
      {:ok, MapSet.new(roots, &{&1["observation_id"], &1["source_input_id"]})}
    else
      _ -> :error
    end
  end

  defp automatic_sources(_context, _session, _kind), do: :error

  defp automatic_document?(%{"environment_known" => true, "environment_ref" => ref}, ref),
    do: true

  defp automatic_document?(_document, _environment_ref), do: false

  @doc "Recheck the bound owner's original briefing, including evidence it has since corrected."
  def authorize_turn(
        %Episodes.Episode{id: episode_id, owner_ref: owner} = episode,
        %Work.Session{id: session_id} = session,
        %Work.Turn{
          episode_id: episode_id,
          session_id: session_id,
          turn_ref: owner,
          coop_turn_id: remote,
          status: :pending
        } = turn
      )
      when is_binary(remote) do
    authorize_submission(episode, session, turn.submission, turn.id)
  end

  def authorize_turn(episode, session, turn),
    do: authorize_submission(episode, session, turn.submission)

  def authorize_submission(destination, session, submission),
    do: authorize_submission(destination, session, submission, nil)

  defp authorize_submission(
         %Episodes.Episode{id: episode_id} = destination,
         %Work.Session{episode_id: episode_id} = session,
         submission,
         rechecking_turn_id
       ) do
    documents = submission_documents(submission, rechecking_turn_id)

    case Repo.transaction(
           fn -> authorize_frozen_documents(destination, session, documents, submission) end,
           timeout: authorization_timeout()
         ) do
      {:ok, result} -> checked(result, :frozen_documents)
      {:error, _} = error -> checked(error, :submission_transaction)
    end
  end

  defp authorize_submission(_destination, _session, _submission, _turn_id),
    do: stale(:destination_session_mismatch)

  defp authorize_frozen_documents(destination, session, documents, submission) do
    query = Work.Session.Query.by_id(session.id)
    episode_id = destination.id

    with {:ok, current} <- checked(Repo.fetch(query), :submission_session_row),
         :ok <- check(current.episode_id == episode_id, :submission_session_owner),
         context = document_context!(destination, current, documents),
         :ok <- still_valid(destination, current.repository_ref, context.knowledge),
         {:ok, _custody} <- validated_disclosures(destination, current.repository_ref, context),
         {:ok, _automatic} <-
           checked(
             automatic_sources(context, current, :submission),
             :submission_automatic_sources
           ),
         {:ok, _guidance} <-
           checked(
             Behaviors.GuidanceSnapshot.authorize(
               context.guidance,
               destination,
               current,
               :submission
             ),
             :submission_guidance
           ),
         {:ok, _personalization} <-
           checked(
             Work.PersonalizationSnapshot.authorize(
               submission,
               destination,
               current,
               :submission
             ),
             :submission_personalization
           ) do
      :ok
    end
  end

  # Kernel-only work with no source body still accepts its host transition
  # after its channel is deleted; the write fence separately drops its draft.
  defp validated_disclosures(_destination, _repository, %{inputs: [], memories: []}),
    do: {:ok, %{roots: [], input_only: MapSet.new(), thread_updates: MapSet.new()}}

  defp validated_disclosures(destination, repository, context) do
    thread_updates = observed_thread_updates(context)

    with {:ok, scope} <-
           checked(
             Learning.Observations.fetch_and_lock_scope(destination, repository),
             :disclosure_destination_scope
           ),
         scope = Map.put(scope, :observed_thread_updates, thread_updates),
         {:ok, custody} <-
           checked(
             Learning.LearningSources.validated_disclosures(
               context.inputs,
               context.memories,
               scope
             ),
             :disclosure_receipts
           ) do
      {:ok, Map.put(custody, :thread_updates, MapSet.new(thread_updates))}
    end
  end

  # The same root can be both a verified Slack update and recalled history.
  # An observed update cannot make the recalled copy cross the input boundary.
  defp observed_thread_updates(%{thread_updates: [_ | _] = updates, recalled: recalled}) do
    case Learning.LearningSources.expand(recalled) do
      roots when is_list(roots) ->
        recalled_ids = MapSet.new(roots, & &1["source_input_id"])

        for %{"source_input_id" => id} <- updates, not MapSet.member?(recalled_ids, id), do: id

      _invalid_recall ->
        []
    end
  end

  defp observed_thread_updates(_context), do: []

  defp submission_documents(submission, rechecking_turn_id \\ nil) do
    briefing = (submission || %{})["context"] || %{}
    context = get_in(briefing, ["operator_context", "continuity"]) || %{}

    memory =
      [context["current"]] ++
        Enum.flat_map(~w(related rollups knowledge observations), &(context[&1] || []))

    guidance = get_in(briefing, ["operator_context", "guidance"]) || []

    updates =
      Enum.map(briefing["thread_updates"] || [], &%{"kind" => "thread_update", "update" => &1})

    ([briefing["routing_clarification"]] ++
       work_input_documents(briefing) ++
       updates ++
       guidance ++
       memory ++ Records.DerivedContext.submission_documents(briefing, rechecking_turn_id))
    |> Enum.reject(&is_nil/1)
  end

  defp work_input_documents(briefing) do
    ((get_in(briefing, ["inputs", "items"]) || []) ++
       (get_in(briefing, ["current_inputs", "items"]) || []) ++
       [get_in(briefing, ["continuity", "first_input"])])
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&%{"kind" => "work_input", "input" => &1})
  end

  # A briefing that quotes earlier alerts brings every producer session behind
  # them, and in one channel those sessions have seen mostly the same topic
  # versions, resting on mostly the same messages. Each version passes its own
  # checks and their sources are checked together, each message once
  # (`LearningSources.validate_all/2`). The checks share-lock the topic, its
  # revision, its sources and their observations, so a version that passed
  # stays passed for the rest of the transaction (`Repo.check_once/3`).
  defp authorize_knowledge_exposures(exposures, scope) do
    Repo.check_once(
      exposures,
      &{:knowledge_exposure, &1.knowledge_id, &1.version, scope},
      fn pending ->
        with {:ok, dependencies} <- exposures_dependencies(pending, scope) do
          checked(
            Learning.LearningSources.validate_all(dependencies, scope),
            :retained_topic_sources
          )
        end
      end
    )
  end

  defp exposures_dependencies(exposures, scope) do
    visible =
      exposures
      |> Enum.map(& &1.knowledge_id)
      |> Enum.uniq()
      |> visible_heads(scope)
      |> Repo.all()

    heads = Map.new(visible, &{&1.id, &1})
    authorized = MapSet.new(Learning.Observations.authorized_notes(visible, scope), & &1.id)

    revisions =
      exposures
      |> KnowledgeRevision.Query.exposed_versions()
      |> KnowledgeRevision.Query.lock_for_share()
      |> Repo.all()
      |> Map.new(&{{&1.knowledge_id, &1.version}, &1})

    # Keep only one version's direct sources in memory at a time. A session
    # can retain many versions of one topic, each with up to 10,000 sources.
    Enum.reduce_while(exposures, {:ok, []}, fn exposure, {:ok, dependencies} ->
      id = exposure.knowledge_id
      facts = %{knowledge_id: id, version: exposure.version}

      with {:ok, revision} <-
             topic_check(
               Map.fetch(revisions, {id, exposure.version}),
               :retained_topic_version_missing,
               facts
             ),
           :ok <- check(exposure.version > 0, :topic_document_shape),
           {:ok, head} <- topic_check(Map.fetch(heads, id), :topic_head_visible, facts),
           :ok <- topic_check(MapSet.member?(authorized, id), :topic_scope, facts),
           {:ok, sources} <- locked_dependencies(head, revision, :retained, facts) do
        {:cont, {:ok, [sources | dependencies]}}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  @doc """
  Whether each topic version in `documents` is still valid for `destination`:
  visible, of the generation it was learned in, not pruned, and resting on
  sources nobody forgot or edited. A Work session keeps a version it saw while
  that holds, even after a newer one; routing and learning need the current
  one (`Knowledge.still_current/3`).
  """
  def still_valid(_destination, _repository, []), do: :ok

  def still_valid(destination, repository, documents)
      when is_list(documents) and length(documents) <= 32 do
    case Repo.transaction(fn -> authorize_topics(destination, repository, documents) end) do
      {:ok, result} -> checked(result, :authorize_topics)
      {:error, _} = error -> checked(error, :topic_transaction)
    end
  rescue
    error in Postgrex.Error ->
      if Repo.conflict?(error),
        do: stale(:topic_transaction_conflict, %{database_code: error.postgres[:code]}),
        else: reraise(error, __STACKTRACE__)
  end

  def still_valid(_, _, _), do: stale(:topic_documents)

  defp authorize_topics(destination, repository, documents) do
    with {:ok, scope} <-
           checked(
             Learning.Observations.fetch_and_lock_scope(destination, repository),
             :topic_destination_scope
           ) do
      authorize_topic_documents(documents, scope)
    end
  end

  defp authorize_topic_documents(documents, scope) do
    Enum.reduce_while(documents, :ok, fn document, :ok ->
      with {:ok, dependencies} <- document_dependencies(document, scope),
           {:ok, _} <-
             checked(
               Learning.LearningSources.validated_roots(dependencies, scope),
               :topic_source_receipts
             ) do
        {:cont, :ok}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # A supplied document must name a specific version of a topic.
  defp document_dependencies(
         %{"source_ref" => "knowledge:" <> id, "version" => version} = document,
         scope
       )
       when is_integer(version) and version > 0 do
    case Ecto.UUID.cast(id) do
      {:ok, ^id} -> authorize_topic_version(document, scope, id, version)
      _ -> stale(:topic_identity)
    end
  end

  defp document_dependencies(_document, _scope), do: stale(:topic_document_shape)

  defp authorize_topic_version(document, scope, id, version) do
    facts = %{knowledge_id: id, version: version}

    with {:ok, head} <-
           topic_check(Repo.fetch(visible_heads([id], scope)), :topic_head_visible, facts),
         :ok <-
           topic_check(
             Learning.Observations.authorized_notes([head], scope) != [],
             :topic_scope,
             facts
           ),
         {:ok, revision} <-
           topic_check(Repo.fetch(shared_revision(id, version)), :topic_revision_exists, facts) do
      locked_dependencies(head, revision, document, facts)
    end
  end

  # A retained exposure names a version, not a second copy of its document.
  # Validate that exact locked revision; a supplied document must also match it.
  defp locked_dependencies(head, revision, document, facts) do
    state = if document == :retained, do: revision.state, else: document

    with :ok <-
           topic_check(
             revision.source_generation == head.source_generation,
             :topic_generation,
             facts
           ),
         :ok <- topic_check(revision.state["retention"] != "pruned", :topic_retention, facts),
         :ok <-
           topic_check(
             revision.state == Map.take(state, ~w(title summary topics anchors)),
             :topic_snapshot,
             facts
           ) do
      sources =
        head.id
        |> KnowledgeSource.Query.by_generation(revision.source_generation)
        |> KnowledgeSource.Query.direct_through(revision.version)
        |> KnowledgeSource.Query.ordered_by_observation()
        |> KnowledgeSource.Query.select_snapshot_fields()
        |> KnowledgeSource.Query.lock_for_share()
        |> Repo.all()
        |> Enum.uniq_by(& &1.observation_id)

      if valid_sources?(sources, document, head),
        do: {:ok, revision.source_dependencies},
        else: stale(:topic_source_snapshot, facts)
    end
  end

  defp topic_check({:ok, value}, _site, _facts), do: {:ok, value}
  defp topic_check(true, _site, _facts), do: :ok
  defp topic_check(_, site, facts), do: stale(site, facts)

  defp visible_heads(ids, scope) do
    ids
    |> ConversationKnowledge.Query.by_ids()
    |> ConversationKnowledge.Query.by_workspace_ref(scope.workspace_ref)
    |> Learning.Visibility.Query.visible_from(scope)
    |> ConversationKnowledge.Query.ordered_by_id()
    |> ConversationKnowledge.Query.select_snapshot_fields()
    |> ConversationKnowledge.Query.lock_for_share()
  end

  defp shared_revision(id, version) do
    id
    |> KnowledgeRevision.Query.by_knowledge_id()
    |> KnowledgeRevision.Query.by_version(version)
    |> KnowledgeRevision.Query.lock_for_share()
  end

  defp valid_sources?([], _, _), do: false

  defp valid_sources?(sources, document, head) do
    ids = Enum.map(sources, & &1.observation_id)

    observations =
      ids
      |> Learning.ConversationObservation.Query.by_ids()
      |> Learning.ConversationObservation.Query.ordered_by_id()
      |> Learning.ConversationObservation.Query.select_receipt_fields()
      |> Learning.ConversationObservation.Query.lock_for_share()
      |> Repo.all()
      |> Map.new(&{&1.id, &1})

    cutoff = Learning.LearningSources.horizon_cutoff()

    matching_topic?(document, head, sources) and
      Enum.all?(sources, &source_valid?(&1, observations[&1.observation_id], head, cutoff))
  end

  defp matching_topic?(:retained, _head, _sources), do: true

  defp matching_topic?(document, head, sources) do
    document["topic_key"] == head.topic_key and
      document["conversation_ref"] == head.conversation_ref and
      document["repository_ref"] == head.repository_ref and
      document["environment_ref"] == head.environment_ref and
      document["environment_known"] == head.environment_known and
      document["source_count"] == length(sources)
  end

  defp source_valid?(_source, nil, _head, _cutoff), do: false

  # Forgetting keeps a message's revision and fingerprint, so the message stays a
  # valid input Ryker answers; what learning took from it does not. A topic
  # resting on a forgotten message passed this check and an open session kept
  # using it (2026-10-04 review).
  # Each source is judged against one horizon (`LearningSources.horizon_cutoff/0`):
  # every source asked the database on its own, ten queries a topic on every
  # turn (2026-10-04 review).
  defp source_valid?(source, observation, head, cutoff) do
    is_nil(observation.forgotten_at) and source.source_revision == observation.revision and
      source.source_fingerprint == observation.source_fingerprint and
      observation.conversation_ref == head.conversation_ref and
      observation.workspace_ref == head.workspace_ref and
      (is_nil(cutoff) or DateTime.after?(source.retained_at, cutoff))
  end
end
