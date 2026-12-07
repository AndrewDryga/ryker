defmodule Ryker.Memories.Cases do
  @moduledoc """
  Durable custody for completed cases.

  A completed investigation can supply a supported diagnosis and an accepted
  outcome as soon as its final turn and delivery have committed. Older retained
  requests are reviewed in bounded batches before transcript cleanup.

  Everything Ryker learned from an incident used to expire with the raw
  transcript that produced it, so a matching outage a year later started from
  nothing. A case is captured from the episode's own retained evidence before
  that evidence is eligible for cleanup, keeps no raw payload, and outlives
  the transcript: it goes only when a message it was built from is taken
  back or its channel is deleted.

  Capture is idempotent by content: repeated close, reopen, cleanup and
  restart events update one case per intended revision instead of appending a
  new one, so nothing here can become a loop that feeds on its own output.
  Deletion is explicit and redacts the text while keeping the identity, so a
  deleted case cannot be reconstructed from a summary that quoted it.

  A person taking back a message the work was built from, by deleting it or
  editing it to say something else, withdraws the case as Ryker receives the
  change (`withdraw_message_in_transaction/1`), whether the case was already
  kept or the work is still running. Deleting a Slack channel withdraws every
  case built from its messages the same way
  (`withdraw_conversation_in_transaction/2`).
  """
  alias Ryker.CanonicalJSON
  alias Ryker.Continuity
  alias Ryker.Episodes
  alias Ryker.Memories.{CaseRecord, MemorySearchPage}
  alias Ryker.Memories.Cases.Diagnosis
  alias Ryker.Repo
  alias Ryker.Work

  @problem_bytes 4_096
  @cause_bytes 4_096
  @outcome_bytes 4_096
  @search_bytes 16_384
  @maximum_actions 32
  # One checked source can be four and a half kilobytes, and thirty-two made a
  # case larger than a search answer may hold (2026-10-04 review).
  @action_bytes 1_024
  @actions_bytes 16_384
  # The row holds 64 (episode_case_record_valid); more raised inside history
  # retention, which then stopped on the same episode every pass.
  @maximum_occurrences 64
  @maximum_links 32
  @maximum_anchors 64
  @recall_limit 5
  @redacted "(deleted)"

  @doc "Schedules capture after all the accepted turn and delivery rows commit."
  def transition_in_transaction(previous, %Episodes.Episode{state: :complete, id: id}) do
    if is_nil(previous) or previous.state != :complete do
      Repo.after_commit(fn -> capture(id) end)
    end

    :ok
  end

  def transition_in_transaction(%Episodes.Episode{state: previous}, %Episodes.Episode{
        id: id,
        state: current
      })
      when previous in [:complete, :cancelled] and previous != current, do: invalidate(id)

  def transition_in_transaction(_previous, _episode), do: :ok

  @doc "A resolved, forgotten, or filed finding changes what this request can still teach."
  def refresh_after_finding_change(id) do
    invalidate(id)
    Repo.after_commit(fn -> capture(id) end)
  end

  defp invalidate(id) do
    Episodes.Episode.Query.by_id(id) |> Repo.update_all(set: [case_reviewed: false])
    query = CaseRecord.Query.by_case_ref("case:" <> id) |> CaseRecord.Query.active()

    case Repo.update_all(query, set: [current: false]) do
      {0, _} -> :ok
      {_hidden, _} -> Ryker.Memories.broadcast_memory_updated(id)
    end
  end

  @doc "Reviews a bounded batch, including a receipt for each request deliberately skipped."
  def review_pending(limit \\ 32) do
    limit |> Episodes.Episode.Query.pending_case_reviews() |> Repo.all() |> Enum.each(&capture/1)
  end

  @doc "Reviews one request at most once per closure or source amendment."
  def capture(id) do
    Repo.transaction(fn ->
      query = id |> Episodes.Episode.Query.by_id() |> Episodes.Episode.Query.lock_for_update()

      case Repo.peek(query) do
        %Episodes.Episode{state: :complete, history_pruned_at: nil, case_reviewed: false} =
            episode ->
          stored = capture_resolution(episode)
          Episodes.Episode.Query.by_id(id) |> Repo.update_all(set: [case_reviewed: true])
          stored

        %Episodes.Episode{state: :complete} ->
          visible_case(id)

        _active_or_gone ->
          :skipped
      end
    end)
  end

  defp capture_resolution(episode) do
    answer = Repo.peek(Work.Turn.Query.latest_answer_document(episode.id))

    with {turn_id, %{"message" => text} = document} when is_binary(text) and text != "" <- answer,
         {:kept, cause, checked} <- Diagnosis.read(episode.id, turn_id, document),
         true <- complete_lineage?(episode) do
      {:ok, stored} = persist(episode, text, cause, checked)
      if stored == :skipped, do: skip_case(episode.id), else: stored
    else
      _ineligible -> skip_case(episode.id)
    end
  end

  @doc "The retained closure a person can confirm, pinned to its answer, sources and case custody."
  def diagnosis_review_source(episode_id, finding, lock) do
    case_query = CaseRecord.Query.by_case_ref("case:" <> episode_id)

    case_record =
      Repo.peek(if lock, do: CaseRecord.Query.lock_for_update(case_query), else: case_query)

    with %Episodes.Episode{state: :complete, history_pruned_at: nil} = episode <-
           Repo.peek(Episodes.Episode.Query.by_id(episode_id)),
         false <- match?(%CaseRecord{status: :deleted}, case_record),
         true <- complete_lineage?(episode),
         {turn, %{"message" => message} = answer} when is_binary(message) and message != "" <-
           Repo.peek(Work.Turn.Query.latest_answer_document(episode_id)),
         false <- other_retired_diagnosis?(finding, answer),
         false <-
           CaseRecord.contains_credentials?(
             attributes(episode, message, finding.payload["what"], [])
           ) do
      CanonicalJSON.digest([turn, answer, all_source_refs(episode_id)])
    else
      _unavailable -> nil
    end
  end

  defp other_retired_diagnosis?(finding, answer) do
    refs = get_in(answer, ["outcome", "record_refs"]) || []

    finding.episode_id
    |> Ryker.Records.Record.Query.by_episode_id()
    |> Ryker.Records.Record.Query.except_id(finding.id)
    |> Ryker.Records.Record.Query.retired_case_findings(refs, answer["message"])
    |> Repo.exists?()
  end

  # Don't publish a mixed-conversation case under its destination alone or retain
  # words from a message whose identity cannot fit the withdrawal index.
  defp complete_lineage?(episode) do
    scopes = episode.id |> Episodes.Origin.Query.conversation_refs() |> Repo.all()

    scopes == [episode.destination_conversation_ref] and
      length(all_source_refs(episode.id)) <= 64 and
      length(Repo.all(Work.Session.Query.case_scopes(episode.id))) == 1
  end

  defp skip_case(id) do
    CaseRecord.Query.by_case_ref("case:#{id}")
    |> CaseRecord.Query.active()
    |> Repo.update_all(set: [current: false])

    visible_case(id)
  end

  defp visible_case(id) do
    "case:#{id}" |> CaseRecord.Query.by_case_ref() |> CaseRecord.Query.current() |> Repo.peek() ||
      :skipped
  end

  @doc """
  Related retained cases for one episode, newest evidence first.

  This is recall, never authority: a historical fix is advice about what
  worked once, not proof that this incident has the same cause.
  """
  @spec recall(Episodes.Episode.t(), pos_integer()) :: [map()]
  def recall(%Episodes.Episode{} = episode, limit \\ @recall_limit) do
    terms = Episodes.RoutingDigests.search_terms(digest_text(episode))

    with false <- terms == "",
         {:ok, scope} <- Continuity.Scope.destination_context(episode, nil) do
      scope
      |> CaseRecord.Query.recallable(episode.execution_mode)
      |> CaseRecord.Query.by_environment(scope.environment_ref)
      |> CaseRecord.Query.excluding_episode(episode.id)
      |> CaseRecord.Query.matching_terms(terms)
      |> CaseRecord.Query.limit_to(limit)
      |> Repo.all()
      |> Enum.reject(&CaseRecord.contains_credentials?/1)
      |> Enum.map(&document/1)
    else
      _nothing_to_recall -> []
    end
  end

  @doc "One `search_memory` page over the retained cases `episode` may see."
  @spec search_page(Episodes.Episode.t(), String.t() | nil, map()) ::
          {:ok, map(), list()} | {:skip, list()} | :done
  def search_page(%Episodes.Episode{} = episode, repository_ref, page) do
    case Continuity.Scope.destination_context(episode, repository_ref) do
      {:ok, scope} ->
        fields = CaseRecord.Query.search_fields()

        scope
        |> CaseRecord.Query.recallable(episode.execution_mode)
        |> CaseRecord.Query.within_scope(scope, page.scope)
        |> MemorySearchPage.one(page, fields.text, fields.changed, fields.source)
        |> search_result()

      {:error, _reason} ->
        :done
    end
  end

  defp search_result(:done), do: :done

  defp search_result({:ok, record, position}) do
    if CaseRecord.contains_credentials?(record),
      do: {:skip, position},
      else: {:ok, document(record), position}
  end

  @doc """
  Explicitly removes one retained case.

  The identity and the lifecycle stay so an operator can see that it was
  deleted; the text is erased, and no summary that quoted it can bring it back.
  """
  @spec delete(String.t()) :: {:ok, CaseRecord.t()} | {:error, term()}
  def delete(case_ref) do
    Repo.transaction(fn ->
      case fetch_and_lock_case(case_ref) do
        {:error, :not_found} -> Repo.rollback(:case_not_found)
        {:ok, record} -> redact!(record)
      end
    end)
  end

  @doc """
  Withdraws every case built from one message a person took back, deleted or
  edited to say something else, inside the transaction that records it.

  Routine expiry of a transcript is not a withdrawal, and a case exists exactly
  so it can outlive one. Taking the words back is different: no derived record
  may keep quoting what the person removed, so the case is redacted rather than
  revalidated into silence later. A case can outlive its source history,
  so the message is traced two ways. Work it joined that has no
  case yet keeps a withdrawn one, which capture never rebuilds, so a typo fixed
  while the work runs gives up that work's case. A case already kept is found
  by the message identities it keeps (`source_refs`) and redacted.
  """
  @spec withdraw_message_in_transaction(String.t()) :: :ok
  def withdraw_message_in_transaction(native_input_id) when is_binary(native_input_id) do
    withdraw(
      Episodes.Episode.Query.joined_by_message(native_input_id),
      CaseRecord.Query.citing_message(native_input_id)
    )
  end

  @doc """
  Withdraws every case built from the messages of a conversation that was
  deleted, inside the transaction that removes what Ryker kept of it, as
  `withdraw_message_in_transaction/1` withdraws one message's: work that
  lived there or that one of its messages joined keeps a withdrawn case, and
  a case already kept is found by the conversations it records.
  """
  @spec withdraw_conversation_in_transaction(String.t(), String.t()) :: :ok
  def withdraw_conversation_in_transaction(transport, conversation_ref)
      when is_binary(transport) and is_binary(conversation_ref) do
    withdraw(
      Episodes.Episode.Query.touching_conversation(transport, conversation_ref),
      CaseRecord.Query.from_conversation(transport, conversation_ref)
    )
  end

  # The work first, then the cases kept: a capture committing meanwhile has
  # either not yet reclaimed the history that names the work, or has already
  # written the case the second look finds. Both go in episode order, the
  # order capture keeps cases in, so the two never wait on each other.
  defp withdraw(work, kept) do
    work
    |> Episodes.Episode.Query.ordered_by_id()
    |> Repo.all()
    |> Enum.each(&withdraw_work!/1)

    kept
    |> CaseRecord.Query.kept()
    |> CaseRecord.Query.ordered_by_case_ref()
    |> CaseRecord.Query.lock_for_update()
    |> Repo.all()
    |> Enum.each(&redact!/1)
  end

  # Work with no case yet keeps a withdrawn one; one kept meanwhile is
  # redacted instead.
  defp withdraw_work!(%Episodes.Episode{} = episode) do
    now = Repo.now!()

    withdrawn = %{
      id: Repo.generate_id(),
      case_ref: "case:#{episode.id}",
      closed_at: episode.updated_at,
      content_fingerprint: CanonicalJSON.digest(%{"problem" => @redacted}),
      conversation_ref: episode.destination_conversation_ref,
      episode_id: episode.id,
      episode_key: episode.key,
      execution_mode: episode.execution_mode,
      inserted_at: now,
      problem: @redacted,
      search_text: "",
      source_refs: source_refs(episode.id),
      conversation_refs: conversation_refs(episode.id),
      status: :deleted,
      transport: episode.destination_transport,
      updated_at: now,
      workspace_ref: Episodes.Scope.workspace_ref(episode)
    }

    case Repo.insert_all(CaseRecord, [withdrawn],
           on_conflict: :nothing,
           conflict_target: [:case_ref]
         ) do
      {1, _inserted} ->
        announce_case(struct!(CaseRecord, withdrawn))

      {0, _kept} ->
        case fetch_and_lock_case(withdrawn.case_ref) do
          {:ok, %CaseRecord{status: :active} = record} -> redact!(record)
          _withdrawn -> :ok
        end
    end
  end

  defp fetch_and_lock_case(case_ref) do
    case_ref
    |> CaseRecord.Query.by_case_ref()
    |> CaseRecord.Query.lock_for_update()
    |> Repo.fetch()
  end

  # The identity and the lifecycle stay; the text is erased.
  defp redact!(%CaseRecord{} = record) do
    record
    |> Ecto.Changeset.change(
      attempted_actions: [],
      cause: nil,
      links: [],
      outcome: nil,
      problem: @redacted,
      search_text: "",
      status: :deleted,
      current: true,
      anchor_keys: []
    )
    |> Repo.update!()
    |> tap(&announce_case/1)
  end

  # A case is stamped by the database clock, the one a memory search takes its
  # cutoff from; the host clock running ahead of it hid a case captured a
  # moment before from the search that followed.
  #
  # It is read under the lock a forget takes before erasing it. Read unlocked,
  # a forget that committed between the read and the rewrite came partly
  # undone: every word that had changed since was written back into the
  # forgotten case.
  defp persist(%Episodes.Episode{} = episode, outcome, cause, checked) do
    attributes = attributes(episode, outcome, cause, checked)

    if CaseRecord.contains_credentials?(attributes),
      do: {:ok, :skipped},
      else: store(episode, attributes)
  end

  defp store(episode, attributes) do
    Repo.transaction(fn ->
      now = Repo.now!()

      case fetch_and_lock_case(attributes.case_ref) do
        {:ok,
         %CaseRecord{current: true, cause_reviewed: true, content_fingerprint: same} = record}
        when same == :erlang.map_get(:content_fingerprint, attributes) ->
          record

        {:ok, %CaseRecord{status: :deleted} = record} ->
          record

        # Recapture cannot turn a missing producer into proof of a bare scope.
        {:ok, %CaseRecord{environment_known: false} = record} ->
          refresh_unknown_case(record, attributes, episode, now)

        {:ok, %CaseRecord{} = record} ->
          update_case!(record, attributes, now)

        {:error, :not_found} ->
          attributes = Map.merge(attributes, %{inserted_at: now, updated_at: now})

          CaseRecord
          |> struct!(attributes)
          |> Repo.insert!(on_conflict: :nothing, conflict_target: [:case_ref])
          |> tap(&announce_case/1)
      end
    end)
  end

  defp refresh_unknown_case(
         %CaseRecord{} = record,
         attributes,
         %Episodes.Episode{} = episode,
         now
       ) do
    source = episode.id |> Work.Session.Query.by_episode_id() |> Work.Session.Query.for_work()

    if Repo.exists?(source), do: update_case!(record, attributes, now), else: record
  end

  defp refresh_unknown_case(_record, _attributes, _episode, _now),
    do: raise(ArgumentError, "expected a retained case and its episode")

  defp update_case!(%CaseRecord{} = record, attributes, now) do
    attributes = Map.put(attributes, :updated_at, now)

    record
    |> Ecto.Changeset.change(attributes)
    |> Repo.update!()
    |> tap(&announce_case/1)
  end

  defp update_case!(_record, _attributes, _now),
    do: raise(ArgumentError, "expected a retained case")

  # A remembered case shows on the memory pages and on the request it was
  # captured from.
  defp announce_case(%CaseRecord{id: id, episode_id: episode_id}) when is_binary(id) do
    Ryker.Episodes.broadcast_episode_updated(episode_id)
    Ryker.Memories.broadcast_memory_updated(id)
  end

  defp announce_case(_not_written), do: :ok

  defp attributes(%Episodes.Episode{} = episode, outcome, cause, evidence) do
    digest = Repo.peek(Episodes.RoutingDigest.Query.by_episode_id(episode.id))
    problem = bounded(digest_problem(digest, episode), @problem_bytes)
    checked = Enum.flat_map(evidence, &checked(&1.payload))

    content = %{
      environment_ref: Work.EnvironmentContext.ref(episode),
      environment_known: true,
      attempted_actions: attempted_actions(checked),
      cause: bounded(cause, @cause_bytes),
      occurrence_refs: occurrence_refs(episode.id),
      outcome: bounded(outcome, @outcome_bytes),
      problem: problem
    }

    fingerprint =
      content
      |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)
      |> CanonicalJSON.digest()

    Map.merge(content, %{
      anchor_keys: Enum.take(anchor_keys(digest), @maximum_anchors),
      case_ref: "case:#{episode.id}",
      closed_at: episode.updated_at,
      content_fingerprint: fingerprint,
      conversation_ref: episode.destination_conversation_ref,
      episode_id: episode.id,
      episode_key: episode.key,
      execution_mode: episode.execution_mode,
      links: Enum.take(links(episode.id), @maximum_links),
      repository_ref: repository_ref(episode.id),
      search_text: bounded(search_text(content, digest), @search_bytes),
      source_refs: source_refs(episode.id),
      conversation_refs: conversation_refs(episode.id),
      status: :active,
      current: true,
      cause_reviewed: true,
      transport: episode.destination_transport,
      workspace_ref: Episodes.Scope.workspace_ref(episode)
    })
  end

  defp digest_problem(%Episodes.RoutingDigest{objective: objective}, _episode)
       when is_binary(objective) and objective != "",
       do: objective

  defp digest_problem(_digest, %Episodes.Episode{key: key}), do: "Work #{key}"

  defp digest_text(%Episodes.Episode{} = episode) do
    case Repo.fetch(Episodes.RoutingDigest.Query.by_episode_id(episode.id)) do
      {:ok, %Episodes.RoutingDigest{} = digest} ->
        "#{digest.objective} #{digest.latest_development}"

      {:error, :not_found} ->
        ""
    end
  end

  defp anchor_keys(%Episodes.RoutingDigest{anchor_keys: keys}) when is_list(keys), do: keys
  defp anchor_keys(_digest), do: []

  defp search_text(content, digest) do
    [
      content.problem,
      content.cause,
      content.outcome,
      Enum.join(content.attempted_actions, "\n"),
      if(digest, do: digest.search_text)
    ]
    |> Enum.reject(&(is_nil(&1) or &1 == ""))
    |> Enum.join("\n")
  end

  # What was tried is what the work checked, and where.
  defp checked(%{"observation" => observation, "source_name" => source})
       when is_binary(observation) and observation != "" and is_binary(source) and source != "",
       do: [source <> ": " <> observation]

  defp checked(_evidence), do: []

  # Each bounded, and as many as fit the case's share of a search answer.
  defp attempted_actions(checked) do
    checked
    |> Enum.take(@maximum_actions)
    |> Enum.map(&bounded(&1, @action_bytes))
    |> Enum.reduce_while({[], 2}, fn action, {kept, used} ->
      size = byte_size(CanonicalJSON.encode!(action)) + 1

      if used + size <= @actions_bytes,
        do: {:cont, {[action | kept], used + size}},
        else: {:halt, {kept, used}}
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  # The newest claims, as later work recurs on them.
  defp occurrence_refs(episode_id) do
    episode_id
    |> Episodes.CorrelationClaim.Query.by_episode_id()
    |> Episodes.CorrelationClaim.Query.ordered_by_recent()
    |> Episodes.CorrelationClaim.Query.limit_to(@maximum_occurrences)
    |> Episodes.CorrelationClaim.Query.select_occurrence_refs()
    |> Repo.all()
    |> Enum.sort()
  end

  defp links(episode_id) do
    episode_id
    |> Episodes.Origin.Query.by_episode_id()
    |> Episodes.Origin.Query.ordered_by_occurred_at()
    |> Episodes.Origin.Query.select_source_item_refs()
    |> Repo.all()
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  # Every conversation the work's messages came from, so that deleting any of
  # them finds the case (`withdraw_conversation_in_transaction/2`).
  defp conversation_refs(episode_id),
    do: episode_id |> Episodes.Origin.Query.conversation_refs() |> Repo.all() |> Enum.take(64)

  # Lineage is kept by the source identity the adapter issued, not by this
  # episode's event key, so an explicit withdrawal of that exact message can
  # still find every record derived from it after the transcript is gone.
  defp source_refs(episode_id), do: Enum.take(all_source_refs(episode_id), 64)

  defp all_source_refs(episode_id),
    do: episode_id |> Episodes.Origin.Query.case_sources() |> Repo.all()

  defp repository_ref(episode_id),
    do: Repo.peek(Work.Turn.Query.latest_repository_ref(episode_id))

  defp document(%CaseRecord{} = record) do
    %{
      "attempted_actions" => record.attempted_actions,
      "case_ref" => record.case_ref,
      "cause" => CaseRecord.reviewed_cause(record),
      "closed_at" => DateTime.to_iso8601(record.closed_at),
      "conversation_ref" => record.conversation_ref,
      "environment_ref" => record.environment_ref,
      "environment_known" => record.environment_known,
      "kind" => "case",
      "links" => record.links,
      "occurrence_refs" => record.occurrence_refs,
      "outcome" => record.outcome,
      "problem" => record.problem,
      "repository_ref" => record.repository_ref
    }
  end

  defp bounded(nil, _limit), do: nil
  defp bounded(text, limit), do: String.byte_slice(text, 0, limit)
end
