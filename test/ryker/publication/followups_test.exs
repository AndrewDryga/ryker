defmodule Ryker.Publication.FollowupsTest do
  use Ryker.DataCase, async: true
  import Ecto.Query
  alias Ryker.Admission.ConversationContext
  alias Ryker.Continuity
  alias Ryker.ControlPlane.{FailureExplanation, FailureProjection}
  alias Ryker.Episodes
  alias Ryker.Episodes.{Command, Event}
  alias Ryker.Fixtures.{DatabaseClock, GitHubActions}
  alias Ryker.Fixtures.Episodes, as: EpisodeFixtures
  alias Ryker.Fixtures.Publication, as: PublicationFixture
  alias Ryker.Ingress.{Inbox, Input}
  alias Ryker.Ingress.Inbox.Entry
  alias Ryker.Inspectors
  alias Ryker.Knowledge.KnowledgeSnapshot
  alias Ryker.Learning.ConversationObservation
  alias Ryker.Learning.LearningSources
  alias Ryker.Learning.Observations
  alias Ryker.Memories.{CaseRecord, Cases}
  alias Ryker.Publication.{Custody, Followup, FollowupExecutor, Followups, LifecycleEvent}
  alias Ryker.Publication.Publication
  alias Ryker.Records
  alias Ryker.Waits.EventWaits
  alias Ryker.Work.Cancellation
  alias Ryker.Work.Custody, as: WorkCustody
  alias Ryker.Work.DeliveryReceipt
  alias Ryker.Work.Session

  # A GitHub that reports the status it was given and says it was asked.
  defmodule GitHubReports do
    def get_publication_status(%{status: status, test_pid: test_pid}, _repository, _number) do
      send(test_pid, :github_asked)
      {:ok, status}
    end
  end

  @now ~U[2026-08-28 12:10:00.000000Z]

  # Structural changed-head variant of this file's existing typed GitHub
  # lifecycle observations: merging must not make an unreviewed head exact.
  test "a merged foreign head cannot be attributed to the reviewed publication" do
    %{publication: publication} = PublicationFixture.published!("audit-foreign-merge")
    assert {:ok, claim} = Followups.claim_poll("audit-foreign-merge", 60)

    status =
      publication
      |> lifecycle_status("passing", true, String.duplicate("b", 40))
      |> Map.put("head_sha", String.duplicate("d", 40))

    assert {:ok, followup} = Followups.store_poll(publication.ref, claim.lease_ref, status)
    assert followup.pr_state == :merged
    assert followup.merge_sha == status["merge_sha"]
    assert DateTime.to_iso8601(followup.merged_at) == "2026-08-28T12:05:00.000000Z"
    assert followup.checks_state == :unknown
    assert Repo.get!(Publication, publication.id).expected_remote_head_sha == status["head_sha"]
    changed = Repo.get_by!(LifecycleEvent, publication_id: publication.id, kind: :merged)
    assert changed.observation == status
    assert changed.wakeup_state == :none
  end

  # The next check of a follow-up that is never checked again.
  @never ~U[9999-01-01 00:00:00.000000Z]

  # An external edit made a draft stale. It merged minutes later, and the
  # stale card kept asking the requester to review it days after GitHub closed it.
  test "a closing webhook reconciles the merged state of an already stale draft" do
    %{publication: publication} = PublicationFixture.published!("merge-after-stale")
    head = String.duplicate("d", 40)
    mark_stale!(publication, head)
    Repo.update_all(Followup.Query.by_publication_id(publication.id), set: [next_poll_at: @never])

    webhook = %{
      "action" => "closed",
      "pull_request" => %{
        "state" => "closed",
        "number" => publication.pull_request_number,
        "head" => %{"sha" => head}
      }
    }

    assert Followups.nudge_github_event("acme/ryker", "pull_request", "merged", webhook) ==
             {:ok, :nudged}

    assert {:ok, claim} = Followups.claim_poll("merge-after-stale", 60)
    remote = Map.put(merged_status(publication), "head_sha", head)
    assert {:ok, followup} = Followups.store_poll(publication.ref, claim.lease_ref, remote)
    assert followup.pr_state == :merged
    assert followup.merge_sha == remote["merge_sha"]
    assert followup.checks_state == :unknown
    assert followup.next_poll_at == @never
    assert Repo.get!(Publication, publication.id).expected_remote_head_sha == head

    assert Repo.get_by!(LifecycleEvent, publication_id: publication.id, kind: :merged).wakeup_state ==
             :none
  end

  test "a stale draft resumes polling after upgrade even when GitHub sends no webhook" do
    %{publication: publication} = PublicationFixture.published!("poll-parked-draft")
    open = ended_status(publication, "stale")
    mark_stale!(publication, open["head_sha"])
    Repo.update_all(Followup.Query.by_publication_id(publication.id), set: [next_poll_at: @never])

    assert {:ok, claim} = Followups.claim_poll("poll-parked-draft", 60)
    polled_after = Repo.now!()
    assert {:ok, followup} = Followups.store_poll(publication.ref, claim.lease_ref, open)
    assert followup.pr_state == :stale
    assert_next_check(followup, ten_minutes_after: polled_after)
    assert Followups.claim_poll("poll-not-due", 60) == {:ok, nil}

    Repo.update_all(Followup.Query.by_publication_id(publication.id),
      set: [next_poll_at: Repo.now!()]
    )

    assert {:ok, claim} = Followups.claim_poll("poll-closed-draft", 60)

    assert {:ok, %{pr_state: :closed, next_poll_at: @never}} =
             Followups.store_poll(publication.ref, claim.lease_ref, %{open | "state" => "closed"})

    webhook = %{
      "action" => "reopened",
      "pull_request" => %{
        "state" => "open",
        "number" => publication.pull_request_number,
        "head" => %{"sha" => open["head_sha"]}
      }
    }

    assert Followups.nudge_github_event("acme/ryker", "pull_request", "reopened", webhook) ==
             {:ok, :nudged}

    assert {:ok, claim} = Followups.claim_poll("poll-reopened-draft", 60)

    assert {:ok, %{pr_state: :stale}} =
             Followups.store_poll(publication.ref, claim.lease_ref, open)
  end

  test "a late close reconciles GitHub facts without restarting expired verification" do
    %{publication: publication} =
      PublicationFixture.published!("late-merge", pull_request_number: 93)

    reach_deadline!(publication)

    Repo.update_all(Followup.Query.by_publication_id(publication.id),
      set: [pr_state: :stale, next_poll_at: @never]
    )

    assert {:ok, claim} = Followups.claim_poll("late-merge", 60)
    open = lifecycle_status(publication, "passing", false)
    foreign = %{open | "head_sha" => String.duplicate("d", 40)}

    assert {:ok, %{pr_state: :expired, checks_state: :unknown}} =
             Followups.store_poll(publication.ref, claim.lease_ref, foreign)

    webhook = %{
      "action" => "closed",
      "pull_request" => %{
        "state" => "closed",
        "number" => publication.pull_request_number,
        "head" => %{"sha" => publication.commit_sha}
      }
    }

    for {case_name, state} <- [
          {"unavailable", :unavailable},
          {"reopened", open},
          {"merged", merged_status(publication)}
        ] do
      assert Followups.nudge_github_event("acme/ryker", "pull_request", case_name, webhook) ==
               {:ok, :nudged}

      assert {:ok, claim} = Followups.claim_poll("late-merge", 60)
      store_late_poll!(publication, claim, state)
      assert Followups.claim_poll("late-merge", 60) == {:ok, nil}
    end

    event = Repo.get_by!(LifecycleEvent, publication_id: publication.id, kind: :merged)
    assert event.wakeup_state == :none
    assert event.summary == "GitHub merged the pull request."
  end

  defp store_late_poll!(publication, claim, :unavailable) do
    assert {:ok, %{pr_state: :expired, next_poll_at: @never}} =
             Followups.defer_poll(publication.ref, claim.lease_ref, 30, :github_unavailable)
  end

  defp store_late_poll!(publication, claim, %{"state" => state} = status) do
    expected = if state == "closed", do: :merged, else: :expired

    assert {:ok, %{pr_state: ^expected, next_poll_at: @never}} =
             Followups.store_poll(publication.ref, claim.lease_ref, status)
  end

  # Harvested 2026-10-29: a person's request to resolve PR conflicts sat behind
  # Ryker's own question for eleven hours. A second task stayed on its CI wait
  # after the retry passed and the PR merged. Receiving the event is not resuming it.
  test "a person's PR feedback resumes the question it answers exactly once" do
    %{episode: episode} = publication_wait!("feedback-wait", :input)
    input = %{feedback_input("feedback-wait") | occurred_at: Repo.now!(), event_kind: :message}
    assert {:ok, %{event: event}} = Followups.observe_github_feedback(input)
    assert {:ok, claim} = Followups.claim_delivery("feedback-wait", 60)
    assert {:ok, _} = Followups.admit_wakeup(event.ref, claim.lease_ref)

    current = Repo.get!(Episodes.Episode, episode.id)
    assert current.state == :working
    assert current.owner_ref == "turn:publication-feedback:#{event.id}"
    assert Repo.get_by!(Records.Record, ref: episode.owner_ref).status == :answered
    assert {:ok, _} = Followups.admit_wakeup(event.ref, claim.lease_ref)
    assert Repo.get!(Episodes.Episode, episode.id).semantic_version == current.semantic_version
  end

  for {kind, checks, merged} <- [{:checks, "passing", false}, {:merged, "passing", true}] do
    test "a #{kind} event resumes the exact publication wait" do
      %{episode: episode, publication: publication} =
        publication_wait!("lifecycle-wait-#{unquote(kind)}", :event)

      assert {:ok, claim} = Followups.claim_poll("lifecycle-wait-#{unquote(kind)}", 60)
      merge_sha = if unquote(merged), do: String.duplicate("b", 40)
      status = lifecycle_status(publication, unquote(checks), unquote(merged), merge_sha)
      assert {:ok, _} = Followups.store_poll(publication.ref, claim.lease_ref, status)
      event = Repo.get_by!(LifecycleEvent, publication_id: publication.id, kind: unquote(kind))
      assert event.wakeup_state == :pending
      deliver_pending!()

      current = Repo.get!(Episodes.Episode, episode.id)
      assert current.state == :working
      assert current.owner_ref == "turn:publication-verification:#{event.id}"
      assert Repo.get_by!(Records.Record, ref: episode.owner_ref).status == :answered
    end
  end

  for {kind, revision, expected} <- [
        {:input, :current, :none},
        {:event, :other, :none},
        {:event, :current, :pending}
      ] do
    test "a bare review on the #{revision} revision while waiting for #{kind} has wakeup #{expected}" do
      %{episode: episode, publication: publication} =
        publication_wait!("review-wait", unquote(kind))

      if unquote(kind) == :event do
        wait = Repo.get_by!(Records.Record, ref: episode.owner_ref)

        payload =
          wait.payload
          |> put_in(["event_matcher", "source_kind"], "github")
          |> put_in(["event_matcher", "match"], %{
            "event_name" => "pull_request_review",
            "payload" => %{"review" => %{"state" => "approved"}}
          })

        wait |> Ecto.Changeset.change(payload: payload) |> Repo.update!()
      end

      commit =
        if unquote(revision) == :current,
          do: publication.commit_sha,
          else: String.duplicate("f", 40)

      base = feedback_input("review-wait")

      content = %{
        "event_name" => "pull_request_review",
        "payload" => %{
          "action" => "submitted",
          "review" => %{"state" => "approved", "commit_id" => commit},
          "repository" => %{"full_name" => publication.github_repository},
          "pull_request" => %{"number" => publication.pull_request_number}
        }
      }

      input = %{base | content: content, occurred_at: Repo.now!(), event_kind: :message}
      assert {:ok, %{event: event}} = Followups.observe_github_feedback(input)
      assert event.wakeup_state == unquote(expected)
      assert {:ok, claim} = Followups.claim_delivery("review-wait", 60)
      assert {:ok, _} = Followups.admit_wakeup(event.ref, claim.lease_ref)
      expected_state = if unquote(expected) == :pending, do: :working, else: episode.state
      assert Repo.get!(Episodes.Episode, episode.id).state == expected_state
    end
  end

  test "bot feedback does not answer a person's outstanding question" do
    %{episode: episode} = publication_wait!("bot-question", :input)

    input = %{
      feedback_input("bot-question")
      | occurred_at: Repo.now!(),
        actor: %{kind: :bot, ref: "checks-bot"}
    }

    assert {:ok, %{event: event}} = Followups.observe_github_feedback(input)
    assert {:ok, claim} = Followups.claim_delivery("bot-question", 60)
    assert {:ok, _} = Followups.admit_wakeup(event.ref, claim.lease_ref)
    assert Repo.get!(Episodes.Episode, episode.id).state == :waiting_for_input
    assert Repo.get_by!(Records.Record, ref: episode.owner_ref).status == :open
  end

  # The check can finish while the continuation is still deciding how to wait.
  # Dropping it then strands the promise just as surely as dropping it in a wait.
  test "a passing check remains queued when its task is already running" do
    %{episode: episode, publication: publication} = publication_wait!("running-check", :event)

    assert {:ok, trigger} =
             Episodes.apply(
               EpisodeFixtures.admit_input(%{
                 episode_id: episode.id,
                 episode_key: episode.key,
                 native_input_id: "running-check-trigger",
                 occurred_at: Repo.now!(),
                 payload: %{"text" => "Continue checking the pull request."},
                 turn_ref: "running-check-turn",
                 destination: %{
                   transport: episode.destination_transport,
                   conversation_ref: episode.destination_conversation_ref,
                   thread_ref: episode.destination_thread_ref
                 }
               })
             )

    assert {:ok, resumed} =
             Episodes.apply(%Command.ResumeWait{
               episode_key: episode.key,
               expected_wait: %{kind: episode.owner_kind, ref: episode.owner_ref},
               occurred_at: Repo.now!(),
               resolution_ref: trigger.event.dedupe_key,
               turn_ref: "running-check-turn"
             })

    assert {:ok, claim} = Followups.claim_poll("running-check", 60)
    status = lifecycle_status(publication, "passing", false)
    assert {:ok, _} = Followups.store_poll(publication.ref, claim.lease_ref, status)
    deliver_pending!()

    current = Repo.get!(Episodes.Episode, episode.id)
    event = Repo.get_by!(LifecycleEvent, publication_id: publication.id, kind: :checks)
    assert event.wakeup_state == :admitted
    assert current.owner_ref == resumed.episode.owner_ref
    assert length(current.queued_input_refs) == length(resumed.episode.queued_input_refs) + 1
  end

  test "doubling a queued conversation reads its replies without copying the queue into every row" do
    %{episode: episode} = publication_wait!("pending-size", :input)

    # The failure list and background reconciliation scan this even for a one-row page.
    [small, large] =
      for batch <- 1..2 do
        for n <- 1..16 do
          suffix = "pending-#{batch}-#{n}"
          input = %{feedback_input(suffix) | occurred_at: Repo.now!(), event_kind: :message}
          admit_retained_reply!(episode, input, suffix)
        end

        {pending, reads} = Ryker.QueryWork.statements(fn -> Ryker.Waits.Inputs.pending(1) end)
        assert [%{episode: %{id: id}}] = pending
        assert id == episode.id
        Ryker.QueryWork.bytes_returned(reads, "episode_kernel_events")
      end

    assert large < small * 2.2
  end

  test "an already admitted human reply is visible and reconciled without rewriting its history" do
    %{episode: episode} = publication_wait!("stranded-reply", :input)
    input = %{feedback_input("stranded-reply") | occurred_at: Repo.now!(), event_kind: :message}

    # The old publication path admitted exactly this input but never resumed
    # its wait. A release must recover retained work, not only fix new arrivals.
    admitted = admit_retained_reply!(episode, input, "stranded-reply")

    # Failures read admissions and wait markers separately for every waiting
    # request, including those that could never resume.
    {pending, reads} = Ryker.QueryWork.statements(fn -> Ryker.Waits.Inputs.pending(100) end)
    assert Enum.any?(pending, &(&1.episode.id == episode.id))
    assert Ryker.QueryWork.count(reads, "episode_kernel_events") == 1

    assert {:ok, failures} = FailureProjection.list(%{})
    failure = Enum.find(failures, &(&1.kind == "waiting" and &1.episode_id == episode.id))
    assert failure
    assert {:ok, detail} = FailureProjection.fetch("waiting", episode.key)
    assert detail.episode_id == episode.id
    assert FailureExplanation.explain(failure).outlook == :automatic
    assert {:ok, _} = EventWaits.resume_due()
    current = Repo.get!(Episodes.Episode, episode.id)
    assert current.state == :working
    assert current.owner_ref == "stranded-reply-turn"
    assert Repo.get!(Event, admitted.event.id) == admitted.event
    assert {:ok, _} = EventWaits.resume_due()
    assert Repo.get!(Episodes.Episode, episode.id).semantic_version == current.semantic_version
    assert {:ok, failures} = FailureProjection.list(%{})
    refute Enum.any?(failures, &(&1.kind == "waiting" and &1.episode_id == episode.id))
  end

  test "an old successful check without an admitted input resumes without redelivering its notice" do
    %{episode: episode, publication: publication} = publication_wait!("old-success", :event)
    assert {:ok, claim} = Followups.claim_poll("old-success", 60)
    status = lifecycle_status(publication, "passing", false)
    assert {:ok, _} = Followups.store_poll(publication.ref, claim.lease_ref, status)
    event = Repo.get_by!(LifecycleEvent, publication_id: publication.id, kind: :checks)
    # The pre-fix host stored successful checks as history only.
    Repo.update!(Ecto.Changeset.change(event, wakeup_state: :none))
    deliver_pending!()
    original = Repo.get!(LifecycleEvent, event.id)
    assert Repo.get!(Episodes.Episode, episode.id).queued_input_refs == []
    assert original.delivery_state == :delivered

    assert {:ok, failures} = FailureProjection.list(%{})
    assert Enum.any?(failures, &(&1.kind == "waiting" and &1.episode_id == episode.id))
    assert {:ok, _} = EventWaits.resume_due()
    current = Repo.get!(Episodes.Episode, episode.id)
    assert current.state == :working
    recovered = Repo.get!(LifecycleEvent, event.id)
    assert recovered.wakeup_state == :admitted
    assert recovered.delivery_receipt == original.delivery_receipt
    assert recovered.occurred_at == original.occurred_at
    assert recovered.observation == original.observation
    assert recovered.delivery_state == :delivered
    assert {:ok, _} = EventWaits.resume_due()
    assert Repo.get!(Episodes.Episode, episode.id).semantic_version == current.semantic_version
  end

  test "a successful CI side watch resumes a task waiting primarily for its merge" do
    %{episode: episode, publication: publication, side: side} =
      publication_wait!("side-check", :event, %{"kind" => "checks"})

    owner = Repo.get_by!(Records.Record, ref: episode.owner_ref)
    assert {:ok, claim} = Followups.claim_poll("side-check", 60)
    status = lifecycle_status(publication, "passing", false)
    assert {:ok, _} = Followups.store_poll(publication.ref, claim.lease_ref, status)
    deliver_pending!()

    assert Repo.get!(Episodes.Episode, episode.id).state == :working
    assert Repo.get!(Records.Record, side.id).status == :answered
    assert Repo.get!(Records.Record, owner.id).status == :open
  end

  # The release hook stranded a CI side watch when the host timestamp was
  # 192 microseconds ahead of its later database-clock observation. A real
  # clock offset must not suppress the event or leave that task waiting.
  test "a CI side watch resumes when the database clock trails the host" do
    DatabaseClock.behind_host!()

    %{episode: episode, publication: publication, side: side} =
      publication_wait!("side-check-clock", :event, %{"kind" => "checks"})

    owner = Repo.get_by!(Records.Record, ref: episode.owner_ref)
    DatabaseClock.behind_host!()
    assert {:ok, claim} = Followups.claim_poll("side-check-clock", 60)
    status = lifecycle_status(publication, "passing", false)
    assert {:ok, _} = Followups.store_poll(publication.ref, claim.lease_ref, status)
    deliver_pending!()

    assert Repo.get!(Episodes.Episode, episode.id).state == :working
    assert Repo.get!(Records.Record, side.id).status == :answered
    assert Repo.get!(Records.Record, owner.id).status == :open
  end

  defp publication_wait!(suffix, kind, side_match \\ nil) do
    %{episode: episode, publication: publication} =
      PublicationFixture.published!(suffix,
        github_repository: "octo/feedback-equivalence",
        pull_request_number: 74
      )

    assert {:ok, active} =
             Episodes.apply(
               EpisodeFixtures.admit_input(%{
                 episode_id: episode.id,
                 episode_key: episode.key,
                 native_input_id: "wait-input:#{suffix}",
                 turn_ref: "wait-turn:#{suffix}",
                 occurred_at: Repo.now!(),
                 payload: %{"text" => "Continue reviewing this change."},
                 destination: %{
                   transport: episode.destination_transport,
                   conversation_ref: episode.destination_conversation_ref,
                   thread_ref: episode.destination_thread_ref
                 }
               })
             )

    assert {:ok, claim} = WorkCustody.claim_next("wait:#{suffix}", 60, :work)

    {record_kind, payload} =
      case kind do
        :input ->
          {"input_request",
           %{"question" => "Which review finding should be addressed?", "choices" => []}}

        :event ->
          {"event_wait",
           %{
             "kind" => "source_event",
             "deadline_at" => nil,
             "verification" =>
               "Read the check result for this pull request and finish its review.",
             "event_matcher" => %{
               "type" => "source_event",
               "source_kind" => "system",
               "poll_after" => nil,
               "on_timeout" => nil,
               "match" => %{
                 "kind" => "publication_lifecycle",
                 "publication" => %{"head_sha" => publication.commit_sha}
               }
             }
           }}
      end

    payload =
      if side_match,
        do: put_in(payload, ["event_matcher", "match", "lifecycle"], %{"kind" => "merged"}),
        else: payload

    assert {:ok, wait} =
             Records.create(Records.token(claim.turn), "wait:#{suffix}", record_kind, payload)

    side =
      if side_match do
        side_payload = put_in(payload, ["event_matcher", "match", "lifecycle"], side_match)

        assert {:ok, side} =
                 Records.create(
                   Records.token(claim.turn),
                   "side:#{suffix}",
                   "event_wait",
                   side_payload
                 )

        side
      end

    assert {:ok, waiting} =
             Episodes.apply(%Command.StartWait{
               episode_key: episode.key,
               expected_turn_ref: active.episode.owner_ref,
               kind: kind,
               wait_ref: wait.ref,
               occurred_at: Repo.now!()
             })

    %{episode: waiting.episode, publication: publication, claim: claim, side: side}
  end

  test "merging a task's pull request resumes its remaining verification exactly once" do
    # Access was granted by a merged change, but the task never checked it:
    # the merge was retained only as history, and polling stopped forever.
    %{publication: publication} = PublicationFixture.published!("merge-continuation")
    assert {:ok, claim} = Followups.claim_poll("merge-continuation", 60)
    status = lifecycle_status(publication, "pending", true, String.duplicate("b", 40))
    assert {:ok, _followup} = Followups.store_poll(publication.ref, claim.lease_ref, status)
    event = Repo.get_by!(LifecycleEvent, publication_id: publication.id, kind: :merged)
    assert event.wakeup_state == :pending
    deliver_pending!()

    assert [wake] =
             publication.episode_id
             |> Event.Query.by_episode_id()
             |> Repo.all()
             |> Enum.filter(
               &(&1.kind == :input_admitted and
                   get_in(&1.payload, ["payload", "content", "kind"]) == "publication_lifecycle")
             )

    content = wake.payload["payload"]["content"]
    assert content["task_card_delivered"] == false
    assert content["publication"]["merge_sha"] == status["merge_sha"]
    assert content["verification_request"] =~ "not deployment"
    assert content["verification_request"] =~ "read-only"
    assert content["verification_request"] =~ "resume automatically"
    assert Followups.claim_delivery("duplicate-merge", 60) == {:ok, nil}
  end

  test "a recorded merge appears in later history for its own thread" do
    # PR #91 stands in for the production merge that appeared on the task
    # timeline and woke verification, but was missing from conversation history.
    %{publication: publication} = PublicationFixture.published!("merge-history")
    assert {:ok, claim} = Followups.claim_poll("merge-history", 60)

    assert {:ok, _followup} =
             Followups.store_poll(
               publication.ref,
               claim.lease_ref,
               ended_status(publication, "merged")
             )

    event = Repo.get_by!(LifecycleEvent, publication_id: publication.id, kind: :merged)

    {:ok, workspace, _channel} =
      Ryker.ConversationRef.parse_slack(publication.destination_conversation_ref)

    current = %Entry{
      id: Ecto.UUID.generate(),
      actor_kind: :user,
      actor_ref: "U1",
      content: %{"text" => "Did it merge?"},
      event_kind: :message,
      execution_mode: :live,
      source_kind: "slack",
      source_ref: workspace,
      source_item_ref: "1789000023.000100",
      destination_transport: publication.destination_transport,
      destination_conversation_ref: publication.destination_conversation_ref,
      destination_thread_ref: publication.destination_thread_ref,
      occurred_at: DateTime.add(event.inserted_at, 1, :microsecond)
    }

    assert %{bundle: %{"messages" => [reply, merge]}, previous_answer: answer} =
             ConversationContext.capture(current)

    assert merge["source_message_ref"] == event.ref
    assert merge["content"]["text"] =~ "Draft PR #91 was merged."
    assert answer["message_ref"] == reply["source_message_ref"]

    assert ConversationContext.capture(%{current | occurred_at: event.inserted_at}).bundle[
             "messages"
           ] == [reply]

    assert ConversationContext.capture(%{current | destination_thread_ref: "another-thread"}).bundle[
             "messages"
           ] == []
  end

  test "merge verification follows the exact queued input into its eventual consumer" do
    # A merge arrived while another input owned production work. Its eventual
    # consumer is turn:after:<prior>, not the merge event's requested turn.
    %{episode: episode, publication: publication} =
      PublicationFixture.published!("queued-merge-consumer")

    assert {:ok, _} =
             Episodes.apply(
               EpisodeFixtures.admit_input(%{
                 episode_id: episode.id,
                 episode_key: episode.key,
                 native_input_id: "busy:#{episode.id}",
                 turn_ref: "turn:busy:#{episode.id}",
                 occurred_at: Repo.now!(),
                 payload: %{"text" => "Check the same change."},
                 destination: %{
                   transport: episode.destination_transport,
                   conversation_ref: episode.destination_conversation_ref,
                   thread_ref: episode.destination_thread_ref
                 }
               })
             )

    woken = wake_on_deployment!(publication)
    a_minute_later!(publication)
    assert next_check!(publication) == :checked_task
    assert Repo.get_by!(Followup, publication_id: publication.id).verification_event_ref
    busy = Inspectors.episode(episode.key)
    consumer_ref = "turn:after:#{busy.owner_ref}"

    assert {:ok, _} =
             Episodes.apply(
               EpisodeFixtures.accept_result(%{
                 episode_key: episode.key,
                 expected_turn_ref: busy.owner_ref,
                 result_ref: "result:busy:#{episode.id}",
                 decision_reason: "Earlier input finished.",
                 delivery: :none,
                 delivery_ref: nil,
                 next_turn_ref: consumer_ref,
                 occurred_at: Repo.now!()
               })
             )

    a_minute_later!(publication)
    assert next_check!(publication) == :checked_task
    assert Repo.get_by!(Followup, publication_id: publication.id).verification_event_ref
    assert {:ok, consumer} = WorkCustody.claim_next("queued-merge-consumer", 60, :work)
    assert consumer.turn.turn_ref == consumer_ref
    assert {:ok, submission} = Inspectors.submission(consumer)

    assert {:ok, _} =
             WorkCustody.freeze_submission(
               episode.id,
               consumer_ref,
               consumer.lease_ref,
               submission,
               selected_input_refs: consumer.episode.active_input_refs
             )

    a_minute_later!(publication)
    assert next_check!(publication) == :checked_task
    followup = Repo.get_by!(Followup, publication_id: publication.id)
    assert followup.verification_event_ref == woken.verification_event_ref
    refute followup.verified_at

    assert {:ok, _} =
             Episodes.apply(
               EpisodeFixtures.accept_result(%{
                 episode_key: episode.key,
                 expected_turn_ref: consumer_ref,
                 result_ref: "result:consumer:#{episode.id}",
                 decision_reason: "Verified the merged change.",
                 delivery: :none,
                 delivery_ref: nil,
                 occurred_at: Repo.now!()
               })
             )

    a_minute_later!(publication)
    assert next_check!(publication) == :checked_task
    assert %DateTime{} = Repo.get_by!(Followup, publication_id: publication.id).verified_at
  end

  test "a follow-up waiting on its pull request's newer change is not a stalled queue" do
    # On 2026-09-28 PR #2's continuation committed a change that self-review
    # blocked. Its publication left :published, so the poller rightly stopped
    # checking the pull request, but readiness still counted the due poll:
    # /readyz said "queue not draining: publication_followup" and every
    # deploy stopped the verified release and refused to pin it.
    %{publication: publication} = PublicationFixture.published!("waits-for-review")
    overdue = DateTime.add(DateTime.utc_now(), -3_600, :second)

    Repo.update_all(from(f in Followup, where: f.publication_id == ^publication.id),
      set: [next_poll_at: overdue]
    )

    # What re-arming the task's review leaves once self-review blocks it.
    Repo.update_all(from(p in Publication, where: p.id == ^publication.id),
      set: [
        status: :blocked,
        approval_ref: nil,
        approved_at: nil,
        approved_by_actor_ref: nil,
        publication_receipt: nil,
        publication_receipt_fingerprint: nil,
        published_at: nil,
        published_delivery_receipt: nil,
        published_delivery_receipt_fingerprint: nil
      ]
    )

    assert Followups.claim_poll("publication-followup:waits", 60) == {:ok, nil}
    assert {:ok, snapshot} = Ryker.Observability.snapshot(900)
    assert Enum.find(snapshot.queues, &(&1.name == :publication_followup)).claimable == 0
    refute :publication_followup in snapshot.stalled_queues

    # The same poll of a published pull request is overdue work.
    Repo.insert!(publication, on_conflict: :replace_all, conflict_target: :id)
    assert {:ok, snapshot} = Ryker.Observability.snapshot(900)
    assert :publication_followup in snapshot.stalled_queues
  end

  test "published work survives checks, merge, exact deployment correlation, and verification wakeup" do
    %{episode: episode, publication: publication} = PublicationFixture.published!("followup")

    followup = Repo.get_by!(Followup, publication_id: publication.id)
    assert followup.pr_state == :open
    assert followup.checks_state == :unknown

    assert {:ok, check_claim} = Followups.claim_poll("publication-followup:checks", 60)
    assert check_claim.publication.id == publication.id

    passing = lifecycle_status(publication, "passing", false)

    assert {:ok, passed} =
             Followups.store_poll(publication.ref, check_claim.lease_ref, passing)

    assert passed.checks_state == :passing
    assert passed.checks_passed == 2
    assert passed.lease_ref == nil

    assert %LifecycleEvent{kind: :checks, state: :succeeded} =
             Repo.get_by!(LifecycleEvent, publication_id: publication.id, kind: :checks)

    deliver_pending!()

    Repo.update_all(
      from(saved in Followup, where: saved.id == ^followup.id),
      set: [next_poll_at: @now]
    )

    assert {:ok, merge_claim} = Followups.claim_poll("publication-followup:merge", 60)
    merge_sha = String.duplicate("b", 40)
    merged = lifecycle_status(publication, "passing", true, merge_sha)

    assert {:ok, merged_followup} =
             Followups.store_poll(publication.ref, merge_claim.lease_ref, merged)

    assert merged_followup.pr_state == :merged
    assert merged_followup.merge_sha == merge_sha

    unrelated = typed_lifecycle_input(["unrelated"], "deployment", "succeeded")
    assert Followups.observe_input(unrelated) == {:ok, 0}

    correlated =
      typed_lifecycle_input(
        [publication.branch_ref, publication.commit_sha],
        "deployment",
        "succeeded"
      )

    assert Followups.observe_input(correlated) == {:ok, 1}
    assert Followups.observe_input(correlated) == {:ok, 0}

    deployment =
      Repo.get_by!(LifecycleEvent,
        publication_id: publication.id,
        kind: :deployment,
        state: :succeeded
      )

    assert deployment.wakeup_state == :pending
    deliver_pending!()

    assert resumed = Ryker.Inspectors.episode(episode.key)
    assert resumed.state == :working
    merge_event = Repo.get_by!(LifecycleEvent, publication_id: publication.id, kind: :merged)
    assert resumed.owner_ref == "turn:publication-verification:#{merge_event.id}"
    assert length(resumed.queued_input_refs) == 1

    stored_followup = Repo.get!(Followup, followup.id)
    assert stored_followup.verification_event_ref == deployment.ref

    assert stored_followup.verification_turn_ref ==
             "turn:publication-verification:#{deployment.id}"

    assert stored_followup.verification_sequence > 0
  end

  # The former own-PR wakeup granted a correction independently of repository policy.
  # It must remain a notice while the shared repair custody decides whether work is allowed.
  test "failing checks cannot bypass the repository CI policy by waking the original task" do
    %{episode: episode, publication: publication} = PublicationFixture.published!("ci-correction")

    assert {:ok, claim} = Followups.claim_poll("publication-followup:ci", 60)

    failing =
      publication
      |> lifecycle_status("failing", false)
      |> Map.merge(%{"checks_failed" => 2, "checks_passed" => 5, "checks_total" => 7})

    assert {:ok, _followup} = Followups.store_poll(publication.ref, claim.lease_ref, failing)

    assert %LifecycleEvent{state: :failed, wakeup_state: :pending} =
             event = Repo.get_by!(LifecycleEvent, publication_id: publication.id, kind: :checks)

    # A failure notice alone is not an authorized repair.
    refute publication.pull_request_number in Ryker.GitHub.Labels.active_pulls("github-main", %{
             repository_id: 99,
             repository_full_name: publication.github_repository
           })

    # The same red run observed again is the same fact, not a second correction.
    Repo.update_all(
      from(saved in Followup, where: saved.publication_id == ^publication.id),
      set: [next_poll_at: @now]
    )

    assert {:ok, repeat} = Followups.claim_poll("publication-followup:ci-repeat", 60)
    assert {:ok, _same} = Followups.store_poll(publication.ref, repeat.lease_ref, failing)

    assert [only] =
             Repo.all(
               from(saved in LifecycleEvent,
                 where: saved.publication_id == ^publication.id and saved.kind == :checks
               )
             )

    assert only.id == event.id

    deliver_pending!()

    assert current = Ryker.Inspectors.episode(episode.key)
    assert current.state == :complete
    assert Repo.get!(LifecycleEvent, event.id).wakeup_state == :none

    refute Repo.exists?(
             from(saved in Event,
               where:
                 saved.episode_id == ^episode.id and saved.kind == :input_admitted and
                   fragment(
                     "?::jsonb -> 'payload' -> 'content' ->> 'kind' = ?",
                     saved.payload,
                     "publication_lifecycle"
                   )
             )
           )
  end

  # The wait is a real deployment wakeup's: one whose turn never held the task
  # now ends at the first look, so a made-up turn could not show this.
  test "only the exact verification turn can satisfy a queued deployment wakeup" do
    %{episode: episode, publication: publication} =
      PublicationFixture.published!("exact-verification-turn")

    woken = wake_on_deployment!(publication)
    insert_result_event!(episode.id, woken.verification_sequence + 1, "turn:older-work")
    a_minute_later!(publication)

    assert {:ok, claim} = Followups.claim_poll("publication-followup:wrong-verification", 60)

    assert {:ok, not_verified} =
             Followups.reconcile_verification(publication.ref, claim.lease_ref, 60)

    assert not_verified.verified_at == nil

    insert_result_event!(episode.id, woken.verification_sequence + 2, woken.verification_turn_ref)
    a_minute_later!(publication)

    assert {:ok, exact_claim} =
             Followups.claim_poll("publication-followup:exact-verification", 60)

    assert {:ok, verified} =
             Followups.reconcile_verification(publication.ref, exact_claim.lease_ref, 60)

    assert %DateTime{} = verified.verified_at
  end

  # This test once put the next check a day after a fixed date that has since
  # passed, so the check was due without the webhook and the test proved
  # nothing. The day now counts from the clock the run reads.
  test "GitHub webhook nudges only the exact recorded pull request and head" do
    %{publication: publication} = PublicationFixture.published!("nudge", pull_request_number: 92)
    head_sha = publication.commit_sha

    Repo.update_all(
      from(followup in Followup, where: followup.publication_id == ^publication.id),
      set: [next_poll_at: DateTime.add(Repo.now!(), 1, :day)]
    )

    assert Followups.claim_poll("publication-followup:webhook:early", 60) == {:ok, nil}

    payload = %{
      "pull_request" => %{"head" => %{"sha" => head_sha}, "number" => 92}
    }

    crossed = put_in(payload, ["pull_request", "head", "sha"], String.duplicate("c", 40))

    # A head other than the one this publication recorded changes nothing.
    assert Followups.nudge_github_event(
             "acme/ryker",
             "pull_request",
             "delivery:2",
             crossed
           ) == {:ok, :ignored}

    assert Followups.claim_poll("publication-followup:webhook:crossed", 60) == {:ok, nil}

    assert Followups.nudge_github_event("acme/ryker", "pull_request", "delivery:1", payload) ==
             {:ok, :nudged}

    assert {:ok, %{publication: %{id: nudged}}} =
             Followups.claim_poll("publication-followup:webhook", 60)

    assert nudged == publication.id
  end

  # The live install listens on 127.0.0.1 only and had never received a GitHub
  # webhook. On 2026-09-27 its pull request AndrewDryga/test#2 sat after its
  # first poll with the next check in the year 9999: nothing would ever have
  # told Ryker it merged, closed or went red, and red checks are what wake the
  # task to fix its own change.
  test "an open pull request is checked again ten minutes after each poll, with no webhook" do
    %{publication: publication} = PublicationFixture.published!("open-recheck")

    assert {:ok, first} = Followups.claim_poll("publication-followup:open-recheck", 60)
    polled_after = Repo.now!()
    pending = lifecycle_status(publication, "pending", false)
    assert {:ok, polled} = Followups.store_poll(publication.ref, first.lease_ref, pending)
    assert polled.pr_state == :open
    assert_next_check(polled, ten_minutes_after: polled_after)

    # Ten minutes on the checks have gone red; the pull request is still open.
    Repo.update_all(
      from(saved in Followup, where: saved.publication_id == ^publication.id),
      set: [next_poll_at: @now]
    )

    assert {:ok, second} = Followups.claim_poll("publication-followup:open-recheck:again", 60)
    polled_after = Repo.now!()
    failing = lifecycle_status(publication, "failing", false)
    assert {:ok, polled} = Followups.store_poll(publication.ref, second.lease_ref, failing)
    assert polled.pr_state == :open
    assert_next_check(polled, ten_minutes_after: polled_after)
  end

  # A merge, a close and the deadline settle automatic polling. A pull request
  # whose head moved can still later merge or close.
  for ending <- ~w(merged closed expired) do
    test "a #{ending} pull request is not checked again" do
      %{publication: publication} = PublicationFixture.published!("ended-#{unquote(ending)}")
      if unquote(ending) == "expired", do: reach_deadline!(publication)

      assert {:ok, claim} = Followups.claim_poll("publication-followup:ended", 60)
      status = ended_status(publication, unquote(ending))
      assert {:ok, ended} = Followups.store_poll(publication.ref, claim.lease_ref, status)
      assert Atom.to_string(ended.pr_state) == unquote(ending)
      assert ended.next_poll_at == @never
    end
  end

  test "a GitHub webhook makes an open pull request's next check due at once" do
    %{publication: publication} =
      PublicationFixture.published!("nudge-recheck", pull_request_number: 94)

    assert {:ok, claim} = Followups.claim_poll("publication-followup:nudge-recheck", 60)
    pending = lifecycle_status(publication, "pending", false)
    assert {:ok, _polled} = Followups.store_poll(publication.ref, claim.lease_ref, pending)

    # Its next check is ten minutes out, so nothing is due yet.
    assert Followups.claim_poll("publication-followup:nudge-recheck:early", 60) == {:ok, nil}

    check_run = %{
      "check_run" => %{
        "head_sha" => publication.commit_sha,
        "pull_requests" => [%{"number" => 94}]
      }
    }

    assert Followups.nudge_github_event("acme/ryker", "check_run", "delivery:94", check_run) ==
             {:ok, :nudged}

    assert {:ok, nudged} = Followups.claim_poll("publication-followup:nudge-recheck:now", 60)
    assert nudged.publication.id == publication.id
  end

  # --- the wait for a woken task --------------------------------------------

  # Passing checks resume a task waiting for them, and Ryker waits for the woken turn before it asks
  # GitHub again. Only that turn accepting a result used to end the wait, so a
  # newer turn taking the task, a cancelled task or a blocked turn left the
  # pull request unchecked for good: nothing would notice it merge, close or go
  # green. A wakeup that finds the task busy is queued behind another turn and
  # never gets its own, so it was stuck the same way.
  for ending <- [:taken_over, :cancelled, :blocked] do
    test "an open pull request is checked at once when the turn its passed checks woke is #{String.replace(to_string(ending), "_", " ")}" do
      %{episode: episode, publication: publication} =
        publication_wait!("woken-#{unquote(ending)}", :event)

      woken = wake_on_passed_checks!(publication)
      end_woken_turn!(unquote(ending), episode, woken)

      a_minute_later!(publication)
      assert next_check!(publication) == :checked_task
      assert next_check!(publication) == :checked_github
      assert next_check!(publication) == :nothing_due
    end
  end

  test "an open pull request is checked at once when its passed checks find the task busy" do
    %{episode: episode, publication: publication} = PublicationFixture.published!("woken-busy")

    # A person's message has the task working on another turn, so the wakeup
    # waits in its queue and the turn it names never holds the task.
    assert {:ok, _transition} =
             Episodes.apply(
               EpisodeFixtures.admit_input(%{
                 destination: %{
                   conversation_ref: episode.destination_conversation_ref,
                   thread_ref: episode.destination_thread_ref,
                   transport: episode.destination_transport
                 },
                 episode_id: episode.id,
                 episode_key: episode.key,
                 native_input_id: "slack:message:busy:#{episode.id}",
                 occurred_at: Repo.now!(),
                 payload: %{"text" => "Also rename the flag."},
                 turn_ref: "turn:person:#{episode.id}"
               })
             )

    wake_on_passed_checks!(publication)
    a_minute_later!(publication)
    assert next_check!(publication) == :checked_task
    assert next_check!(publication) == :checked_github
  end

  # Coop stops any turn after an hour, so a woken turn still holding the task
  # by then is stuck or starting over, and waiting longer only leaves the pull
  # request unwatched.
  test "Ryker waits at most an hour for the turn passed checks woke before it checks the pull request again" do
    %{publication: publication} = publication_wait!("woken-hour", :event)
    woken = wake_on_passed_checks!(publication)
    assert {:ok, work} = WorkCustody.claim_next("work:woken-hour", 60, :work)
    assert work.turn.turn_ref == woken.verification_turn_ref

    # While the woken turn works, GitHub is not asked.
    a_minute_later!(publication)
    assert next_check!(publication) == :checked_task
    assert next_check!(publication) == :nothing_due

    wake_admitted!(woken, minutes_ago: 61)
    a_minute_later!(publication)
    assert next_check!(publication) == :checked_task
    assert next_check!(publication) == :checked_github
  end

  # While Ryker waits for the woken turn it does not ask GitHub, so a webhook
  # that arrives then only brings the wait's next look forward. The pull
  # request used to be checked ten minutes after the turn finished, so what the
  # webhook announced waited that long.
  test "a webhook that arrives while Ryker waits for the woken turn still gets its GitHub check" do
    %{episode: episode, publication: publication} =
      publication_wait!("woken-webhook", :event)

    woken = wake_on_passed_checks!(publication)

    check_run = %{
      "check_run" => %{
        "head_sha" => publication.commit_sha,
        "pull_requests" => [%{"number" => publication.pull_request_number}]
      }
    }

    assert Followups.nudge_github_event(
             publication.github_repository,
             "check_run",
             "delivery:95",
             check_run
           ) ==
             {:ok, :nudged}

    assert next_check!(publication) == :checked_task

    # The woken turn finishes its correction.
    insert_result_event!(
      episode.id,
      Repo.get!(Episodes.Episode, episode.id).next_sequence,
      woken.verification_turn_ref
    )

    a_minute_later!(publication)
    assert next_check!(publication) == :checked_task
    assert next_check!(publication) == :checked_github
  end

  test "review feedback fails closed when two publications claim one pull request" do
    PublicationFixture.published!("ambiguous-review-one",
      github_repository: "octo/ambiguous",
      pull_request_number: 73
    )

    PublicationFixture.published!("ambiguous-review-two",
      github_repository: "octo/ambiguous",
      pull_request_number: 73
    )

    base = lifecycle_input_with(:user, %{}, "ambiguous-review")

    input = %{
      base
      | content: %{
          "event_name" => "issue_comment",
          "payload" => %{
            "issue" => %{"number" => 73, "pull_request" => %{}},
            "repository" => %{"full_name" => "octo/ambiguous"}
          }
        },
        source: %{kind: "github", ref: "ryker-app"}
    }

    assert Followups.observe_github_feedback(input) ==
             {:error, :publication_review_feedback_ambiguous}

    assert Repo.aggregate(LifecycleEvent, :count) == 0
  end

  # A reviewer's comment on Ryker's pull request joins the task it reviews, and
  # the case kept of that task quotes it. Deleting or editing the comment on
  # GitHub reaches Ryker as review feedback, never as a message routing reads,
  # so it has to withdraw the case as it arrives, as a person's message does
  # (found in review, 2026-09-28).
  for {kind, revised} <- [edit: "edited", delete: "deleted"] do
    test "a review comment #{revised} on GitHub withdraws the case of the task it reviews" do
      %{episode: episode} =
        PublicationFixture.published!("review-case-#{unquote(kind)}",
          github_repository: "octo/feedback-equivalence",
          pull_request_number: 74
        )

      comment = %{feedback_input("review-case-#{unquote(kind)}") | event_kind: :message}

      assert {:ok, %{event: event, status: :recorded}} =
               Followups.observe_github_feedback(comment)

      assert {:ok, claim} = Followups.claim_delivery("publication-followup:review-case", 60)
      assert claim.event.id == event.id

      assert {:ok, %{wakeup_state: :admitted}} =
               Followups.admit_wakeup(event.ref, claim.lease_ref)

      revision = %{
        comment
        | event_kind: unquote(kind),
          event_ref: comment.event_ref <> ":#{unquote(revised)}",
          revision: 2
      }

      assert {:ok, %{status: :recorded}} = Followups.observe_github_feedback(revision)

      # The task finishes, and retention keeps its case.
      current = Repo.get!(Episodes.Episode, episode.id)

      assert {:ok, %{episode: %{state: :complete}}} =
               Episodes.apply(%Command.AcceptResult{
                 decision_reason: "The review was addressed.",
                 delivery: :none,
                 delivery_ref: nil,
                 episode_key: current.key,
                 expected_turn_ref: current.owner_ref,
                 next_turn_ref: nil,
                 occurred_at: DateTime.add(@now, 600, :second),
                 result_ref: "result:review-case:#{unquote(kind)}"
               })

      assert {:ok, %CaseRecord{status: :deleted, problem: "(deleted)", search_text: ""}} =
               Cases.capture(episode.id)
    end
  end

  # Andrew, 2026-09-30: "I added a PR comment but don't see any activity in ryker". PR #2's
  # task was updating its draft (its publication back in review and publish), and feedback
  # only matched a publication at rest, so GitHub's delivery was filed as noise. The pull
  # request stays open and the task's own through every update.
  unpublished = [
    publication_receipt: nil,
    publication_receipt_fingerprint: nil,
    published_at: nil,
    published_delivery_receipt: nil,
    published_delivery_receipt_fingerprint: nil
  ]

  # Review latest state clears the approval and re-reviews; Update draft PR is approved and
  # publishing. The pull request and its follow-up stay in both.
  for {status, changes} <- [
        review_pending:
          [
            approval_ref: nil,
            approved_at: nil,
            approved_by_actor_ref: nil,
            review_delivery_receipt: nil,
            review_delivery_receipt_fingerprint: nil,
            review_document: nil,
            review_expected_revision: nil,
            review_fingerprint: nil,
            reviewed_at: nil
          ] ++ unpublished,
        publish_pending: unpublished
      ] do
    test "a comment on the task's pull request reaches it while the PR is being updated (#{status})" do
      %{publication: publication} =
        PublicationFixture.published!("feedback-updating-#{unquote(status)}",
          github_repository: "octo/feedback-equivalence",
          pull_request_number: 74
        )

      Repo.update_all(
        from(saved in Publication, where: saved.id == ^publication.id),
        set: [{:status, unquote(status)} | unquote(changes)]
      )

      comment = %{feedback_input("feedback-updating-#{unquote(status)}") | event_kind: :message}
      assert {:ok, %{status: :recorded}} = Followups.observe_github_feedback(comment)
    end
  end

  test "a fresh human comment on an open PR reaches its original task after tracking expires" do
    # A month-old alert PR received an authorized update request. Routing
    # created a new task while the existing PR's publication stayed idle.
    %{publication: publication, episode: episode} =
      PublicationFixture.published!("feedback-after-deadline",
        github_repository: "octo/feedback-equivalence",
        pull_request_number: 74
      )

    parked = ~U[9999-01-01 00:00:00.000000Z]

    Repo.update_all(from(f in Followup, where: f.publication_id == ^publication.id),
      set: [pr_state: :expired, next_poll_at: parked]
    )

    comment = feedback_input("feedback-after-deadline")

    comment = %{
      comment
      | event_kind: :message,
        content: put_in(comment.content, ["payload", "issue", "state"], "open")
    }

    assert {:ok, :unmatched} ==
             Followups.observe_github_feedback(%{
               comment
               | actor: %{kind: :bot, ref: "github-bot:8"}
             })

    closed = put_in(comment.content, ["payload", "issue", "state"], "closed")
    assert {:ok, :unmatched} == Followups.observe_github_feedback(%{comment | content: closed})

    assert {:ok, %{event: event, status: :recorded}} = Followups.observe_github_feedback(comment)
    assert event.episode_id == episode.id
    assert event.publication_id == publication.id
    assert event.wakeup_state == :pending
    assert {:ok, claim} = Followups.claim_delivery("publication-followup:after-deadline", 60)
    assert claim.event.id == event.id
    assert {:ok, %{wakeup_state: :admitted}} = Followups.admit_wakeup(event.ref, claim.lease_ref)

    assert %{pr_state: :expired, next_poll_at: ^parked} =
             Repo.get_by!(Followup, publication_id: publication.id)
  end

  test "a comment on the pull request of a discarded change starts nothing" do
    %{publication: publication} =
      PublicationFixture.published!("feedback-discarded",
        github_repository: "octo/feedback-equivalence",
        pull_request_number: 74
      )

    Repo.update_all(
      from(saved in Publication, where: saved.id == ^publication.id),
      set: [status: :discarded]
    )

    comment = %{feedback_input("feedback-discarded") | event_kind: :message}
    assert Followups.observe_github_feedback(comment) == {:ok, :unmatched}
  end

  # A bot updating its own review comment, as a checks bot does with each run,
  # is not a person taking back their words.
  test "a bot updating its own review comment keeps the case of the task it reviews" do
    %{episode: episode} =
      PublicationFixture.published!("review-case-bot",
        github_repository: "octo/feedback-equivalence",
        pull_request_number: 74
      )

    base = feedback_input("review-case-bot")
    comment = %{base | actor: %{kind: :bot, ref: "checks-bot"}, event_kind: :message}
    assert {:ok, %{event: event, status: :recorded}} = Followups.observe_github_feedback(comment)
    assert {:ok, claim} = Followups.claim_delivery("publication-followup:review-case-bot", 60)
    assert claim.event.id == event.id
    assert {:ok, %{wakeup_state: :admitted}} = Followups.admit_wakeup(event.ref, claim.lease_ref)

    updated = %{
      comment
      | event_kind: :edit,
        event_ref: comment.event_ref <> ":run-2",
        revision: 2
    }

    assert {:ok, %{status: :recorded}} = Followups.observe_github_feedback(updated)

    current = Repo.get!(Episodes.Episode, episode.id)

    assert {:ok, %{episode: %{state: :complete}}} =
             Episodes.apply(%Command.AcceptResult{
               decision_reason: "The checks pass.",
               delivery: :none,
               delivery_ref: nil,
               episode_key: current.key,
               expected_turn_ref: current.owner_ref,
               next_turn_ref: nil,
               occurred_at: DateTime.add(@now, 600, :second),
               result_ref: "result:review-case:bot"
             })

    assert Cases.capture(episode.id) == {:ok, :skipped}
    refute Repo.get_by(CaseRecord, episode_id: episode.id)
  end

  test "authorized GitHub bot edits retain their actor and edit semantics on continuation" do
    %{episode: episode} =
      PublicationFixture.published!("bot-review-edit",
        github_repository: "octo/bot-review",
        pull_request_number: 74
      )

    base = lifecycle_input_with(:bot, %{}, "bot-review-edit")

    input = %{
      base
      | content: %{
          "event_name" => "issue_comment",
          "payload" => %{
            "issue" => %{"number" => 74, "pull_request" => %{}},
            "repository" => %{"full_name" => "octo/bot-review"}
          }
        },
        event_kind: :edit,
        source: %{kind: "github", ref: "ryker-app"},
        source_item_ref: "github:issue_comment:740"
    }

    assert {:ok, %{event: event, status: :recorded}} =
             Followups.observe_github_feedback(input)

    assert {:ok, claim} = Followups.claim_delivery("publication-followup:bot-edit", 60)
    assert claim.event.id == event.id
    assert {:ok, %{wakeup_state: :admitted}} = Followups.admit_wakeup(event.ref, claim.lease_ref)

    admitted =
      Repo.one!(
        from(saved in Event,
          where: saved.episode_id == ^episode.id and saved.kind == :input_admitted,
          order_by: [desc: saved.sequence],
          limit: 1
        )
      )

    assert get_in(admitted.payload, ["payload", "actor", "kind"]) == "bot"
    assert get_in(admitted.payload, ["payload", "event_kind"]) == "edit"
  end

  for changed_field <- [
        :actor,
        :source,
        :destination,
        :event_kind,
        :revision,
        :native_input_id,
        :source_item_ref,
        :source_capabilities,
        :occurred_at,
        :occurred_at_source,
        :content
      ] do
    test "GitHub feedback changing #{changed_field} is not an equivalent receipt" do
      # Coalescing transport retries must not hide a changed actor, scope, source
      # revision or document; integer and float JSON values also remain distinct.
      suffix = "feedback-distinct-#{unquote(changed_field)}"

      PublicationFixture.published!(suffix,
        github_repository: "octo/feedback-equivalence",
        pull_request_number: 74
      )

      input = feedback_input(suffix)
      assert {:ok, %{event: first, status: :recorded}} = Followups.observe_github_feedback(input)

      alternatives = %{
        actor: %{kind: :bot, ref: "another-actor"},
        source: %{kind: "github", ref: "another-app"},
        destination: %{input.destination | thread_ref: "another-thread"},
        event_kind: :edit,
        revision: input.revision + 1,
        native_input_id: input.native_input_id <> ":another",
        source_item_ref: "github:issue_comment:another",
        source_capabilities: %{"react" => %{"emoji_names" => ["eyes"]}},
        occurred_at: DateTime.add(input.occurred_at, 1, :second),
        occurred_at_source: :ingress,
        content: Map.put(input.content, "numeric_value", 1.0)
      }

      changed =
        input
        |> Map.put(:event_ref, input.event_ref <> ":changed")
        |> Map.put(unquote(changed_field), Map.fetch!(alternatives, unquote(changed_field)))

      assert {:ok, %{event: second, status: :recorded}} =
               Followups.observe_github_feedback(changed)

      assert second.id != first.id
      assert Repo.get!(LifecycleEvent, first.id) == first

      if unquote(changed_field) == :content do
        assert first.observation["content"]["numeric_value"] === 1
        assert second.observation["content"]["numeric_value"] === 1.0
      end
    end
  end

  for malformed <- [:not_a_map, :missing_content, :bad_content, :missing_identity, :bad_identity] do
    test "a #{malformed} historical feedback document cannot become duplicate authority" do
      # A malformed retained observation must neither crash a valid retry nor
      # silently inherit its authority by deleting the malformed fields.
      suffix = "feedback-malformed-#{unquote(malformed)}"

      PublicationFixture.published!(suffix,
        github_repository: "octo/feedback-equivalence",
        pull_request_number: 74
      )

      input = feedback_input(suffix)
      assert {:ok, %{event: first}} = Followups.observe_github_feedback(input)

      malformed =
        case unquote(malformed) do
          :not_a_map -> []
          :missing_content -> Map.delete(first.observation, "content")
          :bad_content -> Map.put(first.observation, "content", nil)
          :missing_identity -> Map.delete(first.observation, "event_ref")
          :bad_identity -> Map.put(first.observation, "event_ref", "")
        end

      Repo.update_all(from(event in LifecycleEvent, where: event.id == ^first.id),
        set: [observation: malformed]
      )

      retry = %{input | event_ref: input.event_ref <> ":retry"}
      assert {:ok, %{event: fresh, status: :recorded}} = Followups.observe_github_feedback(retry)
      assert fresh.id != first.id
      assert Repo.get!(LifecycleEvent, first.id).observation == malformed
    end
  end

  for event_kind <- [:edit, :delete],
      route <- [:matched, :closed, :tied, :reopened],
      event_kind == :edit or route != :tied do
    test "matched GitHub feedback stays private and a later #{route} #{event_kind} invalidates its warm session" do
      # Signed review feedback bypasses Admission. Without independent source
      # custody it either blocks useful Work or leaves its copied facts irrevocable.
      %{episode: episode, publication: publication} =
        PublicationFixture.published!("review-lineage-#{unquote(event_kind)}",
          conversation_ref: "slack:TREVIEW:C456",
          github_repository: "octo/private-review",
          pull_request_number: 74
        )

      for channel <- ["C456", "COTHER"] do
        Repo.insert!(%Ryker.Slack.ChannelMembership{
          id: Ecto.UUID.generate(),
          generation: 1,
          workspace_ref: "TREVIEW",
          channel_ref: channel,
          status: :joined,
          private: false,
          external_shared: false,
          joined_at: @now
        })
      end

      base = lifecycle_input_with(:user, %{}, "review-lineage")

      input = %{
        base
        | source: %{kind: "github", ref: "ryker-app"},
          destination: %{
            transport: "github",
            conversation_ref: "github:ryker-app:octo/private-review:pull:74",
            thread_ref: nil
          },
          event_kind: if(unquote(route) == :tied, do: unquote(event_kind), else: :message),
          content: %{
            "event_name" => "issue_comment",
            "payload" => %{
              "issue" => %{"number" => 74, "pull_request" => %{}},
              "repository" => %{"full_name" => "octo/private-review"}
            }
          }
      }

      {input, previous_source} =
        if unquote(route) == :reopened do
          pr_state!(publication, :closed)

          assert Followups.observe_github_feedback(input) == {:ok, :unmatched}

          assert {:ok, inbox} =
                   Inbox.record(input, revision_ties: :receipt_order)

          assert [receipt] = LearningSources.for_entry(inbox.entry)
          assert {:ok, scope} = Continuity.destination_context(inbox.entry, nil)

          pr_state!(publication, :open)

          {%{input | revision: input.revision + 1, event_ref: input.event_ref <> ":reopened"},
           {receipt, scope}}
        else
          {input, nil}
        end

      assert {:ok, %{event: event}} = Followups.observe_github_feedback(input)
      source = Repo.get_by(ConversationObservation, source_input_id: event.id)
      assert source != nil
      assert source.visibility == :private
      assert source.source_result_ref == "publication-feedback:#{event.id}"
      assert source.conversation_ref == episode.destination_conversation_ref

      if previous_source do
        {previous, previous_scope} = previous_source

        assert Repo.transaction(fn -> LearningSources.valid?([previous], previous_scope) end) ==
                 {:ok, false}

        assert Repo.aggregate(Entry, :count) == 1
      else
        assert Repo.aggregate(Entry, :count) == 0
      end

      assert {:ok, %{event: duplicate, status: :duplicate}} =
               Followups.observe_github_feedback(input)

      assert duplicate.id == event.id
      assert Repo.get!(ConversationObservation, source.id) == source

      assert Repo.transaction(fn ->
               Observations.record_publication_feedback_in_transaction(
                 event,
                 %{publication | episode_id: Ecto.UUID.generate()}
               )
             end) == {:ok, {:error, :publication_feedback_source_invalid}}

      assert {:ok, delivery} = Followups.claim_delivery("review-lineage", 60)
      assert {:ok, _} = Followups.admit_wakeup(event.ref, delivery.lease_ref)
      assert {:ok, claim} = WorkCustody.claim_next("review-lineage", 60, :work)
      assert {:ok, submission} = Inspectors.submission(claim)
      claim = %{claim | turn: %{claim.turn | submission: submission}}
      assert KnowledgeSnapshot.expose_submission(claim) == :ok
      assert [receipt] = KnowledgeSnapshot.session_sources(claim.session.id)
      assert receipt["source_input_id"] == event.id

      assert {:ok, scope} = Continuity.destination_context(episode, publication.repository)
      assert scope.visibility == :public
      assert Repo.transaction(fn -> LearningSources.valid?([receipt], scope) end) == {:ok, true}
      other_scope = %{scope | conversation_ref: "slack:TREVIEW:COTHER"}

      assert Repo.transaction(fn -> LearningSources.valid?([receipt], other_scope) end) ==
               {:ok, false}

      changed = %{
        input
        | event_ref: input.event_ref <> ":changed",
          revision: if(unquote(route) == :tied, do: input.revision, else: input.revision + 1),
          event_kind: unquote(event_kind),
          content: Map.put(input.content, "revision_marker", "changed")
      }

      if unquote(route) != :closed do
        assert {:ok, %{event: replacement}} = Followups.observe_github_feedback(changed)
        assert replacement.id != event.id
      else
        pr_state!(publication, :closed)

        assert Followups.observe_github_feedback(changed) == {:ok, :unmatched}

        assert {:ok, inbox} =
                 Inbox.record(changed, revision_ties: :receipt_order)

        assert [current] = LearningSources.for_entry(inbox.entry)
        assert {:ok, canonical_scope} = Continuity.destination_context(inbox.entry, nil)

        assert Repo.transaction(fn -> LearningSources.valid?([current], canonical_scope) end) ==
                 {:ok, true}
      end

      assert {:error, {:work_knowledge_context_stale, _, _}} =
               KnowledgeSnapshot.authorize_session(episode, claim.session)

      assert LearningSources.for_work_input(Input.document(input)) == nil

      if unquote(route) == :tied do
        quarantined = Repo.get!(ConversationObservation, source.id)
        assert quarantined.updated_at == source.updated_at
        assert String.starts_with?(quarantined.source_result_ref, "source-conflict:")
        assert LearningSources.for_work_input(Input.document(changed)) == nil
        assert {:ok, %{status: :duplicate}} = Followups.observe_github_feedback(input)
        assert Repo.get!(ConversationObservation, source.id) == quarantined

        newer = %{
          changed
          | revision: changed.revision + 1,
            event_ref: changed.event_ref <> ":newer"
        }

        assert {:ok, %{event: recovered}} = Followups.observe_github_feedback(newer)
        assert [current] = LearningSources.for_work_input(Input.document(newer))
        assert current["source_input_id"] == recovered.id
      else
        current = Repo.get!(ConversationObservation, source.id)

        assert Repo.transaction(fn ->
                 Observations.record_publication_feedback_in_transaction(
                   event,
                   publication
                 )
               end) == {:ok, :ok}

        assert Repo.get!(ConversationObservation, source.id) == current
      end
    end
  end

  test "every supported GitHub lifecycle envelope nudges only its exact pull request" do
    %{publication: publication} =
      PublicationFixture.published!("nudge-envelopes", pull_request_number: 93)

    sha = publication.commit_sha

    events = [
      {"check_run",
       %{
         "check_run" => %{
           "head_sha" => sha,
           "pull_requests" => [%{"number" => 93}]
         }
       }},
      {"check_suite",
       %{
         "check_suite" => %{
           "head_sha" => sha,
           "pull_requests" => [%{"number" => 93}]
         }
       }},
      {"workflow_run",
       %{
         "workflow_run" => %{
           "head_commit" => %{"id" => sha},
           "pull_requests" => [%{"number" => 93}]
         }
       }}
    ]

    Enum.with_index(events, 1)
    |> Enum.each(fn {{event, payload}, index} ->
      assert Followups.nudge_github_event(
               "acme/ryker",
               event,
               "delivery:envelope:#{index}",
               payload
             ) == {:ok, :nudged}
    end)

    assert Followups.nudge_github_event(
             "acme/ryker",
             "status",
             "delivery:status",
             %{"sha" => sha}
           ) == {:ok, :ignored}

    assert Followups.nudge_github_event(
             "acme/ryker",
             "check_run",
             "delivery:malformed",
             %{"check_run" => %{"pull_requests" => []}}
           ) == {:ok, :ignored}

    assert Followups.nudge_github_event(
             "other/repository",
             "check_run",
             "delivery:other",
             elem(hd(events), 1)
           ) == {:ok, :ignored}
  end

  test "only exact typed deployment signals can correlate publications" do
    %{publication: publication} = PublicationFixture.published!("nested-signals")
    merge_sha = String.duplicate("d", 40)

    Repo.update_all(
      from(followup in Followup, where: followup.publication_id == ^publication.id),
      set: [merge_sha: merge_sha, pr_state: :merged]
    )

    assert Followups.observe_input(
             lifecycle_input_with(
               :user,
               %{
                 "deployment" => publication.pull_request_url,
                 "status" => "succeeded"
               },
               "human"
             )
           ) == {:ok, 0}

    terraform =
      typed_lifecycle_content([publication.pull_request_url], "terraform", "succeeded")

    assert Followups.observe_input(lifecycle_input_with(:app, terraform, "terraform")) ==
             {:ok, 0}

    assert Followups.observe_input(authorized_lifecycle_input(terraform, "terraform")) ==
             {:ok, 1}

    deployment_failure =
      typed_lifecycle_content([publication.branch_ref], "deployment", "failed")

    assert Followups.observe_input(
             lifecycle_input_with(:bot, deployment_failure, "deployment-failed")
           ) == {:ok, 0}

    assert Followups.observe_input(
             authorized_lifecycle_input(deployment_failure, "deployment-failed")
           ) == {:ok, 1}

    deployment_pending =
      typed_lifecycle_content([publication.commit_sha], "deployment", "pending")

    assert Followups.observe_input(
             lifecycle_input_with(:system, deployment_pending, "deployment-pending")
           ) == {:ok, 0}

    assert Followups.observe_input(
             authorized_lifecycle_input(deployment_pending, "deployment-pending")
           ) == {:ok, 1}

    unknown =
      typed_lifecycle_content([publication.commit_sha], "deployment", "unexpected")

    assert Followups.observe_input(authorized_lifecycle_input(unknown, "unknown")) == {:ok, 0}

    heuristic = %{
      "events" => [
        %{"deployment" => publication.branch_ref},
        %{"conclusion" => "succeeded"}
      ]
    }

    assert Followups.observe_input(authorized_lifecycle_input(heuristic, "heuristic")) ==
             {:ok, 0}

    events =
      Repo.all(
        from(event in LifecycleEvent,
          where: event.publication_id == ^publication.id,
          order_by: [asc: event.kind, asc: event.state]
        )
      )

    assert Enum.map(events, &{&1.kind, &1.state}) == [
             {:deployment, :failed},
             {:deployment, :pending},
             {:terraform, :succeeded}
           ]

    assert Enum.find(events, &(&1.kind == :terraform)).summary =~ "Terraform succeeded"
    assert Enum.find(events, &(&1.state == :failed)).wakeup_state == :pending
    assert Enum.find(events, &(&1.state == :pending)).wakeup_state == :none
  end

  test "lifecycle source scope and repository identity prevent cross-repository branch matches" do
    %{publication: ryker} = PublicationFixture.published!("scoped-ryker")

    %{publication: other} =
      PublicationFixture.published!("scoped-other",
        repository: "other",
        github_repository: "acme/other",
        pull_request_number: 92
      )

    branch_ref = "refs/heads/release/shared"
    merge_sha = String.duplicate("f", 40)
    ids = [ryker.id, other.id]

    Repo.update_all(
      from(publication in Publication, where: publication.id in ^ids),
      set: [branch_ref: branch_ref]
    )

    Repo.update_all(
      from(followup in Followup, where: followup.publication_id in ^ids),
      set: [merge_sha: merge_sha, pr_state: :merged]
    )

    signal = typed_lifecycle_input(["release/shared"], "deployment", "succeeded")
    assert Followups.observe_input(signal) == {:ok, 1}

    assert Repo.get_by(LifecycleEvent,
             publication_id: ryker.id,
             kind: :deployment,
             state: :succeeded
           )

    refute Repo.get_by(LifecycleEvent, publication_id: other.id, kind: :deployment)

    unauthorized =
      put_in(
        signal.source_capabilities,
        ["publication_lifecycle", "repositories"],
        ["other"]
      )
      |> then(&%{signal | source_capabilities: &1})

    assert Followups.observe_input(unauthorized) == {:ok, 0}
  end

  # Closing a PR generated another reply in the review thread that requested
  # the edit, even though GitHub already showed the outcome there.
  for thread <- ["github:github-main:pull:91", "github:github-main:pull:91:review-thread:9000"],
      changed <- [false, true] do
    test "closure stops polling without posting to #{thread} (head changed: #{changed})" do
      publication = github_publication!(unquote(thread), 17)
      assert {:ok, claim} = Followups.claim_poll("github-close", 60)
      status = ended_status(publication, "closed")

      status =
        if unquote(changed), do: %{status | "head_sha" => String.duplicate("d", 40)}, else: status

      assert {:ok, %{pr_state: :closed, next_poll_at: @never, lease_ref: nil}} =
               Followups.store_poll(publication.ref, claim.lease_ref, status)

      assert Followups.claim_delivery("github-close", 60) == {:ok, nil}
      assert Followups.claim_poll("github-close", 60) == {:ok, nil}
      assert Repo.get_by!(Followup, publication_id: publication.id).pr_state == :closed
    end
  end

  # A late reopen webhook can prompt another poll after the PR closed again.
  test "a still closed PR does not resume check notifications or repairs" do
    publication = github_publication!("github:github-main:pull:91", 17)
    pr_state!(publication, :closed)
    assert {:ok, claim} = Followups.claim_poll("github-close", 60)
    status = %{lifecycle_status(publication, "failing", false) | "state" => "closed"}

    assert {:ok, %{pr_state: :closed}} =
             Followups.store_poll(publication.ref, claim.lease_ref, status)

    assert Followups.claim_delivery("github-close", 60) == {:ok, nil}
  end

  test "a separate issue receives the closure outcome without tracking details" do
    publication = github_publication!("github:github-main:issue:91", 17)
    assert {:ok, claim} = Followups.claim_poll("github-close", 60)

    assert {:ok, _} =
             Followups.store_poll(
               publication.ref,
               claim.lease_ref,
               ended_status(publication, "closed")
             )

    assert {:ok, %{event: event}} = Followups.claim_delivery("github-close", 60)
    assert {:ok, request} = Followups.delivery_request(event)
    assert request.thread_ref == "github:github-main:issue:91"
    assert request.document["message"] == "PR #91 was closed without merging."
  end

  # All twelve checks passed after a correction. The automatic notice in
  # the very review thread that asked for it still named the PR by number.
  for {thread, state} <- [
        {"github:github-main:pull:91", "passing"},
        {"github:github-main:pull:91:review-thread:9000", "passing"},
        {"github:github-main:pull:91:review-thread:9000", "failing"}
      ] do
    test "a #{state} checks notice refers to this PR on #{thread}" do
      message = github_checks_notice!(unquote(thread), 17, unquote(state))
      assert message =~ "this PR"
      refute message =~ "91"
      refute message =~ "ready for human review or merge"
      if unquote(state) == "passing", do: assert(message =~ "(12 of 12)")
    end
  end

  for {thread, repository_id} <- [
        {"github:github-main:pull:92", 17},
        {"github:github-main:issue:91", 17},
        {"github:github-main:pull:91", 99}
      ] do
    test "a checks notice identifies the published PR on #{thread} in repository #{repository_id}" do
      message = github_checks_notice!(unquote(thread), unquote(repository_id), "passing")
      assert message =~ "#91"
      refute message =~ "this PR"
    end
  end

  test "a lifecycle update keeps exact lease and receipt custody until it is delivered" do
    %{publication: publication} = PublicationFixture.published!("manual-check")

    assert {:ok, claim} = Followups.claim_poll("publication-followup:manual", 60)
    assert {:ok, renewed} = Followups.renew_poll(publication.ref, claim.lease_ref, 120)
    assert renewed.lease_ref == claim.lease_ref

    passing = lifecycle_status(publication, "passing", false)
    assert {:ok, _stored} = Followups.store_poll(publication.ref, claim.lease_ref, passing)

    event = Repo.get_by!(LifecycleEvent, publication_id: publication.id, kind: :checks)
    assert event.state == :succeeded

    assert {:ok, delivery_claim} =
             Followups.claim_delivery("publication-followup:manual-delivery", 60)

    assert delivery_claim.event.id == event.id

    assert {:ok, renewed_event} =
             Followups.renew_delivery(event.ref, delivery_claim.lease_ref, 120)

    assert renewed_event.lease_ref == delivery_claim.lease_ref
    assert {:ok, request} = Followups.delivery_request(renewed_event)
    # A retry could exhaust a busy Slack channel's history before looking for this update.
    assert request.frozen_at == event.inserted_at
    assert request.document["message"] =~ "GitHub checks passed"
    assert request.document["message"] =~ "#91"

    assert {:ok, deferred} =
             Followups.defer_delivery(event.ref, delivery_claim.lease_ref, 1, :slack_unavailable)

    assert deferred.last_error =~ "slack_unavailable"
    assert deferred.lease_ref == nil

    Repo.update_all(
      from(saved in LifecycleEvent, where: saved.id == ^event.id),
      set: [next_attempt_at: @now]
    )

    assert {:ok, retry_claim} =
             Followups.claim_delivery("publication-followup:manual-delivery-retry", 60)

    assert {:ok, admitted} = Followups.admit_wakeup(event.ref, retry_claim.lease_ref)
    assert admitted.wakeup_state == :none

    {:ok, receipt} =
      DeliveryReceipt.new(
        request.ref,
        request.transport,
        request.conversation_ref,
        request.thread_ref,
        "message:manual-check"
      )

    assert {:ok, delivered} =
             Followups.confirm_delivery(event.ref, retry_claim.lease_ref, receipt)

    assert delivered.delivery_state == :delivered
    assert {:ok, duplicate} = Followups.confirm_delivery(event.ref, "expired-lease", receipt)
    assert duplicate.id == delivered.id

    {:ok, crossed_receipt} =
      DeliveryReceipt.new(
        request.ref,
        request.transport,
        request.conversation_ref,
        request.thread_ref,
        "message:other"
      )

    assert Followups.confirm_delivery(event.ref, "expired-lease", crossed_receipt) ==
             {:error, :publication_lifecycle_delivery_conflict}

    assert Followups.delivery_request(delivered) ==
             {:error, :publication_lifecycle_delivery_not_pending}
  end

  test "failed, closed, stale, and deadline-expired pull requests become durable lifecycle facts" do
    %{publication: failed_publication} = PublicationFixture.published!("checks-failed")
    assert {:ok, failed_claim} = Followups.claim_poll("publication-followup:failed", 60)

    failing =
      failed_publication
      |> lifecycle_status("failing", false)
      |> Map.merge(%{"checks_failed" => 2, "checks_passed" => 0})

    assert {:ok, failed} =
             Followups.store_poll(failed_publication.ref, failed_claim.lease_ref, failing)

    assert failed.checks_state == :failing

    assert %LifecycleEvent{state: :failed} =
             Repo.get_by!(LifecycleEvent,
               publication_id: failed_publication.id,
               kind: :checks
             )

    Repo.update_all(
      from(saved in Followup, where: saved.publication_id == ^failed_publication.id),
      set: [next_poll_at: @now]
    )

    assert {:ok, close_claim} = Followups.claim_poll("publication-followup:closed", 60)
    closed = %{failing | "state" => "closed", "draft" => false}

    assert {:ok, closed_followup} =
             Followups.store_poll(failed_publication.ref, close_claim.lease_ref, closed)

    assert closed_followup.pr_state == :closed

    assert %LifecycleEvent{state: :stopped} =
             Repo.get_by!(LifecycleEvent,
               publication_id: failed_publication.id,
               kind: :closed
             )

    %{publication: stale_publication} = PublicationFixture.published!("stale-head")
    assert {:ok, stale_claim} = Followups.claim_poll("publication-followup:stale", 60)

    stale_status =
      stale_publication
      |> lifecycle_status("pending", false)
      |> Map.put("head_sha", String.duplicate("d", 40))

    assert {:ok, stale_followup} =
             Followups.store_poll(stale_publication.ref, stale_claim.lease_ref, stale_status)

    assert stale_followup.pr_state == :stale

    assert Repo.get!(Publication, stale_publication.id).expected_remote_head_sha ==
             stale_status["head_sha"]

    %{publication: expired_publication} = PublicationFixture.published!("deadline")

    Repo.update_all(
      from(saved in Followup, where: saved.publication_id == ^expired_publication.id),
      set: [
        deadline_at: @now,
        inserted_at: DateTime.add(@now, -1, :second),
        next_poll_at: @now
      ]
    )

    assert {:ok, deadline_claim} = Followups.claim_poll("publication-followup:deadline", 60)

    assert {:ok, expired_followup} =
             Followups.store_poll(
               expired_publication.ref,
               deadline_claim.lease_ref,
               lifecycle_status(expired_publication, "pending", false)
             )

    assert expired_followup.pr_state == :expired
  end

  # The agent corrected the failure and the host republished, so the pull request
  # tracks a newer head. A poll that was already in flight carries the older
  # head's result; letting it through would report checks green for an attempt
  # that observation predates. Two independent fences refuse it, and the test
  # names both because either one alone is a single point of failure.
  test "a late poll for an older head cannot green a newer attempt" do
    %{publication: publication} = PublicationFixture.published!("late-callback")
    older_head = publication.commit_sha

    assert {:ok, in_flight} = Followups.claim_poll("publication-followup:late", 60)
    assert in_flight.publication.id == publication.id

    # This poller's GitHub call outlived its lease, and meanwhile the corrected
    # candidate reached the same pull request, so the publication now records a
    # newer head.
    Repo.update_all(
      from(saved in Followup, where: saved.publication_id == ^publication.id),
      set: [lease_expires_at: @now]
    )

    newer_head = String.duplicate("f", 40)
    republish!(publication, newer_head)

    late =
      publication
      |> lifecycle_status("passing", false)
      |> Map.put("head_sha", older_head)

    # The recovery reset this follow-up, so the in-flight lease is no longer the
    # one that owns the poll.
    assert Followups.store_poll(publication.ref, in_flight.lease_ref, late) ==
             {:error, :publication_followup_lease_lost}

    assert Repo.get_by!(Followup, publication_id: publication.id).checks_state == :unknown

    # Even from a live lease, a result describing a head this publication is no
    # longer at cannot record a passing check.
    assert {:ok, fresh} = Followups.claim_poll("publication-followup:late-fresh", 60)

    assert {:ok, fenced} = Followups.store_poll(publication.ref, fresh.lease_ref, late)
    assert fenced.pr_state == :stale
    assert fenced.checks_state == :unknown

    refute Repo.get_by(LifecycleEvent,
             publication_id: publication.id,
             kind: :checks,
             state: :succeeded
           )
  end

  test "a stale published draft can be review-refreshed by exact generation" do
    %{publication: update_publication} = PublicationFixture.published!("stale-update")
    observed_update_head = String.duplicate("d", 40)
    mark_stale!(update_publication, observed_update_head)

    assert {:ok, %{publication: refreshed}} =
             Custody.recover(update_publication.ref, :update, 1)

    assert refreshed.status == :review_pending
    assert refreshed.recovery_generation == 2
    assert refreshed.review_generation == update_publication.review_generation + 1
    assert refreshed.expected_remote_head_sha == observed_update_head
    assert refreshed.branch_ref == update_publication.branch_ref
    assert refreshed.pull_request_number == update_publication.pull_request_number
    assert refreshed.publication_receipt == nil
    assert refreshed.published_delivery_receipt == nil
    assert refreshed.approval_ref == nil
    assert Repo.get_by!(Followup, publication_id: refreshed.id).pr_state == :open

    Repo.update_all(
      from(followup in Followup, where: followup.publication_id == ^refreshed.id),
      set: [next_poll_at: @now]
    )

    assert Followups.claim_poll("publication-followup:re-review", 60) == {:ok, nil}

    pr_state!(refreshed, :open)

    Repo.update_all(
      from(publication in Publication, where: publication.id == ^refreshed.id),
      set: [
        approval_ref: "interaction:republish",
        approved_at: @now,
        approved_by_actor_ref: "slack:user:U-operator",
        last_error_code: "publication_branch_changed",
        last_error_detail: "The draft head changed again before the leased push.",
        review_delivery_receipt: update_publication.review_delivery_receipt,
        review_delivery_receipt_fingerprint:
          update_publication.review_delivery_receipt_fingerprint,
        review_document: update_publication.review_document,
        review_fingerprint: update_publication.review_fingerprint,
        reviewed_at: update_publication.reviewed_at,
        status: :publish_pending
      ]
    )

    assert {:ok, %{publication: conflict_refreshed}} =
             Custody.recover(update_publication.ref, :update, 2)

    assert conflict_refreshed.status == :review_pending
    assert conflict_refreshed.recovery_generation == 3
    assert conflict_refreshed.approval_ref == nil
  end

  test "a stale published draft can be discarded by exact generation" do
    %{publication: discard_publication} = PublicationFixture.published!("stale-discard")
    observed_discard_head = String.duplicate("e", 40)
    mark_stale!(discard_publication, observed_discard_head)

    assert {:ok, %{publication: discarded}} =
             Custody.recover(discard_publication.ref, :discard, 1)

    assert discarded.status == :discarded
    assert discarded.recovery_generation == 2
    assert discarded.expected_remote_head_sha == observed_discard_head
    assert discarded.publication_receipt == discard_publication.publication_receipt

    assert discarded.published_delivery_receipt ==
             discard_publication.published_delivery_receipt
  end

  test "follow-up public boundaries fail closed without queue mutation" do
    assert {:error, _reason} = Followups.claim_poll("", 0)
    assert {:error, _reason} = Followups.claim_delivery("", 0)
    assert Followups.nudge_github_event(nil, nil, nil, nil) == {:ok, :ignored}

    assert Followups.nudge_github_event("acme/ryker", "unknown", "delivery", %{}) ==
             {:ok, :ignored}

    assert Followups.observe_input(%{}) ==
             {:error, {:invalid_publication_lifecycle_input, :input}}

    assert Followups.observe_github_feedback(%{}) ==
             {:error, {:invalid_publication_review_feedback, :input}}

    slack_input = lifecycle_input("ordinary Slack input", "message", "created")

    assert Followups.observe_github_feedback(slack_input) ==
             {:error, {:invalid_publication_review_feedback, :source}}

    github_input = %{
      slack_input
      | content: %{"event_name" => "push", "payload" => %{}},
        source: %{kind: "github", ref: "ryker-app"}
    }

    assert Followups.observe_github_feedback(github_input) == {:ok, :unmatched}

    unmatched_review = %{
      github_input
      | content: %{
          "event_name" => "issue_comment",
          "payload" => %{
            "issue" => %{"number" => 404, "pull_request" => %{}},
            "repository" => %{"full_name" => "octo/missing"}
          }
        }
    }

    assert Followups.observe_github_feedback(unmatched_review) == {:ok, :unmatched}

    assert {:error, _reason} = Followups.store_poll("publication", "lease", %{})
    assert {:error, _reason} = Followups.defer_poll("publication", "lease", 0, :failed)
    assert {:error, _reason} = Followups.reconcile_verification("publication", "lease", 0)
    assert {:error, _reason} = Followups.renew_poll("publication", "lease", 0)
    assert {:error, _reason} = Followups.renew_delivery("event", "lease", 0)
    assert {:error, _reason} = Followups.defer_delivery("event", "lease", 0, :failed)

    assert Followups.delivery_request(%{}) ==
             {:error, :publication_lifecycle_delivery_not_pending}

    assert Followups.renew_delivery("event:missing", "lease:1", 60) ==
             {:error, :publication_lifecycle_event_not_found}

    assert Followups.defer_delivery("event:missing", "lease:1", 60, :failed) ==
             {:error, :publication_lifecycle_event_not_found}

    assert Followups.admit_wakeup("event:missing", "lease:1") ==
             {:error, :publication_lifecycle_event_not_found}

    assert Followups.delivery_request(%LifecycleEvent{
             delivery_state: :pending,
             publication_id: Ecto.UUID.generate()
           }) == {:error, :publication_not_found}
  end

  # Each generation publishes a new head, often to the same pull request. The
  # follow-up kept the previous head's check state, so a new head that failed
  # the way the old one had recorded nothing and woke nobody (2026-10-04
  # review).
  test "a newly published head is judged by its own checks" do
    %{publication: publication} = PublicationFixture.published!("new-head-checks")

    assert {:ok, claim} = Followups.claim_poll("publication-followup:new-head:first", 60)
    red = lifecycle_status(publication, "failing", false)
    assert {:ok, _followup} = Followups.store_poll(publication.ref, claim.lease_ref, red)

    newer_head = String.duplicate("e", 40)
    republish!(publication, newer_head)
    republished = Repo.get!(Publication, publication.id)

    assert {:ok, rearmed} =
             Repo.transaction(fn ->
               Followups.arm_published_in_transaction(republished, Repo.now!())
             end)

    assert rearmed.checks_state == :unknown

    assert {:ok, claim} = Followups.claim_poll("publication-followup:new-head:second", 60)
    red_again = lifecycle_status(republished, "failing", false)
    assert {:ok, _followup} = Followups.store_poll(publication.ref, claim.lease_ref, red_again)

    heads =
      from(event in LifecycleEvent,
        where:
          event.publication_id == ^publication.id and event.kind == :checks and
            event.state == :failed
      )
      |> Repo.all()
      |> Enum.map(& &1.observation["head_sha"])

    assert Enum.sort(heads) == Enum.sort([publication.commit_sha, newer_head])
  end

  # A closed pull request was never checked again, so one a person reopened
  # was never tracked again either (2026-10-04 review).
  test "a pull request a person reopens is tracked again" do
    %{publication: publication} =
      PublicationFixture.published!("reopened", pull_request_number: 93)

    assert {:ok, claim} = Followups.claim_poll("publication-followup:reopened:closed", 60)
    closed = ended_status(publication, "closed")

    assert {:ok, %{pr_state: :closed}} =
             Followups.store_poll(publication.ref, claim.lease_ref, closed)

    reopened = %{
      "action" => "reopened",
      "pull_request" => %{
        "head" => %{"sha" => publication.commit_sha},
        "number" => 93,
        "state" => "open"
      }
    }

    assert Followups.nudge_github_event(
             "acme/ryker",
             "pull_request",
             "delivery:reopened",
             reopened
           ) ==
             {:ok, :nudged}

    assert {:ok, claim} = Followups.claim_poll("publication-followup:reopened:open", 60)
    polled_after = Repo.now!()
    open = lifecycle_status(publication, "pending", false)
    assert {:ok, tracked} = Followups.store_poll(publication.ref, claim.lease_ref, open)
    assert tracked.pr_state == :open
    assert_next_check(tracked, ten_minutes_after: polled_after)
  end

  # The deadline was checked only after a poll GitHub answered. A renamed or
  # transferred repository, a removed App or publication turned off failed
  # every poll, two minutes apart, forever, and the weekly report said the pull
  # request was waiting for review (2026-10-04 review).
  test "a pull request GitHub stops answering about still ends at its deadline" do
    %{publication: publication} = PublicationFixture.published!("unanswered-deadline")
    reach_deadline!(publication)

    assert {:ok, claim} = Followups.claim_poll("publication-followup:unanswered", 60)

    assert {:ok, ended} =
             Followups.defer_poll(publication.ref, claim.lease_ref, 120, {:github_status, 404})

    assert ended.pr_state == :expired
    assert ended.next_poll_at == @never

    assert %LifecycleEvent{state: :failed} =
             Repo.get_by!(LifecycleEvent, publication_id: publication.id, kind: :deadline)
  end

  test "a poll GitHub does not answer before the deadline is tried again" do
    %{publication: publication} = PublicationFixture.published!("unanswered-early")
    assert {:ok, claim} = Followups.claim_poll("publication-followup:unanswered-early", 60)
    failed_after = Repo.now!()

    assert {:ok, deferred} =
             Followups.defer_poll(publication.ref, claim.lease_ref, 120, {:github_status, 502})

    assert deferred.pr_state == :open
    assert deferred.failure_count == 1
    assert DateTime.diff(deferred.next_poll_at, failed_after) in 120..121
  end

  # The pull request as GitHub last reported it.
  defp pr_state!(publication, state) do
    Repo.update_all(from(f in Followup, where: f.publication_id == ^publication.id),
      set: [pr_state: state]
    )
  end

  defp deliver_pending! do
    case Followups.claim_delivery("publication-followup:delivery", 60) do
      {:ok, nil} ->
        :ok

      {:ok, claim} ->
        assert {:ok, _event} = Followups.admit_wakeup(claim.event.ref, claim.lease_ref)
        assert {:ok, request} = Followups.delivery_request(claim.event)

        {:ok, receipt} =
          DeliveryReceipt.new(
            request.ref,
            request.transport,
            request.conversation_ref,
            request.thread_ref,
            "message:#{claim.event.id}"
          )

        assert {:ok, _event} =
                 Followups.confirm_delivery(claim.event.ref, claim.lease_ref, receipt)

        deliver_pending!()
    end
  end

  defp github_publication!(thread, repository_id) do
    %{publication: publication} = PublicationFixture.published!("github-checks-notice")

    target =
      GitHubActions.publication_target(%{
        "number" => publication.pull_request_number,
        "head_ref" => publication.branch_ref
      })

    Repo.update_all(Session.Query.by_id(publication.session_id),
      set: [publication_target: target]
    )

    Repo.update_all(Publication.Query.by_id(publication.id),
      set: [
        destination_transport: "github",
        destination_conversation_ref: "github:github-main:repository:#{repository_id}",
        destination_thread_ref: thread
      ]
    )

    publication
  end

  defp github_checks_notice!(thread, repository_id, state) do
    publication = github_publication!(thread, repository_id)
    assert {:ok, claim} = Followups.claim_poll("github-checks-notice", 60)
    status = lifecycle_status(publication, state, false)
    failed = if state == "failing", do: 1, else: 0

    checks = %{
      status
      | "checks_total" => 12,
        "checks_passed" => 12 - failed,
        "checks_failed" => failed
    }

    assert {:ok, _} = Followups.store_poll(publication.ref, claim.lease_ref, checks)
    event = Repo.get_by!(LifecycleEvent, publication_id: publication.id, kind: :checks)
    assert {:ok, request} = Followups.delivery_request(event)
    assert request.thread_ref == thread
    request.document["message"]
  end

  defp lifecycle_status(publication, checks_state, merged, merge_sha \\ nil) do
    %{
      "base_ref" => "main",
      "checks_failed" => 0,
      "checks_passed" => 2,
      "checks_state" => checks_state,
      "checks_total" => 2,
      "checks_url" => "#{publication.pull_request_url}/checks",
      "draft" => not merged,
      "head_ref" => String.replace_prefix(publication.branch_ref, "refs/heads/", ""),
      "head_sha" => publication.commit_sha,
      "merge_sha" => merge_sha,
      "merged" => merged,
      "merged_at" => if(merged, do: "2026-08-28T12:05:00Z", else: nil),
      "number" => publication.pull_request_number,
      "state" => if(merged, do: "closed", else: "open"),
      "url" => publication.pull_request_url
    }
  end

  # The poll was stored at `polled_after` or a moment later.
  defp assert_next_check(followup, ten_minutes_after: polled_after) do
    expected = DateTime.add(polled_after, 10, :minute)

    assert DateTime.diff(followup.next_poll_at, expected, :millisecond) in 0..1_000,
           "next check at #{followup.next_poll_at}, expected ten minutes after #{polled_after}"
  end

  defp ended_status(publication, "merged"),
    do: lifecycle_status(publication, "passing", true, String.duplicate("b", 40))

  defp ended_status(publication, "closed"),
    do: %{lifecycle_status(publication, "pending", false) | "state" => "closed"}

  defp ended_status(publication, "stale"),
    do: %{
      lifecycle_status(publication, "pending", false)
      | "head_sha" => String.duplicate("d", 40)
    }

  defp ended_status(publication, "expired"), do: lifecycle_status(publication, "pending", false)

  defp reach_deadline!(publication) do
    Repo.update_all(
      from(saved in Followup, where: saved.publication_id == ^publication.id),
      set: [deadline_at: @now, inserted_at: DateTime.add(@now, -1, :second), next_poll_at: @now]
    )
  end

  # Passing checks resume the real saved wait and hand the task to its verification turn.
  defp wake_on_passed_checks!(publication) do
    assert {:ok, claim} = Followups.claim_poll("publication-followup:red", 60)
    passed = lifecycle_status(publication, "passing", false)
    assert {:ok, _followup} = Followups.store_poll(publication.ref, claim.lease_ref, passed)
    deliver_pending!()

    woken = Repo.get_by!(Followup, publication_id: publication.id)
    assert is_binary(woken.verification_turn_ref)
    woken
  end

  # A deployment of the merged pull request wakes the task to verify it.
  defp wake_on_deployment!(publication) do
    assert {:ok, claim} = Followups.claim_poll("publication-followup:merge", 60)

    assert {:ok, _merged} =
             Followups.store_poll(publication.ref, claim.lease_ref, merged_status(publication))

    deployed = typed_lifecycle_input([publication.branch_ref], "deployment", "succeeded")
    assert Followups.observe_input(deployed) == {:ok, 1}
    deliver_pending!()

    woken = Repo.get_by!(Followup, publication_id: publication.id)
    assert is_binary(woken.verification_turn_ref)
    woken
  end

  defp merged_status(publication),
    do: lifecycle_status(publication, "passing", true, String.duplicate("b", 40))

  defp end_woken_turn!(:taken_over, episode, woken) do
    assert {:ok, _transition} =
             Episodes.apply(%Command.TransferOwner{
               episode_key: episode.key,
               expected_owner: %{kind: :turn, ref: woken.verification_turn_ref},
               new_owner: %{kind: :turn, ref: "turn:newer:#{woken.id}"},
               occurred_at: Repo.now!(),
               transfer_ref: "transfer:newer:#{woken.id}"
             })
  end

  defp end_woken_turn!(:cancelled, episode, woken) do
    assert {:ok, _transition} =
             Episodes.apply(%Command.CancelEpisode{
               cancel_ref: "cancel:#{woken.id}",
               episode_key: episode.key,
               expected_owner: %{kind: :turn, ref: woken.verification_turn_ref},
               occurred_at: Repo.now!(),
               reason: "The task was closed."
             })
  end

  defp end_woken_turn!(:blocked, _episode, woken) do
    assert {:ok, work} = WorkCustody.claim_next("work:woken", 60, :work)
    assert work.turn.turn_ref == woken.verification_turn_ref

    assert {:ok, _blocking} =
             WorkCustody.request_block(
               work.episode.id,
               work.episode.key,
               work.turn.turn_ref,
               work.lease_ref,
               "The correction cannot continue."
             )

    assert {:ok, stopping} = WorkCustody.claim_next("work:woken-stop", 60, :work)

    assert {:ok, stopped} =
             Cancellation.absent_receipt(
               "ryker:work:create:#{work.session.id}:g#{work.session.create_generation}",
               nil,
               work.session.coop_session_id,
               if(work.session.coop_session_id, do: "closed"),
               if(work.session.coop_session_id, do: "ryker:work:cancel-close:#{work.turn.id}:g1")
             )

    assert {:ok, %{turn: %{status: :blocked}}} =
             WorkCustody.settle_cancellation(
               work.episode.id,
               work.episode.key,
               work.turn.turn_ref,
               stopping.lease_ref,
               stopped
             )
  end

  defp wake_admitted!(woken, minutes_ago: minutes) do
    {1, nil} =
      Repo.update_all(
        from(event in Event,
          where:
            event.episode_id == ^woken.episode_id and
              event.sequence == ^woken.verification_sequence
        ),
        set: [inserted_at: DateTime.add(Repo.now!(), -minutes, :minute)]
      )
  end

  # The minute between two looks at a woken task passes.
  defp a_minute_later!(publication) do
    {1, nil} =
      Repo.update_all(
        from(saved in Followup,
          where: saved.publication_id == ^publication.id and saved.next_poll_at < ^@never
        ),
        set: [next_poll_at: @now]
      )
  end

  # Runs the pull request's next check as the follow-up worker would, if one
  # is due, against a GitHub that reports `status`: by default still open with
  # its checks red. Says whether the check asked GitHub or only looked at the
  # woken task.
  defp next_check!(publication, status \\ nil) do
    status = status || lifecycle_status(publication, "failing", false)
    worker = "publication-followup:next:#{System.unique_integer([:positive])}"

    case Followups.claim_poll(worker, 60) do
      {:ok, nil} ->
        :nothing_due

      {:ok, claim} ->
        assert claim.publication.id == publication.id

        options = [
          adapters: %{"slack" => :unused},
          api: GitHubReports,
          client: %{status: status, test_pid: self()},
          interval_seconds: 60,
          lease_seconds: 60
        ]

        assert {:ok, _checked} = FollowupExecutor.run_poll(claim, options)

        receive do
          :github_asked -> :checked_github
        after
          0 -> :checked_task
        end
    end
  end

  # Exactly the row state `persist_publication/3` leaves once the corrected
  # candidate reaches the same pull request: a newer head, nothing outstanding.
  defp republish!(publication, head_sha) do
    {1, _rows} =
      Repo.update_all(
        from(row in Publication, where: row.id == ^publication.id),
        set: [commit_sha: head_sha, expected_remote_head_sha: nil]
      )

    :ok
  end

  defp mark_stale!(publication, head_sha) do
    Repo.update_all(
      from(saved in Followup, where: saved.publication_id == ^publication.id),
      set: [next_poll_at: @now]
    )

    assert {:ok, claim} = Followups.claim_poll("publication-followup:#{publication.id}", 60)

    status =
      publication
      |> lifecycle_status("pending", false)
      |> Map.put("head_sha", head_sha)

    assert {:ok, %Followup{pr_state: :stale}} =
             Followups.store_poll(publication.ref, claim.lease_ref, status)
  end

  defp lifecycle_input(text, event_type, status) do
    lifecycle_input_with(
      :app,
      %{
        "event_type" => event_type,
        "payload" => %{"message" => text, "status" => status}
      },
      "#{event_type}:#{status}:#{:erlang.phash2(text)}"
    )
  end

  defp typed_lifecycle_input(references, kind, state) do
    authorized_lifecycle_input(
      typed_lifecycle_content(references, kind, state),
      "#{kind}:#{state}:#{:erlang.phash2(references)}"
    )
  end

  defp typed_lifecycle_content(references, kind, state) do
    %{
      "event_type" => "responder.publication_lifecycle.v1",
      "payload" => %{
        "environment" => "production",
        "kind" => kind,
        "references" => references,
        "repository" => "ryker",
        "run_ref" => "deployment-run:#{Ecto.UUID.generate()}",
        "state" => state,
        "target" => "ryker"
      }
    }
  end

  defp authorized_lifecycle_input(content, suffix) do
    {:ok, input} =
      Input.new(%{
        actor: %{kind: :system, ref: "webhook-route:deployments"},
        content: content,
        destination: %{
          conversation_ref: "slack:T123:C-deployments",
          thread_ref: "deployment-thread",
          transport: "slack"
        },
        event_kind: :event,
        event_ref: "lifecycle:#{suffix}:#{Ecto.UUID.generate()}",
        native_input_id: "lifecycle-item:#{suffix}:#{Ecto.UUID.generate()}",
        occurred_at: @now,
        occurred_at_source: :source,
        revision: 1,
        source: %{kind: "webhook", ref: "deployments"},
        source_capabilities: %{
          "publication_lifecycle" => %{
            "environments" => ["production"],
            "kinds" => ["deployment", "terraform"],
            "repositories" => ["ryker"],
            "targets" => ["ryker"]
          }
        },
        source_item_ref: nil
      })

    input
  end

  defp admit_retained_reply!(episode, input, suffix) do
    assert {:ok, admitted} =
             Episodes.apply(%Command.AdmitInput{
               actor_ref: Input.actor_ref(input),
               destination: %{
                 transport: episode.destination_transport,
                 conversation_ref: episode.destination_conversation_ref,
                 thread_ref: episode.destination_thread_ref
               },
               episode_id: episode.id,
               episode_key: episode.key,
               native_input_id: input.native_input_id,
               occurred_at: input.occurred_at,
               payload: Input.document(input),
               revision: input.revision,
               turn_ref: "#{suffix}-turn"
             })

    admitted
  end

  defp feedback_input(suffix) do
    base = lifecycle_input_with(:user, %{}, suffix)

    %{
      base
      | source: %{kind: "github", ref: "ryker-app"},
        content: %{
          "event_name" => "issue_comment",
          "numeric_value" => 1,
          "payload" => %{
            "issue" => %{"number" => 74, "pull_request" => %{}},
            "repository" => %{"full_name" => "octo/feedback-equivalence"}
          }
        }
    }
  end

  defp lifecycle_input_with(actor_kind, content, suffix) do
    {:ok, input} =
      Input.new(%{
        actor: %{kind: actor_kind, ref: "lifecycle-actor"},
        content: content,
        destination: %{
          conversation_ref: "slack:T123:C-deployments",
          thread_ref: "deployment-thread",
          transport: "slack"
        },
        event_kind: :event,
        event_ref: "lifecycle:#{suffix}:#{Ecto.UUID.generate()}",
        native_input_id: "lifecycle-item:#{suffix}:#{Ecto.UUID.generate()}",
        occurred_at: @now,
        occurred_at_source: :source,
        revision: 1,
        source: %{kind: "slack", ref: "T123"},
        source_capabilities: %{},
        source_item_ref: nil
      })

    input
  end

  defp insert_result_event!(episode_id, sequence, turn_ref) do
    payload = %{
      "decision_reason" => "Verified exact deployment state.",
      "delivery" => "none",
      "delivery_ref" => nil,
      "episode_key" => "publication-verification-test",
      "expected_turn_ref" => turn_ref,
      "kind" => "accept_result",
      "next_turn_ref" => nil,
      "occurred_at" => DateTime.to_iso8601(@now),
      "result_ref" => "result:#{sequence}"
    }

    %Event{
      dedupe_key: "result:verification:#{sequence}",
      fingerprint: Ryker.CanonicalJSON.digest(payload),
      kind: :result_accepted,
      occurred_at: @now,
      payload: payload,
      sequence: sequence
    }
    |> Event.Changeset.insert(episode_id)
    |> Repo.insert!()
  end
end
