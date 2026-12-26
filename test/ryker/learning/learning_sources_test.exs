defmodule Ryker.Learning.LearningSourcesTest do
  use Ryker.DataCase, async: true
  import Ecto.Query
  alias Ryker.{CanonicalJSON, Repo}
  alias Ryker.Continuity
  alias Ryker.Continuity.ConversationSummary
  alias Ryker.Episodes.Episode
  alias Ryker.Fixtures.Knowledge, as: KnowledgeFixtures
  alias Ryker.Fixtures.Learning, as: LearningFixtures
  alias Ryker.Knowledge
  alias Ryker.Learning.ConversationObservation
  alias Ryker.Learning.LearningSources
  alias Ryker.Learning.Observations
  alias Ryker.QueryWork

  # The host checked the input boundary, observations, membership and
  # retention clock even when a disclosure had no sources at all.
  test "an empty disclosure requires no source reads" do
    scope = %{input_boundary: {Ecto.UUID.generate(), 1, []}}

    {result, statements} =
      QueryWork.statements(fn -> LearningSources.validated_disclosures([], [], scope) end)

    assert result == {:ok, %{roots: [], input_only: MapSet.new()}}
    assert statements == []
  end

  # Validating a receipt loaded and decoded the full observation, including
  # the same receipt again in its source dependencies, for up to 10,000 rows.
  test "receipt validation locks its sources without loading the learned text or its dependencies" do
    [entry | _] = LearningFixtures.inputs!(isolate: true)
    receipts = LearningSources.for_entry(entry)
    {:ok, scope} = Continuity.destination_context(entry, entry.repository_ref)

    {result, statements} =
      QueryWork.statements(fn -> LearningSources.validated_roots(receipts, scope) end)

    assert result == {:ok, receipts}

    assert QueryWork.rows_returned(statements, "conversation_observations") == 1

    assert QueryWork.bytes_returned(statements, "conversation_observations") <
             CanonicalJSON.encoded_size(receipts)
  end

  # Forget preserved fingerprints and revisions, so the locked check accepted
  # withdrawn memory even after the query prefilter had stopped returning it.
  test "only input-only custody accepts a forgotten original receipt" do
    [entry | _] = LearningFixtures.inputs!(isolate: true)
    [receipt] = LearningSources.for_entry(entry)
    {:ok, scope} = Continuity.destination_context(entry, entry.repository_ref)
    assert KnowledgeFixtures.forget!(entry) == :ok
    refute LearningSources.valid?([receipt], scope)

    assert LearningSources.validated_disclosures([receipt], [], scope) ==
             {:ok,
              %{
                roots: [receipt],
                input_only: MapSet.new([{receipt["observation_id"], receipt["source_input_id"]}])
              }}

    assert {:error, {:source_receipt_invalid, {LearningSources, :source_forgotten}, _}} =
             LearningSources.validated_disclosures([], [receipt], scope)

    assert {:error, {:source_receipt_invalid, {LearningSources, :source_forgotten}, _}} =
             LearningSources.validated_disclosures([receipt], [receipt], scope)
  end

  # In production, the same rejected briefing was rebuilt eight times without
  # recording which saved source the worker was prevented from using.
  test "a mismatched source receipt names the input and both revisions" do
    [entry | _] = LearningFixtures.inputs!(isolate: true)
    [receipt] = LearningSources.for_entry(entry)
    {:ok, scope} = Continuity.destination_context(entry, entry.repository_ref)
    id = entry.id
    revision = receipt["revision"]
    saved = revision + 1

    assert {:error,
            {:source_receipt_invalid, {LearningSources, :source_revision_mismatch},
             %{input_id: ^id, saved_revision: ^saved, current_revision: ^revision}}} =
             LearningSources.validated_disclosures([%{receipt | "revision" => saved}], [], scope)
  end

  test "a compact knowledge reference cannot claim to be an authenticated input" do
    reference = LearningSources.knowledge_reference(Ecto.UUID.generate(), 1, 1)

    assert {:error, {:source_receipt_invalid, {LearningSources, :input_receipt_shape}, _}} =
             LearningSources.validated_disclosures([reference], [], %{})
  end

  test "observation custody binds original content independently of optional navigation metadata" do
    # Reader availability can change between a frozen submission and recall.
    # It must not invalidate unchanged original text or admit altered prose.
    {entry, _} =
      KnowledgeFixtures.learn!(%Episode{
        destination_transport: "control_plane",
        destination_conversation_ref: "control-plane:lab:#{Ecto.UUID.generate()}"
      })

    note = Repo.get_by!(ConversationObservation, source_input_id: entry.id)
    document = Observations.document(note)
    sources = LearningSources.document_sources(document)
    assert is_list(sources) and sources != []
    without_navigation = Map.drop(document, ["source_read", "thread_ref"])
    assert LearningSources.document_sources(without_navigation) == sources

    assert LearningSources.document_sources(
             Map.put(without_navigation, "summary", "altered original")
           ) == nil

    assert LearningSources.document_sources(Map.put(document, "thread_ref", "another-thread")) ==
             nil
  end

  test "validating normalized knowledge resolves its terminal roots once" do
    {entry, document} =
      KnowledgeFixtures.learn!(%Episode{
        destination_transport: "control_plane",
        destination_conversation_ref: "control-plane:lab:#{Ecto.UUID.generate()}"
      })

    sources = LearningSources.document_sources(document)
    assert {:ok, scope} = Continuity.destination_context(entry, nil)

    assert_one_expansion(fn reference ->
      # This global handler once counted another async test's query and failed
      # an otherwise green repository gate. Observe only this caller's lookup.
      Task.async(fn -> LearningSources.expand(sources) end) |> Task.await()
      refute_receive {^reference, :expanded}, 0
      assert LearningSources.valid?(sources, scope)
    end)
  end

  # A 15-second Work transaction timed out in source expansion. This mixed
  # briefing reproduced two lookups for the same knowledge in one check.
  test "mixed disclosures expand memory once and keep its authority and earliest lifetime" do
    entry =
      "testdata/learning/retained-draft-keep-thread.json"
      |> File.read!()
      |> Jason.decode!()
      |> Map.fetch!("inputs")
      |> hd()
      |> LearningFixtures.isolate_retained_input()
      |> LearningFixtures.retained_input!(%{
        policy: "fixture",
        policy_digest: String.duplicate("a", 64)
      })

    proposal =
      "testdata/learning/recorded-draft-retention-create.json"
      |> File.read!()
      |> Jason.decode!()
      |> get_in(["result", "updates"])
      |> hd()
      |> Map.drop(~w(action source_input_ids))

    assert Repo.transaction(fn -> KnowledgeFixtures.record_topic(entry, proposal, []) end) ==
             {:ok, :ok}

    # A second source keeps the topic present when the first is forgotten.
    [original] = Knowledge.context(entry, entry.repository_ref)

    {other, built} =
      KnowledgeFixtures.learn!(entry, entry.repository_ref, "built-topic", [original])

    [receipt] = LearningSources.for_entry(entry)
    [second] = LearningSources.for_entry(other)
    [%{"kind" => "knowledge_sources"}] = memories = LearningSources.document_sources(built)
    {:ok, scope} = Continuity.destination_context(entry, entry.repository_ref)
    earlier = %{receipt | "retained_at" => DateTime.to_iso8601(DateTime.add(Repo.now!(), -600))}
    expected = LearningSources.merge([[earlier, second]])

    assert_one_expansion(fn _reference ->
      assert {:ok, %{roots: ^expected, input_only: only}} =
               LearningSources.validated_disclosures([earlier], memories, scope)

      assert only == MapSet.new()
    end)

    assert KnowledgeFixtures.forget!(entry) == :ok

    assert {:error, {:source_receipt_invalid, {LearningSources, :source_forgotten}, _}} =
             LearningSources.validated_disclosures([earlier], memories, scope)
  end

  defp assert_one_expansion(check) do
    handler = {__MODULE__, make_ref()}
    reference = make_ref()

    :ok =
      :telemetry.attach(
        handler,
        [:ryker, :repo, :query],
        &__MODULE__.record_expansion/4,
        {self(), reference}
      )

    try do
      check.(reference)
      assert_receive {^reference, :expanded}
      refute_receive {^reference, :expanded}, 0
    after
      :telemetry.detach(handler)
    end
  end

  def record_expansion(_event, _measurements, %{query: query}, {owner, reference}) do
    if self() == owner and String.contains?(query, "FROM ryker_learning_roots($1)"),
      do: send(owner, {reference, :expanded})
  end

  # Every compact reference in the same disclosure added another database
  # round trip under the session lock. One stale revision must still stop it.
  test "one read checks all referenced topic versions and rejects a single pruned revision" do
    destination = %Episode{
      destination_transport: "control_plane",
      destination_conversation_ref: "control-plane:lab:#{Ecto.UUID.generate()}"
    }

    groups =
      for key <- ~w(topic-one topic-two topic-three) do
        {_entry, document} = KnowledgeFixtures.learn!(destination, nil, key)
        LearningSources.document_sources(document)
      end

    references = LearningSources.merge(groups)
    assert {:ok, scope} = Continuity.destination_context(destination, nil)

    {valid, statements} =
      QueryWork.statements(fn -> LearningSources.valid?(references, scope) end)

    assert valid
    assert length(references) == 3
    assert QueryWork.count(statements, "conversation_knowledge_revisions") == 1

    id = Enum.at(references, 1)["knowledge_id"]

    Repo.update_all(from(r in Knowledge.KnowledgeRevision, where: r.knowledge_id == ^id),
      set: [state: %{"retention" => "pruned"}]
    )

    refute LearningSources.valid?(references, scope)
  end

  test "pruned topic roots remain available to retention but cannot authorize new disclosure" do
    {entry, document} =
      KnowledgeFixtures.learn!(%Episode{
        destination_transport: "control_plane",
        destination_conversation_ref: "control-plane:lab:#{Ecto.UUID.generate()}"
      })

    sources = LearningSources.document_sources(document)
    assert {:ok, scope} = Continuity.destination_context(entry, nil)
    assert LearningSources.valid?(sources, scope)
    "knowledge:" <> id = document["source_ref"]

    Repo.update_all(from(r in Ryker.Knowledge.KnowledgeRevision, where: r.knowledge_id == ^id),
      set: [state: %{"retention" => "pruned"}]
    )

    assert [_] = LearningSources.expand(sources)
    refute LearningSources.valid?(sources, scope)
    query = from(k in Ryker.Knowledge.ConversationKnowledge, where: k.id == ^id)
    assert query |> LearningSources.eligible(scope) |> Repo.all() == []
  end

  test "missing and malformed knowledge references cannot turn into source-free context" do
    reference = LearningSources.knowledge_reference(Ecto.UUID.generate(), 1, 1)

    for invalid <- [
          reference,
          Map.put(reference, "generation", 0),
          Map.put(reference, "generation", "1"),
          Map.put(reference, "through_version", 9_223_372_036_854_775_808),
          Map.put(reference, "knowledge_id", "invalid"),
          Map.put(reference, "unexpected", true)
        ] do
      assert LearningSources.merge([[invalid]]) == nil
      refute LearningSources.valid?([invalid], %{})
    end
  end

  test "generic source eligibility rejects non-array history without rejecting source-free host data" do
    scope = %{
      workspace_ref: "slack:T123",
      conversation_ref: "slack:T123:C123",
      visibility: :public,
      transport: "slack"
    }

    rows =
      for sources <- [[], %{}, "unavailable", nil] do
        id = Ecto.UUID.generate()

        summary =
          Repo.insert!(%ConversationSummary{
            id: id,
            ref: "continuity:#{id}",
            identity_key: CanonicalJSON.digest(id),
            transport: scope.transport,
            workspace_ref: scope.workspace_ref,
            conversation_ref: scope.conversation_ref,
            visibility: scope.visibility,
            state: %{},
            state_fingerprint: CanonicalJSON.digest(%{}),
            source_dependencies: sources || [],
            source_result_ref: "result:#{id}"
          })

        if is_nil(sources),
          do: Repo.update!(Ecto.Changeset.change(summary, source_dependencies: nil)),
          else: summary
      end

    [source_free | _] = rows
    ids = Enum.map(rows, & &1.id)
    query = from(item in ConversationSummary, where: item.id in ^ids)
    assert [eligible] = query |> LearningSources.eligible(scope) |> Repo.all()
    assert eligible.id == source_free.id
    assert LearningSources.valid?([], scope)
  end

  # Raw receipts already fit the byte budget before duplicate removal.
  # Serializing the full list a second time could copy another 8 MiB.
  test "expanding raw receipts measures their size once and keeps their earliest lifetime" do
    [entry | _] = LearningFixtures.inputs!(isolate: true)
    [receipt] = LearningSources.for_entry(entry)
    older = %{receipt | "retained_at" => DateTime.to_iso8601(DateTime.add(Repo.now!(), -600))}
    trace = :trace.session_create(:expansion_cost, self(), [])
    mfa = {CanonicalJSON, :encode!, 1}

    try do
      assert :trace.process(trace, self(), true, [:call]) == 1
      assert :trace.function(trace, mfa, true, [:call_time]) == 1
      assert LearningSources.expand([receipt, older]) == [older]
      # At most the input size check and the one retained item's sort key.
      assert {:call_time, calls} = :trace.info(trace, mfa, :call_time)
      assert {_, count, _, _} = List.keyfind(calls, self(), 0)
      assert count <= 2
    after
      :trace.session_destroy(trace)
    end
  end

  test "multiple paths to one source retain its earliest expiry without spending two receipts" do
    {entry, _} =
      KnowledgeFixtures.learn!(%Episode{
        destination_transport: "control_plane",
        destination_conversation_ref: "control-plane:lab:#{Ecto.UUID.generate()}"
      })

    [receipt] = LearningSources.for_entry(entry)

    older =
      Map.put(receipt, "retained_at", DateTime.to_iso8601(DateTime.add(DateTime.utc_now(), -600)))

    assert LearningSources.merge([[receipt], [older]]) == [older]
  end

  test "invalid source receipts fail closed before UUID queries or timestamp parsing can raise" do
    {entry, _} =
      KnowledgeFixtures.learn!(%Episode{
        destination_transport: "control_plane",
        destination_conversation_ref: "control-plane:lab:#{Ecto.UUID.generate()}"
      })

    [receipt] = LearningSources.for_entry(entry)

    for invalid <- [
          nil,
          "source",
          Map.put(receipt, "observation_id", "not-a-uuid"),
          Map.put(receipt, "revision", -1),
          Map.put(receipt, "retained_at", 3),
          Map.put(receipt, "untrusted_extra", "value")
        ] do
      assert LearningSources.merge([[invalid]]) == nil
      assert LearningSources.valid?([invalid], %{}) == false
    end

    assert LearningSources.document_sources(%{"source_ref" => "observation:invalid"}) == nil
  end

  test "source expiry ordering compares instants rather than ISO timestamp spellings" do
    # Fractional seconds sort before Z as text; that used to extend copied-source TTL.
    {entry, _} =
      KnowledgeFixtures.learn!(%Episode{
        destination_transport: "control_plane",
        destination_conversation_ref: "control-plane:lab:#{Ecto.UUID.generate()}"
      })

    [receipt] = LearningSources.for_entry(entry)
    earlier = Map.put(receipt, "retained_at", "2026-09-06T12:00:00Z")
    later = Map.put(receipt, "retained_at", "2026-09-06T12:00:00.100000Z")
    assert LearningSources.merge([[later], [earlier]]) == [earlier]
  end
end
