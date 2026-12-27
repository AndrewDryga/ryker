defmodule Ryker.Memories.MemoriesTest do
  use Ryker.DataCase, async: false
  import Ryker.TestHelpers, only: [digest: 1]
  import Ecto.Query
  alias Ryker.Behaviors
  alias Ryker.Behaviors.Behavior
  alias Ryker.Episodes
  alias Ryker.Fixtures.DatabaseClock
  alias Ryker.Fixtures.Episodes, as: EpisodeFixtures
  alias Ryker.Fixtures.MemoryPages
  alias Ryker.Fixtures.SavedEntities
  alias Ryker.Fixtures.WorkSessions
  alias Ryker.Ingress.Inbox.Entry
  alias Ryker.Inspectors
  alias Ryker.Memories
  alias Ryker.Memories.MemoryEntry
  alias Ryker.Memories.MemoryReviewItem
  alias Ryker.Memories.MemorySearchPage
  alias Ryker.Memories.Recall
  alias Ryker.Memories.Reviews
  alias Ryker.Records
  alias Ryker.Records.Record
  alias Ryker.Slack.{AppHomeEditor, AppHomeProjection, ChannelConfigurations, ChannelMembership}
  alias Ryker.Work.{Custody, DeliveryReceipt, Result, Submission, Turn}

  # An hour before this file compiles, which is every test run: in the past, as
  # a confirmation is, but never a fixed date. Records confirmed at a fixed
  # 2026-08-28 12:00 expired 30 days later, at 2026-09-27 12:00 UTC, and these
  # tests failed from that minute on.
  @now DateTime.utc_now()
       |> DateTime.add(-3_600, :second)
       |> DateTime.truncate(:second)
       |> Map.put(:microsecond, {0, 6})

  defmodule ModalAPI do
    def open_view(observer, trigger_ref, view) do
      send(observer, {:opened_memory_modal, trigger_ref, view})
      :ok
    end
  end

  test "replacing an expired fact needs a free slot before retention removes it" do
    fixture = delivered_offers!("capacity")
    assert {:ok, _} = Memories.confirm(confirmation(fixture, fixture.first, "first"))
    Repo.update_all(MemoryEntry, set: [expires_at: DateTime.add(DateTime.utc_now(), -1, :second)])
    insert_private_entries!(fixture, "slack:T123:C456", 100)

    assert Memories.confirm(confirmation(fixture, fixture.replacement, "replacement")) ==
             {:error, :memory_capacity_reached}
  end

  test "replacing a current fact in a full conversation needs no extra slot" do
    fixture = delivered_offers!("capacity")
    assert {:ok, _} = Memories.confirm(confirmation(fixture, fixture.first, "first"))
    insert_private_entries!(fixture, "slack:T123:C456", 99)
    assert {:ok, _} = Memories.confirm(confirmation(fixture, fixture.replacement, "replacement"))
    assert Repo.aggregate(MemoryEntry.Query.active(), :count) == 100
  end

  test "the Facts page separates delivered proposals from saved facts" do
    fixture = delivered_offers!("proposed-fact")
    projection = Ryker.ControlPlane.MemoryProjection.fetch()
    assert projection.memory_total == 0
    assert projection.proposals.total == 4
    assert Enum.any?(projection.proposals.items, &(&1.id == fixture.first.id))
    assert {:ok, _} = Memories.confirm(confirmation(fixture, fixture.first, "saved"))

    refreshed = Ryker.ControlPlane.MemoryProjection.fetch()
    assert refreshed.memory_total == 1
    assert refreshed.proposals.total == 3
    html = refreshed |> Ryker.ControlPlane.FactsPage.html() |> IO.iodata_to_binary()
    assert html =~ "Awaiting confirmation"
    assert html =~ "/timeline/#{fixture.episode.id}"
  end

  test "a legacy fact containing a credential in its subject stays out of recall and search" do
    fixture = delivered_offers!("legacy-subject")
    assert {:ok, confirmed} = Memories.confirm(confirmation(fixture, fixture.first, "subject"))
    Repo.update_all(MemoryEntry, set: [subject: "RYKER_CHECKPOINT_KEY=synthetic-example"])

    context = %{conversation_ref: "slack:T123:C456", workspace_ref: "slack:T123", repository: nil}
    assert Recall.recall(context) == []
    assert MemoryPages.facts(context, "ryker", "current_channel", 20) == []
    assert Repo.get!(MemoryEntry, confirmed.memory.id).recall_count == 0
  end

  # The credential scan examined all 1,000 candidates even for a single
  # result. Every rejected fact must still give the next one its place.
  test "recall stops checking credentials when the highest ranked safe facts fill the limit" do
    fixture = delivered_offers!("bounded-recall")
    insert_private_entries!(fixture, "slack:T123:C456", 20)

    Repo.update_all(from(entry in MemoryEntry, where: entry.subject == "private_20"),
      set: [subject: "RYKER_CHECKPOINT_KEY=synthetic-example"]
    )

    context = %{conversation_ref: "slack:T123:C456", workspace_ref: "slack:T123", repository: nil}
    trace = :trace.session_create(:recall_cost, self(), [])
    mfa = {Ryker.InspectionRedactor, :contains_credentials?, 1}

    try do
      assert :trace.process(trace, self(), true, [:call]) == 1
      assert :trace.function(trace, mfa, true, [:call_time]) == 1
      assert Enum.map(Recall.recall(context, 2), & &1["subject"]) == ["private_19", "private_18"]
      assert {:call_time, calls} = :trace.info(trace, mfa, :call_time)
      assert {_, 3, _, _} = List.keyfind(calls, self(), 0)
    after
      :trace.session_destroy(trace)
    end
  end

  test "confirmed facts remain searchable when the database clock trails the host" do
    # The cursor's database cutoff hid fresh confirmations stamped by Ecto's
    # ahead-of-database host clock. Historical confirmation and expiry are distinct.
    fixture = delivered_offers!("database-clock-fact")
    database_time = DatabaseClock.behind_host!()
    assert {:ok, confirmed} = Memories.confirm(confirmation(fixture, fixture.first, "clock"))

    context = %{
      conversation_ref: "slack:T123:C456",
      repository: nil,
      workspace_ref: "slack:T123"
    }

    assert [match] = MemoryPages.facts(context, "ryker", "current_channel", 20)
    assert match["memory_ref"] == confirmed.memory.ref
    assert confirmed.memory.inserted_at == database_time
    assert confirmed.memory.updated_at == database_time
    assert confirmed.memory.confirmed_at == @now
    assert confirmed.memory.expires_at == DateTime.add(@now, 90 * 86_400, :second)

    page = MemorySearchPage.first("ryker", "current_channel")

    assert Recall.search_page(context, %{page | cutoff: DateTime.add(database_time, -1)}) == :done
  end

  test "operator fact edits use database time without entering an older search snapshot" do
    fixture = delivered_offers!("database-clock-edit")
    assert {:ok, confirmed} = Memories.confirm(confirmation(fixture, fixture.first, "edit-clock"))
    database_time = DatabaseClock.behind_host!()
    old = DateTime.add(database_time, -120, :second)
    Repo.update_all(MemoryEntry, set: [inserted_at: old, updated_at: old])
    assert {:ok, %{created: 1}} = Reviews.refresh_reviews("slack:T123", 60)
    [review] = Inspectors.memory_reviews("slack:T123")

    assert {:ok, _} =
             Memories.resolve_review(
               review["review_ref"],
               :edit,
               "slack:user:operator",
               "slack:T123",
               %{"subject" => "primary_repository", "value" => "ryker-elixir"}
             )

    context = %{
      conversation_ref: "slack:T123:C456",
      repository: nil,
      workspace_ref: "slack:T123"
    }

    page = MemorySearchPage.first("ryker-elixir", "current_channel")

    assert Recall.search_page(context, %{page | cutoff: DateTime.add(database_time, -1)}) == :done

    edited = Repo.get!(MemoryEntry, confirmed.memory.id)
    assert edited.edited_at == database_time
    assert edited.inserted_at == old
    assert edited.confirmed_at == confirmed.memory.confirmed_at
    assert edited.expires_at == confirmed.memory.expires_at
    assert {:ok, match, _position} = Recall.search_page(context, page)
    assert match["memory_ref"] == confirmed.memory.ref
  end

  # Memory › Facts lists what people asked Ryker to remember. Until 2026-09-26
  # an open page heard of a new or forgotten fact from a trigger's NOTIFY and
  # a five-second poll; the context now announces each change it commits.
  test "a confirmed and forgotten fact reaches the memory pages" do
    fixture = delivered_offers!("announced")
    :ok = Memories.subscribe_memories()

    assert {:ok, %{memory: %{id: id, ref: ref, payload_fingerprint: fingerprint}}} =
             Memories.confirm(confirmation(fixture, fixture.first, "announced"))

    assert_received {:memory_updated, ^id}

    assert {:ok, _forgotten} = Memories.forget(ref, fingerprint)
    assert_received {:memory_updated, ^id}
  end

  test "confirmed operational memory is scoped, provenance-bearing, replaceable, and forgettable" do
    fixture = delivered_offers!("lifecycle")

    assert {:ok, first} =
             Memories.confirm(confirmation(fixture, fixture.first, "first"))

    assert first.status == :confirmed
    assert first.memory.kind == :repository_binding
    assert first.memory.scope_kind == :conversation
    assert first.memory.scope_ref == "slack:T123:C456"
    assert first.memory.payload["value"] == "ryker"

    context = %{
      conversation_ref: "slack:T123:C456",
      repository: nil,
      workspace_ref: "slack:T123"
    }

    assert [recalled] = Recall.recall(context)
    assert recalled["memory_ref"] == first.memory.ref
    assert recalled["value"] == "ryker"
    assert recalled["source"]["message_ref"] == fixture.receipt["message_ref"]

    refute inspect(recalled) =~ "confirmation_ref"
    assert Recall.recall(%{context | conversation_ref: "slack:T123:C999"}) == []

    first_recalled = Repo.get!(MemoryEntry, first.memory.id)
    assert first_recalled.recall_count == 1
    assert %DateTime{} = first_recalled.last_recalled_at

    assert {:ok, replacement} =
             Memories.confirm(confirmation(fixture, fixture.replacement, "replacement"))

    assert replacement.memory.payload["value"] == "ryker-next"

    superseded = Repo.get!(MemoryEntry, first.memory.id)
    assert superseded.status == :superseded
    assert superseded.payload == %{"replaced_payload_sha256" => first.memory.payload_fingerprint}
    refute inspect(superseded.payload) =~ "ryker"

    assert Memories.forget(first.memory.ref, first.memory.payload_fingerprint) ==
             {:error, :memory_terminal}

    assert [latest] = Recall.recall(context)
    assert latest["memory_ref"] == replacement.memory.ref
    assert latest["value"] == "ryker-next"

    forget = fn workspace_ref ->
      Memories.forget_in_conversation(
        replacement.memory.ref,
        replacement.memory.payload_fingerprint,
        "slack:user:U123",
        workspace_ref,
        "slack:T123:C456"
      )
    end

    assert forget.("slack:T999") == {:error, :memory_workspace_mismatch}
    assert Repo.get!(MemoryEntry, replacement.memory.id).status == :active

    assert {:ok, forgotten} = forget.("slack:T123")
    assert forgotten.status == :deleted
    assert forgotten.payload["forgotten_payload_sha256"] == replacement.memory.payload_fingerprint
    refute inspect(forgotten.payload) =~ "ryker-next"
    assert Recall.recall(context) == []

    assert {:ok, duplicate_forget} = forget.("slack:T123")
    assert duplicate_forget.id == forgotten.id
  end

  # The 2026-09-28 token and context investigation: automatic recall stamped a
  # fact's updated_at and then ranked facts by updated_at, so a fact recalled
  # once outranked every newer one from then on, and the more it was recalled
  # the newer it looked. Reading a fact is not new content.
  test "recalling a fact never makes it rank ahead of a fact confirmed after it" do
    source = SavedEntities.source!("slack:T123:C4242")

    context = %{
      conversation_ref: "slack:T123:C4242",
      repository: nil,
      workspace_ref: "slack:T123"
    }

    older = SavedEntities.memory!(source, "staging-account", "The staging account is acme-stg.")
    older_at = DateTime.add(@now, -3 * 3_600, :second)
    content_time!(older, older_at)

    assert [%{"memory_ref" => recalled}] = Recall.recall(context, 1)
    assert recalled == older.ref

    newer = SavedEntities.memory!(source, "prod-account", "The production account is acme-prd.")
    content_time!(newer, DateTime.add(@now, -3_600, :second))

    assert [%{"memory_ref" => latest}] = Recall.recall(context, 1)
    assert latest == newer.ref

    recalled_entry = Repo.get!(MemoryEntry, older.id)
    assert recalled_entry.recall_count == 1
    assert %DateTime{} = recalled_entry.last_recalled_at
    assert DateTime.compare(recalled_entry.updated_at, older_at) == :eq
  end

  defp content_time!(%MemoryEntry{id: id}, at) do
    {1, _rows} =
      Repo.update_all(from(entry in MemoryEntry, where: entry.id == ^id),
        set: [confirmed_at: at, inserted_at: at, updated_at: at]
      )
  end

  test "explicit workspace visibility recalls across conversations while crossed controls fail closed" do
    fixture = delivered_offers!("visibility")

    assert {:ok, workspace} =
             Memories.confirm(confirmation(fixture, fixture.workspace, "workspace"))

    assert workspace.memory.visibility == :workspace

    assert [entry] =
             Recall.recall(%{
               conversation_ref: "slack:T123:C999",
               repository: nil,
               workspace_ref: "slack:T123"
             })

    assert entry["subject"] == "checkout_service"
    assert entry["value"] == "The checkout API is owned by Payments."

    crossed =
      fixture
      |> confirmation(fixture.first, "crossed")
      |> put_in([:target, :message_ref], "1787832999.999999")

    assert Memories.confirm(crossed) == {:error, :memory_offer_delivery_mismatch}

    Repo.update_all(
      from(record in Record, where: record.id == ^fixture.first.id),
      set: [status: :dismissed]
    )

    assert Memories.confirm(confirmation(fixture, fixture.first, "stale")) ==
             {:error, :memory_offer_stale}
  end

  # J19, overnight QA of 2026-10-10: a fact a person saved in Chat for everywhere was kept for that
  # one chat, since every Chat conversation is its own workspace, so no other chat recalled it.
  # Andrew, 2026-10-11: "if we need that do that". It is kept installation-wide now, as a
  # remembered answer is, and it still expires like any offered fact.
  test "a fact saved in Chat for everywhere is recalled in every other conversation" do
    episode_id = Ecto.UUID.generate()
    conversation_ref = "control-plane:lab:#{episode_id}"

    assert {:ok, transition} =
             Episodes.apply(
               EpisodeFixtures.admit_input(%{
                 destination: %{
                   conversation_ref: conversation_ref,
                   thread_ref: conversation_ref,
                   transport: "control_plane"
                 },
                 episode_id: episode_id,
                 episode_key: "memory-offer:chat-everywhere:#{episode_id}",
                 native_input_id: "control-plane-item:#{episode_id}",
                 occurred_at: @now,
                 turn_ref: "turn:memory:chat-everywhere:#{episode_id}"
               })
             )

    assert {:ok, _session} =
             WorkSessions.pin_episode(episode_id, "ryker-read", String.duplicate("a", 64))

    assert {:ok, claim} = Custody.claim_next("worker:memory:chat-everywhere", 60, :work)

    assert {:ok, offer} =
             Records.create(Records.token(claim.turn), "everywhere", "memory_offer", %{
               "expires_in" => "90d",
               "kind" => "entity_relationship",
               "repository" => nil,
               "scope" => "global",
               "subject" => "qa_marker",
               "value" => "The QA marker for October is mint-rocket.",
               "visibility" => "global"
             })

    fixture =
      bind_and_deliver!(claim, transition.episode, "chat-everywhere", [offer], conversation_ref)

    assert {:ok, %{memory: memory}} =
             Memories.confirm(%{
               confirmation(fixture, offer, "chat-everywhere")
               | actor_ref: "control_plane:user:local-operator"
             })

    assert {memory.scope_kind, memory.visibility, memory.workspace_ref} ==
             {:global, :global, "installation"}

    assert %DateTime{} = memory.expires_at

    other = "control-plane:lab:#{Ecto.UUID.generate()}"

    assert [entry] =
             Recall.recall(%{conversation_ref: other, repository: nil, workspace_ref: other})

    assert entry["value"] == "The QA marker for October is mint-rocket."
  end

  test "a memory offer delivered to a joined input's origin thread can be confirmed from that thread" do
    # Found live 2026-09-11: routing delivered a correction card to the joined
    # root's thread and the Save press was refused as "no longer current"; a
    # human sees the same.
    fixture = delivered_offers!("routed", "1787832500.000700")

    assert fixture.episode.destination_thread_ref == "1787832000.000100"
    assert fixture.receipt["thread_ref"] == "1787832500.000700"

    assert {:ok, confirmed} = Memories.confirm(confirmation(fixture, fixture.first, "routed"))
    assert confirmed.status == :confirmed
    assert confirmed.memory.payload["value"] == "ryker"

    # A fact's source is the card it was saved from, so the recorded thread has
    # to be the one holding the recorded message.
    assert confirmed.memory.source_thread_ref == "1787832500.000700"
    assert confirmed.memory.source_message_ref == fixture.receipt["message_ref"]

    # The card is still only confirmable where it was delivered.
    elsewhere =
      fixture
      |> confirmation(fixture.workspace, "routed-elsewhere")
      |> put_in([:target, :thread_ref], fixture.episode.destination_thread_ref)

    assert Memories.confirm(elsewhere) == {:error, :memory_offer_delivery_mismatch}
  end

  test "expiry and forget controls never widen a fact's scope" do
    fixture = delivered_offers!("bounded")
    assert {:ok, confirmed} = Memories.confirm(confirmation(fixture, fixture.first, "bounded"))

    assert [%MemoryEntry{status: :active} = kept] =
             Repo.all(MemoryEntry.Query.by_workspace("slack:T123"))

    assert kept.ref == confirmed.memory.ref

    assert Recall.recall(:invalid, 20) == []
    assert Recall.recall(%{}, 20) == []
    assert Recall.recall(%{}, 0) == []
    assert Memories.model_context(%{}, nil) == []

    Repo.update_all(
      from(entry in MemoryEntry, where: entry.id == ^confirmed.memory.id),
      set: [expires_at: DateTime.add(DateTime.utc_now(), -1, :second)]
    )

    context = %{
      conversation_ref: "slack:T123:C456",
      repository: nil,
      workspace_ref: "slack:T123"
    }

    assert Recall.recall(context) == []
    assert Repo.get!(MemoryEntry, confirmed.memory.id).status == :active

    assert {:ok, deleted} =
             Memories.forget(confirmed.memory.ref, confirmed.memory.payload_fingerprint)

    assert deleted.status == :deleted

    assert Memories.forget("missing-memory", confirmed.memory.payload_fingerprint) ==
             {:error, :memory_not_found}

    assert {:error, _reason} = Memories.forget("", confirmed.memory.payload_fingerprint)
  end

  test "recall keeps an older shared fact when other conversations' private entries crowd the window" do
    # Recall read the workspace's thousand most recently updated entries and
    # only then dropped the ones this conversation may not see. A workspace
    # with a thousand newer conversation-private entries elsewhere pushed an
    # older workspace-visible fact — one this conversation is entitled to —
    # out of the window before visibility was ever considered.
    fixture = delivered_offers!("crowded-recall")
    assert {:ok, shared} = Memories.confirm(confirmation(fixture, fixture.workspace, "crowded"))

    Repo.update_all(from(entry in MemoryEntry, where: entry.id == ^shared.memory.id),
      set: [updated_at: DateTime.add(DateTime.utc_now(), -86_400, :second)]
    )

    insert_private_entries!(fixture, "slack:T123:C999", 1_000)

    context = %{conversation_ref: "slack:T123:C456", repository: nil, workspace_ref: "slack:T123"}
    assert [recalled] = Recall.recall(context)
    assert recalled["memory_ref"] == shared.memory.ref
  end

  test "App Home does not disclose conversation-private memories" do
    fixture = delivered_offers!("home-count-privacy")
    assert {:ok, private} = Memories.confirm(confirmation(fixture, fixture.first, "private"))

    assert {:ok, workspace} =
             Memories.confirm(confirmation(fixture, fixture.workspace, "workspace"))

    snapshot = AppHomeProjection.snapshot("T123", "U123", MapSet.new(["C456"]))

    assert Enum.any?(snapshot.memories, &(&1.ref == workspace.memory.ref))
    refute Enum.any?(snapshot.memories, &(&1.ref == private.memory.ref))
  end

  test "malformed memory confirmations fail before durable state changes" do
    assert {:error, _reason} = Memories.confirm(%{})
    assert {:error, _reason} = Memories.confirm(actor_ref: "a", actor_ref: "b")

    invalid_target = %{
      actor_ref: "slack:user:U123",
      confirmation_ref: "interaction:invalid",
      occurred_at: "not-a-time",
      record_ref: "record:missing",
      target: %{}
    }

    assert {:error, _reason} = Memories.confirm(invalid_target)
  end

  test "memory review APIs reject malformed requests and out-of-transaction maintenance" do
    assert MemoryPages.facts(%{}, "query", "workspace", 20) == []
    assert MemoryPages.facts(%{}, "query", "workspace", 0) == []

    assert Reviews.refresh_reviews("slack:T123", 0) ==
             {:error, {:invalid_memory_review, :stale_seconds}}

    assert Reviews.refresh_all_reviews(0) == {:error, {:invalid_memory_review, :stale_seconds}}

    assert Memories.revoke_answer_source_in_transaction(%Entry{
             event_kind: :edit,
             source_item_ref: "slack:msg:1"
           }) == {:error, :memory_review_transaction_required}

    assert Memories.home_reviews("", "slack:user:U123") == %{items: [], total: 0}

    assert Memories.home_reviews("slack:T123", "slack:user:U123", :invalid) == %{
             items: [],
             total: 0
           }

    assert Memories.home_reviews("slack:T123", "slack:user:U123", limit: 0) ==
             %{items: [], total: 0}

    assert Memories.pending_reviews(0) == []

    assert Memories.fetch_home_review("", "slack:T123", "slack:user:U123") ==
             {:error, :memory_review_not_found}

    assert Memories.resolve_review(
             "memory-review:missing",
             :invalid,
             "slack:user:U123",
             "slack:T123"
           ) == {:error, {:invalid_memory_review, :action}}

    # A person keeps, merges, edits or forgets a review. Only Ryker dismisses
    # one, when an entry change leaves it nothing to decide; no page or Slack
    # control ever offered a person Dismiss.
    assert Memories.resolve_review(
             "memory-review:missing",
             :dismiss,
             "slack:user:U123",
             "slack:T123"
           ) == {:error, {:invalid_memory_review, :action}}

    assert Memories.resolve_review(
             "memory-review:missing",
             :edit,
             "slack:user:U123",
             "slack:T123"
           ) == {:error, {:invalid_memory_review, :replacement}}

    assert Memories.resolve_review(
             "memory-review:missing",
             :keep,
             "slack:user:U123",
             "slack:T123"
           ) == {:error, :memory_review_not_found}

    assert Memories.resolve_review(
             "memory-review:missing",
             :keep,
             "slack:user:U123",
             "slack:T123",
             %{}
           ) == {:error, {:invalid_memory_review, :replacement}}

    assert Memories.delete_slack_channel_in_transaction("T123", "C456") ==
             {:error, :memory_review_transaction_required}

    assert Memories.delete_slack_channel_in_transaction(nil, nil) ==
             {:error, {:invalid_memory_review, :conversation}}
  end

  test "memory review keep edit merge and forget are scoped and idempotently audited" do
    fixture = delivered_offers!("reviews")

    assert {:ok, first} = Memories.confirm(confirmation(fixture, fixture.first, "review-first"))

    assert {:ok, guidance} =
             Behaviors.confirm(confirmation(fixture, fixture.guidance, "review-guidance"))

    assert {:ok, guidance_duplicate} =
             Behaviors.confirm(
               confirmation(fixture, fixture.guidance_duplicate, "review-guidance-duplicate")
             )

    old = DateTime.add(DateTime.utc_now(), -3_600, :second)

    Repo.update_all(MemoryEntry,
      set: [last_recalled_at: nil, last_reviewed_at: nil, updated_at: old]
    )

    Repo.update_all(Behavior,
      set: [last_used_at: nil, last_reviewed_at: nil, updated_at: old]
    )

    assert {:ok, %{created: 4}} = Reviews.refresh_reviews("slack:T123", 60)
    assert {:ok, %{created: 0}} = Reviews.refresh_reviews("slack:T123", 60)

    reviews = Inspectors.memory_reviews("slack:T123")
    assert length(reviews) == 4
    assert duplicate_review = Enum.find(reviews, &(&1["kind"] == "duplicate"))

    assert Enum.all?(duplicate_review["entries"], &(&1["source_type"] == "guidance"))

    assert Enum.all?(duplicate_review["entries"], fn entry ->
             entry["scope"] == "workspace" and entry["scope_ref"] == "slack:T123" and
               entry["visibility"] == "workspace"
           end)

    assert Enum.map(duplicate_review["entries"], & &1["value"]) ==
             List.duplicate("Always lead with the outcome.", 2)

    stale_first =
      Enum.find(reviews, fn review ->
        review["kind"] == "stale" and
          Enum.any?(review["entries"], &(&1["memory_ref"] == first.memory.ref))
      end)

    assert {:ok, kept} =
             Memories.resolve_review(
               stale_first["review_ref"],
               :keep,
               "slack:user:operator",
               "slack:T123"
             )

    assert kept.review["status"] == "kept"

    Repo.update_all(from(entry in Behavior, where: entry.id == ^guidance.behavior.id),
      set: [updated_at: DateTime.add(old, 1, :second)]
    )

    Repo.update_all(from(entry in Behavior, where: entry.id == ^guidance_duplicate.behavior.id),
      set: [updated_at: DateTime.add(old, 2, :second)]
    )

    assert {:ok, merged} =
             Memories.resolve_review(
               duplicate_review["review_ref"],
               :merge,
               "slack:user:operator",
               "slack:T123"
             )

    assert merged.status == :resolved
    assert merged.review["status"] == "applied"

    duplicate_entries = [guidance.behavior.id, guidance_duplicate.behavior.id]

    assert Repo.aggregate(
             from(entry in Behavior,
               where: entry.id in ^duplicate_entries and entry.status == :active
             ),
             :count
           ) == 1

    assert Repo.get!(Behavior, guidance.behavior.id).status == :superseded
    assert Repo.get!(Behavior, guidance_duplicate.behavior.id).status == :active

    assert {:ok, %{status: :duplicate}} =
             Memories.resolve_review(
               duplicate_review["review_ref"],
               :merge,
               "slack:user:operator",
               "slack:T123"
             )

    assert Memories.resolve_review(
             duplicate_review["review_ref"],
             :keep,
             "slack:user:operator",
             "slack:T123"
           ) == {:error, :memory_review_conflict}

    Repo.update_all(
      from(entry in MemoryEntry, where: entry.id == ^first.memory.id),
      set: [
        last_recalled_at: nil,
        last_reviewed_at: DateTime.add(old, 1, :second),
        updated_at: DateTime.add(old, 1, :second)
      ]
    )

    assert {:ok, %{created: 1}} = Reviews.refresh_reviews("slack:T123", 60)

    stale_first =
      Inspectors.memory_reviews("slack:T123")
      |> Enum.find(fn review ->
        Enum.any?(review["entries"], &(&1["memory_ref"] == first.memory.ref))
      end)

    assert {:ok, edited} =
             Memories.resolve_review(
               stale_first["review_ref"],
               :edit,
               "slack:user:operator",
               "slack:T123",
               %{"subject" => "primary_codebase", "value" => "ryker-elixir"}
             )

    assert edited.review["status"] == "applied"
    edited_memory = Repo.get!(MemoryEntry, first.memory.id)
    assert edited_memory.subject == "primary_codebase"
    assert edited_memory.payload["subject"] == "primary_codebase"
    assert edited_memory.payload["value"] == "ryker-elixir"
    assert edited_memory.edited_by_actor_ref == "slack:user:operator"
    assert edited_memory.edit_review_ref == stale_first["review_ref"]
    assert %DateTime{} = edited_memory.last_reviewed_at

    assert [edited_document] =
             MemoryPages.facts(
               %{
                 conversation_ref: "slack:T123:C456",
                 repository: nil,
                 workspace_ref: "slack:T123"
               },
               "ryker-elixir",
               "current_channel",
               20
             )

    assert edited_document["edit"]["actor_ref"] == "slack:user:operator"
    assert edited_document["edit"]["review_ref"] == stale_first["review_ref"]

    edit_audit = Repo.get_by!(MemoryReviewItem, ref: stale_first["review_ref"])
    assert %{"replacement_payload_sha256" => replacement_digest} = edit_audit.replacement
    assert byte_size(replacement_digest) == 64
    refute inspect(edit_audit.replacement) =~ "ryker-elixir"

    Repo.update_all(
      from(entry in MemoryEntry, where: entry.id == ^first.memory.id),
      set: [
        last_recalled_at: nil,
        last_reviewed_at: DateTime.add(old, 2, :second),
        updated_at: DateTime.add(old, 2, :second)
      ]
    )

    assert {:ok, %{created: 1}} = Reviews.refresh_reviews("slack:T123", 60)

    forget_review =
      Inspectors.memory_reviews("slack:T123")
      |> Enum.find(fn review ->
        Enum.any?(review["entries"], &(&1["memory_ref"] == first.memory.ref))
      end)

    assert {:ok, forgotten} =
             Memories.resolve_review(
               forget_review["review_ref"],
               :forget,
               "slack:user:operator",
               "slack:T123"
             )

    assert forgotten.review["status"] == "applied"

    assert Repo.aggregate(
             from(review in MemoryReviewItem, where: review.status == :pending),
             :count
           ) == 0

    assert Inspectors.memory_reviews("slack:T999") == []

    assert Memories.resolve_review(
             forget_review["review_ref"],
             :forget,
             "slack:user:operator",
             "slack:T999"
           ) == {:error, :memory_review_workspace_mismatch}
  end

  test "confirming a replacement closes the review its superseded fact was waiting on" do
    # forget/1 and channel deletion dismiss the reviews of the entries they
    # redact; confirm/1 superseded the old fact and left its pending review
    # behind. App Home kept counting and listing a review of a redacted row, and
    # keeping it failed as stale instead of resolving.
    fixture = delivered_offers!("supersede-review")

    assert {:ok, first} =
             Memories.confirm(confirmation(fixture, fixture.first, "supersede-first"))

    Repo.update_all(MemoryEntry,
      set: [
        last_recalled_at: nil,
        last_reviewed_at: nil,
        updated_at: DateTime.add(DateTime.utc_now(), -3_600, :second)
      ]
    )

    assert {:ok, %{created: 1}} = Reviews.refresh_reviews("slack:T123", 60)

    assert [%{"kind" => "stale", "review_ref" => review_ref}] =
             Inspectors.memory_reviews("slack:T123")

    assert {:ok, %{status: :confirmed}} =
             Memories.confirm(confirmation(fixture, fixture.replacement, "supersede-replacement"))

    assert Repo.get!(MemoryEntry, first.memory.id).status == :superseded
    assert Repo.get_by!(MemoryReviewItem, ref: review_ref).status == :dismissed
    assert Inspectors.memory_reviews("slack:T123") == []
    assert Memories.home_reviews("slack:T123", "slack:user:U123") == %{items: [], total: 0}
  end

  test "a changed review source rejects the stale confirmation" do
    fixture = delivered_offers!("stale-review")
    assert {:ok, confirmed} = Memories.confirm(confirmation(fixture, fixture.first, "stale"))
    old = DateTime.add(DateTime.utc_now(), -3_600, :second)

    Repo.update_all(from(entry in MemoryEntry, where: entry.id == ^confirmed.memory.id),
      set: [updated_at: old]
    )

    assert {:ok, %{created: 1}} = Reviews.refresh_reviews("slack:T123", 60)
    [review] = Inspectors.memory_reviews("slack:T123")

    Repo.update_all(from(entry in MemoryEntry, where: entry.id == ^confirmed.memory.id),
      set: [last_recalled_at: DateTime.utc_now()]
    )

    assert Memories.resolve_review(
             review["review_ref"],
             :forget,
             "slack:user:operator",
             "slack:T123"
           ) == {:error, :memory_review_stale}

    assert Repo.get!(MemoryEntry, confirmed.memory.id).status == :active
  end

  # A fact's Forget in a channel ran through the App Home gate, which refuses
  # anything kept to one channel, so it failed for every such fact and they
  # could only be forgotten from the console (2026-10-04 review).
  test "a channel's fact is forgotten from that channel, and from no other" do
    fixture = delivered_offers!("channel-forget")

    assert {:ok, conversation} =
             Memories.confirm(confirmation(fixture, fixture.first, "channel-forget"))

    assert Memories.forget_in_conversation(
             conversation.memory.ref,
             conversation.memory.payload_fingerprint,
             "slack:user:U123",
             "slack:T123",
             "slack:T123:C999"
           ) == {:error, :memory_unauthorized}

    assert {:ok, _forgotten} =
             Memories.forget_in_conversation(
               conversation.memory.ref,
               conversation.memory.payload_fingerprint,
               "slack:user:U123",
               "slack:T123",
               conversation.memory.scope_ref
             )

    refute Repo.get!(MemoryEntry, conversation.memory.id).status == :active
  end

  # Search read a fact's or guidance's whole payload as text, so "workspace"
  # or "30d" matched everything kept that wide or that long (2026-10-04
  # review).
  test "fact and guidance search match what they say, not how they are kept" do
    fixture = delivered_offers!("search-words")

    assert {:ok, _fact} =
             Memories.confirm(confirmation(fixture, fixture.workspace, "search-fact"))

    assert {:ok, _guidance} =
             Behaviors.confirm(confirmation(fixture, fixture.guidance, "search-guidance"))

    context = %{conversation_ref: "slack:T123:C456", repository: nil, workspace_ref: "slack:T123"}
    guidance_context = Map.put(context, :operator_ref, "slack:user:U123")

    for word <- ["workspace", "30d", "entity_relationship", "visibility"] do
      assert MemoryPages.facts(context, word, "workspace") == []
      assert MemoryPages.guidance(guidance_context, word, "workspace") == []
    end

    assert [%{"subject" => "checkout_service"}] =
             MemoryPages.facts(context, "Payments", "workspace")

    assert [_guidance] = MemoryPages.guidance(guidance_context, "outcome", "workspace")
  end

  # A turn recalling two facts sent two announcements, for the one redraw
  # each page makes (2026-10-04 review).
  test "recalling several facts announces the change once" do
    fixture = delivered_offers!("recall-announce")
    assert {:ok, _first} = Memories.confirm(confirmation(fixture, fixture.first, "recall-first"))

    assert {:ok, _workspace} =
             Memories.confirm(confirmation(fixture, fixture.workspace, "recall-workspace"))

    :ok = Memories.subscribe_memories()

    context = %{
      conversation_ref: "slack:T123:C456",
      repository: nil,
      workspace_ref: "slack:T123"
    }

    assert [_, _] = Recall.recall(context)
    assert_received {:memory_updated, _id}
    refute_received {:memory_updated, _id}
  end

  # Each candidate took two statements under the workspace review lock
  # every minute. Reading the queue then took two more per review.
  test "refreshing and reading reviews cost the same for one candidate and twenty-one" do
    fixture = delivered_offers!("review-cost")
    assert {:ok, _} = Memories.confirm(confirmation(fixture, fixture.workspace, "review-cost"))

    old = DateTime.add(Repo.now!(), -3_600)
    refresh = fn -> Reviews.refresh_reviews("slack:T123", 60) end
    page = fn -> Memories.pending_reviews(100) end

    :ok = Memories.subscribe_memories()
    Repo.update_all(MemoryEntry, set: [updated_at: old])
    assert {{:ok, %{created: 1}}, one_refresh} = queries(refresh)
    assert {[shared], one_read} = queries(page)

    insert_private_entries!(fixture, "slack:T123:C456", 20)
    Repo.update_all(MemoryEntry, set: [updated_at: old])
    assert {{:ok, %{created: 20}}, many_refresh} = queries(refresh)
    assert {{:ok, %{created: 0}}, repeated} = queries(refresh)
    {reviews, many_read} = queries(page)

    assert hd(reviews) == shared
    assert length(reviews) == 21

    saved = Repo.all(MemoryReviewItem)

    assert Map.new(reviews, fn review ->
             {review["review_ref"], Enum.map(review["entries"], & &1["memory_ref"])}
           end) == Map.new(saved, &{&1.ref, &1.entry_refs})

    for %{id: id} <- saved, do: assert_received({:memory_updated, ^id})
    refute_received {:memory_updated, _id}

    assert Memories.home_reviews("slack:T123", "slack:user:U123") == %{items: [shared], total: 1}
    assert {many_refresh, repeated, many_read} == {one_refresh, one_refresh, one_read}
    assert many_refresh <= 11
    assert many_read <= 3
  end

  # App Home listed reviews of at most eight entries but counted every review
  # it could see, so its total named reviews no click there could reach
  # (2026-10-04 review).
  test "App Home counts only the reviews it can show" do
    fixture = delivered_offers!("home-total")

    assert {:ok, workspace} =
             Memories.confirm(confirmation(fixture, fixture.workspace, "home-total"))

    Repo.update_all(MemoryEntry, set: [updated_at: DateTime.add(DateTime.utc_now(), -3_600)])
    assert {:ok, %{created: 1}} = Reviews.refresh_reviews("slack:T123", 60)

    # A review naming nine entries, as nine copies of one workspace rule would.
    Repo.insert!(%MemoryReviewItem{
      entry_refs: List.duplicate(workspace.memory.ref, 9),
      id: Ecto.UUID.generate(),
      kind: :duplicate,
      reason: "Nine entries",
      ref: "memory-review:nine-entries",
      source_digest: Ryker.CanonicalJSON.digest(%{"nine_entries" => true}),
      status: :pending,
      workspace_ref: "slack:T123"
    })

    assert %{items: [shown], total: 1} = Memories.home_reviews("slack:T123", "slack:user:U123")
    assert get_in(shown, ["entries", Access.at(0), "memory_ref"]) == workspace.memory.ref

    assert Memories.fetch_home_review(
             "memory-review:nine-entries",
             "slack:T123",
             "slack:user:U123"
           ) == {:error, :memory_review_not_found}
  end

  # Forgetting a fact checked every pending review in every workspace, two
  # locking reads each, before it committed (2026-10-04 review).
  test "forgetting a fact costs the same whatever other workspaces have pending" do
    fixture = delivered_offers!("forget-cost")
    assert {:ok, first} = Memories.confirm(confirmation(fixture, fixture.first, "forget-first"))

    assert {:ok, second} =
             Memories.confirm(confirmation(fixture, fixture.workspace, "forget-second"))

    pending_elsewhere!(1)

    assert {{:ok, _forgotten}, few} =
             queries(fn ->
               Memories.forget(first.memory.ref, first.memory.payload_fingerprint)
             end)

    pending_elsewhere!(20)

    assert {{:ok, _forgotten}, many} =
             queries(fn ->
               Memories.forget(second.memory.ref, second.memory.payload_fingerprint)
             end)

    assert many == few
  end

  test "Slack App Home omits and cannot resolve channel-only reviews" do
    fixture = delivered_offers!("home-privacy")

    assert {:ok, conversation} =
             Memories.confirm(confirmation(fixture, fixture.first, "home-conversation"))

    assert {:ok, workspace} =
             Memories.confirm(confirmation(fixture, fixture.workspace, "home-workspace"))

    old = DateTime.add(DateTime.utc_now(), -3_600, :second)
    Repo.update_all(MemoryEntry, set: [updated_at: old])

    assert {:ok, %{created: 2}} = Reviews.refresh_reviews("slack:T123", 60)

    hidden_review_ids =
      Enum.map(1..101, fn index ->
        id = Ecto.UUID.generate()

        Repo.insert!(%MemoryReviewItem{
          entry_refs: [conversation.memory.ref],
          id: id,
          kind: :stale,
          reason: "Hidden channel review #{index}",
          ref: "memory-review:hidden:#{id}",
          source_digest: Ryker.CanonicalJSON.digest(%{"hidden_review" => index}),
          status: :pending,
          workspace_ref: "slack:T123"
        })

        id
      end)

    Repo.update_all(
      from(review in MemoryReviewItem, where: review.id in ^hidden_review_ids),
      set: [inserted_at: DateTime.add(old, -1, :second), updated_at: old]
    )

    assert %{items: [visible], total: 1} =
             Memories.home_reviews("slack:T123", "slack:user:U123", limit: 5)

    assert [^visible] =
             Memories.home_reviews("slack:T123", "slack:user:U123", limit: 5).items

    assert get_in(visible, ["entries", Access.at(0), "memory_ref"]) == workspace.memory.ref
    assert Reviews.home_reviews("slack:T123", "slack:user:U123").total == 1

    assert {:ok, fetched} =
             Memories.fetch_home_review(
               visible["review_ref"],
               "slack:T123",
               "slack:user:U123"
             )

    assert fetched["review_ref"] == visible["review_ref"]

    assert AppHomeEditor.open_memory_review(
             ModalAPI,
             self(),
             visible["review_ref"],
             "trigger.home-memory",
             "slack:user:U123",
             "slack:T123"
           ) == :ok

    assert_received {:opened_memory_modal, "trigger.home-memory", %{"type" => "modal"}}

    hidden =
      Inspectors.memory_reviews("slack:T123")
      |> Enum.find(
        &(get_in(&1, ["entries", Access.at(0), "memory_ref"]) == conversation.memory.ref)
      )

    assert Memories.fetch_home_review(
             hidden["review_ref"],
             "slack:T123",
             "slack:user:U123"
           ) == {:error, :memory_review_not_found}

    assert AppHomeEditor.open_memory_review(
             ModalAPI,
             self(),
             hidden["review_ref"],
             "trigger.hidden-memory",
             "slack:user:U123",
             "slack:T123"
           ) == {:error, :memory_review_not_found}

    assert Memories.resolve_home_review(
             hidden["review_ref"],
             :forget,
             "slack:user:U123",
             "slack:T123"
           ) == {:error, :memory_review_unauthorized}

    assert Memories.forget_home(
             conversation.memory.ref,
             conversation.memory.payload_fingerprint,
             "slack:user:U123",
             "slack:T123"
           ) == {:error, :memory_unauthorized}

    assert Repo.get!(MemoryEntry, conversation.memory.id).status == :active

    edited_subject = String.duplicate("é", 120)
    edited_value = String.duplicate("🙂", 4_000)

    assert {:ok, %{status: :resolved}} =
             Memories.resolve_home_review(
               visible["review_ref"],
               :edit,
               "slack:user:U123",
               "slack:T123",
               %{"subject" => edited_subject, "value" => edited_value}
             )

    edited_workspace = Repo.get!(MemoryEntry, workspace.memory.id)
    assert edited_workspace.subject == edited_subject
    assert edited_workspace.payload["value"] == edited_value

    assert Memories.forget_home(
             "memory:missing",
             workspace.memory.payload_fingerprint,
             "slack:user:U123",
             "slack:T123"
           ) == {:error, :memory_not_found}

    assert Memories.forget_home(
             workspace.memory.ref,
             edited_workspace.payload_fingerprint,
             "slack:user:U123",
             "slack:T999"
           ) == {:error, :memory_workspace_mismatch}

    assert {:ok, forgotten_workspace} =
             Memories.forget_home(
               workspace.memory.ref,
               edited_workspace.payload_fingerprint,
               "slack:user:U123",
               "slack:T123"
             )

    assert forgotten_workspace.status == :deleted
  end

  test "wide offers cannot be confirmed after a channel becomes private or externally shared" do
    fixture = delivered_offers!("changed-channel-visibility")

    catalog = %{default_environment: nil, environments: []}

    assert {:ok, [_private]} =
             ChannelConfigurations.reconcile_joined(
               "T123",
               [%{channel_ref: "C456", external_shared: false, private: true}],
               catalog
             )

    assert Memories.confirm(confirmation(fixture, fixture.workspace, "now-private")) ==
             {:error, :slack_channel_not_public}

    assert {:ok, [_external]} =
             ChannelConfigurations.reconcile_joined(
               "T123",
               [%{channel_ref: "C456", external_shared: true, private: false}],
               catalog
             )

    assert Behaviors.confirm(confirmation(fixture, fixture.guidance, "now-external")) ==
             {:error, :slack_channel_not_public}

    # A workspace preference was confirmed from any channel and then applied
    # in every one of them (2026-10-04 review).
    assert Behaviors.confirm(confirmation(fixture, fixture.preference, "now-external-preference")) ==
             {:error, :slack_channel_not_public}
  end

  test "Slack channel deletion redacts channel-scoped memory and behavior and closes reviews" do
    fixture = delivered_offers!("channel-deletion")
    assert {:ok, confirmed} = Memories.confirm(confirmation(fixture, fixture.first, "delete"))
    behavior = insert_conversation_behavior!(fixture.guidance)
    # Replaced before replacing kept no words; channel deletion passed it by.
    replaced = insert_conversation_behavior!(fixture.guidance_duplicate, :superseded)

    old = DateTime.add(DateTime.utc_now(), -3_600, :second)
    Repo.update_all(MemoryEntry, set: [updated_at: old])
    Repo.update_all(Behavior, set: [updated_at: old])
    assert {:ok, %{created: 2}} = Reviews.refresh_reviews("slack:T123", 60)

    Repo.delete_all(
      from(membership in ChannelMembership,
        where: membership.workspace_ref == "T123" and membership.channel_ref == "C456"
      )
    )

    assert {:ok, _deleted} =
             ChannelConfigurations.observe_membership(
               %{
                 actor_ref: nil,
                 channel_ref: "C456",
                 event_ref: "event:delete-memory-state",
                 kind: :deleted,
                 occurred_at: DateTime.add(@now, 1, :second),
                 workspace_ref: "T123"
               },
               %{default_environment: nil, environments: []}
             )

    deleted_memory = Repo.get!(MemoryEntry, confirmed.memory.id)
    assert deleted_memory.status == :deleted
    assert Map.has_key?(deleted_memory.payload, "channel_deleted_payload_sha256")

    deleted_behavior = Repo.get!(Behavior, behavior.id)
    assert deleted_behavior.status == :deleted
    assert Map.has_key?(deleted_behavior.payload, "channel_deleted_payload_sha256")

    replaced = Repo.get!(Behavior, replaced.id)
    assert replaced.status == :superseded
    assert Map.keys(replaced.payload) == ["channel_deleted_payload_sha256"]

    assert Repo.aggregate(
             from(review in MemoryReviewItem, where: review.status == :pending),
             :count
           ) == 0

    assert Memories.confirm(confirmation(fixture, fixture.workspace, "after-delete")) ==
             {:error, :slack_channel_deleted}

    assert Behaviors.confirm(confirmation(fixture, fixture.guidance, "after-delete")) ==
             {:error, :slack_channel_deleted}
  end

  test "Slack channel deletion redacts the repository facts and guidance only that channel could see" do
    # A repository-scoped, conversation-visible entry is recallable from one
    # channel only. Deletion redacted conversation-scoped entries and left these
    # active with their plaintext: no longer recallable, still listed with
    # their values by the operator projection and still feeding stale reviews.
    fixture = delivered_offers!("channel-deletion-repository")
    fact = insert_repository_fact!(fixture.replacement, :conversation, "slack:T123:C456")
    shared = insert_repository_fact!(fixture.workspace, :workspace, "slack:T123:C456")
    guidance = insert_repository_guidance!(fixture.guidance, "conversation", "slack:T123:C456")

    elsewhere =
      insert_repository_guidance!(fixture.guidance_duplicate, "conversation", "slack:T123:C999")

    Repo.delete_all(
      from(membership in ChannelMembership,
        where: membership.workspace_ref == "T123" and membership.channel_ref == "C456"
      )
    )

    assert {:ok, _deleted} =
             ChannelConfigurations.observe_membership(
               %{
                 actor_ref: nil,
                 channel_ref: "C456",
                 event_ref: "event:delete-repository-memory",
                 kind: :deleted,
                 occurred_at: DateTime.add(@now, 1, :second),
                 workspace_ref: "T123"
               },
               %{default_environment: nil, environments: []}
             )

    deleted_fact = Repo.get!(MemoryEntry, fact.id)
    assert deleted_fact.status == :deleted
    assert deleted_fact.payload == %{"channel_deleted_payload_sha256" => fact.payload_fingerprint}

    deleted_guidance = Repo.get!(Behavior, guidance.id)
    assert deleted_guidance.status == :deleted
    assert Map.keys(deleted_guidance.payload) == ["channel_deleted_payload_sha256"]

    # Workspace-visible entries outlive the channel they were confirmed in, and
    # another channel's private entries are not this deletion's business.
    assert Repo.get!(MemoryEntry, shared.id).status == :active
    assert Repo.get!(Behavior, elsewhere.id).status == :active
  end

  test "equal fact values under different subjects are not destructive duplicates" do
    fixture = delivered_offers!("distinct-facts")
    assert {:ok, _workspace} = Memories.confirm(confirmation(fixture, fixture.workspace, "one"))
    assert {:ok, _duplicate} = Memories.confirm(confirmation(fixture, fixture.duplicate, "two"))

    assert {:ok, %{created: 0}} = Reviews.refresh_reviews("slack:T123", 86_400)
    assert Inspectors.memory_reviews("slack:T123") == []
  end

  # Deleting guidance never closed the reviews that named it, so App Home kept
  # offering a review whose every button failed as stale (2026-10-04 review).
  test "deleting guidance closes the review that named it" do
    fixture = delivered_offers!("guidance-orphan")
    assert {:ok, first} = Behaviors.confirm(confirmation(fixture, fixture.guidance, "first"))

    assert {:ok, _second} =
             Behaviors.confirm(confirmation(fixture, fixture.guidance_duplicate, "second"))

    assert {:ok, %{created: 1}} = Reviews.refresh_reviews("slack:T123", 86_400)
    assert [_review] = Inspectors.memory_reviews("slack:T123")

    assert {:ok, %{status: :deleted}} =
             Behaviors.set_status(first.behavior.ref, :deleted, first.behavior.revision)

    assert Inspectors.memory_reviews("slack:T123") == []
  end

  test "keeping duplicate guidance suppresses the unchanged group and search counts only matches" do
    fixture = delivered_offers!("guidance-keep")
    assert {:ok, first} = Behaviors.confirm(confirmation(fixture, fixture.guidance, "first"))

    assert {:ok, second} =
             Behaviors.confirm(confirmation(fixture, fixture.guidance_duplicate, "second"))

    assert {:ok, %{created: 1}} = Reviews.refresh_reviews("slack:T123", 86_400)
    [review] = Inspectors.memory_reviews("slack:T123")

    assert {:ok, %{status: :resolved}} =
             Memories.resolve_review(
               review["review_ref"],
               :keep,
               "slack:user:operator",
               "slack:T123"
             )

    assert {:ok, %{created: 0}} = Reviews.refresh_reviews("slack:T123", 86_400)
    assert Inspectors.memory_reviews("slack:T123") == []

    context = %{
      conversation_ref: "slack:T123:C456",
      operator_ref: "slack:user:operator",
      repository: nil,
      workspace_ref: "slack:T123"
    }

    assert MemoryPages.guidance(context, "does-not-match", "workspace", 20) == []
    assert Repo.get!(Behavior, first.behavior.id).use_count == 0
    assert Repo.get!(Behavior, second.behavior.id).use_count == 0

    assert [match, _other] =
             MemoryPages.guidance(context, "lead with the outcome", "workspace", 20)

    assert match["kind"] == "guidance"
    assert Repo.get!(Behavior, first.behavior.id).use_count == 1
    assert Repo.get!(Behavior, second.behavior.id).use_count == 1

    # Counted inside the transaction, each rule stayed write-locked for all of a turn's recall:
    # another turn's snapshot read it as busy and refused to go on (2026-11-03).
    assert Repo.transaction(fn ->
             assert [_match, _other] =
                      MemoryPages.guidance(context, "lead with the outcome", "workspace", 20)

             Repo.get!(Behavior, first.behavior.id).use_count
           end) == {:ok, 1}

    assert Repo.get!(Behavior, first.behavior.id).use_count == 2
  end

  test "fact search does not count a nonmatching candidate as recalled" do
    fixture = delivered_offers!("fact-search")
    assert {:ok, confirmed} = Memories.confirm(confirmation(fixture, fixture.first, "fact"))

    context = %{
      conversation_ref: "slack:T123:C456",
      repository: nil,
      workspace_ref: "slack:T123"
    }

    assert MemoryPages.facts(context, "missing", "current_channel", 20) == []
    assert Repo.get!(MemoryEntry, confirmed.memory.id).recall_count == 0

    assert [match] = MemoryPages.facts(context, "ryker", "current_channel", 20)
    assert match["memory_ref"] == confirmed.memory.ref
    assert Repo.get!(MemoryEntry, confirmed.memory.id).recall_count == 1
  end

  defp delivered_offers!(suffix, delivery_thread_ref \\ "1787832000.000100") do
    Repo.insert!(%ChannelMembership{
      channel_ref: "C456",
      external_shared: false,
      generation: 1,
      id: Ecto.UUID.generate(),
      joined_at: @now,
      private: false,
      status: :joined,
      workspace_ref: "T123"
    })

    episode_id = Ecto.UUID.generate()

    assert {:ok, transition} =
             Episodes.apply(
               EpisodeFixtures.admit_input(%{
                 destination: %{
                   conversation_ref: "slack:T123:C456",
                   thread_ref: "1787832000.000100",
                   transport: "slack"
                 },
                 episode_id: episode_id,
                 episode_key: "memory-offer:#{suffix}:#{episode_id}",
                 native_input_id: "slack-message:memory:#{suffix}:#{episode_id}",
                 occurred_at: @now,
                 turn_ref: "turn:memory:#{suffix}:#{episode_id}"
               })
             )

    assert {:ok, _session} =
             WorkSessions.pin_episode(episode_id, "ryker-read", String.duplicate("a", 64))

    assert {:ok, claim} = Custody.claim_next("worker:memory:#{suffix}", 60, :work)

    assert {:ok, first} =
             Records.create(Records.token(claim.turn), "first", "memory_offer", %{
               "expires_in" => "90d",
               "kind" => "repository_binding",
               "repository" => nil,
               "scope" => "conversation",
               "subject" => "primary_repository",
               "value" => "ryker",
               "visibility" => "conversation"
             })

    assert {:ok, replacement} =
             Records.create(Records.token(claim.turn), "replacement", "memory_offer", %{
               "expires_in" => "90d",
               "kind" => "repository_binding",
               "repository" => nil,
               "scope" => "conversation",
               "subject" => "primary_repository",
               "value" => "ryker-next",
               "visibility" => "conversation"
             })

    assert {:ok, workspace} =
             Records.create(Records.token(claim.turn), "workspace", "memory_offer", %{
               "expires_in" => "30d",
               "kind" => "entity_relationship",
               "repository" => nil,
               "scope" => "workspace",
               "subject" => "checkout_service",
               "value" => "The checkout API is owned by Payments.",
               "visibility" => "workspace"
             })

    assert {:ok, duplicate} =
             Records.create(Records.token(claim.turn), "duplicate", "memory_offer", %{
               "expires_in" => "30d",
               "kind" => "entity_relationship",
               "repository" => nil,
               "scope" => "workspace",
               "subject" => "payments_checkout_owner",
               "value" => "The checkout API is owned by Payments.",
               "visibility" => "workspace"
             })

    assert {:ok, guidance} =
             Records.create(Records.token(claim.turn), "guidance", "guidance_offer", %{
               "expires_in" => "30d",
               "repository" => nil,
               "scope" => "workspace",
               "subject" => "outcome_first",
               "summary" => "Lead with the outcome",
               "text" => "Always lead with the outcome.",
               "visibility" => "workspace"
             })

    assert {:ok, guidance_duplicate} =
             Records.create(
               Records.token(claim.turn),
               "guidance-duplicate",
               "guidance_offer",
               %{
                 "expires_in" => "30d",
                 "repository" => nil,
                 "scope" => "workspace",
                 "subject" => "answer_order",
                 "summary" => "Lead with the outcome",
                 "text" => "Always lead with the outcome.",
                 "visibility" => "workspace"
               }
             )

    assert {:ok, preference} =
             Records.create(Records.token(claim.turn), "preference", "preference_offer", %{
               "expires_in" => "30d",
               "key" => "response_detail",
               "repository" => nil,
               "scope" => "workspace",
               "value" => "concise"
             })

    bind_and_deliver!(
      claim,
      transition.episode,
      suffix,
      [
        first,
        replacement,
        workspace,
        duplicate,
        guidance,
        guidance_duplicate,
        preference
      ],
      delivery_thread_ref
    )
    |> Map.merge(%{
      duplicate: duplicate,
      first: first,
      guidance: guidance,
      guidance_duplicate: guidance_duplicate,
      preference: preference,
      replacement: replacement,
      workspace: workspace
    })
  end

  # A repository-scoped fact confirmed in `source_conversation_ref`; visibility
  # decides whether the channel it was confirmed in is the only surface it has.
  # `count` conversation-private facts confirmed in another channel, each
  # newer than anything else in the workspace. Structural rows: each hangs off
  # its own confirmed offer record in the fixture episode's turn, so the offer
  # link and the provenance rule hold.
  defp insert_private_entries!(fixture, conversation_ref, count) do
    now = DateTime.utc_now()
    turn = Repo.one!(from(turn in Turn, where: turn.episode_id == ^fixture.episode.id, limit: 1))

    rows =
      Enum.map(1..count, fn index ->
        id = Ecto.UUID.generate()
        offer_id = Ecto.UUID.generate()
        payload = %{"value" => "private #{index}"}
        confirmed_at = DateTime.add(now, index - count - 1, :second)

        offer = %{
          confirmation_ref: "confirmation:private:#{id}",
          confirmed_at: confirmed_at,
          confirmed_by_actor_ref: "slack:user:U999",
          episode_id: fixture.episode.id,
          id: offer_id,
          inserted_at: confirmed_at,
          kind: "memory_offer",
          operation_id: "private-offer:#{index}",
          payload: payload,
          payload_fingerprint: Ryker.CanonicalJSON.digest(payload),
          ref: "record:memory_offer:private:#{id}",
          status: :confirmed,
          turn_id: turn.id,
          updated_at: confirmed_at
        }

        entry = %{
          confirmation_ref: "confirmation:private:#{id}",
          confirmed_at: confirmed_at,
          confirmed_by_actor_ref: "slack:user:U999",
          expires_at: DateTime.add(now, 86_400, :second),
          id: id,
          inserted_at: confirmed_at,
          kind: :entity_relationship,
          offer_record_id: offer_id,
          payload: payload,
          payload_fingerprint: Ryker.CanonicalJSON.digest(payload),
          recall_count: 0,
          ref: "memory:#{id}",
          scope_kind: :conversation,
          scope_ref: conversation_ref,
          source_conversation_ref: conversation_ref,
          source_message_ref:
            "1787832001.#{String.pad_leading(Integer.to_string(index), 6, "0")}",
          source_thread_ref: nil,
          source_transport: "slack",
          status: :active,
          subject: "private_#{index}",
          updated_at: DateTime.add(now, index, :second),
          visibility: :conversation,
          workspace_ref: "slack:T123"
        }

        {offer, entry}
      end)

    rows
    |> Enum.chunk_every(200)
    |> Enum.each(fn chunk ->
      Repo.insert_all(Record, Enum.map(chunk, &elem(&1, 0)))
      Repo.insert_all(MemoryEntry, Enum.map(chunk, &elem(&1, 1)))
    end)
  end

  defp insert_repository_fact!(offer, visibility, source_conversation_ref) do
    id = Ecto.UUID.generate()
    payload = %{"value" => "ryker-#{visibility}"}

    %{
      confirmation_ref: "confirmation:repository-#{id}",
      confirmed_at: @now,
      confirmed_by_actor_ref: "slack:user:U123",
      expires_at: DateTime.add(DateTime.utc_now(), 86_400, :second),
      id: id,
      kind: :repository_binding,
      offer_record_id: offer.id,
      payload: payload,
      payload_fingerprint: Ryker.CanonicalJSON.digest(payload),
      ref: "memory:#{id}",
      scope_kind: :repository,
      scope_ref: "ryker",
      source_conversation_ref: source_conversation_ref,
      source_message_ref: "1787832001.000200",
      source_thread_ref: "1787832000.000100",
      source_transport: "slack",
      status: :active,
      subject: "primary_repository_#{visibility}",
      visibility: visibility,
      workspace_ref: "slack:T123"
    }
    |> MemoryEntry.Changeset.insert()
    |> Repo.insert!()
  end

  defp insert_repository_guidance!(offer, visibility, source_conversation_ref) do
    id = Ecto.UUID.generate()

    %{
      confirmation_ref: "confirmation:repository-guidance-#{id}",
      confirmed_at: @now,
      confirmed_by_actor_ref: "slack:user:U123",
      expires_at: DateTime.add(DateTime.utc_now(), 86_400, :second),
      id: id,
      identity_key: "repository-guidance-#{id}",
      kind: :guidance,
      offer_record_id: offer.id,
      payload: %{
        "expires_in" => "30d",
        "repository" => "ryker",
        "scope" => "repository",
        "subject" => "repository-guidance-#{id}",
        "summary" => "Repository guidance",
        "text" => "Run the focused test before the gate.",
        "visibility" => visibility
      },
      ref: "behavior:#{id}",
      revision: 1,
      scope_kind: :repository,
      scope_ref: "ryker",
      source_conversation_ref: source_conversation_ref,
      source_message_ref: "1787832001.000200",
      source_thread_ref: "1787832000.000100",
      source_transport: "slack",
      status: :active,
      workspace_ref: "slack:T123"
    }
    |> Behavior.Changeset.insert()
    |> Repo.insert!()
  end

  defp insert_conversation_behavior!(offer, status \\ :active) do
    id = Ecto.UUID.generate()

    %{
      confirmation_ref: "confirmation:channel-deletion",
      confirmed_at: @now,
      confirmed_by_actor_ref: "slack:user:U123",
      expires_at: DateTime.add(DateTime.utc_now(), 86_400, :second),
      id: id,
      identity_key: "channel-deletion-guidance",
      kind: :guidance,
      offer_record_id: offer.id,
      payload: %{
        "expires_in" => "30d",
        "repository" => nil,
        "scope" => "conversation",
        "subject" => "channel-deletion-guidance",
        "summary" => "Delete this channel guidance",
        "text" => "Delete this channel guidance",
        "visibility" => "conversation"
      },
      ref: "behavior:#{id}",
      revision: 1,
      scope_kind: :conversation,
      scope_ref: "slack:T123:C456",
      source_conversation_ref: "slack:T123:C456",
      source_message_ref: "1787832001.000200",
      source_thread_ref: "1787832000.000100",
      source_transport: "slack",
      status: status,
      workspace_ref: "slack:T123"
    }
    |> Behavior.Changeset.insert()
    |> Repo.insert!()
  end

  defp bind_and_deliver!(claim, episode, suffix, records, delivery_thread_ref) do
    assert {:ok, submission} =
             Submission.new(
               %{"episode_id" => episode.id},
               "Offer the exact memory mappings for confirmation.",
               %{"type" => "object"},
               "work-final-live-v3"
             )

    assert {:ok, _turn} =
             Custody.freeze_submission(
               episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               submission
             )

    assert {:ok, session} =
             Custody.bind_session(
               episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               claim.session.generation,
               claim.session.create_generation,
               "coop-session:memory:#{suffix}"
             )

    assert {:ok, turn} =
             Custody.bind_turn(
               episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               session.generation,
               claim.turn.submit_generation,
               "coop-turn:memory:#{suffix}"
             )

    candidate =
      ~s({"delivery":"reply","message":"I can remember those mappings after confirmation."})

    sha256 = digest(candidate)

    assert {:ok, _turn} =
             Custody.stage_candidate(
               episode.id,
               turn.turn_ref,
               claim.lease_ref,
               nil,
               nil,
               candidate,
               sha256,
               1
             )

    assert {:ok, result} =
             Result.new(:reply, %{
               "decision_reason" => nil,
               "delivery" => "reply",
               "message" => "I can remember those mappings after confirmation.",
               "outcome" => %{
                 "artifact_refs" => [],
                 "record_refs" => Enum.map(records, & &1.ref),
                 "state" => "complete"
               }
             })

    assert {:ok, _turn} =
             Custody.prepare_validation(
               episode.id,
               turn.turn_ref,
               claim.lease_ref,
               sha256,
               1,
               :accept,
               result
             )

    assert {:ok, accepted} =
             Custody.accept_result(
               episode.id,
               episode.key,
               turn.turn_ref,
               claim.lease_ref,
               sha256,
               1,
               "validation-receipt:memory:#{suffix}"
             )

    assert {:ok, delivery_claim} =
             Custody.claim_next("delivery:memory:#{suffix}", 60, :delivery)

    # Where this turn's reply goes, exactly as `Custody.Delivery.reply_target/2` freezes
    # it at acceptance: the answering input's own origin, which routing can join
    # into this episode from a thread other than its bound home.
    Repo.get_by!(Turn, episode_id: episode.id, turn_ref: turn.turn_ref)
    |> Ecto.Changeset.change(
      delivery_target: %{
        "conversation_ref" => episode.destination_conversation_ref,
        "thread_ref" => delivery_thread_ref,
        "transport" => episode.destination_transport
      }
    )
    |> Repo.update!()

    assert {:ok, receipt} =
             DeliveryReceipt.new(
               accepted.turn.delivery_ref,
               episode.destination_transport,
               episode.destination_conversation_ref,
               delivery_thread_ref,
               "1787832001.000200"
             )

    assert {:ok, settled} =
             Custody.confirm_delivery(
               episode.id,
               episode.key,
               turn.turn_ref,
               delivery_claim.lease_ref,
               receipt
             )

    %{episode: settled.episode, receipt: receipt}
  end

  defp confirmation(fixture, record, suffix) do
    %{
      actor_ref: "slack:user:U123",
      confirmation_ref: "interaction:#{suffix}",
      occurred_at: @now,
      record_ref: record.ref,
      target: %{
        conversation_ref: fixture.receipt["conversation_ref"],
        message_ref: fixture.receipt["message_ref"],
        thread_ref: fixture.receipt["thread_ref"],
        transport: fixture.receipt["transport"]
      }
    }
  end

  # `count` pending reviews in another workspace, of facts it no longer has.
  defp pending_elsewhere!(count) do
    Enum.each(1..count, fn _index ->
      id = Ecto.UUID.generate()

      Repo.insert!(%MemoryReviewItem{
        entry_refs: ["memory:#{Ecto.UUID.generate()}"],
        id: id,
        kind: :stale,
        reason: "Elsewhere",
        ref: "memory-review:elsewhere:#{id}",
        source_digest: Ryker.CanonicalJSON.digest(%{"elsewhere" => id}),
        status: :pending,
        workspace_ref: "slack:T999"
      })
    end)
  end

  # What `fun` answers, and how many statements it sent the database.
  defp queries(fun) do
    reference = make_ref()
    owner = self()

    :ok =
      :telemetry.attach(
        reference,
        [:ryker, :repo, :query],
        fn _event, _measurements, _metadata, _config ->
          if self() == owner, do: send(owner, reference)
        end,
        nil
      )

    try do
      {fun.(), drain(reference, 0)}
    after
      :telemetry.detach(reference)
    end
  end

  defp drain(reference, count) do
    receive do
      ^reference -> drain(reference, count + 1)
    after
      0 -> count
    end
  end
end
