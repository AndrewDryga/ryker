defmodule Ryker.Learning.ObservationsTest do
  use Ryker.DataCase, async: false
  import Ecto.Query
  alias Ryker.{Admission, CanonicalJSON, Config, Repo}
  alias Ryker.Admission.{Context, Decision, Executor, Prompt}
  alias Ryker.Continuity
  alias Ryker.Continuity.ConversationSummary
  alias Ryker.ControlPlane.{Components, ConversationMemory, LearnedPage}
  alias Ryker.Episodes.Episode
  alias Ryker.Fixtures.DatabaseClock
  alias Ryker.Fixtures.MemoryPages
  alias Ryker.Ingress.Inbox
  alias Ryker.Learning.ConversationObservation
  alias Ryker.Learning.LearningSources
  alias Ryker.Learning.Observations
  alias Ryker.Memories.MemorySearchPage
  alias Ryker.Retention.Data
  alias Ryker.Slack.{ChannelMembership, Input}
  alias Ryker.TestSupport.FakeCoopAPI, as: FakeAPI

  @moduletag isolation: "REPEATABLE READ"

  @now ~U[2026-09-06 10:00:00.000000Z]
  # Harvested from the Tenant service-retention discussion, not a synthetic policy.
  @message "`draft-ai-suggestions`\nplanning to look into it at some point, let’s keep it"
  @note %{
    "summary" => @message,
    "topics" => []
  }

  test "original excerpts are immediately searchable when the database clock trails the host" do
    # The source must not disappear between its successful admission and a
    # database-clock cursor merely because the host clock is ahead.
    database_time = DatabaseClock.behind_host!()
    entry = observe!("database-clock", "C1", @note)
    page = MemorySearchPage.first("draft-ai-suggestions", "current_channel")

    assert {:ok, {:ok, found, _}} =
             Repo.transaction(fn -> Observations.search_page(entry, "tenant-infra", page) end)

    assert found["source_input_id"] == entry.id
    assert found["occurred_at"] == DateTime.to_iso8601(@now)
    source = Repo.get!(ConversationObservation, entry.id)
    assert source.inserted_at == database_time
    assert source.updated_at == database_time
  end

  test "Memory shows original messages only as source provenance for a context record" do
    start_supervised!(
      {Ryker.Slack.Names,
       workspace: "TNOTES",
       workspace_url: "https://example-team.slack.com",
       fetch: fn _ -> {:error, :unavailable} end}
    )

    entry = observe!("visible", "C1", @note)
    # A replay's import time and raw UUID are not the date or substance of the discussion.
    Repo.update_all(from(n in ConversationObservation, where: n.id == ^entry.id),
      set: [note: %{@note | "summary" => @note["summary"] <> " Source: message #{entry.id}."}]
    )

    summary = summary!(LearningSources.for_entry(entry))

    view =
      ConversationMemory.project(%{
        "kind" => "sources",
        "related_to" => "context:#{summary.id}"
      })

    [item] = view.items
    assert item.at == @now
    assert item.text == @note["summary"]
    html = LearnedPage.html(view, "test-secret") |> IO.iodata_to_binary()
    assert html =~ "draft-ai-suggestions"
    # The messages are a sub-page, titled by the record they support.
    assert LearnedPage.heading(view).title == ~s(Messages behind "Retained conversation context")
    assert html =~ "Open message"
    assert html =~ "name=\"q\""
    refute html =~ "Source excerpts"
  end

  test "memory resolves bare people references without corrupting mentions, code or links" do
    # Model summaries mix bare attribution IDs with already-formatted source content.
    text =
      "U0TENANTUS3 and <@U0TENANTUS3> kept `U0TENANTUS3`.\n\n```U0TENANTUS3```\n\n[record](https://example.test/U0TENANTUS3)"

    entry = observe!("formatting", "C1", %{@note | "summary" => text})
    summary = summary!(LearningSources.for_entry(entry))

    html =
      ConversationMemory.project(%{
        "kind" => "sources",
        "related_to" => "context:#{summary.id}"
      })
      |> LearnedPage.html("test-secret")
      |> IO.iodata_to_binary()

    # Both become the person, linked to their profile.
    assert length(Regex.scan(~r/class="kit-person slack-mention"/, html)) == 2
    assert html =~ "<code>U0TENANTUS3</code>"
    assert html =~ ~s(<pre class="md-code"><code>U0TENANTUS3</code></pre>)
    assert html =~ "href=\"https://example.test/U0TENANTUS3\""
    refute html =~ "&lt;@"
  end

  test "memory expiry is the configured retention horizon, not the original message date" do
    Config.put_override(:retention, %{conversation_memory_seconds: 7_776_000})
    entry = observe!("expiry", "C1", @note)
    saved = Repo.get!(ConversationObservation, entry.id)
    [item] = ConversationMemory.present([saved])
    assert item.expires_at == DateTime.add(saved.updated_at, 7_776_000)
    assert Components.timestamp(item.expires_at)
    Config.put_override(:retention, nil)
    [item] = ConversationMemory.present([saved])
    assert item.expires_at == nil
  end

  for channel <- ["CSOURCE", "CTARGET"], boundary <- [:restored, :completed] do
    test "#{boundary} routing rejects frozen notes after #{channel} access changes" do
      # A persisted prompt must not carry formerly-public notes through retry or commit.
      joined!("TNOTES", "CSOURCE")
      joined!("TNOTES", "CTARGET")
      observe!("learn-first", "CSOURCE", @note)
      target = input!("route-later", "CTARGET")
      {:ok, %{lease_ref: lease}} = Inbox.claim_next("privacy-test", @now, 300)

      {:ok, context} =
        Admission.context(Inbox.ref(target),
          now: @now,
          lease_ref: lease,
          continuation_window: 1_800,
          history_window: 604_800,
          candidate_limit: 20
        )

      assert length(context.observations) == 1
      {:ok, _} = Inbox.bind_context(Inbox.ref(target), lease, Context.snapshot(context))

      candidate =
        Jason.encode!(%{
          "action" => "ignore",
          "episode_ref" => nil,
          "messages" => nil,
          "reactions" => nil,
          "relation" => "unrelated",
          "repository" => nil,
          "repository_source" => nil,
          "reason" => "No response needed.",
          "work_class" => nil
        })

      {:ok, fake} = FakeAPI.start_link([candidate])

      revoke = fn ->
        Repo.update_all(from(m in ChannelMembership, where: m.channel_ref == ^unquote(channel)),
          set: [private: true]
        )

        :ok
      end

      # The completed boundary revokes access once Coop has accepted the answer
      # and before the decision is saved: routing reads the clock as it records
      # the finished turn. Routing saves before it closes the session, so the
      # close is no longer between the answer and the save.
      options = [
        api: FakeAPI,
        client: fake,
        lease_ref: lease,
        max_polls: 10,
        now: fn ->
          if unquote(boundary) == :completed and FakeAPI.state(fake).validations != [],
            do: revoke.()

          @now
        end,
        policy: "admission-read-only",
        policy_digest: String.duplicate("a", 64),
        renew_lease: fn -> :ok end,
        sleep: fn _ -> :ok end
      ]

      if unquote(boundary) == :restored, do: revoke.()

      assert {:error,
              {:admission_generation_spent,
               {:admission_rejected, :context_stale, {Ryker.Admission, :routing_observations}, _}}} =
               Executor.run(Inbox.ref(target), options)

      assert {:ok, %{status: :pending, decision_ref: nil}} = Inbox.fetch(Inbox.ref(target))

      assert FakeAPI.state(fake).submit_count ==
               if(unquote(boundary) == :restored, do: 0, else: 1)

      assert Repo.aggregate(Episode, :count) == 0
    end
  end

  test "silent shadow observations are recalled by later live work and frozen routing" do
    joined!("TNOTES", "C1")
    first = observe!("first", "C1", @note, mode: :shadow)

    next =
      input!("next", "C1",
        text: "Why are we keeping draft-ai-suggestions?",
        message_ref: "1787832000.000101"
      )

    context = context!(next)
    assert [%{"summary" => summary}] = context.observations
    assert summary == @note["summary"]
    # Routing reads who noted what and when; the frozen snapshot keeps the rest.
    assert [%{"summary" => ^summary} = note] =
             Prompt.build(context)["context"]["conversation_observations"]

    refute Map.has_key?(note, "source_read")
    refute Map.has_key?(note, "source_ref")
    assert {:ok, restored} = Context.restore(Context.snapshot(context), context.input, next, %{})
    assert restored.observations == context.observations

    destination = destination(next)

    assert [%{"source_input_id" => source}] =
             Continuity.model_context(destination, "tenant-infra", [next.content["text"]])[
               "observations"
             ]

    assert source == first.id
    page = MemorySearchPage.first("draft-ai", "current_channel")

    assert {:ok, [%{"topics" => [], "summary" => @message}]} =
             Repo.transaction(fn ->
               MemoryPages.read(
                 page,
                 10,
                 &Observations.search_page(destination, "tenant-infra", &1)
               )
             end)
  end

  # Routing used a separate recent-notes selector, so filtering Work alone still
  # paid to inject unrelated history before deciding whether the request needed work.
  test "routing excludes unrelated original messages and keeps relevant notes bounded" do
    joined!("TNOTES", "C1")

    for index <- 1..7 do
      observe!("routing-note-#{index}", "C1", @note,
        message_ref: "1787832000.#{String.pad_leading(to_string(index), 6, "0")}"
      )
    end

    unrelated = input!("routing-build", "C1", text: "Build succeeded")
    assert context!(unrelated).observations == []

    related = input!("routing-recall", "C1", text: "Why are we keeping draft-ai-suggestions?")
    context = context!(related)
    assert length(context.observations) == 5
    assert Enum.all?(context.observations, &(&1["summary"] == @message))

    assert {:ok, restored} =
             Context.restore(Context.snapshot(context), context.input, related, %{})

    assert restored.observations == context.observations
  end

  test "silent notes outlive operational records and expire at the memory horizon" do
    # Learning must not disappear when the much shorter execution-detail retention runs.
    entry = observe!("memory-retention", "C1", @note)
    old = DateTime.add(DateTime.utc_now(), -2 * 86_400, :second)
    Repo.update_all(ConversationObservation, set: [updated_at: old])

    settings = %{
      operational_data_seconds: 86_400,
      closed_work_seconds: 86_400,
      episode_history_seconds: 86_400,
      audit_data_seconds: 86_400,
      conversation_memory_seconds: 90 * 86_400,
      routing_examples_enabled: false,
      routing_examples_seconds: 365 * 86_400,
      work_examples_enabled: false,
      work_examples_seconds: 365 * 86_400
    }

    assert {:ok, _} = Data.prune(settings)
    assert [_] = Observations.context(entry, nil)

    Repo.update_all(ConversationObservation,
      set: [updated_at: DateTime.add(old, -90 * 86_400, :second)]
    )

    assert {:ok, _} = Data.prune(settings)
    assert Observations.context(entry, nil) == []
  end

  test "source provenance searches all retained sources before paging" do
    # A decision must remain discoverable after newer chat pushes it off the first page.
    entries =
      for n <- 1..32 do
        observe!("page-#{n}", "C1", %{@note | "summary" => "Decision #{n}"},
          message_ref: "1787832000.#{String.pad_leading(to_string(n), 6, "0")}"
        )
      end

    observe!("unrelated", "C1", %{@note | "summary" => "Not part of this context"},
      message_ref: "1787832000.999999"
    )

    summary = summary!(Enum.flat_map(entries, &LearningSources.for_entry/1))
    parent = "context:#{summary.id}"
    first = ConversationMemory.project(%{"kind" => "sources", "related_to" => parent})
    assert first.total == 32
    assert length(first.items) == 30
    assert first.pages == 2

    filtered =
      ConversationMemory.project(%{
        "kind" => "sources",
        "related_to" => parent,
        "q" => "Decision 32",
        "page" => "99"
      })

    assert [%{text: "Decision 32"}] = filtered.items
    assert filtered.page == 1

    assert %{page: 1, q: ""} =
             ConversationMemory.project(%{"page" => [], "q" => %{}})
  end

  test "cross-channel recall requires public source and destination membership in the same workspace" do
    for channel <- ~w(C1 C2 CPRIVATE CSHARED) do
      joined!("TNOTES", channel, channel == "CPRIVATE", channel == "CSHARED")
    end

    for channel <- ~w(C1 CPRIVATE CSHARED CUNKNOWN) do
      observe!(channel, channel, %{@note | "summary" => "#{channel} #{@note["summary"]}"})
    end

    target = input!("target", "C2")
    assert [public] = Observations.context(target, "tenant-infra")
    assert public["conversation_ref"] == "slack:TNOTES:C1"

    Repo.update_all(from(m in ChannelMembership, where: m.channel_ref == "C1"),
      set: [status: :left, left_at: @now]
    )

    assert Observations.context(target, "tenant-infra") == []
    private_target = input!("private-target", "CPRIVATE", message_ref: "1787832000.000101")
    assert [private] = Observations.context(private_target, "tenant-infra")
    assert private["conversation_ref"] == "slack:TNOTES:CPRIVATE"
    another_workspace = %{target | destination_conversation_ref: "slack:OTHER:C2"}
    assert Observations.context(another_workspace, "tenant-infra") == []
  end

  # The token-cost plan's selection outcome (2026-09-30): "irrelevant recent chatter loses to
  # applicable older knowledge". A briefing carried the sixteen most recent notes of the
  # conversation whatever the request was about, so the one note about the host a person asked
  # after was cut by chatter written later.
  test "a note about what the request names outranks more recent chatter" do
    joined!("TNOTES", "C1")

    for index <- 1..17 do
      observe!(
        "chatter-#{index}",
        "C1",
        %{@note | "summary" => "Lunch plans for Friday, round #{index}"},
        message_ref: "1787832000.#{String.pad_leading(Integer.to_string(index), 6, "0")}"
      )
    end

    about =
      observe!(
        "about-host",
        "C1",
        %{@note | "summary" => "pgsql-prod-01 was failed over to the replica after disk errors"},
        message_ref: "1787830000.000100"
      )

    Repo.update_all(
      from(note in ConversationObservation, where: note.source_input_id == ^about.id),
      set: [occurred_at: DateTime.add(@now, -86_400, :second)]
    )

    target = input!("target-host", "C1", message_ref: "1787832100.000100")
    recent = Observations.context(target, "tenant-infra")
    refute Enum.any?(recent, &(&1["summary"] =~ "pgsql-prod-01"))

    related =
      Observations.related_context(target, "tenant-infra", ["Is pgsql-prod-01 healthy now?"])

    assert [%{"summary" => first}] = related
    assert first =~ "pgsql-prod-01"
    # A build-success briefing received 16 unrelated excerpts after ranking (2026-10-28).
    assert Observations.related_context(target, "tenant-infra", ["Build succeeded"]) == []
  end

  test "edits and deletions replace source notes and a delayed older revision cannot resurrect them" do
    first = observe!("source", "C1", @note)

    updated =
      observe!(
        "edited",
        "C1",
        %{@note | "summary" => "The author has withdrawn the request to keep the service."},
        revision: 2,
        kind: :edit
      )

    assert Repo.aggregate(ConversationObservation, :count) == 1
    assert [note] = Observations.context(updated, nil)
    assert note["summary"] =~ "withdrawn"

    assert Repo.transaction(fn ->
             Observations.record_excerpt_in_transaction(first)
           end) == {:ok, :ok}

    assert Observations.context(updated, nil) == [note]
    deleted = observe!("deleted", "C1", @note, revision: 3, kind: :delete)
    assert Observations.context(deleted, nil) == []
    assert Repo.one!(ConversationObservation).revision == 3
  end

  # Routing read Andrew's #test request of 2026-09-27 back as the note
  # "GAEY4\nuser\nU0C1LCVNF52\n New end-to-end test in AndrewDryga/test: …
  # \ntext\nrich_text_section\nrich_text\nmessage\n<@U0C1LCVNF52> New
  # end-to-end test in AndrewDryga/test: …": every string in the message, its
  # block id, element types and Ryker's user id among them, and its words
  # twice. Two such notes were in the prompt for "And now?" on 2026-09-28.
  test "a conversation note quotes what the message said, never its Slack structure" do
    content =
      "testdata/slack/retained-messages-2026-09-27.json"
      |> File.read!()
      |> Jason.decode!()
      |> get_in(["messages", "end_to_end_test", "content"])

    entry = observe!("end-to-end-test", "C1", @note, content: content)

    assert [%{"summary" => summary}] = Observations.context(entry, nil)
    assert summary == content["text"]
  end

  test "saved routing notes are rejected when destination or source access is revoked" do
    joined!("TNOTES", "CSOURCE")
    joined!("TNOTES", "CTARGET")
    observe!("revoked", "CSOURCE", @note)
    target = input!("later-request", "CTARGET")
    notes = context!(target).observations
    assert length(notes) == 1
    assert Observations.reauthorize(target, nil, notes) == :ok

    Repo.update_all(from(m in ChannelMembership, where: m.channel_ref == "CTARGET"),
      set: [external_shared: true]
    )

    assert Observations.reauthorize(target, nil, notes) ==
             {:error, {:admission_rejected, :context_stale}}

    Repo.update_all(from(m in ChannelMembership, where: m.channel_ref == "CTARGET"),
      set: [external_shared: false]
    )

    Repo.update_all(from(m in ChannelMembership, where: m.channel_ref == "CSOURCE"),
      set: [private: true]
    )

    assert Observations.reauthorize(target, nil, notes) ==
             {:error, {:admission_rejected, :context_stale}}
  end

  test "channel deletion also removes silent notes and neither an old source nor recall restores them" do
    joined!("TNOTES", "C1")
    entry = observe!("delete-channel", "C1", @note)
    Repo.update_all(ChannelMembership, set: [status: :deleted, deleted_at: @now])

    assert Repo.transaction(fn ->
             Continuity.delete_slack_channel_in_transaction("TNOTES", "C1")
           end) == {:ok, :ok}

    assert Repo.aggregate(ConversationObservation, :count) == 0

    assert Repo.transaction(fn -> Observations.record_excerpt_in_transaction(entry) end) ==
             {:ok, :ok}

    assert Observations.context(entry, nil) == []
    assert Repo.aggregate(ConversationObservation, :count) == 0
  end

  test "unaccepted decisions cannot expose even an original source excerpt" do
    entry = input!("pending", "C1")

    assert Observations.record_excerpt_in_transaction(entry) ==
             {:error, :observation_source_not_decided}

    # Receipt custody keeps only a revision fence until classification succeeds.
    assert [%{note: nil, source_result_ref: nil}] = Repo.all(ConversationObservation)
    assert Observations.context(entry, nil) == []
  end

  defp observe!(event, channel, note, options \\ []) do
    # Formatting/cardinality variants are source-text fixtures, not model summaries.
    entry = input!(event, channel, Keyword.put_new(options, :text, note["summary"]))
    context = context!(entry)

    {:ok, decision} =
      Decision.parse(%{
        "action" => "ignore",
        "episode_ref" => nil,
        "messages" => nil,
        "reactions" => nil,
        "relation" => "unrelated",
        "repository" => nil,
        "repository_source" => nil,
        "reason" => "A conversation decision requires no interruption.",
        "work_class" => nil
      })

    {:ok, %{entry: decided}} = Admission.commit(context, decision, "learned:#{event}")
    decided
  end

  defp summary!(dependencies) do
    id = Ecto.UUID.generate()

    state = %{
      "purpose" => "Retained conversation context",
      "situation" => "Context derived from retained source messages."
    }

    Repo.insert!(%ConversationSummary{
      id: id,
      ref: "continuity:#{id}",
      identity_key: CanonicalJSON.digest(id),
      transport: "slack",
      workspace_ref: "slack:TNOTES",
      conversation_ref: "slack:TNOTES:C1",
      visibility: :public,
      state: state,
      state_fingerprint: CanonicalJSON.digest(state),
      source_dependencies: dependencies,
      source_result_ref: "result:#{id}"
    })
  end

  defp input!(event, channel, options \\ []) do
    {:ok, input} =
      Input.new(%{
        actor: %{kind: :user, ref: "U0TENANTUS3"},
        channel_ref: channel,
        workspace_ref: "TNOTES",
        message_ref: Keyword.get(options, :message_ref, "1787832000.000100"),
        thread_ref: nil,
        event_ref: event,
        revision: Keyword.get(options, :revision, 1),
        event_kind: Keyword.get(options, :kind, :message),
        occurred_at: @now,
        content:
          Keyword.get(options, :content, %{"text" => Keyword.get(options, :text, @message)})
      })

    {:ok, %{entry: entry}} =
      Inbox.record(input,
        execution_mode: Keyword.get(options, :mode, :live),
        work_profile: %{
          policy: "test-read-only",
          policy_digest: String.duplicate("a", 64),
          repository_ref: "tenant-infra"
        }
      )

    entry
  end

  defp destination(entry) do
    struct!(
      Episode,
      Map.take(
        Map.from_struct(entry),
        [:destination_transport, :destination_conversation_ref, :destination_thread_ref]
      )
    )
  end

  defp context!(entry) do
    {:ok, context} =
      Admission.context(Inbox.ref(entry),
        now: @now,
        continuation_window: 1_800,
        history_window: 604_800,
        candidate_limit: 20
      )

    context
  end

  defp joined!(workspace, channel, private \\ false, shared \\ false) do
    Repo.insert!(%ChannelMembership{
      id: Ecto.UUID.generate(),
      workspace_ref: workspace,
      channel_ref: channel,
      private: private,
      external_shared: shared,
      generation: 1,
      status: :joined,
      joined_at: @now
    })
  end
end
