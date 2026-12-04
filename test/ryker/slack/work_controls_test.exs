defmodule Ryker.Slack.WorkControlsTest do
  use Ryker.DataCase, async: false
  import Ecto.Query
  alias Ryker.Episodes
  alias Ryker.Fixtures.Episodes, as: EpisodeFixtures
  alias Ryker.Fixtures.Publication, as: PublicationFixture
  alias Ryker.Fixtures.WorkSessions
  alias Ryker.Knowledge.KnowledgeSnapshot
  alias Ryker.Publication.Custody, as: PublicationCustody
  alias Ryker.Publication.{Followup, Publication}
  alias Ryker.Records
  alias Ryker.Repo
  alias Ryker.Slack.{TaskCard, WorkControls, WorkRecord, WorkTarget}
  alias Ryker.TestSupport.FakeSlackAPI
  alias Ryker.Work.{Cancellation, Custody, OperationKeys, Submission}

  @now ~U[2026-08-28 12:00:00.000000Z]

  test "a copied control cannot stop work and the exact operator control keeps the task resumable" do
    fixture = task_fixture!("stop")
    attributes = attributes(fixture.card.ref)

    copied = put_in(attributes, [:target, :message_ref], "1787832009.000900")
    assert WorkControls.stop(copied) == {:error, :work_control_target_mismatch}
    assert Repo.get!(Ryker.Work.Turn, fixture.claim.turn.id).status == :pending

    assert {:ok, result} = WorkControls.stop(attributes)
    assert result.outcome == :stopping
    assert result.work_ref == fixture.card.ref
    assert result.turn.status == :cancel_pending
    assert result.turn.cancellation_intent["action"] == "block"
    assert result.turn.operator_stop["actor_ref"] == attributes.actor_ref
    assert result.turn.operator_stop["source"] == "slack_card"

    # V2: the card read "The operator stopped the current run" under a warning sign. It
    # names who stopped it and the card's own next steps.
    assert result.turn.cancellation_intent["reason"] =~
             ~r/^.+ stopped this run\. Run it again to continue where it left off, or close the task\.$/

    refute result.turn.cancellation_intent["reason"] =~ "operator"

    episode = Repo.get!(Ryker.Episodes.Episode, fixture.episode.id)
    assert episode.state == :working
    assert episode.owner_ref == fixture.claim.turn.turn_ref
  end

  test "a stopped task resumes from Slack, and a stale card cannot" do
    # Stopping a run from Slack left no way back inside Slack: resuming lived
    # only on the control-plane recovery page, so the card that offered Stop
    # was a dead end for whoever pressed it.
    fixture = task_fixture!("resume")
    attributes = attributes(fixture.card.ref)
    bound = bind_remote!(fixture)

    assert {:ok, _stopping} = WorkControls.stop(attributes)
    assert {:ok, claim} = Custody.claim_next("worker:resume-settle", 60, :work)

    assert {:ok, receipt} =
             Cancellation.terminal_receipt(
               bound.session.coop_session_id,
               bound.turn.coop_turn_id,
               "cancelled",
               OperationKeys.cancel(bound.turn.id, 1),
               "closed",
               "ryker:work:cancel-close:#{bound.turn.id}:g1"
             )

    assert {:ok, settled} =
             Custody.settle_cancellation(
               fixture.episode.id,
               fixture.episode.key,
               fixture.claim.turn.turn_ref,
               claim.lease_ref,
               receipt
             )

    assert settled.turn.status == :blocked
    fingerprint = Custody.recovery_fingerprint(settled.turn)

    # A card rendered against a different turn state is refused outright.
    stale = Map.put(attributes, :expected_recovery, String.duplicate("a", 64))
    assert WorkControls.resume(stale) == {:error, :work_recovery_changed}

    assert {:ok, resumed} =
             WorkControls.resume(Map.put(attributes, :expected_recovery, fingerprint))

    assert resumed.outcome == :resumed
    assert resumed.work_ref == fixture.card.ref
    assert resumed.episode.owner_ref =~ "turn:resume-blocked:"

    # The work is claimable again, which is the whole point of the button.
    assert {:ok, continued} = Custody.claim_next("worker:resume-continue", 60, :work)
    assert continued.turn.turn_ref == resumed.episode.owner_ref
  end

  # Andrew, 2026-10-01, of "Timeline for task-card:c00814ba-…", ISO timestamps, "Goal state
  # recorded · diagnostic-design → working" and "Material unknowns: Root cause is not established
  # by the recorded evidence": "overall all this is simply useless in slack for humans to see".
  # Each view is about the task by its title, in a person's words and Slack's own dates.
  test "a task's records read in plain words and never as Ryker's own references" do
    fixture = task_fixture!("record", rich_records: true)
    target = attributes(fixture.card.ref).target

    assert {:ok, %{"message" => timeline}} = WorkRecord.build(fixture.card.ref, target, :timeline)
    assert timeline =~ "*Timeline*"
    assert timeline =~ "<!date^"
    assert timeline =~ "Step planned: Verify background-worker health"
    assert timeline =~ "Step blocked: Verify background-worker health"
    assert timeline =~ "Asked: Which deployment should I inspect?"
    assert timeline =~ "Evidence from Repository test output"

    assert {:ok, %{"message" => evidence}} = WorkRecord.build(fixture.card.ref, target, :evidence)
    assert evidence =~ "*Evidence*"
    assert evidence =~ "Repository test output"
    assert evidence =~ "Focused tests passed"
    assert evidence =~ "Not checked yet: application · Background workers were not sampled."
    assert evidence =~ "Unexplained: Background-worker health was not verified."

    assert {:ok, %{"message" => handoff}} = WorkRecord.build(fixture.card.ref, target, :handoff)
    assert handoff =~ "*Where this stands*"
    assert handoff =~ "Latest update: Worker verification remains."
    assert handoff =~ "! Verify background-worker health · blocked"
    assert handoff =~ "Waiting for an answer: Which deployment should I inspect?"
    assert handoff =~ "No draft PR yet."

    for message <- [timeline, evidence, handoff] do
      refute message =~ "task-card:"
      refute message =~ ~r/\d{4}-\d{2}-\d{2}T\d{2}:/
      refute message =~ "verify-workers"
      refute message =~ "recorded ·"
      refute message =~ "Material unknowns"
      refute message =~ "Root cause is not established"
    end

    assert WorkRecord.build(fixture.card.ref, target, :postmortem) ==
             {:error, :work_record_not_available}

    # Recovery describes a workspace or reply the host is still holding. An
    # ordinary running task holds neither, so the view has nothing to say and
    # must not manufacture a recovery brief for work that is fine.
    assert WorkRecord.build(fixture.card.ref, target, :recovery) ==
             {:error, :work_record_not_available}

    assert WorkRecord.build("unknown", %{}, :timeline) == {:error, :work_control_not_found}

    assert WorkRecord.build(fixture.card.ref, target, :unknown) ==
             {:error, :work_record_not_available}
  end

  # Model and source text went into these views as live Slack markup, so an
  # observation could mention the whole channel, put a link under any label or
  # add a date token (2026-10-04 review). Only Ryker's own dates and links are
  # markup there.
  # Manual test, 2026-10-09: the handoff of a task that had opened its draft pull request read
  # "Completed. No update yet." A finished request has no update still to come.
  test "a finished task's handoff never says an update is still to come" do
    fixture = task_fixture!("finished-handoff")
    target = attributes(fixture.card.ref).target

    assert {:ok, %{"message" => working}} = WorkRecord.build(fixture.card.ref, target, :handoff)
    assert working =~ "Working. No update yet."

    {1, _rows} =
      Repo.update_all(from(episode in Episodes.Episode, where: episode.id == ^fixture.episode.id),
        set: [
          state: :complete,
          owner_kind: nil,
          owner_ref: nil,
          active_input_refs: [],
          queued_input_refs: [],
          queued_input_order_keys: []
        ]
      )

    assert {:ok, %{"message" => finished}} = WorkRecord.build(fixture.card.ref, target, :handoff)
    assert finished =~ "\nCompleted.\n"
    refute finished =~ "No update yet"
  end

  test "model and source text in a task's views is text, never Slack markup" do
    fixture =
      task_fixture!("markup",
        observation: "<!channel> see <https://evil.example|the dashboard> & ask <@U999>",
        source_name: "<#C1|ops> logs"
      )

    target = attributes(fixture.card.ref).target

    for kind <- [:timeline, :evidence] do
      assert {:ok, %{"message" => message}} = WorkRecord.build(fixture.card.ref, target, kind)

      for markup <- ["<!channel>", "<https://evil.example", "<@U999>", "<#C1"],
          do: refute(message =~ markup, "#{kind} kept #{markup}")

      assert message =~
               "&lt;!channel&gt; see &lt;https://evil.example|the dashboard&gt; &amp; ask"
    end

    assert {:ok, %{"message" => timeline}} = WorkRecord.build(fixture.card.ref, target, :timeline)
    assert timeline =~ "<!date^"
  end

  # The handoff said "Draft PR #91 · open" after a person had merged it on
  # GitHub, and the timeline listed it as opened and nothing more (2026-10-04
  # review). What its follow-up last saw is what the views say.
  test "a task's views say a pull request was merged or closed on GitHub" do
    for {state, words} <- [{:merged, "merged"}, {:closed, "closed without merging"}] do
      fixture =
        PublicationFixture.published!("views-#{state}", conversation_ref: "slack:T123:C456")

      card = publication_task_card!(fixture.publication, "views-#{state}")

      Repo.update_all(
        from(followup in Followup, where: followup.publication_id == ^fixture.publication.id),
        set: [pr_state: state]
      )

      target = %{
        conversation_ref: "slack:T123:C456",
        message_ref: card.message_ref,
        thread_ref: card.thread_ref,
        transport: "slack"
      }

      assert {:ok, %{"message" => handoff}} = WorkRecord.build(card.ref, target, :handoff)
      assert handoff =~ "PR <https://github.com/acme/ryker/pull/91|#91> · #{words}"
      refute handoff =~ "· open"
    end
  end

  test "the exact task card approves only its reviewed publication" do
    fixture =
      PublicationFixture.published!("task-card-publish", conversation_ref: "slack:T123:C456")

    card = publication_task_card!(fixture.publication, "publish")

    Repo.delete_all(
      from(followup in Followup, where: followup.publication_id == ^fixture.publication.id)
    )

    {1, _rows} =
      Repo.update_all(
        from(publication in Publication, where: publication.id == ^fixture.publication.id),
        set: [
          approval_ref: nil,
          approved_at: nil,
          approved_by_actor_ref: nil,
          branch_ref: nil,
          commit_sha: nil,
          github_repository: nil,
          publication_receipt: nil,
          publication_receipt_fingerprint: nil,
          published_at: nil,
          published_delivery_receipt: nil,
          published_delivery_receipt_fingerprint: nil,
          pull_request_number: nil,
          pull_request_url: nil,
          status: :reviewed
        ]
      )

    attributes =
      card
      |> publication_attributes()
      |> Map.put(:publication_ref, fixture.publication.ref)

    assert {:ok, result} = WorkControls.approve_publication(attributes)
    assert result.outcome == :approved
    assert Repo.get!(Publication, fixture.publication.id).status == :publish_pending
  end

  # Andrew's 2026-09-09 hosted-runner recovery: the gate could not start, so the
  # candidate was never publishable and the card offered nothing at all, even
  # though the host held one exact snapshot a person could read. The card's own
  # fence has to use the draft-shareability verdict, not merge readiness, and it
  # must still refuse a candidate whose gate actually failed.
  test "a blocked candidate reaches a draft only when its snapshot is shareable" do
    fixture =
      PublicationFixture.published!("task-card-unverified", conversation_ref: "slack:T123:C456")

    card = publication_task_card!(fixture.publication, "unverified")

    Repo.delete_all(
      from(followup in Followup, where: followup.publication_id == ^fixture.publication.id)
    )

    attributes =
      card
      |> publication_attributes()
      |> Map.put(:publication_ref, fixture.publication.ref)

    review = fixture.publication.review_document

    block_publication!(fixture.publication, %{
      review
      | "gate" => "failed",
        "not_publishable_reasons" => ["The trusted gate failed."],
        "publishable" => false
    })

    assert WorkControls.approve_publication(attributes) == {:error, :task_publication_not_ready}
    assert Repo.get!(Publication, fixture.publication.id).status == :blocked

    block_publication!(
      fixture.publication,
      review
      |> Map.merge(%{
        "gate" => "startup_error",
        "gate_error" => "docker: command not found",
        "not_publishable_reasons" => ["The trusted gate could not start."],
        "publishable" => false
      })
    )

    assert {:ok, result} = WorkControls.approve_publication(attributes)
    assert result.outcome == :approved
    assert Repo.get!(Publication, fixture.publication.id).status == :publish_pending
  end

  test "a task card recovers only its exact publication generation" do
    fixture =
      PublicationFixture.published!("task-card-recovery", conversation_ref: "slack:T123:C456")

    card = publication_task_card!(fixture.publication, "recovery")
    observed_head = String.duplicate("d", 40)

    Repo.update_all(
      from(followup in Followup, where: followup.publication_id == ^fixture.publication.id),
      set: [pr_state: :stale]
    )

    {1, _rows} =
      Repo.update_all(
        from(publication in Publication, where: publication.id == ^fixture.publication.id),
        set: [expected_remote_head_sha: observed_head]
      )

    attributes =
      card
      |> publication_attributes()
      |> Map.merge(%{
        expected_generation: 1,
        publication_ref: fixture.publication.ref
      })

    assert {:ok, result} = WorkControls.recover_publication(attributes, :update)
    assert result.outcome == :review_pending
    assert result.work_ref == card.ref

    recovered = Repo.get!(Publication, fixture.publication.id)
    assert recovered.status == :review_pending
    assert recovered.recovery_generation == 2
    assert recovered.expected_remote_head_sha == observed_head
    assert recovered.branch_ref == fixture.publication.branch_ref
    assert Repo.get_by!(Followup, publication_id: recovered.id).pr_state == :open

    stale = %{attributes | request_ref: "interaction:stale-publication-recovery"}

    assert WorkControls.recover_publication(stale, :update) ==
             {:error, :publication_recovery_generation_stale}
  end

  # Andrew, 2026-09-28: after Review latest state the card offered nothing
  # until Coop answered. Discard from the card now ends a running check.
  test "a task card's Discard ends a change whose check is still running" do
    fixture =
      PublicationFixture.published!("task-card-discard-running",
        conversation_ref: "slack:T123:C456"
      )

    card = publication_task_card!(fixture.publication, "discard-running")

    Repo.update_all(
      from(followup in Followup, where: followup.publication_id == ^fixture.publication.id),
      set: [pr_state: :stale]
    )

    {1, _rows} =
      Repo.update_all(
        from(publication in Publication, where: publication.id == ^fixture.publication.id),
        set: [expected_remote_head_sha: String.duplicate("d", 40)]
      )

    attributes =
      card
      |> publication_attributes()
      |> Map.merge(%{expected_generation: 1, publication_ref: fixture.publication.ref})

    assert {:ok, %{outcome: :review_pending}} =
             WorkControls.recover_publication(attributes, :update)

    assert {:ok, running} = PublicationCustody.claim_next("publication:discard-running", 60)
    assert running.publication.id == fixture.publication.id

    discard = %{
      attributes
      | expected_generation: 2,
        request_ref: "interaction:discard-running-check"
    }

    assert {:ok, %{outcome: :discarded}} = WorkControls.recover_publication(discard, :discard)
    assert Repo.get!(Publication, fixture.publication.id).status == :discarded
  end

  # Andrew, 2026-10-01: "timeline/evidence/handoff summary should be visible just for me not
  # posted to thread and spam everyone". They went into the task's thread for everyone.
  test "a task's timeline, evidence and summary go only to the person who asked" do
    fixture = task_fixture!("record-control", rich_records: true)
    slack = start_supervised!({FakeSlackAPI, message_ref: fn _n -> "1787832999.000100" end})
    options = %{slack_api: FakeSlackAPI, slack_client: slack}

    for kind <- [:timeline, :evidence, :handoff] do
      request = fixture.card.ref |> attributes() |> Map.put(:record_kind, kind)
      assert {:ok, shown} = WorkControls.show_record(request, options)
      assert shown.outcome == :shown
      assert shown.record_kind == kind
      assert shown.work_ref == fixture.card.ref
    end

    state = FakeSlackAPI.state(slack)
    assert state.posts == []
    assert state.updates == []

    assert [timeline, evidence, handoff] = state.ephemerals

    for shown <- [timeline, evidence, handoff] do
      assert %{channel: "C456", user: "U123", thread: "1787832000.000100"} = shown
    end

    assert timeline.text =~ "*Timeline*"
    assert evidence.text =~ "*Evidence*"
    assert handoff.text =~ "*Where this stands*"
  end

  test "close requests stop only the exact active turn and stale controls fail closed" do
    fixture = task_fixture!("close")
    exact = attributes(fixture.card.ref)

    assert {:ok, result} = WorkControls.close(exact)
    assert result.outcome == :closing
    assert result.work_ref == fixture.card.ref

    turn = Repo.get!(Ryker.Work.Turn, fixture.claim.turn.id)
    assert turn.status == :cancel_pending
    assert turn.cancellation_intent["action"] == "cancel"

    assert WorkControls.stop(exact) == {:error, :work_control_stale}

    assert WorkControls.close(put_in(exact, [:target, :thread_ref], "copied-thread")) ==
             {:error, :work_control_target_mismatch}
  end

  test "closing a durable wait is immediate and exact retries stay closed" do
    fixture = task_fixture!("close-wait")

    assert {:ok, question} =
             Records.create(Records.token(fixture.claim.turn), "close-wait", "input_request", %{
               "choices" => [],
               "question" => "Should this work remain open?"
             })

    assert {:ok, _waiting} =
             Episodes.apply(
               EpisodeFixtures.start_wait(%{
                 episode_key: fixture.episode.key,
                 expected_turn_ref: fixture.episode.owner_ref,
                 wait_ref: question.ref
               })
             )

    exact = attributes(fixture.card.ref)
    assert {:ok, %{outcome: :closed}} = WorkControls.close(exact)
    assert Repo.get!(Ryker.Episodes.Episode, fixture.episode.id).state == :cancelled
    assert {:ok, %{outcome: :closed}} = WorkControls.close(exact)
    assert WorkControls.stop(exact) == {:error, :work_control_stale}
  end

  test "work presentation controls require exact typed attributes and configured adapters" do
    fixture = task_fixture!("invalid-presentation")
    exact = attributes(fixture.card.ref)

    assert WorkControls.show_record(exact, %{}) == {:error, :invalid_work_control}
    assert WorkControls.show_record(exact, :options) == {:error, :invalid_work_control}
    assert WorkControls.stop(%{}) == {:error, :invalid_work_control}
    assert WorkControls.close(:invalid) == {:error, :invalid_work_control}
    assert WorkControls.approve_publication(%{}) == {:error, :invalid_work_control}
    assert WorkControls.recover_publication(%{}, :retry) == {:error, :invalid_work_control}
  end

  test "work target resolution fences card controls" do
    fixture = task_fixture!("target-resolution")
    exact = attributes(fixture.card.ref).target

    assert WorkTarget.resolve(fixture.card.ref, :invalid) ==
             {:error, :work_control_target_mismatch}

    assert WorkTarget.resolve("task-card:missing", exact) ==
             {:error, :work_control_not_found}

    assert WorkTarget.resolve("incident-room:missing", exact) ==
             {:error, :work_control_not_found}

    assert WorkTarget.resolve("unknown", exact) == {:error, :work_control_not_found}
  end

  defp bind_remote!(fixture) do
    claim = fixture.claim

    assert {:ok, submission} =
             Submission.new(
               %{"request" => "resume"},
               "Handle the request.",
               %{"type" => "object"},
               "work-final-live-v3"
             )

    assert {:ok, _frozen} =
             Custody.freeze_submission(
               fixture.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               submission
             )

    assert {:ok, session} =
             Custody.bind_session(
               fixture.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               claim.session.generation,
               claim.session.create_generation,
               "coop-session:#{fixture.episode.id}"
             )

    assert {:ok, turn} =
             Custody.bind_turn(
               fixture.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               session.generation,
               claim.turn.submit_generation,
               "coop-turn:#{fixture.episode.id}"
             )

    %{session: session, turn: turn}
  end

  defp task_fixture!(suffix, options \\ []) do
    episode_id = Ecto.UUID.generate()

    command =
      EpisodeFixtures.admit_input(%{
        destination: %{
          conversation_ref: "slack:T123:C456",
          thread_ref: "1787832000.000100",
          transport: "slack"
        },
        episode_id: episode_id,
        episode_key: "work-controls:#{suffix}:#{episode_id}",
        native_input_id: "slack-message:work-controls:#{suffix}:#{episode_id}",
        occurred_at: @now,
        payload: %{"text" => "Investigate the parser failure."},
        turn_ref: "turn:work-controls:#{suffix}:#{episode_id}"
      })

    assert {:ok, transition} = Episodes.apply(command)

    assert {:ok, _session} =
             WorkSessions.pin_episode(episode_id, "ryker-contributor", String.duplicate("a", 64))

    assert {:ok, claim} = Custody.claim_next("work-controls:#{suffix}", 60, :work)
    # As a live Work turn records, so its records may be shown in the channel.
    assert KnowledgeSnapshot.expose(claim, []) == :ok

    assert {:ok, evidence} =
             Records.create(Records.token(claim.turn), "record-evidence", "evidence", %{
               "claim_id" => "focused-tests",
               "confidence" => "high",
               "observation" => Keyword.get(options, :observation, "Focused tests passed."),
               "observed_at" => DateTime.to_iso8601(@now),
               "source_name" => Keyword.get(options, :source_name, "Repository test output"),
               "source_type" => "repository",
               "target" => "api.production"
             })

    if Keyword.get(options, :rich_records, false) do
      rich_records!(Records.token(claim.turn), evidence.ref)
    end

    card =
      %{
        attempt_count: 0,
        channel_ref: "C456",
        episode_id: transition.episode.id,
        id: Ecto.UUID.generate(),
        message_ref: "1787832001.000200",
        record_id: evidence.id,
        ref: "task-card:#{evidence.id}",
        thread_ref: "1787832000.000100",
        workspace_ref: "T123"
      }
      |> TaskCard.Changeset.insert()
      |> Repo.insert!()

    claim =
      if Keyword.get(options, :bind_session, false) do
        assert {:ok, _session} =
                 Custody.bind_session(
                   episode_id,
                   claim.turn.turn_ref,
                   claim.lease_ref,
                   claim.session.generation,
                   claim.session.create_generation,
                   "remote-work-controls-#{suffix}"
                 )

        %{claim | session: Repo.get!(Ryker.Work.Session, claim.session.id)}
      else
        claim
      end

    %{card: card, claim: claim, episode: transition.episode}
  end

  defp rich_records!(token, evidence_ref) do
    assert {:ok, _coverage} =
             Records.create(token, "record-coverage", "coverage", %{
               "claim_ids" => ["focused-tests"],
               "detail" => "Background workers were not sampled.",
               "layer" => "application",
               "observed_at" => DateTime.to_iso8601(@now),
               "source" => "Repository test output",
               "status" => "unknown"
             })

    assert {:ok, _finding} =
             Records.create(token, "record-finding", "finding", %{
               "alternatives" => [],
               "cause_evidence" => [],
               "reason" => nil,
               "scope" => "Background workers",
               "status" => "unexplained",
               "what" => "Background-worker health was not verified."
             })

    assert {:ok, _progress} =
             Records.create(token, "record-progress", "progress", %{
               "next_due_at" => nil,
               "phase" => "verifying",
               "summary" => String.duplicate("Worker verification remains. ", 45)
             })

    assert {:ok, _goal} =
             Records.create(token, "record-goal", "goal", %{
               "authority" => "read_only",
               "completion_contract" => "A current worker observation is recorded.",
               "id" => "verify-workers",
               "kind" => "check",
               "prerequisite_goal_ids" => [],
               "read_only_repositories" => [],
               "requested_outcome" => "Verify background-worker health",
               "required" => true,
               "stage" => "implementation",
               "writable_repository" => nil
             })

    assert {:ok, _goal_state} =
             Records.create(token, "record-goal-state", "goal_state", %{
               "detail" => "No worker metric was available.",
               "goal_id" => "verify-workers",
               "state" => "blocked"
             })

    assert {:ok, _question} =
             Records.create(token, "record-question", "input_request", %{
               "choices" => ["Production", "Staging"],
               "question" => "Which deployment should I inspect?"
             })

    assert {:ok, _wait} =
             Records.create(token, "record-wait", "event_wait", %{
               "deadline_at" => "2099-08-28T13:00:00.000000Z",
               "event_matcher" => %{"deployment_id" => "deploy-1"},
               "kind" => "deployment",
               "verification" => "All allocations are healthy."
             })

    assert {:ok, _assessment} =
             Records.create(token, "record-assessment", "alert_assessment", %{
               "cause" => nil,
               "cause_claim_ids" => [],
               "cause_status" => nil,
               "evidence_refs" => [],
               "immediate_action" => "Inspect a current worker-health signal.",
               "immediate_action_kind" => "investigation",
               "impact" => "The API is healthy, but worker health is not verified.",
               "long_term_solution" => nil,
               "scope" => %{
                 "checked_targets" => ["api.production"],
                 "evidence_refs" => [evidence_ref],
                 "status" => "bounded",
                 "unverified_targets" => ["workers.production"],
                 "universe_evidence_ref" => nil
               },
               "verification" => nil,
               "verdict" => "unverified"
             })
  end

  defp publication_task_card!(publication, suffix) do
    %{
      attempt_count: 0,
      channel_ref: "C456",
      episode_id: publication.episode_id,
      id: Ecto.UUID.generate(),
      message_ref: "message:task-card:#{suffix}",
      record_id: publication.record_id,
      ref: "task-card:#{publication.record_id}",
      thread_ref: "thread:task-card-#{suffix}",
      workspace_ref: "T123"
    }
    |> TaskCard.Changeset.insert()
    |> Repo.insert!()
  end

  defp block_publication!(publication, review) do
    {1, _rows} =
      Repo.update_all(
        from(row in Publication, where: row.id == ^publication.id),
        set: [
          approval_ref: nil,
          approved_at: nil,
          approved_by_actor_ref: nil,
          branch_ref: nil,
          commit_sha: nil,
          github_repository: nil,
          publication_receipt: nil,
          publication_receipt_fingerprint: nil,
          published_at: nil,
          published_delivery_receipt: nil,
          published_delivery_receipt_fingerprint: nil,
          pull_request_number: nil,
          pull_request_url: nil,
          review_document: review,
          status: :blocked
        ]
      )

    :ok
  end

  defp publication_attributes(card) do
    %{
      actor_ref: "slack:user:U123",
      occurred_at: DateTime.add(@now, 10, :second),
      request_ref: "interaction:#{card.ref}",
      target: %{
        conversation_ref: "slack:T123:C456",
        message_ref: card.message_ref,
        thread_ref: card.thread_ref,
        transport: "slack"
      },
      work_ref: card.ref
    }
  end

  defp attributes(work_ref) do
    %{
      actor_ref: "slack:user:U123",
      occurred_at: DateTime.add(@now, 1, :second),
      request_ref: "interaction:#{work_ref}",
      target: %{
        conversation_ref: "slack:T123:C456",
        message_ref: "1787832001.000200",
        thread_ref: "1787832000.000100",
        transport: "slack"
      },
      work_ref: work_ref
    }
  end
end
