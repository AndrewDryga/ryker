defmodule Ryker.Learning.LearningSources do
  @moduledoc "Bounded, host-owned source receipts carried across derived conversation memory."
  alias Ryker.Admission
  alias Ryker.{CanonicalJSON, Crypto, Maps, Repo, UTCDateTime}
  alias Ryker.Config
  alias Ryker.Continuity
  alias Ryker.Episodes
  alias Ryker.Ingress
  alias Ryker.Knowledge
  alias Ryker.Learning.{ConversationObservation, Observations, SourceDependency}
  alias Ryker.Publication
  alias Ryker.Reference

  @maximum_sources 10_000
  @maximum_bytes 8 * 1_024 * 1_024
  # `publication-review` is a refused review sent back to its task's work
  # (`Ryker.Publication.FixLoop`): the host's own words and the gate's output.
  @system_source_refs [
    "ryker",
    "emisar",
    "publication-lifecycle",
    "publication-review",
    "publication-result"
  ]
  @receipt_fields ~w(observation_id source_input_id revision fingerprint transport workspace_ref conversation_ref repository_ref visibility retained_at)
  @utc_timestamp_pattern ~S/\A[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])[T ]([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9]([.,][0-9]+)?(Z|[+]00(:?00)?|-00(00)?)\Z/

  # PostgreSQL also accepts relative times, infinity and non-UTC offsets. The
  # SQL prefilter must reject those before a malformed receipt spends a slot.
  # Calendar validity is still checked before casting; the locked host check
  # remains authoritative for the complete receipt.
  @doc false
  def utc_timestamp_pattern, do: @utc_timestamp_pattern

  @doc false
  def with_input_boundary(scope, %Ryker.Episodes.Episode{id: id} = episode)
      when is_binary(id) do
    Map.put(
      scope,
      :input_boundary,
      {episode.id, episode.next_sequence, episode.queued_input_refs}
    )
  end

  def with_input_boundary(scope, _destination), do: scope

  def merge(groups) do
    case resolve(groups) do
      {sources, _roots} -> sources
      nil -> nil
    end
  end

  @doc "Merge source groups and keep their terminal receipts for storage."
  def merge_roots(groups) do
    case resolve(groups) do
      {_sources, roots} -> roots
      nil -> nil
    end
  end

  @doc "Terminal receipts of an already canonical source list, or nil for invalid history."
  def canonical_roots(sources) do
    case resolve([sources]) do
      {^sources, roots} -> roots
      _ -> nil
    end
  end

  defp resolve(groups) when is_list(groups) do
    with true <- Enum.all?(groups, &is_list/1),
         sources = List.flatten(groups),
         true <- Enum.all?(sources, &(valid_shape?(&1) or reference?(&1))),
         {references, raw} = Enum.split_with(sources, &reference?/1),
         sources when is_list(sources) <- normalized_sources(references, raw),
         # Raw receipts are already validated, normalized, ordered and bounded.
         # Re-expanding them repeated that work three times inside custody;
         # historical oversized transcripts exhausted the transaction timeout.
         expanded when is_list(expanded) <-
           if(references == [], do: sources, else: expand(sources)) do
      {sources, expanded}
    else
      _ -> nil
    end
  end

  defp resolve(_), do: nil

  defp normalized_sources(references, raw) do
    raw = earliest_receipts(raw)

    sources =
      if references == [],
        do: raw,
        else: Enum.sort_by(Enum.uniq(references) ++ raw, &CanonicalJSON.encode!/1)

    if length(sources) <= @maximum_sources and
         CanonicalJSON.encoded_size(sources) <= @maximum_bytes,
       do: sources
  end

  @doc "Expand host references to terminal receipts; no recursive dependency graph or truncation."
  def expand(sources) when is_list(sources) and length(sources) <= @maximum_sources do
    with true <- Enum.all?(sources, &(valid_shape?(&1) or reference?(&1))),
         encoded = CanonicalJSON.encode!(sources),
         true <- byte_size(encoded) <= @maximum_bytes do
      if Enum.any?(sources, &reference?/1) do
        Repo.query!(
          """
          SELECT DISTINCT ON (CASE WHEN jsonb_typeof(r) = 'object' THEN r - 'retained_at' ELSE r END) r
          FROM ryker_learning_roots($1) r
          ORDER BY CASE WHEN jsonb_typeof(r) = 'object' THEN r - 'retained_at' ELSE r END,
            CASE WHEN pg_input_is_valid(r->>'retained_at', 'timestamptz')
              THEN (r->>'retained_at')::timestamptz ELSE '-infinity'::timestamptz END
          LIMIT 10001
          """,
          [encoded]
        ).rows
        |> Enum.map(&hd/1)
        |> bounded_roots()
      else
        # Raw receipts already passed the shape and size checks. Keeping
        # the earliest copy of each one can only shrink their encoding.
        earliest_receipts(sources)
      end
    else
      _ -> nil
    end
  end

  def expand(_), do: nil

  defp bounded_roots(roots) do
    if length(roots) <= @maximum_sources and Enum.all?(roots, &valid_shape?/1) do
      roots = earliest_receipts(roots)
      if CanonicalJSON.encoded_size(roots) <= @maximum_bytes, do: roots
    end
  end

  def knowledge_reference(id, generation, version),
    do: %{
      "kind" => "knowledge_sources",
      "knowledge_id" => id,
      "generation" => generation,
      "through_version" => version
    }

  defp reference?(
         %{
           "kind" => "knowledge_sources",
           "knowledge_id" => id,
           "generation" => generation,
           "through_version" => version
         } = reference
       ) do
    map_size(reference) == 4 and Ecto.UUID.cast(id) == {:ok, id} and
      is_integer(generation) and generation in 1..9_223_372_036_854_775_807 and
      is_integer(version) and version in 1..9_223_372_036_854_775_807
  end

  defp reference?(_), do: false

  defp earliest_receipts(sources) do
    sources
    |> Enum.group_by(&Map.delete(&1, "retained_at"))
    |> Enum.map(fn {_identity, receipts} -> Enum.min_by(receipts, &retained_at/1, DateTime) end)
    |> Enum.sort_by(&CanonicalJSON.encode!/1)
  end

  def oldest(sources, fallback \\ nil) do
    oldest_from_roots(expand(sources) || [], fallback)
  end

  @doc "Oldest receipt time when the caller has already resolved the terminal roots."
  def oldest_from_roots(roots, fallback) do
    dates = for source <- roots, valid_shape?(source), do: retained_at(source)
    dates = if fallback, do: [fallback | dates], else: dates
    Enum.min(dates, DateTime, fn -> nil end)
  end

  defp retained_at(receipt) do
    {:ok, date} = UTCDateTime.parse(receipt["retained_at"])
    date
  end

  @doc """
  An input learning may still read: decided, not a deletion, its body neither
  pruned nor absent. Every learning step re-checks this on the exact rows.
  """
  @spec current_entry?(Ingress.Inbox.Entry.t()) :: boolean()
  def current_entry?(%Ingress.Inbox.Entry{} = entry) do
    entry.status == :decided and entry.event_kind != :delete and
      is_nil(entry.operational_pruned_at) and is_map(entry.content)
  end

  @doc "Derived prose requires at least one source; source-free host tasks do not."
  def sourced?([_ | _]), do: true
  def sourced?(_), do: false

  @doc "Exclude receiptless derived prose before bounded recall and compaction selection."
  def sourced(query), do: SourceDependency.Query.sourced(query)

  @doc "Rows whose every source is still eligible in `scope`; locked validation still follows."
  def eligible(query, scope),
    do: SourceDependency.Query.eligible(query, scope, retention_seconds(), @utc_timestamp_pattern)

  @doc "Filter automatic derived context by the provenance of every original source."
  def in_environment(query, environment_ref),
    do: SourceDependency.Query.in_environment(query, environment_ref)

  @doc "Whether all retained original roots prove the producing environment."
  def in_environment?(sources, environment_ref) do
    case expand(sources) do
      [_ | _] = roots ->
        encoded = CanonicalJSON.encode!(roots)

        encoded
        |> SourceDependency.Query.roots()
        |> in_environment(environment_ref)
        |> Repo.exists?()

      _unproven ->
        false
    end
  end

  defp future_inputs_absent?(roots, %{input_boundary: _} = scope) do
    roots
    |> CanonicalJSON.encode!()
    |> SourceDependency.Query.roots()
    |> SourceDependency.Query.without_future_inputs(
      scope,
      Map.get(scope, :observed_thread_updates, [])
    )
    |> Repo.exists?()
  end

  defp future_inputs_absent?(_roots, _scope), do: true

  defp valid_shape?(receipt) when is_map(receipt) do
    Maps.exact_keys?(receipt, @receipt_fields) and
      Enum.all?(
        ~w(observation_id source_input_id),
        &(Ecto.UUID.cast(receipt[&1]) == {:ok, receipt[&1]})
      ) and
      is_integer(receipt["revision"]) and receipt["revision"] > 0 and
      Reference.valid?(receipt["fingerprint"], 64) and
      Crypto.sha256_hex?(receipt["fingerprint"]) and
      scope_shape?(receipt) and timestamp?(receipt["retained_at"])
  end

  defp valid_shape?(_), do: false

  defp scope_shape?(receipt) do
    Enum.all?(~w(transport workspace_ref conversation_ref), &Reference.valid?(receipt[&1], 1024)) and
      (is_nil(receipt["repository_ref"]) or Reference.valid?(receipt["repository_ref"], 1024)) and
      receipt["visibility"] in ~w(public private direct conversation)
  end

  defp timestamp?(value) when is_binary(value),
    do: UTCDateTime.iso8601?(value)

  defp timestamp?(_), do: false

  def for_entry(entry) do
    identity = Observations.source_identity(entry)

    source =
      identity
      |> ConversationObservation.Query.by_identity()
      |> ConversationObservation.Query.select_receipt_fields()
      |> Repo.fetch()

    case source do
      {:ok, %{source_result_ref: "source-conflict:" <> _}} ->
        nil

      # A forgotten message is never learned from again.
      {:ok, %{forgotten_at: %DateTime{}}} ->
        nil

      {:ok, %{source_input_id: id, revision: revision} = observation}
      when id == entry.id and revision == entry.revision ->
        [receipt(observation)]

      _ ->
        nil
    end
  end

  def for_source(source) do
    existing =
      source.identity_key
      |> ConversationObservation.Query.by_identity()
      |> ConversationObservation.Query.select_receipt_fields()
      |> Repo.peek()

    source = if existing, do: %{source | id: existing.id}, else: source

    source =
      if existing && existing.revision == source.revision &&
           existing.source_input_id == source.source_input_id,
         do: %{source | updated_at: existing.updated_at},
         else: source

    [receipt(source)]
  end

  def authorize_context(
        %Admission.Context{source_dependencies: sources} = context,
        %Ingress.Inbox.Entry{} = entry
      )
      when is_list(sources) do
    case Observations.fetch_and_lock_scope(entry, entry.repository_ref) do
      {:ok, scope} -> authorize_routing_receipts(context, sources, scope)
      _ -> source_error(:routing_source_scope, %{input_id: entry.id})
    end
  end

  def authorize_context(%Admission.Context{}, %Ingress.Inbox.Entry{}), do: :ok

  def authorize_context(_context, _entry), do: source_error(:routing_source_arguments)

  defp authorize_routing_receipts(context, sources, scope) do
    input_receipts = context.input |> Ingress.Input.document() |> input_sources() || []
    input_keys = source_keys(input_receipts)

    {inputs, remaining} =
      Enum.split_with(sources, fn source ->
        key = source_key(source)
        MapSet.member?(input_keys, key)
      end)

    candidate_receipts = Enum.map(context.candidates, &candidate_sources/1)
    documents = context.observations ++ context.knowledge
    memory_receipts = Enum.map(documents, &document_sources/1)
    groups = [remaining | candidate_receipts ++ memory_receipts]
    memories = merge(groups)

    with {:ok, _custody} <- validated_disclosures(inputs, memories, scope), do: :ok
  end

  defp receipt(source) do
    %{
      "observation_id" => source.id,
      "source_input_id" => source.source_input_id,
      "revision" => source.revision,
      "fingerprint" => source.source_fingerprint,
      "transport" => source.transport,
      "workspace_ref" => source.workspace_ref,
      "conversation_ref" => source.conversation_ref,
      "repository_ref" => source.repository_ref,
      "visibility" => Atom.to_string(source.visibility),
      "retained_at" => DateTime.to_iso8601(source.updated_at)
    }
  end

  def freeze(context) do
    context = omit_ineligible_candidates(context)

    base =
      merge([for_entry(context.input_entry) | Enum.map(context.candidates, &candidate_sources/1)])

    fit(context, base)
  end

  # Correlation can find an episode in a now-public channel whose original
  # source was conversation-only. Offering it poisoned every valid decision's
  # final custody check, even when the model selected different work.
  defp omit_ineligible_candidates(context) do
    case Observations.fetch_and_lock_scope(
           context.input_entry,
           context.input_entry.repository_ref
         ) do
      {:ok, scope} ->
        recovering_question? = recovering_question?(context.input_entry)

        candidates =
          Enum.filter(
            context.candidates,
            &candidate_sources_current?(&1, scope, recovering_question?)
          )

        offered_ids = Enum.map(candidates, & &1.episode.id)

        %{
          context
          | candidates: candidates,
            candidate_messages:
              candidates
              |> Enum.flat_map(&Admission.Candidate.previewed_messages/1)
              |> Enum.uniq(),
            routing_receipt:
              Admission.Ranking.finish_receipt(context.routing_receipt, offered_ids)
        }

      {:error, _reason} ->
        Repo.rollback(
          {:admission_rejected, :context_stale, {__MODULE__, :candidate_source_scope},
           %{input_id: context.input_entry.id}}
        )
    end
  end

  defp candidate_sources_current?(candidate, scope, recovering_question?) do
    case candidate_sources(candidate) do
      nil -> not recovering_question? or candidate.source_owner
      sources -> valid?(sources, scope)
    end
  end

  # Rebuild a question's briefing without earlier work that cannot name its
  # sources. Keep an exact source owner selectable so edits cannot be rerouted.
  defp recovering_question?(%Ingress.Inbox.Entry{id: id, execution_generation: generation})
       when generation > 1 do
    id
    |> Ingress.InputCustodyTransition.Query.by_input_id()
    |> Ingress.InputCustodyTransition.Query.retry_scheduled_for(
      "clarification_context_unavailable"
    )
    |> Repo.exists?()
  end

  defp recovering_question?(_entry), do: false

  defp fit(context, nil), do: %{context | source_dependencies: nil}

  defp fit(context, base) do
    sources =
      merge([base | Enum.map(context.observations ++ context.knowledge, &document_sources/1)])

    cond do
      is_list(sources) ->
        %{context | source_dependencies: sources}

      context.observations != [] ->
        fit(%{context | observations: Enum.drop(context.observations, -1)}, base)

      context.knowledge != [] ->
        omitted = List.last(context.knowledge)

        receipt =
          omitted
          |> Map.take(~w(source_ref version topic_key conversation_ref repository_ref))
          |> Map.put("reason", "source_capacity")

        fit(
          %{
            context
            | knowledge: Enum.drop(context.knowledge, -1),
              knowledge_omissions: context.knowledge_omissions ++ [receipt]
          },
          base
        )

      true ->
        %{context | source_dependencies: nil}
    end
  end

  defp candidate_sources(candidate) do
    inputs = Enum.map(candidate.source_documents, &admitted_input_sources/1)
    merge([document_sources(candidate.clarification) | inputs])
  end

  defp input_sources(%{"event_kind" => "delete"}), do: nil
  defp input_sources(document), do: matching_input_sources(document)

  defp matching_input_sources(
         %{
           "source" => %{"kind" => kind, "ref" => ref},
           "native_input_id" => native,
           "revision" => revision,
           "content" => content
         } = document
       ) do
    identity =
      CanonicalJSON.digest(%{
        "source_kind" => kind,
        "source_ref" => ref,
        "native_input_id" => native
      })

    with %{} = source <- Repo.peek(ConversationObservation.Query.by_identity(identity)),
         true <- source.revision == revision,
         true <- source_payload_matches?(source, document, content) do
      [receipt(source)]
    else
      _ -> nil
    end
  end

  defp matching_input_sources(_), do: nil

  defp source_payload_matches?(
         %{source_input_id: id, source_result_ref: "publication-feedback:" <> id},
         document,
         _content
       ) do
    case get_uuid(&Publication.LifecycleEvent.Query.by_id/1, id) do
      {:ok, %Publication.LifecycleEvent{kind: :review_feedback, observation: observation}} ->
        fields = ~w(source native_input_id revision event_kind content)
        Map.take(observation, fields) == Map.take(document, fields)

      _ ->
        false
    end
  end

  defp source_payload_matches?(%{source_result_ref: "publication-feedback:" <> _}, _, _),
    do: false

  defp source_payload_matches?(%{source_result_ref: "source-conflict:" <> _}, _, _),
    do: false

  defp source_payload_matches?(source, document, content) do
    case Repo.fetch(Ingress.Inbox.Entry.Query.by_id(source.source_input_id)) do
      {:ok, %Ingress.Inbox.Entry{content: ^content, event_kind: kind}} ->
        Atom.to_string(kind) == document["event_kind"]

      _ ->
        false
    end
  end

  @doc "Resolve raw Work ingress before its content is shortened for a briefing."
  def for_work_input(payload), do: payload |> admitted_input_sources() |> unexpired_sources()

  defp admitted_input_sources(%{"event_kind" => "delete", "source" => %{}}), do: nil

  # These source type/ref pairs are authored only by host producers. The shipped
  # Slack, GitHub and webhook adapters fix their own outer source kinds; content
  # nested inside their envelopes can never select this no-ingress path.
  defp admitted_input_sources(%{
         "source" => %{"kind" => "system", "ref" => ref},
         "actor" => %{"kind" => "system"},
         "native_input_id" => native,
         "revision" => revision,
         "content" => content
       })
       when ref in @system_source_refs and
              is_binary(native) and native != "" and is_integer(revision) and revision > 0 and
              is_map(content),
       do: []

  defp admitted_input_sources(%{
         "source" => %{"kind" => "schedule", "ref" => "schedule:" <> id},
         "actor" => %{"kind" => "system", "ref" => "schedule"},
         "native_input_id" => native,
         "revision" => revision,
         "content" => content
       })
       when is_binary(native) and native != "" and is_integer(revision) and revision > 0 and
              is_map(content) do
    if Ecto.UUID.cast(id) == {:ok, id}, do: []
  end

  defp admitted_input_sources(payload) when is_map(payload) do
    if Enum.any?(
         ~w(source native_input_id source_capabilities occurred_at_source),
         &Map.has_key?(payload, &1)
       ) do
      input_sources(payload)
    else
      # Kernel-originated schedules and tasks need not originate in ingress.
      []
    end
  end

  defp admitted_input_sources(_), do: nil

  defp unexpired_sources(nil), do: nil
  defp unexpired_sources([]), do: []

  defp unexpired_sources(sources) do
    cutoff = horizon_cutoff()
    if Enum.all?(sources, &unexpired?(&1["retained_at"], cutoff)), do: sources
  end

  @doc "An authenticated deletion discloses its current receipt and event pointer, never its body."
  def deleted_work_input(
        %Episodes.Event{
          kind: :input_admitted,
          payload: %{"payload" => %{"event_kind" => "delete"} = input}
        } =
          event,
        current
      )
      when is_boolean(current) do
    case unexpired_sources(matching_input_sources(input)) do
      [_ | _] = sources ->
        %{
          "content" => %{"event_kind" => "delete", "unavailable" => "source_deleted"},
          "current" => current,
          "revision" => input["revision"],
          "source_ref" => event.dedupe_key,
          "source_event_id" => event.id,
          "source_dependencies" => sources
        }

      _ ->
        nil
    end
  end

  def deleted_work_input(_, _), do: nil

  defp exact_deletion_sources(document, event) do
    case deleted_work_input(event, document["current"]) do
      ^document -> document["source_dependencies"]
      _ -> nil
    end
  end

  defp unavailable_work_sources(document, event) do
    if document == withdrawn_work_input(event) do
      []
    else
      exact_deletion_sources(document, event)
    end
  end

  @doc "A withdrawn historical input keeps an audit pointer, never its old prose."
  def withdrawn_work_input(%Episodes.Event{} = event) do
    %{
      "content" => %{"unavailable" => "source_not_current"},
      "current" => false,
      "source_ref" => event.dedupe_key,
      "source_event_id" => event.id,
      "source_dependencies" => []
    }
  end

  defp work_document_sources(
         %{"source_event_id" => id, "source_dependencies" => _sources} = document
       ) do
    case get_uuid(&Episodes.Event.Query.by_id/1, id) do
      {:ok, %Episodes.Event{kind: :input_admitted} = event} ->
        exact_work_sources(document, event, for_work_input(event.payload["payload"]))

      _ ->
        nil
    end
  end

  defp work_document_sources(_), do: nil

  defp exact_work_sources(document, event, nil), do: unavailable_work_sources(document, event)

  defp exact_work_sources(%{"source_dependencies" => sources}, _event, sources)
       when is_list(sources),
       do: sources

  defp exact_work_sources(_, _, _), do: nil

  def document_sources(%{"kind" => "work_input", "input" => document}),
    do: work_document_sources(document)

  def document_sources(%{"source_ref" => "routing-clarification:" <> _} = document),
    do: Admission.Clarifications.sources(document)

  # These require the receiving destination and exact producer ownership.
  # KnowledgeSnapshot resolves them together, once per producing session.
  def document_sources(%{"kind" => kind})
      when kind in ~w(episode_record episode_delivery episode_outcome),
      do: nil

  def document_sources(%{"source_ref" => "observation:" <> id} = document) do
    case get_uuid(&ConversationObservation.Query.by_id/1, id) do
      {:ok, %{note: note, source_dependencies: sources} = source} when is_map(note) ->
        # Navigation is a host projection, not the original's custody receipt.
        # Keep exact content/identity checks across reader availability changes.
        if Observations.original_document(source) ==
             Map.drop(document, ["source_read", "thread_ref"]) and
             Map.get(document, "thread_ref", source.thread_ref) == source.thread_ref,
           do: sources

      _ ->
        nil
    end
  end

  def document_sources(%{"source_ref" => "knowledge:" <> id, "version" => version}) do
    with true <- is_integer(version),
         {:ok, ^id} <- Ecto.UUID.cast(id),
         %{source_dependencies: sources} <- Repo.peek(knowledge_revision(id, version)) do
      sources
    else
      _ -> nil
    end
  end

  def document_sources(%{"source_ref" => "continuity:" <> id} = document),
    do: summary_sources(get_uuid(&Continuity.ConversationSummary.Query.by_id/1, id), document)

  def document_sources(%{"source_ref" => "continuity-rollup:" <> _} = document) do
    summary_sources(
      Repo.fetch(Continuity.ConversationRollup.Query.by_ref(document["source_ref"])),
      document
    )
  end

  # A new source-backed document must implement custody before it can be shown.
  # Confirmed facts/guidance use their own refs and are not raw-source receipts.
  def document_sources(%{"source_ref" => _}), do: nil
  def document_sources(_), do: []

  defp knowledge_revision(id, version) do
    id
    |> Knowledge.KnowledgeRevision.Query.by_knowledge_id()
    |> Knowledge.KnowledgeRevision.Query.by_version(version)
  end

  # The row `by_id` finds for `id`, or nil when there is none or `id` is no UUID.
  defp get_uuid(by_id, id) do
    if Ecto.UUID.cast(id) == {:ok, id}, do: Repo.fetch(by_id.(id)), else: {:error, :not_found}
  end

  defp summary_sources(
         {:ok,
          %{
            state: state,
            environment_ref: ref,
            environment_known: known,
            source_dependencies: [_ | _] = sources
          }},
         %{"state" => state, "environment_ref" => ref, "environment_known" => known}
       ),
       do: sources

  defp summary_sources(_, _), do: nil

  def valid?(sources, scope), do: match?({:ok, _}, validated_roots(sources, scope))

  @doc "Validate once and return the exact authorized roots for this transaction."
  def validated_roots(sources, scope) when is_list(sources) do
    case resolve([sources]) do
      {^sources, roots} ->
        input_only = MapSet.new()
        validate_roots(sources, roots, scope, input_only)

      _ ->
        source_error(:resolve_source_roots)
    end
  end

  def validated_roots(_, _), do: source_error(:resolve_source_roots)

  @doc """
  Validate authenticated input receipts separately from recalled or derived
  sources. Only a source disclosed exclusively as an input may remain valid
  after Forget. The same source in both roles is always memory custody.
  """
  def validated_disclosures(inputs, memories, scope) when is_list(inputs) and is_list(memories) do
    with :ok <- check_sources(Enum.all?(inputs, &valid_shape?/1), :input_receipt_shape),
         {:ok, {_sources, memory_roots} = memory} <- resolve_disclosures(memories),
         {:ok, {sources, roots}} <- merge_disclosures(inputs, memory),
         input_only = MapSet.difference(source_keys(inputs), source_keys(memory_roots)),
         {:ok, roots} <- validate_roots(sources, roots, scope, input_only) do
      {:ok, %{roots: roots, input_only: input_only}}
    end
  end

  def validated_disclosures(_, _, _), do: source_error(:disclosure_receipt_lists)

  defp resolve_disclosures(memories) do
    case resolve([memories]) do
      {_sources, _roots} = result -> {:ok, result}
      _ -> source_error(:resolve_memory_receipts)
    end
  end

  # Inputs cannot add references. Keep both the compact and expanded bounds
  # without asking PostgreSQL to expand the same knowledge a second time.
  defp merge_disclosures([], memory), do: {:ok, memory}

  defp merge_disclosures(inputs, {sources, memory_roots}) do
    {references, raw} = Enum.split_with(sources, &reference?/1)

    with compact when is_list(compact) <- normalized_sources(references, inputs ++ raw),
         roots when is_list(roots) <-
           if(references == [], do: compact, else: normalized_sources([], inputs ++ memory_roots)) do
      {:ok, {compact, roots}}
    else
      _ -> source_error(:merge_receipts)
    end
  end

  defp check_sources(true, _check), do: :ok
  defp check_sources(false, check), do: source_error(check)

  defp source_error(check, facts \\ %{}),
    do: {:error, {:source_receipt_invalid, {__MODULE__, check}, facts}}

  @doc """
  Whether only ordinary source edits prevent an old, already delivered reply
  from retaining its original words with an out-of-date notice. This never
  authorizes these receipts for model context or a new delivery.
  """
  def edited_sources_visible?(sources, scope) when is_list(sources) do
    with true <- sources != [] and Enum.all?(sources, &valid_shape?/1),
         {^sources, roots} <- resolve([sources]) do
      notes =
        roots
        |> Enum.map(& &1["observation_id"])
        |> Enum.uniq()
        |> ConversationObservation.Query.by_ids()
        |> ConversationObservation.Query.ordered_by_id()
        |> ConversationObservation.Query.select_receipt_fields()
        |> ConversationObservation.Query.lock_for_share()
        |> Repo.all()
        |> Observations.authorized_notes(scope)
        |> Map.new(&{&1.id, &1})

      entries =
        notes
        |> Map.values()
        |> Enum.map(& &1.source_input_id)
        |> Ingress.Inbox.Entry.Query.by_ids()
        |> Repo.all()
        |> Map.new(&{&1.id, &1})

      cutoff = horizon_cutoff()

      states =
        Enum.map(roots, &historical_source_state(&1, notes, entries, scope, cutoff))

      :edited in states and :unavailable not in states
    else
      _ -> false
    end
  end

  def edited_sources_visible?(_sources, _scope), do: false

  defp historical_source_state(receipt, notes, entries, scope, cutoff) do
    source = notes[receipt["observation_id"]]
    input_only = MapSet.new()

    cond do
      valid_receipt?(receipt, source, scope, cutoff, input_only) -> :current
      visible_edit?(receipt, source, entries, scope, cutoff) -> :edited
      true -> :unavailable
    end
  end

  defp visible_edit?(receipt, %ConversationObservation{} = source, entries, scope, cutoff) do
    source_updated_at = DateTime.to_iso8601(source.updated_at)

    is_nil(source.forgotten_at) and source.revision > receipt["revision"] and
      source.workspace_ref == scope.workspace_ref and
      not String.starts_with?(source.source_result_ref || "", "source-conflict:") and
      same_source_origin?(receipt, source) and
      unexpired?(receipt["retained_at"], cutoff) and unexpired?(source_updated_at, cutoff) and
      current_edit?(entries[source.source_input_id], source)
  end

  defp visible_edit?(_receipt, _source, _entries, _scope, _cutoff), do: false

  # Authenticated ingress advances the source before routing decides what to
  # do with the edit. Its pending state does not withdraw a historical answer.
  defp current_edit?(%Ingress.Inbox.Entry{operational_pruned_at: nil} = entry, source) do
    entry.event_kind != :delete and is_map(entry.content) and entry.revision == source.revision and
      entry.event_fingerprint == source.source_fingerprint
  end

  defp current_edit?(_entry, _source), do: false

  defp same_source_origin?(receipt, source) do
    source.workspace_ref == receipt["workspace_ref"] and
      source.transport == receipt["transport"] and
      source.conversation_ref == receipt["conversation_ref"] and
      source.repository_ref == receipt["repository_ref"] and
      Atom.to_string(source.visibility) == receipt["visibility"]
  end

  defp source_keys(sources), do: MapSet.new(sources, &source_key/1)
  defp source_key(source), do: {source["observation_id"], source["source_input_id"]}

  defp validate_roots(sources, roots, scope, input_only) do
    with :ok <- check_sources(available_references?(sources), :knowledge_reference_current),
         :ok <- check_roots(roots, scope, input_only) do
      {:ok, roots}
    end
  end

  defp check_roots([], _scope, _input_only), do: :ok

  defp check_roots(roots, scope, input_only) do
    with :ok <- check_sources(future_inputs_absent?(roots, scope), :input_newer_than_boundary) do
      ids = roots |> Enum.map(& &1["observation_id"]) |> Enum.uniq()

      notes =
        ids
        |> ConversationObservation.Query.by_ids()
        |> ConversationObservation.Query.ordered_by_id()
        |> ConversationObservation.Query.select_receipt_fields()
        |> ConversationObservation.Query.lock_for_share()
        |> Repo.all()

      notes = notes |> Observations.authorized_notes(scope) |> Map.new(&{&1.id, &1})
      cutoff = horizon_cutoff()

      check_root_receipts(roots, notes, scope, cutoff, input_only)
    end
  end

  defp check_root_receipts(roots, notes, scope, cutoff, input_only) do
    Enum.reduce_while(roots, :ok, fn receipt, :ok ->
      case check_receipt(receipt, notes[receipt["observation_id"]], scope, cutoff, input_only) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  @doc """
  Whether `valid?/2` holds for every dependency list in `lists`, each distinct
  source checked once. A topic version's list is one reference to its topic's
  sources up to that version, so the versions a session saw rest on mostly
  the same messages: 181 versions in one session on the tenant install
  expanded to 16,605 sources, 499 of them distinct, and checking each list on
  its own grew with every topic the channel learned (2026-11-03). Each
  reference keeps the bounds `expand/1` sets on it.
  """
  @spec validate_all([list()], map()) :: :ok | {:error, term()}
  def validate_all(lists, scope) when is_list(lists) do
    {references, others} = Enum.split_with(lists, &single_reference?/1)

    with :ok <- check_receipt_lists(others, scope) do
      references |> Enum.map(&hd/1) |> Enum.uniq() |> check_references(scope)
    end
  end

  def validate_all(_lists, _scope), do: source_error(:source_receipt_lists)

  defp check_receipt_lists(lists, scope) do
    Enum.reduce_while(lists, :ok, fn receipts, :ok ->
      case validated_roots(receipts, scope) do
        {:ok, _} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp single_reference?([source]), do: reference?(source)
  defp single_reference?(_sources), do: false

  defp check_references([], _scope), do: :ok

  defp check_references(references, scope) do
    case expand_references(references) do
      {:ok, roots} -> check_roots(roots, scope, MapSet.new())
      :exact -> references |> Enum.map(&[&1]) |> check_receipt_lists(scope)
      :error -> source_error(:expand_topic_references)
    end
  end

  # One statement expands every reference as `expand/1` expands one: a receipt
  # per source, its earliest kept. It reports, per reference, whether its
  # revision is still current, how many sources it has, and their size as
  # PostgreSQL prints them, which never undercounts the canonical encoding the
  # byte bound measures; only a reference over the bound by that count is
  # measured exactly, on its own. The receipts every reference kept come back
  # once each, the same source under two retention times as two.
  defp expand_references(references) do
    %{rows: rows} =
      Repo.query!(
        """
        WITH refs AS (
          SELECT d, i FROM jsonb_array_elements($1::text::jsonb) WITH ORDINALITY AS t(d, i)
        ), kept AS (
          SELECT DISTINCT ON (refs.i, CASE WHEN jsonb_typeof(r) = 'object' THEN r - 'retained_at' ELSE r END)
            refs.i, r
          FROM refs, LATERAL ryker_learning_roots(jsonb_build_array(refs.d)::text) r
          ORDER BY refs.i,
            CASE WHEN jsonb_typeof(r) = 'object' THEN r - 'retained_at' ELSE r END,
            CASE WHEN pg_input_is_valid(r->>'retained_at', 'timestamptz')
              THEN (r->>'retained_at')::timestamptz ELSE '-infinity'::timestamptz END
        ), bounds AS (
          SELECT i, count(*) AS sources, coalesce(sum(octet_length(r::text)), 0) AS bytes,
            bool_or(r IS NULL OR jsonb_typeof(r) <> 'object') AS malformed
          FROM kept GROUP BY i
        )
        SELECT 'reference', refs.i,
          EXISTS (
            SELECT 1 FROM conversation_knowledge_revisions v
            JOIN conversation_knowledge head
              ON head.id = v.knowledge_id AND head.source_generation = v.source_generation
            WHERE v.knowledge_id = (refs.d->>'knowledge_id')::uuid
              AND v.source_generation = (refs.d->>'generation')::bigint
              AND v.version = (refs.d->>'through_version')::bigint
              AND v.state::jsonb <> '{"retention":"pruned"}'::jsonb
          ),
          coalesce(bounds.malformed, true), coalesce(bounds.sources, 0),
          coalesce(bounds.bytes, 0)::bigint, NULL::jsonb
        FROM refs LEFT JOIN bounds ON bounds.i = refs.i
        UNION ALL
        SELECT DISTINCT 'receipt', NULL::bigint, NULL::boolean, NULL::boolean, NULL::bigint,
          NULL::bigint, r
        FROM kept WHERE jsonb_typeof(r) = 'object'
        """,
        [CanonicalJSON.encode!(references)]
      )

    {bounds, receipts} = Enum.split_with(rows, &match?(["reference" | _], &1))
    references_kept(bounds, Enum.map(receipts, &List.last/1), length(references))
  end

  defp references_kept(bounds, receipts, count) do
    cond do
      length(bounds) != count or
          Enum.any?(bounds, fn [_kind, _index, current, malformed, sources, _bytes, _root] ->
            not current or malformed or sources > @maximum_sources
          end) ->
        :error

      Enum.any?(bounds, fn [_kind, _index, _current, _malformed, sources, bytes, _root] ->
        bytes + sources + 1 > @maximum_bytes
      end) ->
        :exact

      Enum.all?(receipts, &valid_shape?/1) ->
        {:ok, receipts}

      true ->
        :error
    end
  end

  defp available_references?(sources) do
    references = Enum.filter(sources, &reference?/1)

    # Each (topic, version) identifies at most one revision. Check every
    # generation together, including older versions retained by this session.
    references == [] or
      Repo.aggregate(Knowledge.KnowledgeRevision.Query.current_references(references), :count) ==
        length(references)
  end

  defp valid_receipt?(receipt, source, scope, cutoff, input_only),
    do: check_receipt(receipt, source, scope, cutoff, input_only) == :ok

  defp check_receipt(receipt, nil, _scope, _cutoff, _input_only),
    do: source_error(:source_missing_or_not_visible, %{input_id: receipt["source_input_id"]})

  defp check_receipt(
         receipt,
         %{source_result_ref: "source-conflict:" <> _},
         _scope,
         _cutoff,
         _input_only
       ),
       do: source_error(:source_revision_conflict, %{input_id: receipt["source_input_id"]})

  defp check_receipt(receipt, source, scope, cutoff, input_only) do
    facts = %{input_id: receipt["source_input_id"]}

    cond do
      not is_nil(source.forgotten_at) and not MapSet.member?(input_only, source_key(receipt)) ->
        source_error(:source_forgotten, facts)

      source.revision != receipt["revision"] ->
        source_error(
          :source_revision_mismatch,
          Map.merge(facts, %{
            saved_revision: receipt["revision"],
            current_revision: source.revision
          })
        )

      not receipt_matches_source?(receipt, source) ->
        source_error(:source_receipt_mismatch, facts)

      source.workspace_ref != scope.workspace_ref ->
        source_error(:source_workspace_mismatch, facts)

      not unexpired?(DateTime.to_iso8601(source.updated_at), cutoff) ->
        source_error(:source_expired, facts)

      not unexpired?(receipt["retained_at"], cutoff) ->
        source_error(:receipt_expired, facts)

      true ->
        :ok
    end
  end

  defp receipt_matches_source?(receipt, source) do
    source.source_input_id == receipt["source_input_id"] and
      source.revision == receipt["revision"] and
      source.source_fingerprint == receipt["fingerprint"] and
      source.workspace_ref == receipt["workspace_ref"] and
      source.transport == receipt["transport"] and
      source.conversation_ref == receipt["conversation_ref"] and
      source.repository_ref == receipt["repository_ref"]
  end

  @doc """
  What the conversation-memory horizon still keeps: anything retained after
  this moment, by the database clock retention prunes by. Judged by the
  host's, a source the database had expired stayed valid to learning
  (2026-10-04 review). Nil keeps all. Learning, recall and a Work session's
  snapshot all ask here.
  """
  @spec horizon_cutoff() :: DateTime.t() | nil
  def horizon_cutoff do
    case retention_seconds() do
      seconds when is_integer(seconds) and seconds > 0 -> DateTime.add(Repo.now!(), -seconds)
      _unbounded -> nil
    end
  end

  defp unexpired?(at, cutoff) do
    case UTCDateTime.parse(at) do
      {:ok, time} -> is_nil(cutoff) or DateTime.after?(time, cutoff)
      _ -> false
    end
  end

  @doc false
  def retention_seconds do
    settings = Config.get_env(:retention) || %{}

    value =
      if is_list(settings),
        do: Keyword.get(settings, :conversation_memory_seconds),
        else: Map.get(settings, :conversation_memory_seconds)

    if is_integer(value) and value > 0, do: value
  end
end
