defmodule Ryker.Learning.LearningTest do
  use Ryker.DataCase, async: false
  alias Ryker.CanonicalJSON
  alias Ryker.Episodes.{Episode, Event}
  alias Ryker.Fixtures.Learning, as: Fixtures
  alias Ryker.Ingress.Inbox.Entry
  alias Ryker.Ingress.RecallText
  alias Ryker.Instructions
  alias Ryker.Knowledge
  alias Ryker.Knowledge.KnowledgeRevision
  alias Ryker.Learning
  alias Ryker.Learning.ConversationObservation
  alias Ryker.Learning.LearningRun
  alias Ryker.Learning.LearningSources
  alias Ryker.Learning.Observations
  alias Ryker.People
  alias Ryker.Repo
  alias Ryker.Retention.Data
  alias Ryker.Slack.ChannelMembership
  alias Ryker.Work.Turn

  @policy %{policy: "recorded-read-only-policy", policy_digest: String.duplicate("a", 64)}

  # Three learning turns spent all nine answers on summaries of 1,225 to
  # 1,318 characters. The instructions only asked for a concise summary.
  test "learning asks for a short summary well inside the enforced character limit" do
    assert {:ok, run} = Learning.prepare(Enum.map(Fixtures.inputs!(), & &1.id), @policy)
    [topic, _defer] = get_in(run.output_schema, ~w(properties updates items oneOf))
    limit = get_in(topic, ~w(properties summary maxLength))
    assert limit == 1_200
    instructions = Jason.decode!(run.prompt)["instructions"]
    assert instructions =~ "Aim for #{div(limit, 2)} characters or fewer per summary"
    assert instructions =~ "Each summary must fit within #{limit} characters"
  end

  test "learning freezes scoped instructions without restarting a saved batch after an edit" do
    [first, second] = Fixtures.inputs!()
    ["slack", workspace, channel] = String.split(first.destination_conversation_ref, ":")
    scope = {:channel, workspace, channel}

    destination = %{
      transport: first.destination_transport,
      conversation_ref: first.destination_conversation_ref
    }

    assert {:ok, _} =
             Instructions.save(:global, "Keep durable facts concise.", 0, "operator:test")

    assert {:ok, _} = Instructions.save(scope, "Preserve deployment context.", 0, "operator:test")
    assert {:ok, run} = Learning.prepare([first.id], @policy)
    assert Jason.decode!(run.prompt)["custom_instructions"] == Instructions.snapshot(destination)

    assert {:ok, _} = Instructions.save(scope, "", 1, "operator:test")
    assert {:ok, ^run} = Learning.prepare([first.id], @policy)
    assert {:ok, next} = Learning.prepare([second.id], @policy)
    assert Jason.decode!(next.prompt)["custom_instructions"]["channel"]["text"] == ""
    assert Jason.decode!(next.prompt)["custom_instructions"]["channel"]["revision"] == 2
  end

  test "editing instructions cannot reset the learning start budget" do
    first = hd(Fixtures.inputs!())

    keys =
      for generation <- 1..3 do
        assert {:ok, run} = Learning.prepare([first.id], @policy)
        assert run.generation == generation
        assert Fixtures.accept(run.id, "not-json", %{}) == {:error, :invalid_learning_result}

        assert {:ok, _} =
                 Ryker.Instructions.save(
                   :global,
                   "Revision #{generation}",
                   generation - 1,
                   "operator:test"
                 )

        run.batch_key
      end

    assert length(Enum.uniq(keys)) == 1
    assert Learning.prepare([first.id], @policy) == {:error, :learning_retry_exhausted}
  end

  test "the frozen learning input preserves the original conversation and reply identities" do
    # Starfall replay starfall_b.json, run 380c7761-2ed8-4f66-a084-8d6519c96bef,
    # deferred the concern below because its prompt omitted the actual reply/thread
    # identity. The release topic was offered, but the host hid their relationship.
    raw =
      "testdata/learning/retained-starfall-manual-correction.json"
      |> File.read!()
      |> Jason.decode!()
      |> Map.fetch!("inputs")
      |> Enum.find(&(&1["id"] == "d60fa803-de87-49a4-9672-cd7561176f1d"))

    entry = Fixtures.retained_input!(raw, @policy)
    assert {:ok, run} = Learning.prepare([entry.id], @policy)
    assert [input] = Jason.decode!(run.prompt)["inputs"]

    assert input["destination"] == %{
             "transport" => raw["destination_transport"],
             "conversation_ref" => raw["destination_conversation_ref"],
             "thread_ref" => raw["destination_thread_ref"]
           }

    assert input["native_input_id"] == raw["native_input_id"]
    assert input["source_item_ref"] == raw["source_item_ref"]
    assert input["source_input_id"] == raw["id"]
    # The message's own words, once: not its blocks and attachments again.
    assert input["content"] == %{"text" => RecallText.prose(raw["content"])}
    assert input["source"] == %{"kind" => raw["source_kind"], "ref" => raw["source_ref"]}
    assert input["actor"] == %{"kind" => raw["actor_kind"], "ref" => raw["actor_ref"]}
    assert input["revision"] == raw["revision"]
    assert input["occurred_at"] == DateTime.to_iso8601(entry.occurred_at)
    assert {:ok, ^run} = Learning.prepare([entry.id], @policy)
    assert {:ok, ^run} = Learning.authorize(run.id)
  end

  test "topic identity instructions permit current titles and distinguish colliding occurrence keys" do
    # Live consolidation kept a deletion-question title after an explicit keep
    # decision; create-check retries must also explain how distinct subjects can remain distinct.
    first = hd(Fixtures.inputs!())
    assert {:ok, run} = Learning.prepare([first.id], @policy)
    instructions = Jason.decode!(run.prompt)["instructions"]
    assert instructions =~ "The title may change to reflect the current state"
    assert instructions =~ "A create must use an unused topic_key"
    assert instructions =~ "Preserve who made material decisions or corrections"
    assert instructions =~ "An occurrence-specific topic must not absorb a different occurrence"
    assert instructions =~ "complete subject-identifying URLs or standalone identifier tokens"

    assert instructions =~
             "Never use actor, source, source_input_id, native_input_id, source_item_ref"

    assert instructions =~ "revision or occurred_at metadata as anchors"
    assert instructions =~ "Any unsourced anchor rejects the whole result"
  end

  # Replaying all 1,034 decided inputs must not reroute them or create another
  # delivery. The actual firing/resolved pair is harvested from the private replay.
  test "a mixed batch cannot turn a successful provider receipt into a topic of its own" do
    [source, decision] = Fixtures.inputs!()

    body =
      "testdata/slack/terraform-deployment-lifecycles.json"
      |> File.read!()
      |> Jason.decode!()
      |> Map.fetch!("controls")
      |> List.last()

    receipt =
      source
      |> Ecto.Changeset.change(content: body, actor_kind: :bot, actor_ref: body["bot_id"])
      |> Repo.update!()

    assert {:ok, run} = Learning.prepare([receipt.id, decision.id], @policy)
    document = Jason.decode!(result([decision]))
    [noise] = Jason.decode!(result([receipt]))["updates"]
    noise = Map.put(noise, "topic_key", "routine-deploy")
    candidate = Jason.encode!(Map.update!(document, "updates", &[noise | &1]))

    assert {:ok, applied} = Fixtures.accept(run.id, candidate, %{})
    assert applied.status == :applied
    assert applied.applied_topic_count == 1
    assert applied.result == candidate
    assert Repo.aggregate(KnowledgeRevision, :count) == 1
    refute Repo.get_by(Knowledge.ConversationKnowledge, topic_key: "routine-deploy")
  end

  test "learning batches preserve source and execution history and reference their own saved result" do
    entries = Fixtures.inputs!()
    before = protected_rows()
    assert {:ok, run} = Learning.prepare(Enum.map(entries, & &1.id), @policy)
    assert run.status == :prepared
    prompt = Jason.decode!(run.prompt)
    assert Enum.map(prompt["inputs"], & &1["source_input_id"]) == Enum.map(entries, & &1.id)

    assert Enum.map(prompt["inputs"], & &1["content"]) ==
             Enum.map(entries, &%{"text" => RecallText.prose(&1.content)})

    assert prompt["knowledge"] == []
    assert {:ok, ^run} = Learning.authorize(run.id)
    candidate = result(entries)

    assert {:ok, applied} =
             Fixtures.accept(run.id, candidate, %{
               "model" => "host-contract-test-provider",
               "turn_id" => "host-contract-test-turn"
             })

    assert applied.status == :applied
    assert applied.result == candidate
    assert applied.prompt == run.prompt
    assert applied.result_sha256 == CanonicalJSON.digest(candidate)
    assert [revision] = Repo.all(KnowledgeRevision)
    assert revision.source_result_ref == "learning:#{run.id}:#{applied.result_sha256}"
    assert [item] = Knowledge.context(hd(entries), "tenant-infra")
    assert item["source_count"] == 2
    assert protected_rows() == before

    assert {:ok, ^applied} = Learning.prepare(Enum.reverse(Enum.map(entries, & &1.id)), @policy)

    assert {:ok, ^applied} =
             Fixtures.accept(run.id, candidate, applied.producer)

    assert Repo.aggregate(KnowledgeRevision, :count) == 1
    assert protected_rows() == before
  end

  test "no useful learning is a recorded outcome not a manufactured memory" do
    entries = Fixtures.inputs!()
    before = protected_rows()
    assert {:ok, run} = Learning.prepare(Enum.map(entries, & &1.id), @policy)
    candidate = Jason.encode!(%{"updates" => [], "reason" => "No new durable information."})
    assert {:ok, %{status: :applied}} = Fixtures.accept(run.id, candidate, %{})
    assert Repo.aggregate(KnowledgeRevision, :count) == 0
    assert protected_rows() == before
  end

  # Andrew, 2026-09-30: Ryker learns what people say about themselves without
  # asking them (`Ryker.People`). The pass that learns topics names those too;
  # only a person's own message may teach one, whatever the answer says, and
  # the next pass reads what is known so it can keep a kind or take it back.
  # The answer is constructed host-contract output over harvested messages.
  test "a learning pass keeps what an author said about themselves, and the next pass reads it" do
    [release, stuck, woke] =
      "testdata/learning/retained-starfall-manual-correction.json"
      |> File.read!()
      |> Jason.decode!()
      |> Map.fetch!("inputs")
      |> Enum.map(&Fixtures.retained_input!(&1, @policy))

    assert {:ok, run} = Learning.prepare(Enum.map([release, stuck, woke], & &1.id), @policy)

    assert get_in(run.output_schema, ~w(properties people items properties source_input_id enum)) ==
             [stuck.id, woke.id]

    candidate =
      Jason.encode!(%{
        "reason" => "Nothing durable about the release itself.",
        "updates" => [],
        "people" => [
          %{"source_input_id" => woke.id, "key" => "working-hours", "fact" => "Starts late."},
          %{"source_input_id" => release.id, "key" => "working-hours", "fact" => "Never sleeps."}
        ]
      })

    document = Jason.decode!(candidate)
    schema = JSV.build!(run.output_schema)
    assert {:error, _app_message} = JSV.validate(document, schema, cast: false)
    people_only = Map.update!(document, "people", &Enum.take(&1, 1))
    assert {:ok, ^people_only} = JSV.validate(people_only, schema, cast: false)

    assert {:ok, %{status: :applied}} = Fixtures.accept(run.id, candidate, %{})

    here = woke.destination_conversation_ref
    assert People.about("slack:user:#{woke.actor_ref}", here) == ["Starts late."]
    assert Enum.map(People.people(), & &1.person_ref) == ["slack:user:#{woke.actor_ref}"]

    assert {:ok, next} = Learning.prepare([woke.id], @policy)

    assert Jason.decode!(next.prompt)["known_about_authors"] == [
             %{
               "actor" => %{"kind" => "user", "ref" => woke.actor_ref},
               "facts" => [%{"fact" => "Starts late.", "key" => "working-hours"}]
             }
           ]
  end

  test "the batch identity includes the actual prompt contract not a fixed version label" do
    entries = Fixtures.inputs!()
    assert {:ok, run} = Learning.prepare(Enum.map(entries, & &1.id), @policy)

    old_key =
      CanonicalJSON.digest(%{
        "inputs" => run.inputs,
        "policy" => run.policy,
        "policy_digest" => run.policy_digest,
        "contract" => "conversation-learning-v1"
      })

    # Following a clean topic reset, old applied receipts must not suppress
    # relearning under the new schema. This is a host identity regression.
    refute run.batch_key == old_key
    prompt = Jason.decode!(run.prompt)

    assert run.batch_key ==
             CanonicalJSON.digest(%{
               "inputs" => run.inputs,
               "policy" => run.policy,
               "policy_digest" => run.policy_digest,
               "contract" =>
                 CanonicalJSON.digest(%{
                   "instructions" => prompt["instructions"],
                   "schema" => run.output_schema
                 })
             })
  end

  test "learning does not coalesce live and shadow inputs even in one conversation" do
    [first, second] = Fixtures.inputs!()
    Repo.update!(Ecto.Changeset.change(second, execution_mode: :live))
    assert Learning.prepare([first.id, second.id], @policy) == {:error, :learning_source_stale}
  end

  test "uncertain identity can be explicitly deferred without inventing or changing knowledge" do
    entries = Fixtures.inputs!()
    assert {:ok, run} = Learning.prepare(Enum.map(entries, & &1.id), @policy)

    document = %{
      "updates" => [
        %{
          "action" => "defer",
          "source_input_ids" => Enum.map(entries, & &1.id),
          "reason" => "The sources do not establish whether this is the same occurrence."
        }
      ],
      "reason" => "Keep the uncertainty for review."
    }

    assert {:ok, ^document} = JSV.validate(document, JSV.build!(run.output_schema), cast: false)
    candidate = Jason.encode!(document)
    assert {:ok, saved} = Fixtures.accept(run.id, candidate, %{})
    assert saved.result == candidate
    assert Repo.aggregate(KnowledgeRevision, :count) == 0
  end

  test "action and target must agree" do
    entries = Fixtures.inputs!()
    assert {:ok, run} = Learning.prepare(Enum.map(entries, & &1.id), @policy)
    document = Jason.decode!(result(entries))
    invalid = hd(document["updates"]) |> Map.put("action", "update")
    document = %{document | "updates" => [invalid]}
    assert {:error, _} = JSV.validate(document, JSV.build!(run.output_schema), cast: false)

    assert Fixtures.accept(run.id, Jason.encode!(document), %{}) ==
             {:error, :invalid_learning_result}

    assert Repo.aggregate(KnowledgeRevision, :count) == 0
  end

  test "exact source identities retrieve a renamed subject and unsupported anchors are rejected" do
    entries = Fixtures.inputs!()
    [first, second] = entries
    anchor = "7abc3462-415e-4c6a-8688-c6a0778fe5bc"
    assert {:ok, run} = Learning.prepare([first.id], @policy)
    document = Jason.decode!(result([first]))
    proposal = hd(document["updates"]) |> Map.put("anchors", [anchor])

    assert {:ok, _} =
             Fixtures.accept(
               run.id,
               Jason.encode!(%{document | "updates" => [proposal]}),
               %{}
             )

    assert [topic] = Knowledge.context(first, first.repository_ref, {:anchors, [anchor]})
    assert topic["anchors"] == [anchor]
    assert Knowledge.context(first, first.repository_ref, {:anchors, ["unknown-identity"]}) == []

    assert {:ok, next} = Learning.prepare([second.id], @policy)

    update =
      proposal
      |> Map.merge(%{
        "action" => "update",
        "target_ref" => topic["source_ref"],
        "expected_version" => topic["version"],
        "source_input_ids" => [second.id],
        "anchors" => ["forged:unrelated-deployment"]
      })

    assert Fixtures.accept(
             next.id,
             Jason.encode!(%{document | "updates" => [update]}),
             %{}
           ) == {:error, :knowledge_anchor_not_sourced}

    assert Repo.aggregate(KnowledgeRevision, :count) == 1

    # The live draft-keep replay spent repeated starts on the same unsupported
    # sender anchor: a fresh judgment was never told what the host rejected.
    assert {:ok, retry} = Learning.prepare([second.id], @policy)
    feedback = Jason.decode!(retry.prompt)["previous_attempt_error"]
    assert feedback["code"] == "knowledge_anchor_not_sourced"
    assert feedback["instruction"] =~ "message content"
    refute retry.prompt =~ "forged:unrelated-deployment"
  end

  test "an anchor beyond the recall excerpt remains valid in the full submitted message" do
    # Structural padding of the retained alert, not a captured model answer.
    # The model saw the whole input but host validation used only 512 characters.
    original = hd(Fixtures.inputs!())
    identity = Ecto.UUID.generate()

    content = %{
      "text" =>
        String.duplicate("header ", 100) <>
          RecallText.from(original.content),
      "blocks" => [%{"url" => "https://github.com/Acme/Api/pull/42?tab=files"}]
    }

    entry =
      original
      |> Map.from_struct()
      |> Map.take(Entry.__schema__(:fields))
      |> Map.merge(%{
        id: identity,
        dedupe_key: identity,
        native_input_id: identity,
        decision_ref: "host-source-padding:#{identity}",
        content: content,
        event_fingerprint: CanonicalJSON.digest(content)
      })
      |> then(&Repo.insert!(struct!(Entry, &1)))

    assert Repo.transaction(fn -> Observations.receive_in_transaction(entry) end) == {:ok, :ok}
    assert {:ok, run} = Learning.prepare([entry.id], @policy)
    document = Jason.decode!(result([entry]))

    proposal =
      hd(document["updates"]) |> Map.put("anchors", ["https://github.com/acme/api/pull/42"])

    assert {:ok, _} =
             Fixtures.accept(
               run.id,
               Jason.encode!(%{document | "updates" => [proposal]}),
               %{}
             )
  end

  test "renaming an unavailable subject with the same title cannot create a duplicate" do
    [first, second] = Fixtures.inputs!()
    assert {:ok, initial} = Learning.prepare([first.id], @policy)
    document = Jason.decode!(result([first]))

    proposal =
      hd(document["updates"]) |> Map.put("anchors", ["7abc3462-415e-4c6a-8688-c6a0778fe5bc"])

    assert {:ok, _} =
             Fixtures.accept(
               initial.id,
               Jason.encode!(%{document | "updates" => [proposal]}),
               %{}
             )

    assert Repo.transaction(fn ->
             Observations.receive_in_transaction(%{
               first
               | id: Ecto.UUID.generate(),
                 revision: first.revision + 1,
                 event_kind: :delete
             })
           end) == {:ok, :ok}

    assert {:ok, fresh} = Learning.prepare([second.id], @policy)
    assert fresh.knowledge == []

    renamed =
      Map.merge(proposal, %{
        "topic_key" => "another-name",
        "title" => "  " <> String.upcase(proposal["title"]) <> "  ",
        "anchors" => [],
        "source_input_ids" => [second.id]
      })

    assert Fixtures.accept(
             fresh.id,
             Jason.encode!(%{document | "updates" => [renamed]}),
             %{}
           ) == {:error, :knowledge_target_unavailable}

    assert Repo.aggregate(KnowledgeRevision, :count) == 1
  end

  test "the result receipt accepts the complete bounded batch contract including Unicode" do
    # Sixteen valid topic updates exceeded the old 32 KiB receipt cap, leaving
    # a successful model response unsaved and impossible to resume safely.
    entries = Fixtures.inputs!()
    assert {:ok, run} = Learning.prepare(Enum.map(entries, & &1.id), @policy)
    document = Jason.decode!(result(entries))
    template = hd(document["updates"])

    updates =
      for n <- 1..16 do
        Map.merge(template, %{
          "topic_key" => "topic-#{n}",
          "summary" => String.duplicate("界", 1200)
        })
      end

    candidate = Jason.encode!(%{document | "updates" => updates})
    assert byte_size(candidate) > 32_768

    assert {:ok, %{status: :applied} = saved} =
             Fixtures.accept(run.id, candidate, %{})

    assert saved.result == candidate
    assert Repo.aggregate(KnowledgeRevision, :count) == 16
    assert {:ok, ^saved} = Fixtures.accept(run.id, candidate, %{})

    assert Fixtures.accept(run.id, String.duplicate("x", 524_289), %{}) ==
             {:error, :invalid_learning_result}
  end

  test "a source changed after freezing rejects the saved result without refreshing its prompt" do
    entries = Fixtures.inputs!()
    assert {:ok, run} = Learning.prepare(Enum.map(entries, & &1.id), @policy)
    entry = hd(entries)

    edited = %{
      entry
      | id: Ecto.UUID.generate(),
        revision: entry.revision + 1,
        event_kind: :edit,
        event_fingerprint: String.duplicate("c", 64)
    }

    assert Repo.transaction(fn -> Observations.receive_in_transaction(edited) end) == {:ok, :ok}
    assert Learning.authorize(run.id) == {:error, :learning_source_stale}
    candidate = result(entries)

    assert Fixtures.accept(run.id, candidate, %{}) == {:error, :learning_source_stale}

    saved = Repo.get!(LearningRun, run.id)
    assert saved.prompt == run.prompt
    assert saved.result == candidate
    assert saved.status == :stale
    assert Repo.aggregate(KnowledgeRevision, :count) == 0
  end

  test "a failure in a later proposed update rolls back every knowledge change" do
    entries = Fixtures.inputs!()
    assert {:ok, run} = Learning.prepare(Enum.map(entries, & &1.id), @policy)
    document = Jason.decode!(result(entries))

    invalid =
      hd(document["updates"])
      |> Map.put("topic_key", "unoffered-topic")
      |> Map.put("target_ref", "knowledge:" <> Ecto.UUID.generate())
      |> Map.put("action", "update")
      |> Map.put("expected_version", 1)

    candidate = Jason.encode!(%{document | "updates" => document["updates"] ++ [invalid]})

    assert Fixtures.accept(run.id, candidate, %{}) == {:error, :learning_context_stale}

    assert Repo.aggregate(KnowledgeRevision, :count) == 0
    assert Repo.get!(LearningRun, run.id).result == candidate
  end

  test "a finished stale attempt cannot consume its old response again" do
    entries = Fixtures.inputs!()
    assert {:ok, run} = Learning.prepare(Enum.map(entries, & &1.id), @policy)
    candidate = result(entries)

    Repo.update!(
      Ecto.Changeset.change(run,
        status: :stale,
        result: candidate,
        result_sha256: CanonicalJSON.digest(candidate)
      )
    )

    assert Fixtures.accept(run.id, candidate, %{}) == {:error, :learning_attempt_finished}

    assert Repo.aggregate(KnowledgeRevision, :count) == 0
    assert {:ok, fresh} = Learning.prepare(Enum.map(entries, & &1.id), @policy)
    assert fresh.generation == run.generation + 1
    assert fresh.id != run.id
    assert fresh.result == nil
  end

  test "learning prompt and result copies expire with inherited sources without erasing receipts" do
    entries = Fixtures.inputs!()
    assert {:ok, run} = Learning.prepare(Enum.map(entries, & &1.id), @policy)
    assert {:ok, applied} = Fixtures.accept(run.id, result(entries), %{})
    expired = DateTime.add(DateTime.utc_now(), -3601) |> DateTime.to_iso8601()
    dependencies = Enum.map(applied.source_dependencies, &Map.put(&1, "retained_at", expired))
    Repo.update!(Ecto.Changeset.change(applied, source_dependencies: dependencies))
    assert Repo.transaction(fn -> Learning.prune_in_transaction(3600) end) == {:ok, 1}
    saved = Repo.get!(LearningRun, run.id)
    assert saved.prompt == nil
    assert saved.result == nil
    assert saved.knowledge == []
    assert saved.status == :applied
    assert saved.prompt_sha256 == run.prompt_sha256
    assert saved.result_sha256 == applied.result_sha256
    assert saved.source_dependencies == dependencies
    assert saved.pruned_at != nil
    assert Learning.authorize(run.id) == {:error, :learning_source_stale}
  end

  test "a late model result cannot resurrect an already pruned learning attempt" do
    # A late response used to repopulate a pruned row that retention would skip forever.
    entries = Fixtures.inputs!()
    assert {:ok, run} = Learning.prepare(Enum.map(entries, & &1.id), @policy)
    expired = DateTime.add(DateTime.utc_now(), -3601) |> DateTime.to_iso8601()
    dependencies = Enum.map(run.source_dependencies, &Map.put(&1, "retained_at", expired))
    Repo.update!(Ecto.Changeset.change(run, source_dependencies: dependencies))
    assert Repo.transaction(fn -> Learning.prune_in_transaction(3600) end) == {:ok, 1}

    assert Fixtures.accept(run.id, result(entries), %{
             "detail" => "late-response"
           }) == {:error, :learning_source_stale}

    saved = Repo.get!(LearningRun, run.id)
    assert saved.result == nil
    assert saved.result_sha256 == nil
    assert saved.producer == %{}
    assert Repo.transaction(fn -> Learning.prune_in_transaction(3600) end) == {:ok, 0}
    assert Repo.aggregate(KnowledgeRevision, :count) == 0
  end

  test "the supporting subset cannot omit other raw messages from derived-source expiry" do
    entries = Fixtures.inputs!()
    assert {:ok, run} = Learning.prepare(Enum.map(entries, & &1.id), @policy)
    document = Jason.decode!(result(entries))
    update = hd(document["updates"]) |> Map.put("source_input_ids", [hd(entries).id])

    assert {:ok, _} =
             Fixtures.accept(
               run.id,
               Jason.encode!(%{document | "updates" => [update]}),
               %{}
             )

    [revision] = Repo.all(KnowledgeRevision)

    assert LearningSources.expand(revision.source_dependencies) ==
             LearningSources.expand(run.source_dependencies)

    second = List.last(entries)

    edited = %{
      second
      | id: Ecto.UUID.generate(),
        revision: second.revision + 1,
        event_kind: :edit,
        event_fingerprint: String.duplicate("c", 64)
    }

    assert Repo.transaction(fn -> Observations.receive_in_transaction(edited) end) == {:ok, :ok}
    assert Knowledge.context(hd(entries), "tenant-infra") == []
  end

  test "operational source pruning also removes the learning copy in the same retention pass" do
    entries = Fixtures.inputs!()
    assert {:ok, run} = Learning.prepare(Enum.map(entries, & &1.id), @policy)
    assert {:ok, _} = Fixtures.accept(run.id, result(entries), %{})
    old = DateTime.add(DateTime.utc_now(), -120)
    Repo.update_all(Entry, set: [updated_at: old])

    assert {:ok, _} =
             Data.prune(%{
               operational_data_seconds: 60,
               closed_work_seconds: 3600,
               conversation_memory_seconds: 3600,
               episode_history_seconds: 3600,
               audit_data_seconds: 3600,
               routing_examples_enabled: false,
               routing_examples_seconds: 365 * 86_400,
               work_examples_enabled: false,
               work_examples_seconds: 365 * 86_400
             })

    assert Repo.get!(LearningRun, run.id).prompt == nil
    assert Repo.get!(LearningRun, run.id).result == nil
  end

  test "a prepared batch is reusable but conflicting saved results are not" do
    entries = Fixtures.inputs!()
    ids = Enum.map(entries, & &1.id)
    assert {:ok, run} = Learning.prepare(ids, @policy)
    assert {:ok, ^run} = Learning.prepare(ids, @policy)
    candidate = result(entries)

    Repo.update!(
      Ecto.Changeset.change(run,
        status: :responded,
        result: candidate,
        result_sha256: CanonicalJSON.digest(candidate)
      )
    )

    assert {:ok, saved} = Learning.prepare(ids, @policy)
    assert saved.result == candidate
    assert {:ok, _} = Fixtures.accept(run.id, candidate, %{})

    assert Fixtures.accept(run.id, "{}", %{}) == {:error, :learning_result_conflict}

    assert Repo.aggregate(KnowledgeRevision, :count) == 1
  end

  test "invalid and oversized batches fail without creating attempts" do
    entries = Fixtures.inputs!()
    ids = Enum.map(entries, & &1.id)
    assert Learning.prepare([], @policy) == {:error, :invalid_learning_inputs}
    assert Learning.prepare(ids ++ ids, @policy) == {:error, :invalid_learning_inputs}
    assert Learning.prepare(["not-an-id"], @policy) == {:error, :invalid_learning_inputs}
    assert Learning.prepare([Ecto.UUID.generate()], @policy) == {:error, :learning_source_stale}
    assert Learning.prepare(ids, %{@policy | policy: ""}) == {:error, :invalid_learning_inputs}

    assert Learning.prepare(ids, %{@policy | policy_digest: "x"}) ==
             {:error, :invalid_learning_inputs}

    Repo.update!(
      Ecto.Changeset.change(hd(entries), content: %{"text" => String.duplicate("x", 65_537)})
    )

    assert Learning.prepare(ids, @policy) == {:error, :learning_capacity_exceeded}
    assert Repo.aggregate(LearningRun, :count) == 0
  end

  test "a deleted source channel denies preparation without crashing or saving a prompt" do
    entries = Fixtures.inputs!()

    Repo.insert!(%ChannelMembership{
      id: Ecto.UUID.generate(),
      workspace_ref: "T0TENANT001",
      channel_ref: "C0TENANTOPS",
      private: false,
      external_shared: false,
      generation: 1,
      status: :deleted,
      joined_at: DateTime.utc_now(),
      deleted_at: DateTime.utc_now()
    })

    assert Learning.prepare(Enum.map(entries, & &1.id), @policy) ==
             {:error, :learning_source_stale}

    assert Repo.aggregate(LearningRun, :count) == 0
  end

  test "invalid output is retained as a rejected attempt and cannot write knowledge" do
    entries = Fixtures.inputs!()
    assert {:ok, run} = Learning.prepare(Enum.map(entries, & &1.id), @policy)

    assert Fixtures.accept(run.id, "not-json", %{}) == {:error, :invalid_learning_result}

    assert Repo.get!(LearningRun, run.id).status == :rejected
    assert Repo.get!(LearningRun, run.id).result == "not-json"
    assert Learning.authorize(run.id) == {:error, :learning_attempt_finished}

    assert Fixtures.accept(run.id, String.duplicate("x", 524_289), %{}) ==
             {:error, :invalid_learning_result}

    assert Learning.authorize("invalid") == {:error, :learning_run_not_found}
    assert Learning.authorize(Ecto.UUID.generate()) == {:error, :learning_run_not_found}
    assert Repo.aggregate(KnowledgeRevision, :count) == 0
  end

  test "later messages update the offered topic and stale judgments require a fresh version" do
    [first, second] = entries = Fixtures.inputs!()
    assert {:ok, initial} = Learning.prepare([first.id], @policy)
    assert {:ok, _} = Fixtures.accept(initial.id, result([first]), %{})
    assert {:ok, waiting} = Learning.prepare([second.id], @policy)
    assert [offered] = waiting.knowledge
    assert offered["version"] == 1
    assert {:ok, other} = Learning.prepare(Enum.map(entries, & &1.id), @policy)

    assert {:ok, _} =
             Fixtures.accept(other.id, update_result(entries, offered), %{})

    assert Learning.authorize(waiting.id) == {:error, :learning_context_stale}
    assert {:ok, fresh} = Learning.prepare([second.id], @policy)
    assert fresh.generation == 2
    assert Repo.get!(LearningRun, waiting.id).status == :stale
    assert [current] = fresh.knowledge
    assert current["version"] == 2

    assert {:ok, _} =
             Fixtures.accept(fresh.id, update_result([second], current), %{})

    assert [head] = Knowledge.context(second, "tenant-infra")
    assert head["version"] == 3
    assert head["source_count"] == 2
    assert Repo.aggregate(KnowledgeRevision, :count) == 3
  end

  test "an unoffered topic collision prepares a fresh judgment with that exact authorized head" do
    # Search is bounded, not omniscient. A valid existing topic key must not
    # trap the same retained batch in an identical failed briefing forever.
    [first, second] = Fixtures.inputs!()
    assert {:ok, initial} = Learning.prepare([first.id], @policy)
    document = Jason.decode!(result([first]))

    opaque =
      Map.merge(hd(document["updates"]), %{
        "topic_key" => "previous-initiative",
        "title" => "Earlier initiative",
        "summary" => "Keep the prior decision.",
        "topics" => ["Earlier initiative"]
      })

    assert {:ok, _} =
             Fixtures.accept(
               initial.id,
               Jason.encode!(%{document | "updates" => [opaque]}),
               %{}
             )

    for n <- 1..33 do
      proposal =
        opaque
        |> Map.drop(~w(action source_input_ids))
        |> Map.merge(%{
          "topic_key" => "other-#{n}",
          "title" => "Another project #{n}",
          "summary" => "An unrelated project discussion.",
          "topics" => ["Another project"]
        })

      assert Repo.transaction(fn ->
               Knowledge.record_sources_in_transaction([second], proposal, [], %{
                 result_ref: "host-contract-test:#{n}",
                 source_dependencies: LearningSources.for_entry(second),
                 omissions: []
               })
             end) == {:ok, :ok}
    end

    assert {:ok, missing} = Learning.prepare([second.id], @policy)
    refute Enum.any?(missing.knowledge, &(&1["topic_key"] == "previous-initiative"))
    proposal = Map.put(opaque, "source_input_ids", [second.id])
    candidate = Jason.encode!(%{document | "updates" => [proposal]})

    assert Fixtures.accept(missing.id, candidate, %{}) == {:error, :learning_match_required}

    assert {:ok, fresh} = Learning.prepare([second.id], @policy)
    assert fresh.id != missing.id
    assert fresh.result == nil
    assert fresh.generation == missing.generation + 1
    assert [head | _] = fresh.knowledge
    assert head["topic_key"] == "previous-initiative"
    assert head["can_update"]

    proposal =
      Map.merge(proposal, %{
        "target_ref" => head["source_ref"],
        "action" => "update",
        "expected_version" => head["version"]
      })

    assert {:ok, _} =
             Fixtures.accept(
               fresh.id,
               Jason.encode!(%{document | "updates" => [proposal]}),
               %{}
             )

    assert Repo.get!(LearningRun, missing.id).result == candidate
  end

  # Two recovered learning batches spent their added starts on unrelated alert topics,
  # displaced one after another by broad OR matches for "monitoring" and the same month.
  test "unrelated alert subjects do not become mandatory matches through shared vocabulary" do
    [first, second] = Fixtures.inputs!()
    subjects = "testdata/learning/distinct-alert-subjects.json" |> File.read!() |> Jason.decode!()
    assert {:ok, initial} = Learning.prepare([first.id], @policy)
    assert {:ok, pending} = Learning.prepare([second.id], @policy)
    assert pending.knowledge == []

    existing = Jason.decode!(result([first]))

    existing =
      put_in(existing, ["updates"], [Map.merge(hd(existing["updates"]), subjects["existing"])])

    assert {:ok, _} = Fixtures.accept(initial.id, Jason.encode!(existing), %{})

    proposed = Jason.decode!(result([second]))

    proposed =
      put_in(proposed, ["updates"], [Map.merge(hd(proposed["updates"]), subjects["proposed"])])

    assert {:ok, _} = Fixtures.accept(pending.id, Jason.encode!(proposed), %{})
    assert Repo.aggregate(KnowledgeRevision, :count) == 2
  end

  # A recovered six-subject batch was rejected again because two separate proxy alerts
  # mentioned the same host. The contract explicitly permits many subjects per resource.
  for {count, unavailable} <- [{1, false}, {9, false}, {1, true}] do
    @head_count count
    @unavailable unavailable
    test "shared host with #{count} subjects and unavailable=#{unavailable} cannot veto a distinct subject" do
      [first, second] = Fixtures.inputs!()
      subjects = "testdata/learning/shared-host-subjects.json" |> File.read!() |> Jason.decode!()
      assert {:ok, pending} = Learning.prepare([second.id], @policy)
      assert pending.knowledge == []

      for n <- 1..@head_count do
        proposal =
          subjects["existing"]
          |> Map.merge(%{"target_ref" => nil, "expected_version" => 0})
          |> Map.update!("topic_key", &(&1 <> "-#{n}"))
          |> Map.update!("title", &(&1 <> " #{n}"))

        assert Repo.transaction(fn ->
                 Knowledge.record_sources_in_transaction([first], proposal, [], %{
                   result_ref: "host-contract-test:shared-host:#{n}",
                   source_dependencies: LearningSources.for_entry(first),
                   omissions: []
                 })
               end) == {:ok, :ok}
      end

      if @unavailable do
        assert Repo.transaction(fn ->
                 Observations.receive_in_transaction(%{
                   first
                   | id: Ecto.UUID.generate(),
                     revision: first.revision + 1,
                     event_kind: :delete
                 })
               end) == {:ok, :ok}

        assert Knowledge.context(
                 second,
                 second.repository_ref,
                 {:anchors, subjects["existing"]["anchors"]}
               ) == []
      else
        assert Knowledge.context(
                 second,
                 second.repository_ref,
                 {:anchors, subjects["existing"]["anchors"]}
               ) != []
      end

      document = Jason.decode!(result([second]))

      document =
        put_in(document, ["updates"], [Map.merge(hd(document["updates"]), subjects["proposed"])])

      assert {:ok, _} = Fixtures.accept(pending.id, Jason.encode!(document), %{})
      assert Repo.aggregate(KnowledgeRevision, :count) == @head_count + 1
    end
  end

  test "a renamed create is checked against unoffered existing subjects before it writes" do
    # Host-contract mutation of the recorded lifecycle inputs: the subject is
    # unchanged but the proposed key differs. This isolates matching, not model quality.
    [first, second] = Fixtures.inputs!()
    document = Jason.decode!(result([first]))

    proposal =
      Map.merge(hd(document["updates"]), %{
        "topic_key" => "previous-initiative",
        "title" => "Earlier initiative",
        "summary" => "Keep the prior decision.",
        "topics" => ["Earlier initiative"]
      })

    assert {:ok, initial} = Learning.prepare([first.id], @policy)

    assert {:ok, _} =
             Fixtures.accept(
               initial.id,
               Jason.encode!(%{document | "updates" => [proposal]}),
               %{}
             )

    [head] = Knowledge.context(first, first.repository_ref)
    assert {:ok, missing} = Learning.prepare([second.id], @policy)
    assert missing.knowledge == []

    renamed =
      Map.merge(proposal, %{
        "topic_key" => "renamed-initiative",
        "title" => "  EARLIER initiative  ",
        "source_input_ids" => [second.id]
      })

    candidate = Jason.encode!(%{document | "updates" => [renamed]})

    assert Fixtures.accept(missing.id, candidate, %{}) == {:error, :learning_match_required}

    assert Repo.aggregate(KnowledgeRevision, :count) == 1
    assert {:ok, fresh} = Learning.prepare([second.id], @policy)
    assert fresh.knowledge == [head]
    assert fresh.generation == missing.generation + 1
  end

  defp update_result(entries, offered) do
    document = Jason.decode!(result(entries))

    update =
      hd(document["updates"])
      |> Map.put("target_ref", offered["source_ref"])
      |> Map.put("action", "update")
      |> Map.put("expected_version", offered["version"])

    Jason.encode!(%{document | "updates" => [update]})
  end

  defp result(entries) do
    # Constructed host-contract output, not a recorded model judgment. These
    # tests prove transactional custody; the separate live replay proves learning quality.
    Jason.encode!(%{
      "reason" => "Maintain the reported alert lifecycle with uncertainty.",
      "updates" => [
        %{
          "source_input_ids" => Enum.map(entries, & &1.id),
          "action" => "create",
          "topic_key" => "website-haproxy-edge-oom",
          "title" => "Website HAProxy memory limit",
          "summary" =>
            "Grafana reported this OOM warning resolved; application recovery remains unverified.",
          "topics" => ["website", "haproxy-edge", "OOM"],
          "target_ref" => nil,
          "anchors" => [],
          "expected_version" => 0
        }
      ]
    })
  end

  defp protected_rows,
    do: Enum.map([Entry, ConversationObservation, Episode, Event, Turn], &Repo.all/1)
end
