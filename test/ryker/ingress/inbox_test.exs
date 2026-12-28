defmodule Ryker.Ingress.InboxTest do
  use Ryker.DataCase, async: true
  import Ecto.Query
  alias Ryker.Artifacts
  alias Ryker.ControlPlane.FailureProjection
  alias Ryker.Ingress.Inbox
  alias Ryker.Ingress.Inbox.Entry
  alias Ryker.Ingress.WorkProfile
  alias Ryker.Slack.Input, as: SlackInput
  alias Ryker.Slack.SourceRef

  @occurred_at ~U[2026-08-27 12:00:00Z]

  test "Slack addressing belongs to the first receipt without changing source identity" do
    # Admission could see a human mention but not which user was Ryker.
    input = input!()
    fingerprint = Ryker.Ingress.Input.fingerprint(input)

    assert {:ok, %{entry: first}} =
             Inbox.record(input, slack_audience: :mention, slack_bot_user_ref: "UBOT")

    assert Map.get(first, :slack_audience) == :mention
    assert Map.get(first, :slack_bot_user_ref) == "UBOT"
    assert first.event_fingerprint == fingerprint

    assert {:ok, %{status: :duplicate, entry: duplicate}} =
             Inbox.record(input, slack_audience: :ambient, slack_bot_user_ref: "UNEWBOT")

    assert duplicate == first
    assert {:ok, %{status: :duplicate, entry: ^first}} = Inbox.record(input)
    assert Ryker.Ingress.Input.fingerprint(input) == fingerprint
    refute Map.has_key?(Ryker.Ingress.Input.document(input), "slack_addressing")
  end

  test "an old receipt with no addressing cannot be backfilled by a retry" do
    input = input!()
    assert {:ok, %{entry: original}} = Inbox.record(input)

    assert {:ok, %{status: :duplicate, entry: duplicate}} =
             Inbox.record(input, slack_audience: :direct, slack_bot_user_ref: "UBOT")

    assert duplicate == original
    assert Map.get(duplicate, :slack_audience) == nil
    assert Map.get(duplicate, :slack_bot_user_ref) == nil
  end

  test "invalid or partial Slack addressing is rejected before any batch input is retained" do
    slack = input!()
    other = %{slack | source: %{kind: "webhook", ref: "other"}, source_capabilities: %{}}

    for options <- [
          [slack_audience: :mention],
          [slack_bot_user_ref: "UBOT"],
          [slack_audience: :unknown, slack_bot_user_ref: "UBOT"],
          [slack_audience: :mention, slack_bot_user_ref: ""],
          [slack_audience: :mention, slack_bot_user_ref: " UBOT"],
          [slack_audience: :mention, slack_bot_user_ref: "U-bot"],
          [slack_audience: :mention, slack_bot_user_ref: String.duplicate("U", 257)]
        ] do
      assert Inbox.record(slack, options) ==
               {:error, {:invalid_ingress_execution, :slack_addressing}}
    end

    assert Inbox.record_many([slack, other],
             slack_audience: :ambient,
             slack_bot_user_ref: "UBOT"
           ) == {:error, {:invalid_ingress_execution, :slack_addressing}}

    assert Repo.aggregate(Entry, :count) == 0

    assert {:ok, %{entry: maximum}} =
             Inbox.record(slack,
               slack_audience: :ambient,
               slack_bot_user_ref: String.duplicate("U", 256)
             )

    assert byte_size(Map.get(maximum, :slack_bot_user_ref)) == 256
  end

  for {name, kind, audience, user_ref} <- [
        {"missing identity", "slack", :mention, nil},
        {"missing audience", "slack", nil, "UBOT"},
        {"empty identity without audience", "slack", nil, ""},
        {"invalid identity", "slack", :ambient, "UBOT\n"},
        {"non-Slack source", "webhook", :direct, "UBOT"}
      ] do
    test "direct receipt insertion cannot bypass the addressing constraint: #{name}" do
      input = %{
        input!()
        | source: %{kind: unquote(kind), ref: "source"},
          source_capabilities: %{}
      }

      changeset =
        Entry.Changeset.insert(input, Ecto.UUID.generate(), :live, nil, %{
          audience: unquote(audience),
          bot_user_ref: unquote(user_ref)
        })

      assert {:error, rejected} = Repo.insert(changeset)
      {_message, constraint} = rejected.errors[:slack_audience]
      assert constraint[:constraint_name] == "ingress_inbox_slack_addressing_valid"
      assert Repo.aggregate(Entry, :count) == 0
    end
  end

  test "a Slack burst keeps its receipts immediately and claims after the bounded quiet window" do
    # Routing immediately used to start answering before the teammate's takeover arrived.
    Repo.delete_all(from(entry in Entry, where: entry.status == :pending))
    addressing = [slack_audience: :direct, slack_bot_user_ref: "UBOT"]
    opening = "1787832000.000100"

    message = fn n ->
      input!(
        actor: %{kind: :user, ref: "U123"},
        event_ref: "Ev-burst-#{n}",
        message_ref: "178783200#{n}.000100",
        thread_ref: opening
      )
    end

    assert {:ok, %{entry: first}} = Inbox.record(message.(1), addressing)
    assert Inbox.claim_next("router", first.inserted_at, 60) == {:ok, nil}
    assert {:ok, %{entry: second}} = Inbox.record(message.(2), addressing)
    assert {:ok, waiting} = Inbox.fetch(Inbox.ref(first))
    assert waiting.routing_batch_ref == first.id
    assert second.routing_batch_ref == first.id
    deadline = DateTime.add(second.inserted_at, 2, :second)
    assert waiting.next_attempt_at == deadline
    assert Inbox.next_due_at(first.inserted_at) == deadline
    assert {:ok, %{status: :duplicate}} = Inbox.record(message.(1), addressing)
    assert Inbox.claim_next("router", DateTime.add(deadline, -1, :microsecond), 60) == {:ok, nil}
    assert {:ok, %{entry: claimed}} = Inbox.claim_next("router", deadline, 60)
    assert claimed.id == first.id

    assert {:ok, %{entry: later}} = Inbox.record(message.(3), addressing)
    assert later.routing_batch_ref == later.id
  end

  test "continuous Slack messages cannot extend routing past the first receipt's fixed deadline" do
    addressing = [slack_audience: :direct, slack_bot_user_ref: "UBOT"]

    message = fn n ->
      input!(
        actor: %{kind: :user, ref: "U123"},
        event_ref: "Ev-cap-#{n}",
        message_ref: "178783201#{n}.000100",
        thread_ref: "1787832000.000100"
      )
    end

    assert {:ok, %{entry: first}} = Inbox.record(message.(1), addressing)
    opened = DateTime.add(first.inserted_at, -7, :second)
    # The previous messages have kept this batch open for seven seconds.
    Repo.update_all(Entry.Query.by_id(first.id), set: [inserted_at: opened])
    assert {:ok, %{entry: second}} = Inbox.record(message.(2), addressing)
    assert second.routing_batch_ref == first.id
    assert second.next_attempt_at == DateTime.add(opened, 8, :second)
  end

  test "a full routing batch keeps overflow, independent threads and attachments separate" do
    addressing = [slack_audience: :mention, slack_bot_user_ref: "UBOT"]

    record = fn n, thread, content ->
      input =
        input!(
          actor: %{kind: :user, ref: "U123"},
          event_ref: "Ev-limit-#{n}",
          message_ref: "178783202#{n}.000100",
          thread_ref: thread,
          content: content
        )

      assert {:ok, %{entry: entry}} = Inbox.record(input, addressing)
      entry
    end

    thread = "1787832000.000100"
    large = %{"text" => String.duplicate("q", 14_000)}
    first = record.(1, thread, large)
    second = record.(2, thread, large)
    assert first.routing_batch_ref == first.id
    assert second.routing_batch_ref == second.id
    other = record.(3, "1787832010.000100", %{"text" => "another topic"})
    assert other.routing_batch_ref == other.id

    attachment =
      record.(4, thread, %{"text" => "a file", "attachments" => [%{"title" => "report"}]})

    assert is_nil(attachment.routing_batch_ref)
    assert is_nil(attachment.next_attempt_at)
  end

  test "incoming messages and model answers share the database clock" do
    # A 28 ms app/database clock skew reordered Lab follow-ups before their answers.
    assert {:ok, _} = Inbox.record(input!())
    input = input!(event_ref: "Ev-clock-order", message_ref: "1787832001.000100")
    %{rows: [[before_record]]} = Repo.query!("SELECT clock_timestamp()")
    assert {:ok, %{entry: entry}} = Inbox.record(input)
    %{rows: [[after_record]]} = Repo.query!("SELECT clock_timestamp()")
    assert DateTime.compare(entry.inserted_at, before_record) in [:eq, :gt]
    assert DateTime.compare(entry.inserted_at, after_record) in [:eq, :lt]
    assert entry.updated_at == entry.inserted_at
    assert {:ok, %{status: :duplicate, entry: duplicate}} = Inbox.record(input)
    assert duplicate.inserted_at == entry.inserted_at
    assert duplicate.updated_at == entry.updated_at
  end

  test "records an arbitrary Slack event without interpreting its provider" do
    content = %{
      "blocks" => [%{"type" => "rich_text", "vendor_state" => "something-new"}],
      "files" => [%{"id" => "F1", "mimetype" => "application/octet-stream"}],
      "text" => "A message from an app added tomorrow"
    }

    input = input!(content: content)

    assert {:ok, %{status: :recorded, entry: entry}} = Inbox.record(input)
    assert entry.content == content
    assert entry.status == :pending
    assert entry.episode_id == nil
    assert entry.occurred_at == ~U[2026-08-27 12:00:00.000000Z]
    assert entry.source_item_ref == "1787832000.000100"
    assert entry.source_kind == "slack"
    assert entry.source_capabilities == %{"react" => %{"emoji_names" => nil}}

    assert {:ok, loaded} = Inbox.fetch(Inbox.ref(entry))
    assert loaded.id == entry.id
    assert loaded.content == content
    assert loaded.source_item_ref == "1787832000.000100"
  end

  test "returns the original durable record when Slack retries the exact event" do
    input = input!()

    assert {:ok, %{status: :recorded, entry: first}} = Inbox.record(input)
    assert {:ok, %{status: :duplicate, entry: retried}} = Inbox.record(input)

    assert retried.id == first.id
    assert Repo.aggregate(Entry, :count) == 1
  end

  test "queue custody transitions retain their exact causal order" do
    Repo.delete_all(from(entry in Entry, where: entry.status == :pending))
    assert {:ok, %{entry: entry}} = Inbox.record(input!(event_ref: "Ev-custody-history"))
    # Saved and claimed deliberately share one occurrence time: retained
    # sequence, not database row order, must keep their causal order.
    now = entry.inserted_at

    assert {:ok, %{entry: %{id: claimed_id}, lease_ref: first_lease}} =
             Inbox.claim_next("executor:first", now, 60)

    assert claimed_id == entry.id

    assert {:ok, _deferred} =
             Inbox.defer(
               Inbox.ref(entry),
               first_lease,
               DateTime.add(now, 1, :second),
               1_000,
               "coop_unreachable",
               "The routing worker could not reach Coop"
             )

    assert {:ok, %{entry: %{id: reclaimed_id}, lease_ref: second_lease}} =
             Inbox.claim_next("executor:second", DateTime.add(now, 3, :second), 60)

    assert reclaimed_id == entry.id

    assert {:ok, _blocked} =
             Inbox.block(
               Inbox.ref(entry),
               second_lease,
               "provider_unavailable",
               "The provider remained unavailable"
             )

    assert {:ok, _rearmed} = Inbox.rearm(Inbox.ref(entry))

    assert %{rows: rows} =
             Repo.query!(
               "SELECT sequence, kind, attempt, error_code FROM input_custody_transitions WHERE input_id = $1 ORDER BY sequence",
               [Ecto.UUID.dump!(entry.id)]
             )

    assert rows == [
             [1, "saved", 0, nil],
             [2, "claimed", 1, nil],
             [3, "retry_scheduled", 1, "coop_unreachable"],
             [4, "reclaimed", 2, nil],
             [5, "blocked", 2, "provider_unavailable"],
             [6, "rearmed", 0, nil]
           ]
  end

  test "a batch records every normalized input atomically" do
    stored = input!(event_ref: "Ev-batch-conflict", content: %{"text" => "original"})
    assert {:ok, _receipt} = Inbox.record(stored)

    new_input = input!(event_ref: "Ev-batch-new")
    conflict = input!(event_ref: "Ev-batch-conflict", content: %{"text" => "changed"})

    assert {:error, {:input_conflict, _details}} = Inbox.record_many([new_input, conflict])
    assert Repo.aggregate(Entry, :count) == 1

    assert {:ok, receipts} = Inbox.record_many([new_input, stored])
    assert Enum.map(receipts, & &1.status) == [:recorded, :duplicate]
    assert Repo.aggregate(Entry, :count) == 2
  end

  test "freezes execution mode on first receipt instead of re-reading channel settings" do
    input = input!(event_ref: "Ev-shadow")

    assert {:ok, %{status: :recorded, entry: first}} =
             Inbox.record(input, execution_mode: :shadow)

    assert first.execution_mode == :shadow

    assert {:ok, %{status: :duplicate, entry: retried}} =
             Inbox.record(input, execution_mode: :live)

    assert retried.id == first.id
    assert retried.execution_mode == :shadow
    assert Repo.aggregate(Entry, :count) == 1
  end

  test "freezes trusted work placement on first receipt instead of accepting retry drift" do
    input = input!(event_ref: "Ev-work-placement")

    original = %{
      authority_digest: String.duplicate("8", 64),
      class_policies: %{
        conversational: %{
          authority_digest: String.duplicate("8", 64),
          policy: "incident-conversation-v1",
          policy_digest: String.duplicate("b", 64)
        },
        standard: %{
          authority_digest: String.duplicate("8", 64),
          policy: "incident-standard-v1",
          policy_digest: String.duplicate("c", 64)
        },
        deep: %{
          authority_digest: String.duplicate("8", 64),
          policy: "incident-deep-v1",
          policy_digest: String.duplicate("d", 64)
        }
      },
      policy: "incident-read-v1",
      policy_digest: String.duplicate("a", 64),
      repository_ref: "infrastructure"
    }

    changed = %{
      authority_digest: String.duplicate("9", 64),
      class_policies: %{
        conversational: %{
          authority_digest: String.duplicate("9", 64),
          policy: "changed-conversation-v2",
          policy_digest: String.duplicate("f", 64)
        },
        standard: %{
          authority_digest: String.duplicate("9", 64),
          policy: "changed-standard-v2",
          policy_digest: String.duplicate("0", 64)
        },
        deep: %{
          authority_digest: String.duplicate("9", 64),
          policy: "changed-deep-v2",
          policy_digest: String.duplicate("1", 64)
        }
      },
      policy: "incident-read-v2",
      policy_digest: String.duplicate("e", 64),
      repository_ref: "backend"
    }

    assert {:ok, %{status: :recorded, entry: first}} =
             Inbox.record(input, work_profile: original)

    assert first.work_policy == original.policy
    assert first.work_policy_digest == original.policy_digest
    assert first.repository_ref == original.repository_ref
    assert {:ok, frozen_profile} = WorkProfile.prepare(original)
    assert first.work_profile == WorkProfile.document(frozen_profile)

    assert {:ok, %{status: :duplicate, entry: retried}} =
             Inbox.record(input, work_profile: changed)

    assert retried.work_policy == original.policy
    assert retried.work_policy_digest == original.policy_digest
    assert retried.repository_ref == original.repository_ref
    assert retried.work_profile == WorkProfile.document(frozen_profile)
    assert Repo.aggregate(Entry, :count) == 1
  end

  test "the database rejects a malformed frozen work class profile" do
    profile = %{
      authority_digest: String.duplicate("e", 64),
      class_policies: %{
        conversational: %{
          authority_digest: String.duplicate("e", 64),
          policy: "conversation-v1",
          policy_digest: String.duplicate("b", 64)
        },
        standard: %{
          authority_digest: String.duplicate("e", 64),
          policy: "standard-v1",
          policy_digest: String.duplicate("c", 64)
        },
        deep: %{
          authority_digest: String.duplicate("e", 64),
          policy: "deep-v1",
          policy_digest: String.duplicate("d", 64)
        }
      },
      policy: "base-v1",
      policy_digest: String.duplicate("a", 64),
      repository_ref: "infrastructure"
    }

    assert {:ok, %{entry: entry}} =
             Inbox.record(input!(event_ref: "Ev-work-profile-constraint"), work_profile: profile)

    error =
      assert_raise Postgrex.Error, fn ->
        Repo.query!(
          """
          UPDATE ingress_inbox_entries
          SET work_profile = jsonb_set(
            work_profile::jsonb,
            '{class_policies,deep,policy_digest}',
            '\"wrong\"'::jsonb
          )::text
          WHERE id = $1
          """,
          [Ecto.UUID.dump!(entry.id)]
        )
      end

    assert error.postgres.constraint == "ingress_inbox_work_class_profile_valid"
  end

  test "the database rejects mismatched model-class execution authority" do
    authority_digest = String.duplicate("e", 64)

    profile = %{
      authority_digest: authority_digest,
      class_policies: %{
        conversational: %{
          authority_digest: authority_digest,
          policy: "conversation-v1",
          policy_digest: String.duplicate("b", 64)
        },
        standard: %{
          authority_digest: authority_digest,
          policy: "standard-v1",
          policy_digest: String.duplicate("c", 64)
        },
        deep: %{
          authority_digest: authority_digest,
          policy: "deep-v1",
          policy_digest: String.duplicate("d", 64)
        }
      },
      policy: "base-v1",
      policy_digest: String.duplicate("a", 64),
      repository_ref: "infrastructure"
    }

    assert {:ok, %{entry: entry}} =
             Inbox.record(input!(event_ref: "Ev-work-authority-constraint"),
               work_profile: profile
             )

    authority_error =
      assert_raise Postgrex.Error, fn ->
        Repo.query!(
          """
          UPDATE ingress_inbox_entries
          SET work_profile = jsonb_set(
            work_profile::jsonb,
            '{class_policies,deep,authority_digest}',
            to_jsonb($2::text)
          )::text
          WHERE id = $1
          """,
          [Ecto.UUID.dump!(entry.id), String.duplicate("f", 64)]
        )
      end

    assert authority_error.postgres.constraint == "ingress_inbox_work_class_profile_valid"
  end

  test "the database rejects a present null model-class authority" do
    authority_digest = String.duplicate("e", 64)

    profile = %{
      authority_digest: authority_digest,
      class_policies: %{
        conversational: %{
          authority_digest: authority_digest,
          policy: "conversation-v1",
          policy_digest: String.duplicate("b", 64)
        },
        standard: %{
          authority_digest: authority_digest,
          policy: "standard-v1",
          policy_digest: String.duplicate("c", 64)
        },
        deep: %{
          authority_digest: authority_digest,
          policy: "deep-v1",
          policy_digest: String.duplicate("d", 64)
        }
      },
      policy: "base-v1",
      policy_digest: String.duplicate("a", 64),
      repository_ref: "infrastructure"
    }

    assert {:ok, %{entry: entry}} =
             Inbox.record(input!(event_ref: "Ev-work-null-authority-constraint"),
               work_profile: profile
             )

    error =
      assert_raise Postgrex.Error, fn ->
        Repo.query!(
          """
          UPDATE ingress_inbox_entries
          SET work_profile = jsonb_set(
            work_profile::jsonb,
            '{class_policies,deep,authority_digest}',
            'null'::jsonb
          )::text
          WHERE id = $1
          """,
          [Ecto.UUID.dump!(entry.id)]
        )
      end

    assert error.postgres.constraint == "ingress_inbox_work_class_profile_valid"
  end

  test "rejects a reused Slack event identity with changed content" do
    assert {:ok, %{entry: stored}} = Inbox.record(input!())

    assert {:error,
            {:input_conflict,
             dedupe_key: dedupe_key,
             stored_fingerprint: stored_fingerprint,
             submitted_fingerprint: submitted_fingerprint}} =
             Inbox.record(input!(content: %{"text" => "different bytes"}))

    assert dedupe_key == stored.dedupe_key
    assert stored_fingerprint == stored.event_fingerprint
    refute submitted_fingerprint == stored_fingerprint
    assert Repo.aggregate(Entry, :count) == 1
  end

  test "keeps different Slack events independent even when they update one message" do
    assert {:ok, %{entry: first}} = Inbox.record(input!())

    assert {:ok, %{entry: edit}} =
             Inbox.record(
               input!(
                 event_kind: :edit,
                 event_ref: "Ev-edit",
                 revision: 2,
                 content: %{"text" => "edited"}
               )
             )

    refute first.id == edit.id

    assert Repo.all(from(entry in Entry, order_by: entry.revision, select: entry.revision)) ==
             [1, 2]
  end

  test "unbounded receipt order continues beyond a provider's first thousand occurrences" do
    assert {:ok, %{entry: first}} =
             Inbox.record(input!(event_ref: "Ev-provider-1000", revision: 1_000))

    assert {:ok, %{entry: next}} =
             Inbox.record(
               input!(
                 content: %{"text" => "a later provider occurrence"},
                 event_ref: "Ev-provider-1001",
                 revision: 1
               ),
               revision_ties: :receipt_order_unbounded
             )

    assert first.native_input_id == next.native_input_id
    assert next.revision == 1_001
  end

  # A deployment burst filled all four available worker slots. An addressed
  # question in another conversation should reach routing first.
  test "routing gives people a bounded lead without passing older messages in their channel" do
    assert {:ok, %{entry: routine}} = Inbox.record(input!(event_ref: "Ev-first"))
    human = %{kind: :user, ref: "U123"}

    assert {:ok, _} =
             Inbox.record(
               input!(actor: human, event_ref: "Ev-second", message_ref: "1787832001.000100"),
               slack_audience: :mention,
               slack_bot_user_ref: "UBOT"
             )

    assert {:ok, %{entry: question}} =
             Inbox.record(
               input!(
                 actor: human,
                 channel_ref: "C789",
                 event_ref: "Ev-third",
                 message_ref: "1787832002.000100"
               ),
               slack_audience: :mention,
               slack_bot_user_ref: "UBOT"
             )

    assert {:ok, %{entry: first}} = Inbox.claim_next("router", DateTime.add(Repo.now!(), 10), 60)
    assert first.id == question.id
    assert {:ok, %{entry: second}} = Inbox.claim_next("router", DateTime.add(Repo.now!(), 10), 60)
    assert second.id == routine.id
  end

  test "a stream of new questions cannot starve an older automated input" do
    assert {:ok, %{entry: routine}} = Inbox.record(input!(event_ref: "Ev-first"))
    old = DateTime.add(Repo.now!(), -3600)
    Repo.update_all(from(e in Entry, where: e.id == ^routine.id), set: [inserted_at: old])

    assert {:ok, _} =
             Inbox.record(
               input!(
                 actor: %{kind: :user, ref: "U123"},
                 channel_ref: "C789",
                 event_ref: "Ev-person"
               ),
               slack_audience: :direct,
               slack_bot_user_ref: "UBOT"
             )

    assert {:ok, %{entry: first}} = Inbox.claim_next("router", DateTime.add(Repo.now!(), 10), 60)
    assert first.id == routine.id
  end

  test "claims the oldest eligible input and fences retry updates with its lease" do
    assert {:ok, %{entry: first}} = Inbox.record(input!(event_ref: "Ev-first"))

    assert {:ok, %{entry: _second}} =
             Inbox.record(
               input!(
                 event_ref: "Ev-second",
                 channel_ref: "C789",
                 message_ref: "1787832001.000100",
                 occurred_at: DateTime.add(@occurred_at, 1, :second)
               )
             )

    assert {:ok, %{entry: claimed, lease_ref: lease_ref}} =
             Inbox.claim_next("executor:test", @occurred_at, 60)

    assert claimed.id == first.id
    assert claimed.attempt_count == 1
    assert claimed.lease_owner == "executor:test"
    assert claimed.lease_ref == lease_ref

    assert DateTime.compare(claimed.lease_expires_at, DateTime.add(@occurred_at, 60, :second)) ==
             :eq

    assert Inbox.defer(
             Inbox.ref(claimed),
             "ingress-lease:wrong",
             @occurred_at,
             1_000,
             "coop_unavailable",
             "temporary failure"
           ) == {:error, {:ingress_retry_failed, :lease_lost}}

    assert {:ok, deferred} =
             Inbox.defer(
               Inbox.ref(claimed),
               lease_ref,
               @occurred_at,
               1_000,
               "coop_unavailable",
               "temporary failure"
             )

    assert deferred.lease_ref == nil

    assert DateTime.compare(deferred.next_attempt_at, DateTime.add(@occurred_at, 1, :second)) ==
             :eq

    assert deferred.last_error_code == "coop_unavailable"

    assert {:ok, %{entry: next}} =
             Inbox.claim_next("executor:test", @occurred_at, 60)

    refute next.id == first.id
  end

  test "source occurrence time cannot jump ahead of earlier received work" do
    assert {:ok, %{entry: received_first}} =
             Inbox.record(input!(event_ref: "Ev-received-first"))

    assert {:ok, %{entry: backfilled_later}} =
             Inbox.record(
               input!(
                 event_ref: "Ev-backfilled-later",
                 message_ref: "1787832001.000100",
                 occurred_at: ~U[2020-01-01 00:00:00Z]
               )
             )

    assert DateTime.compare(received_first.inserted_at, backfilled_later.inserted_at) in [
             :lt,
             :eq
           ]

    assert {:ok, %{entry: claimed}} =
             Inbox.claim_next("executor:receipt-order", @occurred_at, 60)

    assert claimed.id == received_first.id
  end

  # The Lab could wait behind unrelated minute-long classifiers. More slots are
  # safe only if later messages cannot classify against an unfinished earlier
  # message from the same conversation, including during retry backoff.
  test "a slow admission blocks only its conversation and preserves message order" do
    {:ok, %{entry: first}} = Inbox.record(input!(event_ref: "Ev-order-first"))

    {:ok, %{entry: second}} =
      Inbox.record(input!(event_ref: "Ev-order-second", message_ref: "1787832001.000100"))

    {:ok, %{entry: other}} =
      Inbox.record(input!(event_ref: "Ev-order-other", channel_ref: "C789"))

    {:ok, %{entry: claimed, lease_ref: lease}} = Inbox.claim_next("slot:1", @occurred_at, 60)
    assert claimed.id == first.id
    assert {:ok, %{entry: independent}} = Inbox.claim_next("slot:2", @occurred_at, 60)
    assert independent.id == other.id
    assert Inbox.claim_next("slot:3", @occurred_at, 60) == {:ok, nil}

    assert {:ok, _} =
             Inbox.defer(
               Inbox.ref(first),
               lease,
               @occurred_at,
               1_000,
               "retry",
               "Retry under the same request identity"
             )

    assert Inbox.claim_next("slot:3", @occurred_at, 60) == {:ok, nil}

    assert {:ok, %{entry: retry, lease_ref: next_lease}} =
             Inbox.claim_next("slot:3", DateTime.add(@occurred_at, 1, :second), 60)

    assert retry.id == first.id

    assert {:ok, _} =
             Inbox.block(Inbox.ref(first), next_lease, "blocked", "Operator recovery required")

    assert {:ok, %{entry: following}} =
             Inbox.claim_next("slot:4", DateTime.add(@occurred_at, 1, :second), 60)

    assert following.id == second.id
  end

  # A voice message is recorded before its words are known. Words that never
  # come must not hold its conversation for good: three minutes after it was
  # recorded routing takes it and reads that Ryker could not transcribe it,
  # and words that turn up afterwards change nothing routing read.
  test "a voice message whose transcript never comes is routed after three minutes saying so" do
    assert {:ok, %{entry: voice}} = Inbox.record(voice_input!("Ev-voice-deadline"))

    # A later message in its conversation keeps its place behind it.
    assert {:ok, %{entry: _later}} =
             Inbox.record(input!(event_ref: "Ev-after-voice", message_ref: "1787832001.000100"))

    deadline = DateTime.add(voice.inserted_at, 180, :second)
    assert Inbox.claim_next("routing:test", DateTime.add(deadline, -1, :second), 60) == {:ok, nil}

    # Routing sleeps until then. The due time is a database aggregate, which
    # comes back without a zone.
    assert Inbox.next_due_at(voice.inserted_at) == deadline

    assert {:ok, %{entry: claimed}} = Inbox.claim_next("routing:test", deadline, 60)
    assert claimed.id == voice.id
    assert claimed.awaiting_transcript_until == nil

    assert [%{"transcript_unavailable" => "a voice message Ryker could not transcribe"} = file] =
             claimed.content["files"]

    refute Map.has_key?(file, "transcript_pending")

    assert %{rows: [["saved"], ["transcript_timed_out"], ["claimed"]]} =
             Repo.query!(
               "SELECT kind FROM input_custody_transitions WHERE input_id = $1 ORDER BY sequence",
               [Ecto.UUID.dump!(voice.id)]
             )

    assert Inbox.transcribed(Inbox.ref(claimed), %{file["artifact_ref"] => {:ok, "Too late"}}) ==
             {:ok, :released}

    assert {:ok, %{content: content}} = Inbox.fetch(Inbox.ref(claimed))
    assert content == claimed.content
  end

  test "the named queue predecessor is the lane predicate the dispatcher claims by" do
    # The Input queue card names what an input is waiting for. It must name the
    # same input the dispatcher would actually claim first, and nothing outside
    # that lane: a different conversation or execution mode never blocks it, a
    # later input holding a live routing lease does, and an input that already
    # left the queue has no predecessor at all.
    {:ok, %{entry: first}} = Inbox.record(input!(event_ref: "Ev-pred-first"))

    {:ok, %{entry: second}} =
      Inbox.record(input!(event_ref: "Ev-pred-second", message_ref: "1787832001.000100"))

    {:ok, %{entry: elsewhere}} =
      Inbox.record(input!(event_ref: "Ev-pred-other", channel_ref: "C789"))

    assert predecessor_id(second, @occurred_at) == first.id
    assert predecessor_id(first, @occurred_at) == nil
    assert predecessor_id(elsewhere, @occurred_at) == nil

    {:ok, %{entry: claimed, lease_ref: lease}} = Inbox.claim_next("slot:1", @occurred_at, 60)
    assert claimed.id == first.id
    assert predecessor_id(second, @occurred_at) == first.id

    # Once the first input is decided it has left the queue for good.
    assert {:ok, _} = Inbox.block(Inbox.ref(first), lease, "blocked", "operator recovery")
    assert predecessor_id(second, @occurred_at) == nil
    assert predecessor_id(Repo.get!(Entry, first.id), @occurred_at) == nil

    # A later input that holds a live lease keeps the lane busy for everyone else.
    {:ok, %{entry: third}} =
      Inbox.record(input!(event_ref: "Ev-pred-third", message_ref: "1787832002.000100"))

    {:ok, %{entry: held}} = Inbox.claim_next("slot:2", @occurred_at, 60)
    assert held.id == second.id
    assert predecessor_id(third, @occurred_at) == second.id
    assert predecessor_id(third, DateTime.add(@occurred_at, 61, :second)) == second.id
  end

  # Harvested on the live install, 2026-09-27: a Slack file share nobody could
  # read arrives with empty text, and waits for routing like any message. The
  # next message in that conversation was refused while it waited: the note
  # naming what it waits behind was the file's empty text, and the custody
  # transition's check refuses an empty note. Chat shows that as a failed send.
  test "a message that waits behind one with no text is still saved" do
    file_share = %{
      "attachments" => [],
      "blocks" => [],
      "files" => [%{"reason" => "unsupported_media_type", "status" => "unavailable"}],
      "slack_event_kind" => "message",
      "subtype" => "file_share",
      "text" => ""
    }

    {:ok, %{entry: first}} =
      Inbox.record(input!(event_ref: "Ev-empty-first", content: file_share))

    assert {:ok, %{entry: second, status: :recorded}} =
             Inbox.record(input!(event_ref: "Ev-empty-second", message_ref: "1787832001.000100"))

    assert predecessor_id(second, @occurred_at) == first.id

    assert [%{kind: :saved}, %{kind: :waiting_predecessor, detail: nil}] =
             Repo.all(
               from(transition in Ryker.Ingress.InputCustodyTransition,
                 where: transition.input_id == ^second.id,
                 order_by: transition.sequence
               )
             )
  end

  # A voice message, or an app's attachment-only notification, has no text of
  # its own. The next message in its conversation named it as the message it
  # waits behind with an empty summary, which the queue ledger refuses, and
  # the insert raised inside the Slack gateway: the gateway restarted and Slack
  # delivered the event again, until the earlier message was routed. Found on
  # 2026-09-27 while voice messages started waiting for their words.
  test "a message behind an earlier one with no text of its own is still recorded" do
    {:ok, %{entry: silent}} =
      Inbox.record(input!(event_ref: "Ev-no-text", content: %{"text" => "", "files" => []}))

    assert {:ok, %{entry: next, status: :recorded}} =
             Inbox.record(input!(event_ref: "Ev-after-no-text", message_ref: "1787832001.000100"))

    assert %{rows: [["waiting_predecessor", predecessor, nil]]} =
             Repo.query!(
               "SELECT kind, predecessor_input_id, detail FROM input_custody_transitions WHERE input_id = $1 AND kind = 'waiting_predecessor'",
               [Ecto.UUID.dump!(next.id)]
             )

    assert Ecto.UUID.cast!(predecessor) == silent.id
  end

  test "an expired claim becomes eligible without spending or losing the input" do
    assert {:ok, %{entry: entry}} = Inbox.record(input!(event_ref: "Ev-expired"))
    assert {:ok, %{lease_ref: first_lease}} = Inbox.claim_next("executor:old", @occurred_at, 1)

    assert Inbox.claim_next("executor:new", @occurred_at, 60) == {:ok, nil}

    later = DateTime.add(@occurred_at, 2, :second)

    assert {:ok, %{entry: reclaimed, lease_ref: second_lease}} =
             Inbox.claim_next("executor:new", later, 60)

    assert reclaimed.id == entry.id
    assert reclaimed.attempt_count == 2
    refute second_lease == first_lease

    assert Inbox.defer(
             Inbox.ref(entry),
             first_lease,
             later,
             1_000,
             "late_worker",
             "stale executor finished after its lease expired"
           ) == {:error, {:ingress_retry_failed, :lease_lost}}
  end

  test "the current executor can renew its fenced lease without spending another attempt" do
    assert {:ok, %{entry: entry}} = Inbox.record(input!(event_ref: "Ev-renewed-lease"))
    assert {:ok, %{lease_ref: lease_ref}} = Inbox.claim_next("executor:slow", @occurred_at, 2)

    renewed_at = DateTime.add(@occurred_at, 1, :second)

    assert {:ok, renewed} =
             Inbox.renew(Inbox.ref(entry), lease_ref, renewed_at, 2)

    assert renewed.attempt_count == 1
    assert renewed.lease_ref == lease_ref

    assert DateTime.compare(
             renewed.lease_expires_at,
             DateTime.add(@occurred_at, 3, :second)
           ) == :eq

    assert Inbox.claim_next("executor:other", DateTime.add(@occurred_at, 2, :second), 2) ==
             {:ok, nil}

    assert {:ok, %{entry: reclaimed}} =
             Inbox.claim_next("executor:other", DateTime.add(@occurred_at, 4, :second), 2)

    assert reclaimed.id == entry.id
    assert reclaimed.attempt_count == 2
  end

  test "irreducibly uncertain work leaves the retry queue under durable custody" do
    assert {:ok, %{entry: entry}} = Inbox.record(input!(event_ref: "Ev-uncertain"))

    assert {:ok, %{lease_ref: lease_ref}} =
             Inbox.claim_next("executor:test", @occurred_at, 60)

    assert {:ok, blocked} =
             Inbox.block(
               Inbox.ref(entry),
               lease_ref,
               "operation_uncertain",
               "Coop cannot prove whether validation was accepted"
             )

    assert blocked.status == :blocked
    assert blocked.lease_ref == nil
    assert blocked.next_attempt_at == nil
    assert blocked.last_error_code == "operation_uncertain"

    assert Inbox.claim_next("executor:test", DateTime.add(@occurred_at, 1, :hour), 60) ==
             {:ok, nil}
  end

  # A full batch waiting on a person could hide every later message from
  # automatic recovery until its one-hour window closed.
  test "worker recovery reaches messages behind a batch of operator-only stops" do
    for index <- 1..50 do
      input =
        input!(event_ref: "Ev-uncertain-#{index}", message_ref: "1787832#{100 + index}.000100")

      assert {:ok, %{entry: entry}} = Inbox.record(input)
      assert {:ok, %{lease_ref: lease}} = Inbox.claim_next("executor:test", @occurred_at, 60)

      assert {:ok, _} =
               Inbox.block(
                 Inbox.ref(entry),
                 lease,
                 "operation_uncertain",
                 "Coop cannot prove whether validation was accepted"
               )
    end

    assert {:ok, %{entry: latest}} = Inbox.record(input!(event_ref: "Ev-outage"))
    assert {:ok, %{lease_ref: lease}} = Inbox.claim_next("executor:test", @occurred_at, 60)
    ref = Inbox.ref(latest)

    assert {:ok, _} =
             Inbox.block_after_worker_failure(
               ref,
               lease,
               "acp_process_error",
               "ACP child closed before its response",
               :execution
             )

    assert Inbox.recover_after_worker_failure(latest.inserted_at) == {:ok, 1}
    assert {:ok, %{status: :pending}} = Inbox.fetch(ref)
  end

  test "an operator can rearm one exact blocked admission without changing its frozen decision context" do
    assert {:ok, %{entry: entry}} = Inbox.record(input!(event_ref: "Ev-operator-rearm"))

    assert {:ok, %{lease_ref: lease_ref}} =
             Inbox.claim_next("executor:operator-rearm", @occurred_at, 60)

    context = %{"candidate_episode_ids" => [], "input" => %{"event_ref" => entry.event_ref}}

    assert {:ok, frozen} = Inbox.bind_context(Inbox.ref(entry), lease_ref, context)

    assert {:ok, _blocked} =
             Inbox.block(
               Inbox.ref(entry),
               lease_ref,
               "operation_uncertain",
               "Coop could not prove the exact mutation outcome"
             )

    assert {:ok, %{action: :rearm, ref: blocked_ref, status: :blocked}} =
             FailureProjection.admission(Inbox.ref(entry))

    assert blocked_ref == Inbox.ref(entry)

    assert {:ok, rearmed} = Inbox.rearm(Inbox.ref(entry))
    assert rearmed.status == :pending
    assert rearmed.attempt_count == 0
    assert rearmed.admission_context == frozen.admission_context
    assert rearmed.admission_context_fingerprint == frozen.admission_context_fingerprint
    assert rearmed.execution_generation == frozen.execution_generation
    assert rearmed.validation_generation == frozen.validation_generation
    assert rearmed.last_error_code == nil
    assert rearmed.lease_ref == nil

    assert Inbox.rearm(Inbox.ref(entry)) == {:error, {:ingress_rearm_failed, :input_not_blocked}}
  end

  test "the database requires an exact source item before a reaction can be admitted" do
    assert {:ok, %{entry: entry}} = Inbox.record(input!(event_ref: "Ev-reaction-target"))

    assert_raise Postgrex.Error, ~r/ingress_inbox_source_capabilities_valid/, fn ->
      Repo.query!(
        "UPDATE ingress_inbox_entries SET source_item_ref = NULL WHERE id = $1",
        [Ecto.UUID.dump!(entry.id)]
      )
    end
  end

  test "the database cannot move a Slack post grant onto a non-user source" do
    destination_ref = SourceRef.channel("T1C9FD29A9B6E", "C789")

    assert {:ok, %{entry: entry}} =
             Inbox.record(
               input!(
                 actor: %{kind: :user, ref: "U123"},
                 event_ref: "Ev-post-grant",
                 post_destination_refs: [destination_ref]
               )
             )

    assert_raise Postgrex.Error, ~r/ingress_inbox_source_capabilities_valid/, fn ->
      Repo.query!(
        "UPDATE ingress_inbox_entries SET actor_kind = 'app' WHERE id = $1",
        [Ecto.UUID.dump!(entry.id)]
      )
    end
  end

  test "the raw source envelope is kept beside the normalized content, never in its place" do
    # The page used to show the normalized document under a "raw" heading. The
    # envelope is what the adapter received; the content is what Ryker made
    # of it; and an input recorded without one says so instead of pretending.
    input = input!()

    envelope = %{
      "type" => "message",
      "text" => "A generic Slack message",
      "ts" => "1787832000.000100"
    }

    assert {:ok, %{entry: entry}} = Inbox.record(input, source_envelope: envelope)
    assert entry.source_envelope == envelope
    assert entry.content == input.content
    assert entry.event_fingerprint == Ryker.Ingress.Input.fingerprint(input)

    assert {:ok, %{entry: bare}} =
             Inbox.record(input!(event_ref: "Ev-bare", message_ref: "1787832000.000200"))

    assert bare.source_envelope == nil

    assert bare.event_fingerprint ==
             Ryker.Ingress.Input.fingerprint(
               input!(event_ref: "Ev-bare", message_ref: "1787832000.000200")
             )
  end

  test "an oversized or malformed envelope is an explicit omission and never fails the input" do
    input = input!()
    huge = %{"blob" => String.duplicate("x", 70_000)}

    assert {:ok, %{entry: entry}} = Inbox.record(input, source_envelope: huge)

    assert %{"omitted" => "oversized", "bytes" => bytes, "bound" => 65_536} =
             entry.source_envelope

    assert bytes > 65_536

    assert Inbox.record(input!(event_ref: "Ev-list"), source_envelope: ["not", "a", "map"]) ==
             {:error, {:invalid_ingress_execution, :record_options}}
  end

  # Open pages learn about a message from this context once it commits. Until
  # 2026-09-26 a trigger's NOTIFY named the table and a central map guessed
  # which pages cared; a page for one message, or for one conversation, could
  # not listen for it alone.
  test "a recorded message and each custody step it takes reach the pages that show it" do
    :ok = Inbox.subscribe_inputs()
    assert {:ok, %{entry: entry}} = Inbox.record(input!())
    id = entry.id
    assert_received {:input_updated, ^id}

    :ok = Inbox.subscribe_input(id)

    :ok =
      Ryker.Episodes.subscribe_conversation(
        entry.destination_transport,
        entry.destination_conversation_ref
      )

    assert {:ok, %{entry: %{id: ^id}}} = Inbox.claim_next("executor:test", @occurred_at, 60)
    assert_received {:input_updated, ^id}
    assert_received {:input_updated, ^id}
    conversation = entry.destination_conversation_ref
    assert_received {:conversation_updated, ^conversation}
  end

  defp input!(overrides \\ []) do
    attributes =
      Keyword.merge(
        [
          actor: %{kind: :app, ref: "A123"},
          channel_ref: "C456",
          content: %{"text" => "A generic Slack message"},
          event_kind: :message,
          event_ref: "Ev123",
          message_ref: "1787832000.000100",
          occurred_at: @occurred_at,
          revision: 1,
          thread_ref: nil,
          workspace_ref: "T1C9FD29A9B6E"
        ],
        overrides
      )

    assert {:ok, input} = SlackInput.new(attributes)
    input
  end

  # A Slack voice message as the gateway records it: the recording kept, its
  # transcript still to come.
  defp voice_input!(event_ref) do
    assert {:ok, recording} =
             Artifacts.put(%{
               data: Ryker.TestTranscriber.recording("Roll back the payments deploy"),
               media_type: "audio/mp4",
               name: "audio_message.m4a",
               source_kind: "slack",
               source_ref: "T1C9FD29A9B6E:F" <> event_ref
             })

    input!(
      actor: %{kind: :user, ref: "U123"},
      content: %{
        "files" => [
          %{
            "artifact_ref" => recording.ref,
            "bytes" => recording.byte_size,
            "media_type" => recording.media_type,
            "name" => recording.name,
            "sha256" => recording.sha256,
            "status" => "available",
            "transcript_pending" => true
          }
        ],
        "text" => ""
      },
      event_ref: event_ref
    )
  end

  # The input `entry` waits behind at `now`, by the lane predicate the
  # dispatcher claims by; one that left the queue waits behind nothing.
  defp predecessor_id(%Entry{status: :pending} = entry, now) do
    case entry |> Entry.Query.queue_predecessor(now) |> Repo.fetch() do
      {:ok, predecessor} -> predecessor.id
      {:error, :not_found} -> nil
    end
  end

  defp predecessor_id(%Entry{}, _now), do: nil
end
