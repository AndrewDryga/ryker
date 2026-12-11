defmodule Ryker.AdmissionConcurrencyTest do
  use Ryker.ConcurrencyCase, async: false
  alias Ecto.Adapters.SQL.Sandbox
  alias Ryker.Admission
  alias Ryker.Admission.Decision
  alias Ryker.Episodes
  alias Ryker.Episodes.{Command, Episode, Event}
  alias Ryker.Ingress.{Inbox, Input}
  alias Ryker.Ingress.Inbox.Entry
  alias Ryker.Repo
  alias Ryker.Slack.Input, as: SlackInput

  @now ~U[2026-08-27 12:00:01.000000Z]

  # The gateway crashed recording a second message while routing held the first
  # row and waited for the conversation lock already held by the gateway.
  test "a new receipt can record its predecessor while a decision waits for the conversation" do
    Sandbox.unboxed_run(Repo, fn ->
      input = input!(Ecto.UUID.generate())
      next = %{input!(Ecto.UUID.generate()) | destination: input.destination}
      assert {:ok, %{entry: entry}} = Inbox.record(input)
      assert {:ok, context} = context(entry)

      decision = %Decision{
        action: :ignore,
        episode_ref: nil,
        relation: :unrelated,
        reason: "No reply is needed.",
        repository_source: nil,
        work_class: nil
      }

      parent = self()

      routing =
        unboxed_task(fn ->
          send(parent, {:routing_ready, backend_pid()})

          receive do
            :commit -> Admission.commit(context, decision, "decision:#{entry.id}")
          end
        end)

      try do
        assert_receive {:routing_ready, backend}, 5_000

        assert {:ok, {:ok, %{status: :recorded}}} =
                 Repo.transaction(fn ->
                   :ok = Episodes.ConversationLock.lock(input.destination)
                   send(routing.pid, :commit)
                   await_blocked_by(backend, backend_pid())
                   Inbox.record(next)
                 end)

        assert {:ok, %{status: :applied}} = Task.await(routing)
      after
        stop_tasks([routing])
        ref = input.destination.conversation_ref
        delete_entries!(from(e in Entry, where: e.destination_conversation_ref == ^ref))
      end
    end)
  end

  test "simultaneous model decisions create one episode and one durable decision" do
    Sandbox.unboxed_run(Repo, fn ->
      suffix = Ecto.UUID.generate()
      input = input!(suffix)
      assert {:ok, %{entry: entry}} = Inbox.record(input)
      assert {:ok, context} = context(entry)
      episode_key = "ingress-input:#{entry.id}"

      assert {:ok, decision} =
               Decision.parse(%{
                 "action" => "start_episode",
                 "episode_ref" => nil,
                 "messages" => nil,
                 "reactions" => nil,
                 "relation" => "unrelated",
                 "repository" => nil,
                 "repository_source" => nil,
                 "reason" => "This message asks Ryker to do new work.",
                 "work_class" => "standard"
               })

      parent = self()
      blocker = entry_lock_task(entry.id, parent)
      assert_receive {:entry_locked, blocker_backend}, 5_000

      contenders =
        Enum.map(1..2, fn _index ->
          unboxed_task(fn ->
            send(parent, {:contender_ready, self(), backend_pid()})
            Admission.commit(context, decision, "decision:#{suffix}")
          end)
        end)

      contender_backends =
        Enum.map(contenders, fn contender ->
          contender_pid = contender.pid
          assert_receive {:contender_ready, ^contender_pid, backend}, 5_000
          backend
        end)

      try do
        Enum.each(contender_backends, fn contender_backend ->
          possible_blockers = [
            blocker_backend | List.delete(contender_backends, contender_backend)
          ]

          await_blocked_by_any(contender_backend, possible_blockers)
        end)

        send(blocker.pid, :release)

        results = Enum.map(contenders, &Task.await(&1, 5_000))

        assert Enum.sort(Enum.map(results, fn {:ok, result} -> result.status end)) == [
                 :applied,
                 :duplicate
               ]

        assert [stored] = Repo.all(from(inbox in Entry, where: inbox.id == ^entry.id))
        assert stored.status == :decided
        assert stored.decision_action == :start_episode

        assert [%{id: episode_id}] =
                 Repo.all(from(episode in Episode, where: episode.key == ^episode_key))

        assert Repo.aggregate(
                 from(event in Event, where: event.episode_id == ^episode_id),
                 :count
               ) ==
                 1
      after
        send(blocker.pid, :release)
        stop_tasks([blocker | contenders])

        delete_entries!(from(inbox in Entry, where: inbox.id == ^entry.id))

        case Repo.one(from(episode in Episode, where: episode.key == ^episode_key)) do
          nil -> :ok
          episode -> Repo.delete_all(from(event in Event, where: event.episode_id == ^episode.id))
        end

        Repo.delete_all(from(episode in Episode, where: episode.key == ^episode_key))
      end
    end)
  end

  test "context and concurrent input admission observe one coherent ordering" do
    # A source update can land while classification waits for the conversation
    # lock. Mixing before/after reads could make a stale context look current
    # and split one conversation into two episodes.
    Sandbox.unboxed_run(Repo, fn ->
      suffix = Ecto.UUID.generate()
      input = input!(suffix)
      assert {:ok, %{entry: entry}} = Inbox.record(input)
      parent = self()
      blocker = conversation_lock_task(input, parent)
      assert_receive {:conversation_locked, blocker_backend}, 5_000

      context_task =
        unboxed_task(fn ->
          send(parent, {:context_ready, self(), backend_pid()})
          context(entry)
        end)

      context_pid = context_task.pid
      assert_receive {:context_ready, ^context_pid, context_backend}, 5_000

      episode_id = Ecto.UUID.generate()
      episode_key = "context-snapshot:#{episode_id}"

      creator =
        unboxed_task(fn ->
          send(parent, {:creator_ready, self(), backend_pid()})

          Episodes.apply(%Command.AdmitInput{
            actor_ref: Input.actor_ref(input),
            destination: input.destination,
            episode_id: episode_id,
            episode_key: episode_key,
            linked_episode_id: nil,
            native_input_id: "snapshot-source:#{episode_id}",
            occurred_at: DateTime.add(@now, -1, :second),
            payload: Input.document(input),
            revision: 1,
            turn_ref: "snapshot-turn:#{episode_id}"
          })
        end)

      creator_pid = creator.pid
      assert_receive {:creator_ready, ^creator_pid, creator_backend}, 5_000

      try do
        await_blocked_by(context_backend, blocker_backend)
        await_blocked_by(creator_backend, blocker_backend)

        send(blocker.pid, :release)
        assert {:ok, context} = Task.await(context_task, 5_000)
        assert {:ok, _transition} = Task.await(creator, 5_000)

        candidate_ids = Enum.map(context.candidates, & &1.episode.id)
        assert context.conversation_episode_count in [0, 1]
        assert length(candidate_ids) == context.conversation_episode_count

        if context.conversation_episode_count == 0 do
          assert {:ok, decision} =
                   Decision.parse(%{
                     "action" => "start_episode",
                     "episode_ref" => nil,
                     "messages" => nil,
                     "reactions" => nil,
                     "relation" => "unrelated",
                     "repository" => nil,
                     "repository_source" => nil,
                     "reason" => "The frozen snapshot offered no existing work.",
                     "work_class" => "standard"
                   })

          assert {:error, {:admission_rejected, :context_stale, _, _}} =
                   Admission.commit(context, decision, "decision:#{suffix}")
        else
          assert candidate_ids == [episode_id]
        end
      after
        send(blocker.pid, :release)
        stop_tasks([blocker, context_task, creator])
        delete_entries!(from(inbox in Entry, where: inbox.id == ^entry.id))

        Repo.delete_all(from(event in Event, where: event.episode_id == ^episode_id))
        Repo.delete_all(from(episode in Episode, where: episode.id == ^episode_id))
      end
    end)
  end

  test "every admitted input waits for the conversation routing lock" do
    # An input admitted outside the model-admission path can reopen work while
    # a routing decision is committing. Both paths must use the same short
    # conversation lock or one lifecycle can split into two episodes.
    Sandbox.unboxed_run(Repo, fn ->
      suffix = Ecto.UUID.generate()
      input = input!(suffix)
      episode_id = Ecto.UUID.generate()
      episode_key = "conversation-lock:#{episode_id}"
      parent = self()
      blocker = conversation_lock_task(input, parent)
      assert_receive {:conversation_locked, blocker_backend}, 5_000

      admitted =
        unboxed_task(fn ->
          send(parent, {:admit_started, self(), backend_pid()})

          Episodes.apply(%Command.AdmitInput{
            actor_ref: Input.actor_ref(input),
            destination: input.destination,
            episode_id: episode_id,
            episode_key: episode_key,
            linked_episode_id: nil,
            native_input_id: input.native_input_id,
            occurred_at: input.occurred_at,
            payload: Input.document(input),
            revision: input.revision,
            turn_ref: "turn-conversation-lock:#{episode_id}"
          })
        end)

      admitted_pid = admitted.pid
      assert_receive {:admit_started, ^admitted_pid, admitted_backend}, 5_000

      try do
        await_blocked_by(admitted_backend, blocker_backend)
        send(blocker.pid, :release)
        assert {:ok, _transition} = Task.await(admitted, 5_000)
      after
        send(blocker.pid, :release)
        stop_tasks([blocker, admitted])
        Repo.delete_all(from(event in Event, where: event.episode_id == ^episode_id))
        Repo.delete_all(from(episode in Episode, where: episode.id == ^episode_id))
      end
    end)
  end

  test "a concurrent episode reopen is serialized before new work can be created" do
    Sandbox.unboxed_run(Repo, fn ->
      suffix = Ecto.UUID.generate()
      input = input!(suffix)
      old_id = Ecto.UUID.generate()
      old_key = "reopen-serialization:#{old_id}"
      old_turn = "turn-old:#{old_id}"

      assert {:ok, _admitted} =
               Episodes.apply(%Command.AdmitInput{
                 actor_ref: Input.actor_ref(input),
                 destination: input.destination,
                 episode_id: old_id,
                 episode_key: old_key,
                 linked_episode_id: nil,
                 native_input_id: "old-source:#{old_id}",
                 occurred_at: DateTime.add(@now, -120, :second),
                 payload: Input.document(input),
                 revision: 1,
                 turn_ref: old_turn
               })

      assert {:ok, _completed} =
               Episodes.apply(%Command.AcceptResult{
                 decision_reason: "The earlier work completed.",
                 delivery: :none,
                 delivery_ref: nil,
                 episode_key: old_key,
                 expected_turn_ref: old_turn,
                 next_turn_ref: nil,
                 occurred_at: DateTime.add(@now, -119, :second),
                 result_ref: "result-old:#{old_id}"
               })

      assert {:ok, %{entry: entry}} = Inbox.record(input)
      assert {:ok, context} = context(entry)
      candidate = Enum.find(context.candidates, &(&1.episode.id == old_id))

      assert {:ok, decision} =
               Decision.parse(%{
                 "action" => "start_episode",
                 "episode_ref" => candidate.ref,
                 "messages" => nil,
                 "reactions" => nil,
                 "relation" => "history_only",
                 "repository" => nil,
                 "repository_source" => nil,
                 "reason" => "This appears to be new work with relevant history.",
                 "work_class" => "standard"
               })

      parent = self()
      blocker = episode_lock_task(old_id, parent)
      assert_receive {:episode_locked, blocker_backend}, 5_000

      reopener =
        unboxed_task(fn ->
          send(parent, {:reopen_started, self(), backend_pid()})

          Episodes.apply(%Command.AdmitInput{
            actor_ref: Input.actor_ref(input),
            destination: input.destination,
            episode_id: old_id,
            episode_key: old_key,
            linked_episode_id: nil,
            native_input_id: "reopen-source:#{old_id}",
            occurred_at: DateTime.add(@now, -1, :second),
            payload: Input.document(input),
            revision: 1,
            turn_ref: "turn-reopen:#{old_id}"
          })
        end)

      reopener_pid = reopener.pid
      assert_receive {:reopen_started, ^reopener_pid, reopener_backend}, 5_000
      await_blocked_by(reopener_backend, blocker_backend)

      commit =
        unboxed_task(fn ->
          send(parent, {:commit_started, self(), backend_pid()})
          Admission.commit(context, decision, "decision-reopen-serialization")
        end)

      commit_pid = commit.pid
      assert_receive {:commit_started, ^commit_pid, commit_backend}, 5_000

      try do
        await_blocked_by(commit_backend, reopener_backend)
        send(blocker.pid, :release)
        assert {:ok, _transition} = Task.await(reopener, 5_000)

        assert {:error, {:admission_rejected, :context_stale, _, _}} =
                 Task.await(commit, 5_000)

        assert Ryker.Inspectors.episode("ingress-input:#{entry.id}") == nil
      after
        send(blocker.pid, :release)
        stop_tasks([blocker, reopener, commit])
        delete_entries!(from(inbox in Entry, where: inbox.id == ^entry.id))

        case Repo.one(
               from(episode in Episode, where: episode.key == ^"ingress-input:#{entry.id}")
             ) do
          nil ->
            :ok

          episode ->
            Repo.delete_all(from(event in Event, where: event.episode_id == ^episode.id))
            Repo.delete_all(from(row in Episode, where: row.id == ^episode.id))
        end

        Repo.delete_all(from(event in Event, where: event.episode_id == ^old_id))
        Repo.delete_all(from(episode in Episode, where: episode.id == ^old_id))
      end
    end)
  end

  test "two conversations reporting one trusted occurrence leave one active owner" do
    # Conversation locks cannot fence an occurrence reported in two places:
    # each admission takes a different lock, sees an empty candidate set, and
    # creates its own active work for the same pull request. The scoped claim
    # is the only fence, so it has to hold under real PostgreSQL scheduling.
    Sandbox.unboxed_run(Repo, fn ->
      item = "github:pull:#{System.unique_integer([:positive])}"
      entries = Enum.map(["devops", "alerts"], &record_github!(item, &1))

      contexts =
        Enum.map(entries, fn entry ->
          {:ok, context} = context(entry)
          context
        end)

      assert Enum.all?(contexts, &(&1.candidates == []))

      assert {:ok, decision} =
               Decision.parse(%{
                 "action" => "start_episode",
                 "episode_ref" => nil,
                 "messages" => nil,
                 "reactions" => nil,
                 "relation" => "unrelated",
                 "reason" => "This pull request needs a review.",
                 "repository" => nil,
                 "repository_source" => nil,
                 "work_class" => "standard"
               })

      parent = self()

      contenders =
        Enum.map(contexts, fn context ->
          unboxed_task(fn ->
            send(parent, {:contender_ready, self()})
            Admission.commit(context, decision, "occurrence:#{context.input_entry.id}")
          end)
        end)

      Enum.each(contenders, fn contender ->
        pid = contender.pid
        assert_receive {:contender_ready, ^pid}, 5_000
      end)

      try do
        results = Enum.map(contenders, &Task.await(&1, 10_000))

        assert [{:ok, %{status: :applied}}] = Enum.filter(results, &match?({:ok, _}, &1))

        assert [{:error, {:admission_rejected, :occurrence_claimed, details}}] =
                 Enum.filter(results, &match?({:error, _}, &1))

        winner =
          Enum.find_value(results, fn
            {:ok, result} -> result.episode
            _rejected -> nil
          end)

        assert details[:owner_episode_id] == winner.id

        # The loser keeps its input: nothing was decided, so the next attempt
        # classifies it again against a context that now contains the winner.
        assert Repo.aggregate(
                 from(entry in Entry,
                   where: entry.id in ^Enum.map(entries, & &1.id) and entry.status == :pending
                 ),
                 :count
               ) == 1
      after
        stop_tasks(contenders)
        ids = Enum.map(entries, & &1.id)

        episodes =
          Repo.all(
            from(episode in Episode,
              where: episode.key in ^Enum.map(ids, &"ingress-input:#{&1}"),
              select: episode.id
            )
          )

        delete_entries!(from(inbox in Entry, where: inbox.id in ^ids))
        Repo.delete_all(from(event in Event, where: event.episode_id in ^episodes))
        Repo.delete_all(from(episode in Episode, where: episode.id in ^episodes))
      end
    end)
  end

  defp entry_lock_task(entry_id, parent) do
    unboxed_task(fn ->
      Repo.transaction(fn ->
        Repo.one!(from(entry in Entry, where: entry.id == ^entry_id, lock: "FOR UPDATE"))
        send(parent, {:entry_locked, backend_pid()})

        receive do
          :release -> :ok
        end
      end)
    end)
  end

  defp conversation_lock_task(input, parent) do
    conversation_ref = input.destination.conversation_ref

    unboxed_task(fn ->
      Repo.transaction(fn ->
        Repo.query!(
          "SELECT pg_advisory_xact_lock(hashtextextended($1, 0))",
          ["ingress-admission:#{input.destination.transport}:#{conversation_ref}"]
        )

        send(parent, {:conversation_locked, backend_pid()})

        receive do
          :release -> :ok
        end
      end)
    end)
  end

  defp episode_lock_task(episode_id, parent) do
    unboxed_task(fn ->
      Repo.transaction(fn ->
        Repo.one!(from(row in Episode, where: row.id == ^episode_id, lock: "FOR UPDATE"))

        send(parent, {:episode_locked, backend_pid()})

        receive do
          :release -> :ok
        end
      end)
    end)
  end

  defp context(entry) do
    Admission.context(Inbox.ref(entry),
      now: @now,
      continuation_window: 1_800,
      history_window: 2_592_000,
      candidate_limit: 8
    )
  end

  defp record_github!(item, binding) do
    unique = System.unique_integer([:positive])

    assert {:ok, input} =
             Input.new(%{
               actor: %{kind: :user, ref: "octocat"},
               content: %{"text" => "Please review #{item}."},
               destination: %{
                 conversation_ref: "github:#{binding}:repository:#{unique}",
                 thread_ref: item,
                 transport: "github"
               },
               event_kind: :message,
               event_ref: "gh-event-#{unique}",
               native_input_id: "github:#{binding}:comment:#{unique}",
               occurred_at: @now,
               occurred_at_source: :source,
               revision: 1,
               source: %{kind: "github", ref: "eval"},
               source_capabilities: %{},
               source_item_ref: item
             })

    assert {:ok, %{entry: entry}} = Inbox.record(input)
    entry
  end

  defp input!(suffix) do
    assert {:ok, input} =
             SlackInput.new(%{
               actor: %{kind: :user, ref: "U123"},
               channel_ref: "C#{String.replace(suffix, "-", "")}",
               content: %{"text" => "Please handle this once."},
               event_kind: :message,
               event_ref: "Ev-#{suffix}",
               message_ref: "1787832000.#{String.slice(suffix, 0, 6)}",
               occurred_at: ~U[2026-08-27 12:00:00.000000Z],
               revision: 1,
               thread_ref: nil,
               workspace_ref: "T123"
             })

    input
  end
end
