defmodule Ryker.Knowledge.KnowledgeRebuildTest do
  use Ryker.DataCase, async: true
  import Ecto.Query
  alias Ryker.{CanonicalJSON, Episodes, Repo}
  alias Ryker.Continuity.ConversationSummary
  alias Ryker.Fixtures.Episodes, as: EpisodeFixtures
  alias Ryker.Fixtures.Knowledge, as: KnowledgeFixtures
  alias Ryker.Fixtures.Learning, as: LearningFixtures
  alias Ryker.Fixtures.WorkSessions
  alias Ryker.Knowledge
  alias Ryker.Knowledge.ConversationKnowledge
  alias Ryker.Knowledge.KnowledgeRevision
  alias Ryker.Knowledge.KnowledgeSnapshot
  alias Ryker.Knowledge.KnowledgeSource
  alias Ryker.Learning.LearningSources
  alias Ryker.Learning.Observations
  alias Ryker.Learning.SourceExposure
  alias Ryker.Work.{Custody, Session}

  @capture "testdata/learning/recorded-draft-retention-create.json"

  test "relearning preserves topic identity and history but uses only newly selected raw roots" do
    {entries, head, _first_document} = history!()
    [first, second | _] = entries
    KnowledgeFixtures.revoke!(second)
    context = context(head, [first])
    before = {Repo.all(KnowledgeRevision), Repo.all(KnowledgeSource)}

    assert Repo.transaction(fn ->
             Knowledge.check_rebuild_sources_in_transaction([first], proposal(), [], context)
           end) == {:ok, :ok}

    assert Repo.get!(ConversationKnowledge, head.id) == head
    assert {Repo.all(KnowledgeRevision), Repo.all(KnowledgeSource)} == before

    # The model's create-shaped name is not a new durable identity in this path.
    renamed = Map.put(proposal(), "topic_key", "different-create-shaped-key")

    assert Repo.transaction(fn ->
             Knowledge.rebuild_sources_in_transaction([first], renamed, [], context)
           end) == {:ok, :ok}

    rebuilt = Repo.get!(ConversationKnowledge, head.id)
    assert rebuilt.topic_key == head.topic_key
    assert rebuilt.version == head.version + 1
    assert rebuilt.source_generation == head.source_generation + 1
    assert rebuilt.latest_source_at == first.occurred_at
    assert Repo.aggregate(ConversationKnowledge, :count) == 1
    assert Repo.aggregate(KnowledgeRevision, :count) == 3
    assert LearningSources.expand(rebuilt.source_dependencies) == LearningSources.for_entry(first)
    assert length(LearningSources.expand(head.source_dependencies)) == 2
    assert [document] = Knowledge.context(first, first.repository_ref)
    assert document["source_ref"] == "knowledge:#{head.id}"
    assert document["source_count"] == 1

    assert Repo.transaction(fn ->
             Knowledge.rebuild_sources_in_transaction([first], renamed, [], context)
           end) == {:ok, {:error, :knowledge_rebuild_conflict}}
  end

  test "relearning rejects available targets and changed version or generation without a write" do
    {entries, head, _document} = history!()
    [first, second | _] = entries
    valid = context(head, [first])

    assert Repo.transaction(fn ->
             Knowledge.check_rebuild_sources_in_transaction([first], proposal(), [], valid)
           end) == {:ok, {:error, :knowledge_rebuild_conflict}}

    KnowledgeFixtures.revoke!(second)

    for target <- [
          %{valid.rebuild | version: head.version - 1},
          %{valid.rebuild | generation: head.source_generation + 1}
        ] do
      assert Repo.transaction(fn ->
               Knowledge.rebuild_sources_in_transaction([first], proposal(), [], %{
                 valid
                 | rebuild: target
               })
             end) == {:ok, {:error, :knowledge_rebuild_conflict}}
    end

    assert Repo.get!(ConversationKnowledge, head.id) == head
    assert Repo.aggregate(KnowledgeRevision, :count) == 2

    # Structurally move the target to a different conversation while preserving
    # the source selection; an operator target id is not cross-scope authority.
    other_conversation = head.conversation_ref <> "-other"

    key =
      head
      |> Map.take([:transport, :workspace_ref, :conversation_ref])
      |> Map.put(:conversation_ref, other_conversation)
      |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)
      |> CanonicalJSON.digest()

    other =
      Repo.update!(
        Ecto.Changeset.change(head, conversation_ref: other_conversation, scope_key: key)
      )

    assert Repo.transaction(fn ->
             Knowledge.rebuild_sources_in_transaction([first], proposal(), [], valid)
           end) == {:ok, {:error, :knowledge_rebuild_conflict}}

    assert Repo.get!(ConversationKnowledge, head.id) == other
  end

  test "relearning retains every disclosed original without claiming each one was directly cited" do
    {[first, second, third], head, _} = history!()
    [current] = Knowledge.context(first, first.repository_ref)

    update =
      Map.merge(proposal(), %{
        "target_ref" => current["source_ref"],
        "expected_version" => head.version
      })

    inherited =
      source_context([third])
      |> Map.update!(
        :source_dependencies,
        &LearningSources.merge([&1, LearningSources.document_sources(current)])
      )

    assert Repo.transaction(fn ->
             Knowledge.record_sources_in_transaction([third], update, [current], inherited)
           end) == {:ok, :ok}

    head = Repo.get!(ConversationKnowledge, head.id)
    KnowledgeFixtures.revoke!(second)

    # Both surviving originals were shown; the valid create names only the first
    # as direct support. The uncited disclosed original still contributes custody.
    context = context(head, [first, third])

    assert Repo.transaction(fn ->
             Knowledge.rebuild_sources_in_transaction([first], proposal(), [], context)
           end) == {:ok, :ok}

    rebuilt = Repo.get!(ConversationKnowledge, head.id)

    assert LearningSources.expand(rebuilt.source_dependencies) ==
             LearningSources.merge([
               LearningSources.for_entry(first),
               LearningSources.for_entry(third)
             ])

    assert [document] = Knowledge.context(first, first.repository_ref)
    assert document["source_count"] == 1
  end

  test "relearning cannot inherit old derived dependencies or accept a selected source withdrawn after checking" do
    {entries, head, first_document} = history!()
    [first, second | _] = entries
    KnowledgeFixtures.revoke!(second)
    context = context(head, [first])
    inherited = %{context | source_dependencies: LearningSources.document_sources(first_document)}

    assert Repo.transaction(fn ->
             Knowledge.check_rebuild_sources_in_transaction([first], proposal(), [], inherited)
           end) == {:ok, {:error, :learning_source_stale}}

    assert Repo.transaction(fn ->
             Knowledge.check_rebuild_sources_in_transaction([first], proposal(), [], context)
           end) == {:ok, :ok}

    KnowledgeFixtures.revoke!(first)

    assert Repo.transaction(fn ->
             Knowledge.rebuild_sources_in_transaction([first], proposal(), [], context)
           end) == {:ok, {:error, :learning_source_stale}}

    assert Repo.get!(ConversationKnowledge, head.id) == head
  end

  test "a generation change withdraws even an older clean revision from model context but not audit expansion" do
    {entries, head, first_document} = history!()
    [first, second | _] = entries
    KnowledgeFixtures.revoke!(second)

    {:ok, {:ok, scope}} =
      Repo.transaction(fn -> Observations.fetch_and_lock_scope(first, first.repository_ref) end)

    old_reference = LearningSources.document_sources(first_document)
    summary = retained_summary!(head, first_document, old_reference)
    query = from(s in ConversationSummary, where: s.id == ^summary.id)
    warm = warm_reader!(first, first_document)

    summary_reader =
      warm_reader!(first, %{
        "repository_ref" => summary.repository_ref,
        "source_ref" => summary.ref,
        "environment_ref" => summary.environment_ref,
        "environment_known" => summary.environment_known,
        "state" => summary.state,
        "updated_at" => DateTime.to_iso8601(summary.updated_at)
      })

    assert KnowledgeSnapshot.still_valid(first, first.repository_ref, [first_document]) == :ok
    assert KnowledgeSnapshot.authorize_session(warm.episode, warm.session) == :ok

    assert KnowledgeSnapshot.authorize_session(summary_reader.episode, summary_reader.session) ==
             :ok

    assert LearningSources.valid?(old_reference, scope)
    assert Repo.exists?(LearningSources.eligible(query, scope))

    # Structural generation boundary isolates eligibility from the new rebuild
    # API: v1 used only A, v2 inherited B, and B is now withdrawn. A alone remains
    # a valid raw source, but the superseded understanding is no longer current.
    Repo.update!(Ecto.Changeset.change(head, source_generation: head.source_generation + 1))

    assert {:error, {:work_knowledge_context_stale, _, _}} =
             KnowledgeSnapshot.still_valid(first, first.repository_ref, [first_document])

    assert {:error, {:work_knowledge_context_stale, _, _}} =
             KnowledgeSnapshot.authorize_session(warm.episode, warm.session)

    refute LearningSources.valid?(old_reference, scope)
    assert [_] = LearningSources.expand(old_reference)

    refute Repo.exists?(LearningSources.eligible(query, scope))

    # Expanding summary dependencies into raw roots alone loses the generation
    # boundary even though the old prose remains in the native transcript.
    assert {:error, {:work_knowledge_context_stale, _, _}} =
             KnowledgeSnapshot.authorize_session(summary_reader.episode, summary_reader.session)
  end

  test "handover dependencies keep compact generations and the earliest raw lifetime without double accounting" do
    {[first | _], _head, document} = history!()
    reader = warm_reader!(first, document)
    reference = LearningSources.document_sources(document)

    assert {:ok, {:ok, ^reference}} =
             Repo.transaction(fn -> KnowledgeSnapshot.summary_sources(reader.session.id) end)

    exposure = Repo.get_by!(SourceExposure, session_id: reader.session.id)
    {:ok, retained_at, 0} = DateTime.from_iso8601(exposure.receipt["retained_at"])

    earlier =
      Map.put(
        exposure.receipt,
        "retained_at",
        DateTime.to_iso8601(DateTime.add(retained_at, -60))
      )

    Repo.update!(Ecto.Changeset.change(exposure, receipt: earlier))

    assert {:ok, {:ok, dependencies}} =
             Repo.transaction(fn -> KnowledgeSnapshot.summary_sources(reader.session.id) end)

    assert length(dependencies) == 2
    assert hd(reference) in dependencies
    assert earlier in dependencies
    assert LearningSources.expand(dependencies) == [earlier]

    session = Repo.get!(Session, reader.session.id)

    Repo.update!(Ecto.Changeset.change(session, source_exposure_count: 0))

    assert Repo.transaction(fn -> KnowledgeSnapshot.summary_sources(reader.session.id) end) ==
             {:ok, {:error, "source_unavailable"}}

    Repo.update!(Ecto.Changeset.change(Repo.get!(Session, session.id), source_exposure_count: 1))
    Repo.delete_all(from(r in KnowledgeRevision, where: r.version == ^document["version"]))

    assert Repo.transaction(fn -> KnowledgeSnapshot.summary_sources(reader.session.id) end) ==
             {:ok, {:error, "source_unavailable"}}
  end

  defp warm_reader!(entry, document) do
    id = Ecto.UUID.generate()

    {:ok, _} =
      Episodes.apply(
        EpisodeFixtures.admit_input(%{
          episode_id: id,
          episode_key: "generation-reader:#{id}",
          native_input_id: "generation-reader-input:#{id}",
          turn_ref: "generation-reader-turn:#{id}",
          destination: %{
            transport: entry.destination_transport,
            conversation_ref: entry.destination_conversation_ref,
            thread_ref: nil
          }
        })
      )

    {:ok, _} =
      WorkSessions.pin_episode(id, "fixture", String.duplicate("a", 64),
        repository_ref: entry.repository_ref
      )

    {:ok, claim} = Custody.claim_next("generation-reader:#{id}", 60)
    assert KnowledgeSnapshot.expose(claim, [document]) == :ok
    claim
  end

  defp retained_summary!(head, document, sources) do
    id = Ecto.UUID.generate()
    state = Map.take(document, ~w(summary topics))

    Repo.insert!(%ConversationSummary{
      id: id,
      ref: "continuity:#{id}",
      identity_key: CanonicalJSON.digest(id),
      transport: head.transport,
      workspace_ref: head.workspace_ref,
      conversation_ref: head.conversation_ref,
      repository_ref: head.repository_ref,
      visibility: head.visibility,
      state: state,
      state_fingerprint: CanonicalJSON.digest(state),
      source_dependencies: sources,
      source_result_ref: "host-generation-fixture:#{id}"
    })
  end

  defp history! do
    entries =
      "testdata/learning/retained-draft-keep-thread.json"
      |> File.read!()
      |> Jason.decode!()
      |> Map.fetch!("inputs")
      |> Enum.map(
        &LearningFixtures.retained_input!(&1, %{
          policy: "fixture",
          policy_digest: String.duplicate("a", 64)
        })
      )

    [first, second | _] = entries

    assert Repo.transaction(fn ->
             Knowledge.record_sources_in_transaction(
               [first],
               proposal(),
               [],
               source_context([first])
             )
           end) == {:ok, :ok}

    [first_document] = Knowledge.context(first, first.repository_ref)

    # Host-contract membership expansion only. The captured text is unchanged;
    # this is not presented as a model answer to the second source.
    update =
      Map.merge(proposal(), %{
        "target_ref" => first_document["source_ref"],
        "expected_version" => 1
      })

    inherited =
      source_context([second])
      |> Map.update!(
        :source_dependencies,
        &LearningSources.merge([&1, LearningSources.document_sources(first_document)])
      )

    assert Repo.transaction(fn ->
             Knowledge.record_sources_in_transaction(
               [second],
               update,
               [first_document],
               inherited
             )
           end) == {:ok, :ok}

    {entries, Repo.one!(ConversationKnowledge), first_document}
  end

  defp context(head, entries) do
    source_context(entries)
    |> Map.put(:rebuild_source_entries, entries)
    |> Map.put(:rebuild, %{
      topic_id: head.id,
      version: head.version,
      generation: head.source_generation
    })
  end

  defp source_context(entries),
    do: %{
      result_ref: "host-rebuild-fixture:#{CanonicalJSON.digest(Enum.map(entries, & &1.id))}",
      source_dependencies:
        entries |> Enum.map(&LearningSources.for_entry/1) |> LearningSources.merge(),
      omissions: []
    }

  defp proposal do
    @capture
    |> File.read!()
    |> Jason.decode!()
    |> get_in(["result", "updates"])
    |> hd()
    |> Map.drop(~w(action source_input_ids))
  end
end
