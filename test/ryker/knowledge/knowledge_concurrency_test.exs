defmodule Ryker.Knowledge.KnowledgeConcurrencyTest do
  use Ryker.ConcurrencyCase, async: false
  alias Ecto.Adapters.SQL.Sandbox
  alias Ryker.Episodes.Episode
  alias Ryker.Fixtures.Knowledge, as: KnowledgeFixtures
  alias Ryker.Fixtures.Learning, as: LearningFixtures
  alias Ryker.Ingress.Inbox.Entry
  alias Ryker.Ingress.RecallText
  alias Ryker.Inspectors
  alias Ryker.Knowledge
  alias Ryker.Knowledge.ConversationKnowledge
  alias Ryker.Knowledge.KnowledgeRevision
  alias Ryker.Knowledge.KnowledgeSource
  alias Ryker.Learning
  alias Ryker.Learning.ConversationObservation
  alias Ryker.Learning.LearningRun
  alias Ryker.Learning.LearningSources
  alias Ryker.Repo
  alias Ryker.Slack.ChannelMembership

  @policy %{policy: "recorded-read-only-policy", policy_digest: String.duplicate("a", 64)}

  test "simultaneous differently named creates must reconsider the winner in the same scope" do
    # The replay produced one memory per message about the same subject. A
    # different proposed key cannot bypass matching while another create commits.
    # These are constructed host-contract results using retained alert text,
    # not a claim that either candidate was captured from a model.
    Sandbox.unboxed_run(Repo, fn ->
      [first_entry, second_entry] = entries = LearningFixtures.inputs!()
      assert {:ok, first_run} = Learning.prepare([first_entry.id], @policy)
      assert {:ok, second_run} = Learning.prepare([second_entry.id], @policy)
      assert first_run.knowledge == []
      assert second_run.knowledge == []
      parent = self()

      first =
        unboxed_task(fn ->
          Repo.transaction(fn ->
            :ok = Knowledge.lock_scope_in_transaction(first_entry, first_entry.repository_ref)
            send(parent, {:create_locked, backend_pid()})

            receive do
              :commit_create ->
                LearningFixtures.accept(
                  first_run.id,
                  create_result(first_entry, "first-name"),
                  %{}
                )
            end
          end)
        end)

      assert_receive {:create_locked, first_backend}, 5000

      second =
        unboxed_task(fn ->
          send(parent, {:competing_create, backend_pid()})

          LearningFixtures.accept(
            second_run.id,
            create_result(second_entry, "different-name"),
            %{}
          )
        end)

      try do
        assert_receive {:competing_create, second_backend}, 5000
        await_blocked_by(second_backend, first_backend)
        send(first.pid, :commit_create)
        assert {:ok, {:ok, %{status: :applied}}} = Task.await(first)
        assert Task.await(second) == {:error, :learning_match_required}

        assert [head] = Knowledge.context(first_entry, first_entry.repository_ref)
        assert head["topic_key"] == "first-name"
        rejected = Repo.get!(LearningRun, second_run.id)
        assert rejected.status == :rejected
        assert rejected.match_refs == [head["source_ref"]]
        assert length(Inspectors.knowledge_history(head["source_ref"])) == 1
        assert {:ok, retried} = Learning.prepare([second_entry.id], @policy)
        assert retried.knowledge == [head]
      after
        stop_tasks([first, second])
        cleanup_learning(entries)
      end
    end)
  end

  for count <- [8, 9] do
    test "#{count} known subjects sharing an anchor preserve the matching boundary" do
      # Generic anchors are not unique identities: one allocation may support
      # several topics. Structural cardinality setup repeats the retained alert,
      # without pretending these are distinct captured model judgments.
      Sandbox.unboxed_run(Repo, fn ->
        [first, second] = entries = LearningFixtures.inputs!()

        try do
          for n <- 1..unquote(count) do
            proposal = create_proposal(first, "known-subject-#{n}")

            assert Repo.transaction(fn ->
                     KnowledgeFixtures.record_topic(
                       first,
                       Map.drop(proposal, ~w(action source_input_ids)),
                       []
                     )
                   end) == {:ok, :ok}
          end

          assert {:ok, run} = Learning.prepare([second.id], @policy)
          assert length(run.knowledge) == 8
          result = LearningFixtures.accept(run.id, create_result(second, "another-subject"), %{})

          if unquote(count) == 9 do
            assert result == {:error, :knowledge_match_ambiguous}
            assert Repo.get!(LearningRun, run.id).error_code == "knowledge_match_ambiguous"
            assert Repo.aggregate(ConversationKnowledge, :count) == 9
            assert Repo.aggregate(KnowledgeRevision, :count) == 9
          else
            # The model has seen all eight alternatives, so a distinct subject
            # is still permitted. The host must not make an anchor a unique key.
            assert {:ok, %{status: :applied}} = result
            assert Repo.aggregate(ConversationKnowledge, :count) == 9
            assert Repo.aggregate(KnowledgeRevision, :count) == 9
          end
        after
          cleanup_learning(entries)
        end
      end)
    end
  end

  defp create_result(entry, key) do
    Jason.encode!(%{
      "updates" => [create_proposal(entry, key)],
      "reason" => "Host-contract matching boundary over a retained alert."
    })
  end

  defp create_proposal(entry, key),
    do: %{
      "action" => "create",
      "source_input_ids" => [entry.id],
      "topic_key" => key,
      "title" => "Website HAProxy memory limit",
      "summary" => entry.content |> RecallText.from() |> String.slice(0, 1200),
      "topics" => ["website", "haproxy-edge", "Host OOM kills"],
      "anchors" => ["7abc3462-415e-4c6a-8688-c6a0778fe5bc"],
      "target_ref" => nil,
      "expected_version" => 0
    }

  defp cleanup_learning(entries) do
    ids = Enum.map(entries, & &1.id)

    run_ids =
      Repo.all(
        from(r in LearningRun,
          where:
            fragment(
              "EXISTS (SELECT 1 FROM jsonb_array_elements(?::jsonb) i WHERE i->>'source_input_id' = ANY(?::text[]))",
              r.inputs,
              ^ids
            ),
          select: r.id
        )
      )

    Repo.delete_all(from(s in Ryker.Work.Session, where: s.learning_run_id in ^run_ids))
    Repo.delete_all(from(r in LearningRun, where: r.id in ^run_ids))
    Repo.delete_all(from(k in ConversationKnowledge, where: k.source_input_id in ^ids))
    Repo.delete_all(from(o in ConversationObservation, where: o.source_input_id in ^ids))
    Repo.delete_all(from(e in Entry, where: e.id in ^ids))
    Repo.delete_all(from(e in Ryker.Episodes.Event, where: e.episode_id in ^ids))
    Repo.delete_all(from(e in Episode, where: e.id in ^ids))
  end

  # Two learning polls timed out asking for an exclusive lock on a topic
  # they only needed to read. A judgment changing it must still wait.
  test "a learning poll can share a topic with another reader while updates serialize" do
    Sandbox.unboxed_run(Repo, fn ->
      [first, second] = entries = LearningFixtures.inputs!()
      clean_up_on_exit(fn -> cleanup_learning(entries) end)
      assert {:ok, initial} = Learning.prepare([first.id], @policy)
      assert {:ok, _} = LearningFixtures.accept(initial.id, create_result(first, "website"), %{})
      assert {:ok, run} = Learning.prepare([second.id], @policy)
      assert [topic] = run.knowledge
      ids = Enum.map(entries, & &1.id)
      assert {:ok, other} = Learning.prepare(ids, @policy)
      update = Map.merge(proposal(topic), %{"action" => "update", "source_input_ids" => ids})
      result = Jason.encode!(%{"updates" => [update], "reason" => "Update the alert lifecycle."})
      parent = self()

      poll =
        unboxed_task(fn ->
          send(parent, {:poll, backend_pid()})
          receive do: (:authorize -> Learning.authorize(run.id))
        end)

      writer =
        unboxed_task(fn ->
          send(parent, {:writer, backend_pid()})
          receive do: (:update -> LearningFixtures.accept(other.id, result, %{}))
        end)

      try do
        assert_receive {:poll, poll_backend}, 5_000
        assert_receive {:writer, writer_backend}, 5_000

        assert Repo.transaction(fn ->
                 :ok = Knowledge.still_current(second, second.repository_ref, run.knowledge)
                 reader_backend = backend_pid()
                 send(poll.pid, :authorize)

                 assert await_finished_or_blocked(poll, poll_backend, reader_backend) ==
                          :finished

                 assert Task.await(poll) == {:ok, run}
                 send(writer.pid, :update)
                 await_blocked_by(writer_backend, reader_backend)
               end) == {:ok, :ok}

        assert {:ok, %{status: :applied}} = Task.await(writer)
        assert Learning.authorize(run.id) == {:error, :learning_context_stale}
      after
        stop_tasks([poll, writer])
      end
    end)
  end

  test "cross-channel updates serialize instead of deadlocking shared recall lock upgrades" do
    # Both classifiers were offered both public topics, then each updated its own.
    Sandbox.unboxed_run(Repo, fn ->
      workspace = "TKUPDATE#{System.unique_integer([:positive])}"

      destinations =
        Enum.map(["CA", "CB"], fn channel ->
          Repo.insert!(%ChannelMembership{
            id: Ecto.UUID.generate(),
            workspace_ref: workspace,
            channel_ref: channel,
            private: false,
            external_shared: false,
            generation: 1,
            status: :joined,
            joined_at: DateTime.utc_now()
          })

          %Episode{
            destination_transport: "slack",
            destination_conversation_ref: "slack:#{workspace}:#{channel}"
          }
        end)

      [{entry_a, item_a}, {entry_b, item_b}] =
        Enum.map(destinations, fn destination ->
          {entry, _} = KnowledgeFixtures.learn!(destination)
          item = Enum.find(Knowledge.context(destination, nil), & &1["can_update"])
          {entry, item}
        end)

      offered_a = Knowledge.context(entry_a, nil)
      offered_b = Knowledge.context(entry_b, nil)
      assert length(offered_a) == 2
      parent = self()

      first =
        unboxed_task(fn ->
          safely_update(fn ->
            :ok = Knowledge.still_current_for_update(entry_a, nil, offered_a)
            send(parent, {:first_locked, backend_pid()})

            receive do: (:update ->
                           Ryker.Fixtures.Knowledge.record_topic(
                             entry_a,
                             proposal(item_a),
                             offered_a
                           ))
          end)
        end)

      assert_receive {:first_locked, first_backend}, 5000

      second =
        unboxed_task(fn ->
          safely_update(fn ->
            send(parent, {:second_started, backend_pid()})

            with :ok <- Knowledge.still_current_for_update(entry_b, nil, offered_b) do
              Ryker.Fixtures.Knowledge.record_topic(entry_b, proposal(item_b), offered_b)
            end
          end)
        end)

      try do
        assert_receive {:second_started, second_backend}, 5000
        await_blocked_by(second_backend, first_backend)
        send(first.pid, :update)
        results = [Task.await(first), Task.await(second)]

        assert Enum.sort(results) ==
                 Enum.sort([{:ok, :ok}, {:ok, {:error, {:admission_rejected, :context_stale}}}])
      after
        stop_tasks([first, second])
        scope = "slack:#{workspace}"
        Repo.delete_all(from(k in ConversationKnowledge, where: k.workspace_ref == ^scope))
        Repo.delete_all(from(o in ConversationObservation, where: o.workspace_ref == ^scope))
        Repo.delete_all(from(m in ChannelMembership, where: m.workspace_ref == ^workspace))
      end
    end)
  end

  defp safely_update(function) do
    Repo.transaction(function)
  rescue
    error in Postgrex.Error -> {:crashed, error.postgres[:code]}
  end

  defp proposal(item) do
    item
    |> Map.take(~w(topic_key title summary topics))
    |> Map.merge(%{
      "target_ref" => item["source_ref"],
      "anchors" => [],
      "expected_version" => item["version"]
    })
  end

  for action <- [:edit, :delete], boundary <- [:recall, :reauthorize] do
    test "#{boundary} cannot reuse a source changed by #{action} while waiting for its row lock" do
      # A source-channel edit can race another channel's Work briefing/search.
      # READ COMMITTED must validate the locked source, not its pre-lock snapshot.
      Sandbox.unboxed_run(Repo, fn ->
        workspace = "TKNOWRACE#{System.unique_integer([:positive])}"
        now = DateTime.utc_now()

        for channel <- ["CSOURCE", "CTARGET"] do
          Repo.insert!(%ChannelMembership{
            id: Ecto.UUID.generate(),
            workspace_ref: workspace,
            channel_ref: channel,
            private: false,
            external_shared: false,
            generation: 1,
            status: :joined,
            joined_at: now
          })
        end

        id = Ecto.UUID.generate()

        note = %{
          "summary" =>
            "U0TENANTUS3 wants to keep `draft-ai-suggestions` and plans to look into it at an unspecified future time.",
          "topics" => ["draft-ai-suggestions"]
        }

        source =
          Repo.insert!(%ConversationObservation{
            id: id,
            identity_key: id,
            source_input_id: id,
            transport: "slack",
            workspace_ref: "slack:#{workspace}",
            conversation_ref: "slack:#{workspace}:CSOURCE",
            visibility: :public,
            source_message_ref: "1787832000.000100",
            source_result_ref: "recorded-result",
            source_fingerprint: String.duplicate("a", 64),
            actor_ref: "U0TENANTUS3",
            execution_mode: :shadow,
            revision: 1,
            occurred_at: now,
            note: note
          })

        item =
          Repo.insert!(%ConversationKnowledge{
            id: Ecto.UUID.generate(),
            scope_key: id,
            topic_key: "draft-ai-suggestions",
            transport: "slack",
            workspace_ref: source.workspace_ref,
            conversation_ref: source.conversation_ref,
            visibility: :public,
            state: Map.put(note, "title", "Keep draft-ai-suggestions"),
            version: 1,
            source_generation: 1,
            source_dependencies: [],
            source_input_id: id,
            latest_source_at: now
          })

        [receipt] = LearningSources.for_source(source)

        Repo.insert!(%KnowledgeSource{
          knowledge_id: item.id,
          observation_id: id,
          generation: 1,
          receipt: receipt,
          receipt_fingerprint: Ryker.CanonicalJSON.digest(receipt),
          direct_support_version: 1,
          source_revision: 1,
          source_fingerprint: source.source_fingerprint,
          retained_at: source.updated_at,
          introduced_version: 1
        })

        target = %{
          destination_transport: "slack",
          destination_conversation_ref: "slack:#{workspace}:CTARGET",
          destination_thread_ref: nil
        }

        frozen = Knowledge.context(target, nil)
        assert length(frozen) == 1
        parent = self()

        blocker =
          unboxed_task(fn ->
            Repo.transaction(fn ->
              Repo.one!(
                from(o in ConversationObservation, where: o.id == ^id, lock: "FOR UPDATE")
              )

              send(parent, {:locked, backend_pid()})

              receive do
                :change_source ->
                  if unquote(action) == :delete,
                    do: Repo.delete_all(from(o in ConversationObservation, where: o.id == ^id)),
                    else:
                      Repo.update_all(from(o in ConversationObservation, where: o.id == ^id),
                        # An authenticated edit advances the raw revision fence.
                        # Clearing only a derived note is not a source edit.
                        set: [
                          note: nil,
                          revision: 2,
                          source_fingerprint: String.duplicate("b", 64)
                        ]
                      )
              end
            end)
          end)

        assert_receive {:locked, blocker_backend}, 5000

        reader =
          unboxed_task(fn ->
            Repo.transaction(fn ->
              Repo.query!("SET TRANSACTION ISOLATION LEVEL READ COMMITTED")
              send(parent, {:reader, backend_pid()})

              if unquote(boundary) == :recall,
                do: Knowledge.context(target, nil),
                else: Knowledge.still_current(target, nil, frozen)
            end)
          end)

        try do
          assert_receive {:reader, reader_backend}, 5000
          await_blocked_by(reader_backend, blocker_backend)
          send(blocker.pid, :change_source)
          Task.await(blocker)

          expected =
            if unquote(boundary) == :recall,
              do: [],
              else: {:error, {:admission_rejected, :context_stale}}

          assert Task.await(reader) == {:ok, expected}
        after
          stop_tasks([blocker, reader])
          Repo.delete_all(from(k in ConversationKnowledge, where: k.id == ^item.id))
          Repo.delete_all(from(o in ConversationObservation, where: o.id == ^id))
          Repo.delete_all(from(m in ChannelMembership, where: m.workspace_ref == ^workspace))
        end
      end)
    end
  end
end
