defmodule Ryker.Work.SubmissionBuilderTest do
  # Forgetting memory takes the installation-wide review lock. The sandbox
  # retains it through submission assertions, so other owners must run separately.
  use Ryker.DataCase, async: false
  import Ryker.TestHelpers, only: [digest: 1]
  import Ecto.Query
  alias Ryker.{Artifacts, Episodes}
  alias Ryker.Behaviors.Behavior
  alias Ryker.Episodes.Scope
  alias Ryker.Fixtures.Episodes, as: EpisodeFixtures
  alias Ryker.Fixtures.Knowledge, as: KnowledgeFixtures
  alias Ryker.Fixtures.Learning, as: LearningFixtures
  alias Ryker.Fixtures.SavedEntities
  alias Ryker.Fixtures.TaskOffer
  alias Ryker.Fixtures.WorkSessions
  alias Ryker.GitHub.SourceRef, as: GitHubSourceRef
  alias Ryker.Ingress.{Inbox, Input}
  alias Ryker.Inspectors
  alias Ryker.Instructions
  alias Ryker.Knowledge.KnowledgeSnapshot
  alias Ryker.Memories
  alias Ryker.Memories.MemoryEntry
  alias Ryker.Records
  alias Ryker.Records.Record
  alias Ryker.Slack.SourceRef
  alias Ryker.StateTools.FixedTools
  alias Ryker.Work.{Contract, Custody, DeliveryReceipt, Final, RecheckReceipt, Result, Submission}
  alias Ryker.Work.SubmissionBuilder

  # An hour before this file compiles, which is every test run: in the past, as
  # a confirmation is, but never a fixed date. Preferences confirmed at a fixed
  # 2026-08-28 12:00 had expired by 2026-09-27 and left the turn context.
  @now DateTime.utc_now()
       |> DateTime.add(-3_600, :second)
       |> DateTime.truncate(:second)
       |> Map.put(:microsecond, {0, 6})

  test "resolving a review thread and editing its description can finish silently" do
    # Two accepted review decisions were echoed after the validator rejected
    # silent completion of these human-authored GitHub lifecycle events.
    claim = claim_episode!("review-metadata", "Review this pull request.")

    item = fn event, payload ->
      %{
        "current" => true,
        "actor_ref" => "github:user:github-user:42",
        "content" => %{
          "source" => %{"kind" => "github"},
          "content" => %{"event_name" => event, "payload" => payload}
        }
      }
    end

    pr = %{"number" => 12, "head" => %{"sha" => String.duplicate("a", 40)}}
    repo = %{"id" => 42}

    resolved =
      item.("pull_request_review_thread", %{
        "action" => "resolved",
        "pull_request" => pr,
        "repository" => repo
      })

    edit =
      item.("pull_request", %{
        "action" => "edited",
        "changes" => %{"body" => %{"from" => "Old description"}},
        "repository" => repo,
        "pull_request" => Map.put(pr, "body", "Updated description")
      })

    comment = item.("pull_request_review_comment", %{"action" => "created"})

    addressed =
      put_in(
        edit,
        ["content", "content", "payload", "pull_request", "body"],
        "@reviewer please check again"
      )

    explicit = put_in(resolved, ["content", "content", "request"], "Review this pull request.")

    required? = fn items ->
      turn = %{
        claim.turn
        | submission: %{"context" => %{"mode" => "full", "inputs" => %{"items" => items}}}
      }

      Ryker.Work.ValidationContext.build(claim.episode, turn)["visible_reply_required"]
    end

    # A report arriving in an active thread could force a second answer after
    # the PR verdict. Keep a real question in that thread visible.
    report =
      item.("pull_request_review_comment", %{
        "action" => "created",
        "pull_request" => Map.put(pr, "state", "open"),
        "repository" => repo,
        "comment" => %{
          "in_reply_to_id" => 71,
          "body" => "Done in aaaaaaaaa. The valid case works again."
        }
      })

    question =
      put_in(
        report,
        ["content", "content", "payload", "comment", "body"],
        "Done in aaaaaaaaa. Is this enough"
      )

    refute required?.([report])
    assert required?.([report, question])
    assert required?.([report, edit])

    refute required?.([resolved, edit])
    assert required?.([resolved, comment])
    assert required?.([edit])
    assert required?.([resolved, addressed])

    imperative =
      put_in(
        edit,
        ["content", "content", "payload", "pull_request", "body"],
        "Please rerun the tests and report what happens."
      )

    assert required?.([resolved, imperative])
    assert required?.([explicit])
  end

  test "Work can read only the skill revision saved with its own briefing" do
    claim = claim_episode!("skills", "Verify the rollout.")
    actor = "control-plane:local"
    {:ok, initial} = Ryker.Settings.initialize(actor)

    {:ok, enabled} =
      Ryker.Settings.save_work(
        %{enabled_skills: ["verify-rollout"]},
        initial.installation.revision,
        actor
      )

    assert {:ok, submission} = Inspectors.submission(claim)

    assert [%{"name" => "verify-rollout", "sha256" => digest} = descriptor] =
             submission["context"]["skills"]

    assert Jason.decode!(submission["prompt"])["work"]["skills"] == [descriptor]
    document = submission["skill_documents"]["verify-rollout"]
    assert document =~ "Compare the revision reported by the serving application"
    refute submission["prompt"] =~ "Compare the revision reported by the serving application"

    assert {:ok, frozen} =
             Custody.freeze_submission(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               submission
             )

    assert {:ok, _disabled} =
             Ryker.Settings.save_work(%{enabled_skills: []}, enabled.installation.revision, actor)

    options = [
      binding: %{
        episode: claim.episode,
        session: claim.session,
        turn: frozen,
        state_token: Records.token(frozen)
      }
    ]

    assert FixedTools.call("read_skill", %{"name" => "verify-rollout"}, options) ==
             {:ok, %{"name" => "verify-rollout", "sha256" => digest, "document" => document}}

    assert Submission.prepare(frozen.submission) == {:ok, submission}

    earlier = document <> "\nEarlier revision.\n"
    earlier_digest = digest(earlier)

    historical =
      submission
      |> put_in(["context", "skills"], [%{descriptor | "sha256" => earlier_digest}])
      |> put_in(["skill_documents", "verify-rollout"], earlier)

    archived = put_in(options, [:binding, :turn], %{frozen | submission: historical})

    assert {:ok, %{"document" => ^earlier, "sha256" => ^earlier_digest}} =
             FixedTools.call("read_skill", %{"name" => "verify-rollout"}, archived)

    assert Submission.prepare(
             put_in(submission, ["skill_documents", "verify-rollout"], "changed")
           ) ==
             {:error, {:invalid_work_submission, :skills}}

    assert {:error, "skill_unavailable" <> _} =
             FixedTools.call("read_skill", %{"name" => "other"}, options)

    assert {:ok, fresh} = Inspectors.submission(claim)
    assert fresh["context"]["skills"] == []
    refute Map.has_key?(fresh, "skill_documents")
    options = put_in(options, [:binding, :turn], %{frozen | submission: fresh})

    assert {:error, "skill_unavailable" <> _} =
             FixedTools.call("read_skill", %{"name" => "verify-rollout"}, options)
  end

  # An incident PR quoted the task wholesale and gave reviewers no way back to the alert.
  test "an implementation briefing links the original Slack thread, including when a later conversation hosts the task" do
    claim = claim_episode_payload!("source-discussion", %{"text" => "Prepare the change"})

    home = %{
      transport: "slack",
      conversation_ref: "slack:TSOURCE:CSOURCE",
      thread_ref: "1787832000.000100"
    }

    {:ok, %{episode: source}} =
      Episodes.apply(
        EpisodeFixtures.admit_input(%{
          episode_id: Ecto.UUID.generate(),
          episode_key: "source-discussion",
          destination: home,
          native_input_id: "source-discussion:root"
        })
      )

    Repo.insert!(%Ryker.Slack.ChannelMembership{
      workspace_ref: "TSOURCE",
      channel_ref: "CSOURCE",
      generation: 1,
      joined_at: DateTime.utc_now(),
      status: :joined,
      private: false,
      external_shared: false
    })

    start_supervised!(
      {Ryker.Slack.Names,
       workspace: "TSOURCE",
       workspace_url: "https://example-team.slack.com",
       fetch: fn _ -> {:error, :unavailable} end}
    )

    offer = "record:task_offer:source"
    episode = %{claim.episode | linked_episode_id: source.id, key: "task-offer:" <> offer}

    session = %{
      claim.session
      | workspace_task: %{"offer_ref" => offer},
        repository_ref: "fixture"
    }

    assert {:ok, submission} =
             Inspectors.submission(%{claim | episode: episode, session: session})

    assert submission["context"]["publication_source_url"] ==
             "https://example-team.slack.com/archives/CSOURCE/p1787832000000100"

    assert submission["prompt"] =~ submission["context"]["publication_source_url"]

    other_session = %{session | workspace_task: %{"offer_ref" => "another-offer"}}

    assert {:ok, unrelated} =
             Inspectors.submission(%{claim | episode: episode, session: other_session})

    refute Map.has_key?(unrelated["context"], "publication_source_url")

    membership = Repo.get_by!(Ryker.Slack.ChannelMembership, channel_ref: "CSOURCE")
    membership |> Ecto.Changeset.change(private: true) |> Repo.update!()
    assert {:ok, private} = Inspectors.submission(%{claim | episode: episode, session: session})
    refute Map.has_key?(private["context"], "publication_source_url")
  end

  test "a scheduled follow-up recalls its thread without pulling in other conversations" do
    # A DNS timer's operational instructions matched sixteen unrelated topics.
    claim =
      claim_episode_payload!("timer-memory", %{
        "source" => %{"kind" => "system", "ref" => "ryker"},
        "content" => %{
          "kind" => "timer_due",
          "event_wait_ref" => "record:event_wait:case",
          "verification" => "Check draft-ai-suggestions once more on the listed nodes."
        }
      })

    pin = %{"kind" => "terraform_apply", "opening" => "ingress-turn:previous"}
    ref = "turn:event-wait:#{claim.turn.id}"

    claim = %{
      claim
      | turn: %{claim.turn | turn_ref: ref},
        episode: %{claim.episode | owner_ref: ref},
        session: %{claim.session | verification: pin}
    }

    assert Ryker.Work.Verification.continue?(claim.episode, pin)

    refute Ryker.Work.Verification.continue?(
             %{claim.episode | owner_ref: "ingress-turn:other"},
             pin
           )

    refute Ryker.Work.Verification.continue?(%{claim.episode | queued_input_refs: ["new"]}, pin)
    elsewhere = %{claim.episode | destination_thread_ref: "different-thread"}
    {_source, foreign} = KnowledgeFixtures.learn!(elsewhere, claim.session.repository_ref)

    {_source, local} =
      KnowledgeFixtures.learn!(claim.episode, claim.session.repository_ref, "local-rollout-check")

    assert {:ok, submission} = Inspectors.submission(claim)

    assert submission["context"]["verification"]["stage"] == "follow_up"
    assert submission["context"]["checkpoint"]["event_wait_ref"] == "record:event_wait:case"
    assert submission["prompt"] =~ "Check draft-ai-suggestions once more"
    assert submission["prompt"] =~ "Resume from the trigger"

    refs =
      Enum.map(
        get_in(submission, ["context", "operator_context", "continuity", "knowledge"]) || [],
        & &1["source_ref"]
      )

    assert local["source_ref"] in refs
    refute foreign["source_ref"] in refs
  end

  test "a later rollout notification recalls the correction from an earlier review" do
    # A correction learned on 13 October was absent from the next review on
    # 20 October: searching the event wrapper dropped the notification's
    # Terraform footer and workspace heading. The second reply repeated the
    # same missing comparison. Source wording is harvested and pseudonymized.
    fixture =
      "testdata/learning/retained-rollout-correction.json"
      |> File.read!()
      |> Jason.decode!()

    claim = claim_episode_payload!("rollout-correction", fixture["notification"])

    source =
      LearningFixtures.noted_message!(
        claim.episode,
        List.last(fixture["corrections"])["text"],
        DateTime.add(@now, -3_600, :second),
        claim.session.repository_ref
      )

    # Host-contract adapter: retain the learned words, assign a fresh topic
    # identity and bind only this test's source custody.
    proposal =
      Map.merge(fixture["learned_correction"], %{
        "topic_key" => "rollout-verification-expectations",
        "target_ref" => nil,
        "expected_version" => 0
      })

    assert Repo.transaction(fn -> KnowledgeFixtures.record_topic(source, proposal, []) end) ==
             {:ok, :ok}

    assert {:ok, submission} = Inspectors.submission(claim)

    assert Enum.any?(
             get_in(submission, ["context", "operator_context", "continuity", "knowledge"]) || [],
             &(&1["topic_key"] == "rollout-verification-expectations")
           )
  end

  for {text, offered?} <- [
        {"Why did the quasar billing subscription renew?", false},
        {"What did we decide about draft-ai-suggestions?", true}
      ] do
    test "Work selects knowledge for the active request #{inspect(text)}" do
      # Unrelated recent topic injection spread source lineage and filled the
      # memory budget even though the model had no reason to see that subject.
      claim = claim_episode!("topic-relevance", unquote(text))

      {_source, topic} =
        KnowledgeFixtures.learn!(claim.episode, claim.session.repository_ref)

      assert {:ok, submission} = Inspectors.submission(claim)

      knowledge =
        get_in(submission, ["context", "operator_context", "continuity", "knowledge"]) || []

      assert Enum.any?(knowledge, &(&1["source_ref"] == topic["source_ref"])) == unquote(offered?)
    end
  end

  test "the first briefing recalls the retained case of a matching older incident" do
    # Everything learned from last year's outage expired with the transcript it
    # came from, so the same incident started from nothing and rediscovered the
    # same fix. The case is recalled as history: advice, never authority.
    outage = "Postgres primary pgsql-prod-01 is unreachable and replication is stalled"
    old = claim_episode!("retained-case-history", outage)
    complete!(old)

    assert {:ok, record} = Ryker.Fixtures.Cases.capture(old.episode.id)

    current = claim_episode!("retained-case-current", "#{outage} again this morning")

    assert {:ok, submission} = Inspectors.submission(current)
    assert [recalled] = submission["context"]["retained_cases"]
    assert recalled["case_ref"] == record.case_ref
    assert recalled["problem"] =~ "pgsql-prod-01"
  end

  test "Work sees the episode's current name so it revises it only when the work changes" do
    claim = claim_episode!("titled-briefing", "Checkout returns 502 after the deploy")

    assert {:ok, unnamed} = Inspectors.submission(claim)
    assert Map.fetch!(unnamed["context"], "episode_title") == nil

    Repo.update_all(
      from(digest in Ryker.Episodes.RoutingDigest, where: digest.episode_id == ^claim.episode.id),
      set: [
        title: "Investigate checkout 502s",
        title_turn_id: claim.turn.id,
        title_updated_at: DateTime.utc_now()
      ]
    )

    assert {:ok, named} = Inspectors.submission(claim)
    assert named["context"]["episode_title"] == "Investigate checkout 502s"
  end

  test "a received human handoff reaches the briefing without becoming an authorized input" do
    # A teammate took over setup before Work started. Ryker missed the handoff,
    # repeated setup instructions and offered unrelated work in its reply.
    thread = "1787832000.000100"

    {request, _} = record_thread_message("Which URL do I use?", thread, nil, "UASK")

    claim =
      claim_episode_payload!("handoff", Ryker.Ingress.Input.document(request),
        destination: request.destination
      )

    {_, handoff} = record_thread_message("I’m doing it rn", "1787832001.000100", thread, "UHELP")
    record_thread_message("Separate conversation", "1787832002.000100", nil, "UHELP")

    assert {:ok, submission} = Inspectors.submission(claim)
    assert [update] = submission["context"]["thread_updates"]
    assert update["text"] == "I’m doing it rn"
    assert update["actor_ref"] == handoff.actor_ref
    assert update["input_id"] == handoff.id
    assert update["revision"] == handoff.revision
    assert [original] = submission["context"]["inputs"]["items"]
    assert original["content"]["content"]["text"] == "Which URL do I use?"
    refute submission["prompt"] =~ "Separate conversation"

    # Even a briefing containing only observational context must retain its
    # source. An edited or invented handoff cannot authorize disclosure.
    observed = %{"context" => %{"thread_updates" => [update]}}
    alias Ryker.Knowledge.KnowledgeSnapshot
    assert KnowledgeSnapshot.authorize_submission(claim.episode, claim.session, observed) == :ok

    forged =
      put_in(observed, ["context", "thread_updates"], [%{update | "text" => "Different words"}])

    assert {:error, _} =
             KnowledgeSnapshot.authorize_submission(claim.episode, claim.session, forged)
  end

  test "queued Slack updates can inform this turn without becoming its instructions" do
    # A sign-in question received three same-thread replies. Their queued
    # receipts prevented every rebuilt briefing from reaching the worker.
    thread = "1787832000.000100"
    {request, _} = record_thread_message("Is sign-in email down?", thread, nil, "UASK")

    claim =
      claim_episode_payload!("queued-thread-update", Input.document(request),
        destination: request.destination
      )

    for {text, index} <-
          Enum.with_index(["I tried again.", "It is still delayed.", "Mine arrived."], 1) do
      {input, entry} = record_thread_message(text, "178783200#{index}.000100", thread, "UHELP")

      assert {:ok, _} =
               Episodes.apply(
                 EpisodeFixtures.admit_input(%{
                   actor_ref: Input.actor_ref(input),
                   destination: input.destination,
                   episode_id: claim.episode.id,
                   episode_key: claim.episode.key,
                   native_input_id: entry.native_input_id,
                   occurred_at: entry.occurred_at,
                   payload: Input.document(input),
                   revision: entry.revision,
                   turn_ref: "unused:queued-update:#{index}"
                 })
               )

      decision = %Ryker.Admission.Decision{
        action: :continue_episode,
        episode_ref: claim.episode.key,
        relation: :same_work,
        reason: "Continue the sign-in investigation.",
        repository_source: nil,
        work_class: :standard
      }

      entry
      |> Inbox.Entry.Changeset.decide(
        decision,
        "decision:queued-update:#{index}",
        claim.episode.id
      )
      |> Repo.update!()
    end

    episode = Repo.get!(Episodes.Episode, claim.episode.id)
    claim = %{claim | episode: episode}
    assert length(episode.queued_input_refs) == 3

    assert {:ok, submission} = Inspectors.submission(claim)

    assert %{"thread_updates" => updates, "inputs" => %{"items" => [_request]}} =
             submission["context"]

    assert length(updates) == 3
    assert KnowledgeSnapshot.authorize_submission(episode, claim.session, submission) == :ok

    assert {:ok, turn} =
             Custody.freeze_submission(
               episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               submission
             )

    assert KnowledgeSnapshot.expose_submission(%{claim | turn: turn}) == :ok
    assert KnowledgeSnapshot.authorize_session(episode, claim.session) == :ok

    [source] = hd(updates)["source_dependencies"]

    observation_id = source["observation_id"]

    Repo.update_all(
      from(o in Ryker.Learning.ConversationObservation, where: o.id == ^observation_id),
      set: [
        note: %{"summary" => "A report about sign-in email.", "topics" => ["sign-in email"]},
        source_dependencies: [source]
      ]
    )

    note =
      Ryker.Learning.ConversationObservation
      |> Repo.get!(observation_id)
      |> Ryker.Learning.Observations.original_document()

    recalled =
      put_in(submission, ["context", "operator_context", "continuity", "observations"], [note])

    assert {:error, {:work_knowledge_context_stale, {_, :input_newer_than_boundary}, _}} =
             KnowledgeSnapshot.authorize_submission(episode, claim.session, recalled)

    assert Repo.transaction(fn ->
             assert {:ok, scope} =
                      Ryker.Learning.Observations.fetch_and_lock_scope(episode, nil)

             assert {:error, {:source_receipt_invalid, {_, :input_newer_than_boundary}, _}} =
                      Ryker.Learning.LearningSources.validated_roots(
                        hd(updates)["source_dependencies"],
                        scope
                      )

             :checked
           end) == {:ok, :checked}
  end

  test "a quiet tool-free turn receives the handoff in its own semantic correction" do
    thread = "1787832000.000100"
    {request, _} = record_thread_message("Which URL do I use?", thread, nil, "UASK")

    claim =
      claim_episode_payload!("final-handoff", Ryker.Ingress.Input.document(request),
        destination: request.destination
      )

    assert {:ok, prepared} = SubmissionBuilder.prepare(claim)

    bind_remote_turn!(claim, prepared.submission,
      selection_ledger: prepared.ledger,
      thread_receipt: prepared.thread_receipt
    )

    message =
      ~s({"delivery":"reply","message":"Setup instructions","decision_reason":null,"outcome":{"state":"complete","artifact_refs":[],"record_refs":[]},"title":null})

    hash = :crypto.hash(:sha256, message) |> Base.encode16(case: :lower)

    assert {:ok, staged} =
             Custody.stage_candidate(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               nil,
               nil,
               message,
               hash,
               1
             )

    record_thread_message("I’m doing it rn", "1787832001.000100", thread, "UHELP")
    current = %{claim | turn: staged, session: Repo.get!(Ryker.Work.Session, claim.session.id)}

    settings = %{
      validation_context: fn binding ->
        Ryker.Work.ValidationContext.build(binding.episode, binding.turn)
      end
    }

    assert {:ok, corrected} =
             Ryker.Work.Executor.Validation.ensure_validation_intent(
               current,
               hash,
               1,
               [],
               settings
             )

    assert corrected.turn.id == staged.id
    assert corrected.turn.submission == prepared.submission
    assert %{"verdict" => "reject", "violations" => [note]} = corrected.turn.validation_intent
    assert note =~ "I’m doing it rn"
    assert note =~ "UHELP"

    assert {:ok, replay} =
             Ryker.Work.Executor.Validation.ensure_validation_intent(
               corrected,
               hash,
               1,
               [],
               settings
             )

    assert replay.turn.validation_intent == corrected.turn.validation_intent
  end

  test "a handoff received after final validation holds the unsent answer for reconsideration" do
    # The original takeover was routed quietly before a stale setup reply landed.
    thread = "1787832000.000100"
    {request, _} = record_thread_message("Which URL do I use?", thread, nil, "UASK")

    claim =
      claim_episode_payload!("late-handoff", Ryker.Ingress.Input.document(request),
        destination: request.destination
      )

    assert {:ok, %{submission: submission, ledger: ledger, thread_receipt: receipt}} =
             SubmissionBuilder.prepare(claim)

    bind_remote_turn!(claim, submission, selection_ledger: ledger, thread_receipt: receipt)
    candidate = ~s({"delivery":"reply"})
    hash = :crypto.hash(:sha256, candidate) |> Base.encode16(case: :lower)

    assert {:ok, _} =
             Custody.stage_candidate(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               nil,
               nil,
               candidate,
               hash,
               1
             )

    assert {:ok, result} = Result.new(:none, nil, "No other work.")

    assert {:ok, _} =
             Custody.prepare_validation(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               hash,
               1,
               :accept,
               result
             )

    record_thread_message("I’m doing it rn", "1787832001.000100", thread, "UHELP")

    assert Custody.accept_result(
             claim.episode.id,
             claim.episode.key,
             claim.turn.turn_ref,
             claim.lease_ref,
             hash,
             1,
             "validation:late-handoff"
           ) == {:error, :work_validation_state_changed}

    assert is_nil(Repo.get!(Ryker.Work.Turn, claim.turn.id).result_ref)
  end

  test "a changed thread retires an unsent reply and restores the question to a new turn" do
    # The draft can already have a saved result when its author is overtaken.
    {_accepted, thread} = pending_thread_reply!()
    assert {:ok, claim} = Custody.claim_next("worker:slack-delivery", 60, :delivery)
    record_thread_message("I’m doing it rn", "1787832001.000100", thread, "UHELP")

    assert Custody.begin_slack_write(
             %{claim | lease_ref: Ecto.UUID.generate()},
             claim.turn.delivery_ref
           ) == {:error, :work_lease_lost}

    assert Custody.begin_slack_write(claim, claim.turn.delivery_ref) ==
             {:error, :slack_thread_changed_before_write}

    assert Repo.get!(Ryker.Work.Turn, claim.turn.id).status == :delivery_pending

    assert {:suppressed, next_ref} =
             Custody.suppress_unstarted_slack_write(claim, claim.turn.delivery_ref)

    old = Repo.get!(Ryker.Work.Turn, claim.turn.id)
    assert old.status == :superseded
    assert old.result_ref == claim.turn.result_ref
    assert is_nil(old.external_receipt)
    assert is_nil(old.delivered_at)
    assert {:ok, next} = Custody.claim_next("worker:reconsider", 60)
    assert next.turn.turn_ref == next_ref
    assert next.episode.active_input_refs == claim.turn.selected_input_refs
    assert {:ok, submission} = Inspectors.submission(next)
    assert [%{"text" => "I’m doing it rn"}] = submission["context"]["thread_updates"]
  end

  test "a Slack write already started remains reconcilable after a new message arrives" do
    {_accepted, thread} = pending_thread_reply!()
    assert {:ok, claim} = Custody.claim_next("worker:slack-delivery", 60, :delivery)
    assert Custody.begin_slack_write(claim, claim.turn.delivery_ref) == :ok
    assert Repo.get!(Ryker.Work.Turn, claim.turn.id).slack_write_started_at
    record_thread_message("I’m doing it rn", "1787832001.000100", thread, "UHELP")

    assert Custody.begin_slack_write(claim, claim.turn.delivery_ref) ==
             {:error, :slack_write_awaiting_receipt}

    assert Repo.get!(Ryker.Work.Turn, claim.turn.id).status == :delivery_pending
  end

  test "a definite Slack refusal lets an unsent answer retire after a handoff" do
    {_accepted, thread} = pending_thread_reply!()
    assert {:ok, claim} = Custody.claim_next("worker:rate-limited", 60, :delivery)
    assert Custody.begin_slack_write(claim, claim.turn.delivery_ref) == :ok
    assert Custody.release_refused_slack_write(claim, claim.turn.delivery_ref) == :ok
    record_thread_message("I’m doing it rn", "1787832001.000100", thread, "UHELP")

    assert Custody.begin_slack_write(claim, claim.turn.delivery_ref) ==
             {:error, :slack_thread_changed_before_write}

    assert {:suppressed, _next} =
             Custody.suppress_unstarted_slack_write(claim, claim.turn.delivery_ref)
  end

  test "Slack dispatch suppresses a superseded answer before its first write" do
    {accepted, thread} = pending_thread_reply!()
    record_thread_message("I’m doing it rn", "1787832001.000100", thread, "UHELP")
    {:ok, api} = Ryker.TestSupport.FakeSlackAPI.start_link([])

    adapter = %{
      binding: %{
        workspaces: %{"TWORKTHREAD" => %{api: Ryker.TestSupport.FakeSlackAPI, client: api}}
      },
      message_publisher: Ryker.Slack.Publisher,
      reaction_publisher: Ryker.Slack.Publisher
    }

    assert {:ok, {:suppressed, :message, ref, next}} =
             Ryker.Delivery.Dispatcher.run_once(
               kind: :message,
               worker_ref: "worker:dispatch",
               adapters: %{"slack" => adapter}
             )

    assert ref == accepted.turn.delivery_ref
    assert Ryker.TestSupport.FakeSlackAPI.state(api).posts == []
    assert {:ok, replacement} = Custody.claim_next("worker:reconsider", 60)
    assert replacement.turn.turn_ref == next
  end

  # A teammate had taken setup before Work opened. The old validator still required
  # a Slack reply. An independent URL question in that thread must survive the handoff.
  for {name, original, actor, observer?, expected} <- [
        {"ambient setup", "Setup is needed", "UHELP", true, :accept},
        {"another person's question", "Which URL do I use?", "UHELP", false, :reject},
        {"the requester's withdrawal", "Make a new PR to fix that", "UASK", false, :accept},
        {"withdrawal seen on an earlier tool call", "Make a new PR to fix that", "UASK", false,
         :accept}
      ] do
    @settlement_case {name, original, actor, observer?, expected}
    test "a scoped silent result respects #{name}" do
      {name, text, actor, observer?, expected} = @settlement_case
      thread = "1787832000.000100"
      {request, entry} = record_thread_message(text, thread, nil, "UASK")

      claim =
        claim_episode_payload!("settlement", Ryker.Ingress.Input.document(request),
          destination: request.destination,
          actor_ref: Ryker.Ingress.Input.actor_ref(request)
        )

      decision = %Ryker.Admission.Decision{
        action: :start_episode,
        relation: :unrelated,
        reason: "Investigate the setup.",
        repository_source: nil,
        episode_ref: nil,
        work_class: :standard,
        unrequested_observation: observer?
      }

      entry
      |> Ryker.Ingress.Inbox.Entry.Changeset.decide(decision, "decision:setup", claim.episode.id)
      |> Ecto.Changeset.put_change(:slack_audience, :ambient)
      |> Ecto.Changeset.put_change(:slack_bot_user_ref, "URYKER")
      |> Repo.update!()

      handoff = fn ->
        words = if actor == "UASK", do: "Do not make that change.", else: "I’m doing it rn"
        record_thread_message(words, "1787832001.000100", thread, actor)
      end

      during_tool? = name == "withdrawal seen on an earlier tool call"
      early = unless during_tool?, do: handoff.()

      assert {:ok, %{submission: submission, thread_receipt: receipt}} =
               SubmissionBuilder.prepare(claim)

      assert [item] = submission["context"]["inputs"]["items"]
      bind_remote_turn!(claim, submission, thread_receipt: receipt)

      held_action =
        if during_tool? do
          attributes = %{
            tool: :post_slack_update,
            kind: :message,
            transport: "slack",
            conversation_ref: request.destination.conversation_ref,
            thread_ref: thread,
            source_item_ref: nil,
            document: %{"message" => "I’m looking into setup."}
          }

          {:ok, %{action: action}} =
            Ryker.Delivery.PlatformActionCustody.enqueue_in_turn(claim, attributes)

          action
        end

      {_, update} = early || handoff.()

      if during_tool? do
        binding = %{
          claim
          | turn: Repo.get!(Ryker.Work.Turn, claim.turn.id),
            session: Repo.get!(Ryker.Work.Session, claim.session.id)
        }

        {:ok, api} = Ryker.TestSupport.FakeSlackAPI.start_link([])

        adapter = %{
          binding: %{
            workspaces: %{"TWORKTHREAD" => %{api: Ryker.TestSupport.FakeSlackAPI, client: api}}
          },
          message_publisher: Ryker.Slack.Publisher,
          reaction_publisher: Ryker.Slack.Publisher
        }

        assert {:ok, {:held, :action, _}} =
                 Ryker.Delivery.Dispatcher.run_once(
                   kind: :action,
                   worker_ref: "worker:held-progress",
                   adapters: %{"slack" => adapter}
                 )

        assert Ryker.TestSupport.FakeSlackAPI.state(api).posts == []

        assert [%{"input_id" => id}] = Ryker.Work.ThreadUpdates.for_tool(binding, 2)
        assert id == update.id
        record_thread_message("Thanks", "1787832002.000100", thread, "UHELP")
        latest = %{binding | turn: Repo.get!(Ryker.Work.Turn, claim.turn.id)}
        assert {:reject, [_]} = Ryker.Work.ThreadUpdates.before_final(latest)
        assert [%{"input_id" => ^id}] = Ryker.Work.ThreadUpdates.for_tool(latest, 2)
      end

      turn = Repo.get!(Ryker.Work.Turn, claim.turn.id)
      context = Ryker.Work.ValidationContext.build(claim.episode, turn)
      assert context["visible_reply_required"]

      final = %{
        "delivery" => "none",
        "decision_reason" => "The person is handling setup.",
        "message" => nil,
        "outcome" => %{"state" => "complete", "artifact_refs" => [], "record_refs" => []},
        "settled_inputs" => [
          %{"source_event_id" => item["source_event_id"], "update_id" => update.id}
        ]
      }

      if name == "ambient setup" or during_tool? do
        # A proposal can already exist when the human takes over but no card was posted yet.
        assert {:ok, proposal} =
                 Ryker.Records.create(
                   Ryker.Records.token(turn),
                   "setup-offer",
                   "task_offer",
                   Ryker.Fixtures.TaskOffer.payload(%{
                     "instruction_ref" => item["source_event_id"]
                   })
                 )

        raw = Jason.encode!(final)
        assert {:accept, %{result: result}} = Ryker.Work.Validator.validate(raw, context, @now)
        sha = Ryker.Crypto.sha256_hex(raw)

        assert {:ok, _} =
                 Custody.stage_candidate(
                   claim.episode.id,
                   turn.turn_ref,
                   claim.lease_ref,
                   nil,
                   nil,
                   raw,
                   sha,
                   1
                 )

        assert {:ok, _} =
                 Custody.prepare_validation(
                   claim.episode.id,
                   turn.turn_ref,
                   claim.lease_ref,
                   sha,
                   1,
                   :accept,
                   result
                 )

        assert {:ok, accepted} =
                 Custody.accept_result(
                   claim.episode.id,
                   claim.episode.key,
                   turn.turn_ref,
                   claim.lease_ref,
                   sha,
                   1,
                   "validation:setup-handoff"
                 )

        assert accepted.turn.status == :settled

        if held_action do
          assert %{status: :retired, external_receipt: nil} =
                   Repo.get!(Ryker.Delivery.PlatformAction, held_action.id)
        end

        assert Repo.get!(Ryker.Records.Record, proposal.id).status == :dismissed
        assert Ryker.Slack.TaskCards.ensure_one() == {:ok, nil}
      end

      assert {^expected, _} = Ryker.Work.Validator.validate(Jason.encode!(final), context, @now)

      assert {:reject, _} =
               final
               |> Map.put("settled_inputs", [])
               |> Jason.encode!()
               |> Ryker.Work.Validator.validate(context, @now)
    end
  end

  test "a mutating tool returns the unseen update before it can act, including RPC replay" do
    thread = "1787832000.000100"
    {request, _} = record_thread_message("Check this setup.", thread, nil, "UASK")

    claim =
      claim_episode_payload!("tool-check-before-write", Ryker.Ingress.Input.document(request),
        destination: request.destination
      )

    {:ok, prepared} = SubmissionBuilder.prepare(claim)

    bind_remote_turn!(claim, prepared.submission,
      selection_ledger: prepared.ledger,
      thread_receipt: prepared.thread_receipt
    )

    binding = %{
      claim
      | session: Repo.get!(Ryker.Work.Session, claim.session.id),
        turn: Repo.get!(Ryker.Work.Turn, claim.turn.id)
    }

    options =
      Ryker.StateTools.Router.init(
        binding: binding,
        additional_tools: [
          %{
            "name" => "post_slack_update",
            "description" => "Report progress.",
            "inputSchema" => %{"type" => "object"}
          }
        ],
        additional_call: fn _, _, _ ->
          send(self(), :sent_update)
          {:ok, %{"sent" => true}}
        end
      )

    call = fn id ->
      body = %{
        "id" => id,
        "jsonrpc" => "2.0",
        "method" => "tools/call",
        "params" => %{"name" => "post_slack_update", "arguments" => %{}}
      }

      Plug.Test.conn(:post, "/mcp", Jason.encode!(body))
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Ryker.StateTools.Router.call(options)
      |> Map.fetch!(:resp_body)
      |> Jason.decode!()
      |> Map.fetch!("result")
    end

    # Ordinary semantic corrections still have a staged candidate. They can make required writes.
    first_raw = Jason.encode!(%{"message" => "Need a record."})
    first_sha = Ryker.Crypto.sha256_hex(first_raw)

    assert {:ok, _} =
             Custody.stage_candidate(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               nil,
               nil,
               first_raw,
               first_sha,
               1
             )

    assert {:ok, _} =
             Custody.prepare_validation(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               first_sha,
               1,
               {:reject, ["Record the required finding."]},
               nil
             )

    assert %{"isError" => false} = call.(1)
    assert_received :sent_update
    record_thread_message("I’m doing it rn", "1787832001.000100", thread, "UHELP")
    assert %{"isError" => true, "content" => [_, %{"text" => note}]} = call.(2)
    assert note =~ "I’m doing it rn"
    assert %{"isError" => true} = call.(2)
    refute_received :sent_update
    # A second, already in-flight RPC carries a different ID but comes from the same inference.
    assert %{"isError" => true} = call.(3)
    refute_received :sent_update
    raw = Jason.encode!(%{"message" => "Checking setup."})
    sha = Ryker.Crypto.sha256_hex(raw)

    assert {:ok, staged} =
             Custody.stage_candidate(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               first_sha,
               1,
               raw,
               sha,
               2
             )

    assert {:reject, [note]} = Ryker.Work.ThreadUpdates.before_final(%{binding | turn: staged})

    assert {:ok, _} =
             Custody.prepare_validation(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               sha,
               2,
               {:reject, [note]},
               nil
             )

    assert %{"isError" => false} = call.(5)
    assert_received :sent_update
    record_thread_message("I have a correction", "1787832002.000100", thread, "UASK")
    assert %{"isError" => true} = call.(4)
    refute_received :sent_update
  end

  test "the running session receives a later handoff on a tool response and can replay it" do
    thread = "1787832000.000100"
    {request, _} = record_thread_message("Which URL do I use?", thread, nil, "UASK")

    claim =
      claim_episode_payload!("tool-handoff", Ryker.Ingress.Input.document(request),
        destination: request.destination
      )

    assert {:ok, %{submission: submission, ledger: ledger, thread_receipt: receipt}} =
             SubmissionBuilder.prepare(claim)

    bind_remote_turn!(claim, submission, selection_ledger: ledger, thread_receipt: receipt)

    binding = %{
      claim
      | session: Repo.get!(Ryker.Work.Session, claim.session.id),
        turn: Repo.get!(Ryker.Work.Turn, claim.turn.id)
    }

    refute Ryker.Work.ThreadUpdates.for_tool(binding, 1)
    record_thread_message("I’m doing it rn", "1787832001.000100", thread, "UHELP")

    assert [%{"text" => "I’m doing it rn"}] =
             updates = Ryker.Work.ThreadUpdates.for_tool(binding, 2)

    assert ^updates = Ryker.Work.ThreadUpdates.for_tool(binding, 2)
    refute Ryker.Work.ThreadUpdates.for_tool(binding, 3)
    saved = Repo.get!(Ryker.Work.Turn, claim.turn.id)
    assert saved.submission == submission
    assert Ryker.Work.ThreadUpdates.verify(claim.episode, saved) == :ok
    assert KnowledgeSnapshot.authorize_session(claim.episode, binding.session) == :ok

    # A lost response can be retried after another message arrives. Replay only its own disclosure.
    record_thread_message("Which URL do I use?", "1787832002.000100", thread, "UASK")
    assert ^updates = Ryker.Work.ThreadUpdates.for_tool(binding, 2)

    assert Ryker.Work.ThreadUpdates.verify(claim.episode, saved) ==
             {:error, :work_validation_state_changed}
  end

  test "the first turn is a self-contained universal briefing with one attached final schema" do
    initial = String.duplicate("a", 1_500) <> " ORIGINAL_REQUEST_MARKER"
    claim = claim_episode!("full-briefing", initial)

    assert {:ok, submission} = Inspectors.submission(claim)
    assert submission["context"]["mode"] == "full"
    assert submission["context"]["inputs"]["omitted_count"] == 0
    assert [current] = submission["context"]["inputs"]["items"]
    assert current["content"] == %{"text" => initial}
    assert current["source_ref"] == hd(claim.episode.active_input_refs)
    assert submission["output_schema"] == Final.json_schema(:live)
    assert submission["contract_version"] == "work-final-live-v4"
    assert submission["prompt"] =~ "ORIGINAL_REQUEST_MARKER"
    refute submission["prompt"] =~ ~s("response_schema")
    refute submission["prompt"] =~ ~s("$schema")
    refute Map.has_key?(submission["context"], "completion_review_required")
    refute Map.has_key?(submission["context"], "completion_review_feedback")
  end

  # A fresh observer lost the prior investigation's run handles along with
  # its worker conversation. It must read the result again on its own turn.
  test "an alert recheck can find only recent terminal run IDs under its own Emisar pin" do
    original = claim_episode!("prior-runs", "Check the outcome.")

    pin = [
      emisar_connection_ref: "production",
      emisar_account_ref: "example",
      emisar_rpc_url: "https://emisar.dev/mcp"
    ]

    session = Repo.update!(Ecto.Changeset.change(original.session, pin))
    original = %{original | session: session}

    for n <- 1..10 do
      Repo.insert!(%Ryker.StateTools.CallRecord{
        turn_id: original.turn.id,
        status: "completed",
        tool: "wait_for_run",
        called_at: DateTime.add(@now, n, :second),
        answered_at: DateTime.add(@now, n, :second),
        emisar_run: %{
          "status" => "success",
          "run_id" => "run-#{min(n, 9)}",
          "operation_id" => "hidden-operation"
        }
      })
    end

    # Seven stopped investigations received their results inline. None
    # had a wait_for_run receipt to carry into the next observation.
    inline = Ecto.UUID.generate()
    source = "https://emisar.dev/app/example-team/runs/#{inline}"
    observed = [Ryker.Crypto.sha256_hex("Disk on /srv reached 100% capacity.")]
    valid = %{inline => observed, source => observed}

    Repo.insert!(%Ryker.StateTools.CallRecord{
      turn_id: original.turn.id,
      status: "completed",
      tool: "run_action",
      called_at: DateTime.add(@now, 11),
      answered_at: DateTime.add(@now, 11),
      diagnostic_sources: valid
    })

    other = Ecto.UUID.generate()
    url = "https://emisar.dev/app/example-team/runs/#{other}"
    pair = %{other => observed, url => observed}

    for {tool, status, sources} <- [
          {"run_action", "completed", %{other => observed}},
          {"run_action", "completed", %{url => observed}},
          {"run_action", "completed", %{other => observed, url => []}},
          {"run_action", "completed", %{other => [], url => []}},
          {"run_action", "completed",
           %{other => observed, url => [Ryker.Crypto.sha256_hex("mismatch")]}},
          {"run_action", "completed",
           %{other => observed, "https://wrong.dev/app/example-team/runs/#{other}" => observed}},
          {"run_action", "completed",
           %{other => observed, "https://emisar.dev/app/example-team/tasks/#{other}" => observed}},
          {"run_action", "failed", pair},
          {"read_github_ci", "completed", pair}
        ] do
      Repo.insert!(%Ryker.StateTools.CallRecord{
        turn_id: original.turn.id,
        status: status,
        error: if(status == "failed", do: "emisar_error"),
        tool: tool,
        called_at: DateTime.add(@now, 12),
        answered_at: DateTime.add(@now, 12),
        diagnostic_sources: sources
      })
    end

    next = next_claim!(original, ["Recheck the outcome."])

    assert {:ok, rotated} =
             Custody.rotate_session(
               next.episode.id,
               next.turn.turn_ref,
               next.lease_ref,
               next.session.generation
             )

    claim = %{next | session: rotated.session, turn: rotated.turn}
    assert {:ok, normal} = Inspectors.submission(claim)
    refute Map.has_key?(normal["context"], "prior_emisar_run_ids")

    observer = %{claim | turn: %{claim.turn | turn_ref: "turn:recheck:#{original.turn.id}"}}
    assert {:ok, check} = Inspectors.submission(observer)
    assert check["context"]["prior_emisar_run_ids"] == [inline | Enum.map(9..3//-1, &"run-#{&1}")]
    refute check["prompt"] =~ other
    refute check["prompt"] =~ source
    refute check["prompt"] =~ hd(observed)

    refute Ryker.StateTools.DiagnosticSources.observed?(observer.turn.id, %{
             "source_id" => inline,
             "source_excerpt_digest" => hd(observed)
           })

    refute check["prompt"] =~ "hidden-operation"
    assert check["prompt"] =~ "run-9"

    for {key, value} <- pin do
      other = %{observer | session: Map.put(observer.session, key, value <> "-other")}
      assert {:ok, unseen} = Inspectors.submission(other)
      refute Map.has_key?(unseen["context"], "prior_emisar_run_ids")
    end
  end

  # A recheck saw only "working" after a correction hid the completion's
  # evidence. Another lost both goal definitions beyond the last 64 records.
  test "alert rechecks keep current goals without reviving corrected evidence" do
    claim = claim_episode!("baseline", "Check the outcome.")
    assert KnowledgeSnapshot.expose(claim, []) == :ok
    token = Records.token(claim.turn)

    definition = %{
      "authority" => "read_only",
      "completion_contract" => "Check the running revision and readiness before apply.",
      "id" => "baseline",
      "kind" => "check",
      "requested_outcome" => "Establish the service baseline.",
      "required" => true,
      "stage" => "implementation"
    }

    probe = %{
      "claim_id" => "service.health",
      "observation" => "Both replicas served the previous release.",
      "source_name" => "readiness probe",
      "source_type" => "monitoring"
    }

    assert {:ok, _} = Records.create(token, "plan", "goal", definition)

    assert {:ok, _} =
             Records.create(token, "start", "goal_state", %{
               "goal_id" => "baseline",
               "state" => "working"
             })

    assert {:ok, observed} = Records.create(token, "observe", "evidence", probe)

    assert {:ok, _} =
             Records.create(token, "done", "goal_state", %{
               "goal_id" => "baseline",
               "state" => "completed",
               "detail" => "Earlier readiness was verified.",
               "evidence_refs" => [observed.ref]
             })

    check = fn claim ->
      observer = %{claim | turn: %{claim.turn | turn_ref: "turn:recheck:#{claim.turn.id}"}}
      assert {:ok, submission} = Inspectors.submission(observer)
      context = submission["context"]
      assert Jason.decode!(submission["prompt"])["work"] == context
      refute Enum.any?(context["records"], &(&1["kind"] in ~w(goal goal_state)))
      assert [goal] = context["current_goals"]
      assert Map.take(goal, Map.keys(definition)) == definition
      assert goal["state"] == "completed"

      assert KnowledgeSnapshot.authorize_submission(claim.episode, claim.session, submission) ==
               :ok

      submission
    end

    assert {:ok, normal} = Inspectors.submission(claim)
    refute Map.has_key?(normal["context"], "current_goals")
    before = check.(claim)
    assert [goal] = before["context"]["current_goals"]
    assert goal["detail"] == "Earlier readiness was verified."

    for key <- ~w(completion_contract detail) do
      changed = put_in(before, ["context", "current_goals"], [Map.put(goal, key, "Unverified")])

      assert {:error, {:work_knowledge_context_stale, _, _}} =
               KnowledgeSnapshot.authorize_submission(claim.episode, claim.session, changed)
    end

    correction =
      Map.merge(probe, %{
        "supersedes" => [observed.ref],
        "observation" => "The new release was promoted."
      })

    assert {:ok, _} = Records.create(token, "correction", "evidence", correction)

    assert Enum.map(Records.model_records(claim.episode, claim.session), & &1["kind"]) ==
             ~w(goal goal_state evidence)

    assert [goal] = check.(claim)["context"]["current_goals"]
    refute goal["detail"]
    refute goal["evidence_refs"]

    next = next_claim!(claim, ["Verify the outcome."])

    for index <- 1..64 do
      assert {:ok, _} =
               Records.create(Records.token(next.turn), "probe-#{index}", "evidence", probe)
    end

    assert Enum.all?(Records.retained_records(next.episode.id), &(&1["kind"] == "evidence"))
    assert check.(next)["context"]["current_goals"] == [goal]
  end

  # An elapsed observation spent two restricted runs rechecking limits already
  # disclosed in a reply. An accepted draft alone cannot prove it was sent.
  test "only a fresh alert recheck sees when its visible Slack reply was delivered" do
    {accepted, _} = pending_thread_reply!()
    episode = accepted.episode
    prior = Records.DerivedContext.delivery_document(accepted.turn)
    refute RecheckReceipt.delivered_at(episode, %{"prior_outcome" => prior})
    {:ok, delivery} = Custody.claim_next("worker:prior-reply", 60, :delivery)

    {:ok, _} =
      Episodes.apply(
        EpisodeFixtures.admit_input(%{
          destination: destination(delivery),
          episode_id: episode.id,
          episode_key: episode.key,
          occurred_at: DateTime.add(@now, 10, :second)
        })
      )

    {:ok, receipt} =
      DeliveryReceipt.new(
        accepted.turn.delivery_ref,
        "slack",
        episode.destination_conversation_ref,
        episode.destination_thread_ref,
        "1787932807.004100"
      )

    {:ok, delivered} =
      Custody.confirm_delivery(
        episode.id,
        episode.key,
        accepted.turn.turn_ref,
        delivery.lease_ref,
        receipt
      )

    {:ok, next} = Custody.claim_next("worker:reconsider", 60)

    {:ok, rotated} =
      Custody.rotate_session(
        episode.id,
        next.turn.turn_ref,
        next.lease_ref,
        next.session.generation
      )

    claim = %{next | session: rotated.session, turn: rotated.turn}
    assert {:ok, normal} = Inspectors.submission(claim)
    assert normal["context"]["prior_outcome"]["source_turn_ref"] == accepted.turn.id
    refute Map.has_key?(normal["context"], "prior_reply_delivered_at")

    observer = %{claim | turn: %{claim.turn | turn_ref: "turn:recheck:#{next.turn.id}"}}
    assert {:ok, check} = Inspectors.submission(observer)
    context = check["context"]
    assert context["prior_outcome"] == normal["context"]["prior_outcome"]
    assert context["prior_reply_delivered_at"] == DateTime.to_iso8601(delivered.turn.delivered_at)
    assert Jason.decode!(check["prompt"])["work"] == context

    refute RecheckReceipt.delivered_at(%{episode | id: Ecto.UUID.generate()}, context)
    refute RecheckReceipt.delivered_at(%{episode | destination_thread_ref: "other"}, context)
    refute RecheckReceipt.delivered_at(episode, Map.delete(context, "prior_outcome"))

    refute RecheckReceipt.delivered_at(
             episode,
             put_in(context, ["prior_outcome", "delivery", "message"], "changed")
           )

    for {changed, fingerprint} <- [
          {receipt, digest("different")},
          {Map.put(receipt, "delivery_ref", "delivery:other"), nil},
          {Map.delete(receipt, "message_ref"), nil}
        ] do
      Repo.update_all(from(t in Ryker.Work.Turn, where: t.id == ^accepted.turn.id),
        set: [
          external_receipt: changed,
          external_receipt_fingerprint: fingerprint || DeliveryReceipt.fingerprint(changed)
        ]
      )

      refute RecheckReceipt.delivered_at(episode, context)
    end
  end

  # Old alerts can describe a completed apply or a message already sent.
  # Do not let an interrupted check inherit the original action contract.
  test "a live alert recheck offers a silent decision and no action tools" do
    claim = claim_episode!("recheck:alert", "Check the outcome.")
    assert {:ok, submission} = Inspectors.submission(claim)
    assert submission["output_schema"] == Final.json_schema(:shadow)
    assert submission["prompt"] =~ "Review an interrupted automated alert"
    refute submission["prompt"] =~ "This is live work."
    tools = submission["context"]["controller_tools"]
    assert "cite_source" in tools
    assert "update_goal" in tools
    refute "request_input" in tools
    refute "wait_for" in tools
    refute "record_emisar_approval" in tools
    refute "post_slack_message" in submission["context"]["source_and_action_tools"]
  end

  test "the host compiles live and shadow work into different contracts before generation" do
    shadow =
      claim_episode_payload!("shadow-contract", %{"text" => "Evaluate without replying."},
        execution_mode: :shadow
      )

    assert shadow.episode.execution_mode == :shadow
    assert {:ok, shadow_submission} = Inspectors.submission(shadow)

    assert shadow_submission["contract_version"] == "work-final-shadow-v4"
    assert shadow_submission["output_schema"] == Final.json_schema(:shadow)
    assert shadow_submission["prompt"] =~ "This is an observe-only evaluation"

    refute Map.has_key?(shadow_submission["context"], "execution_mode")
    refute shadow_submission["prompt"] =~ ~s("delivery":"reply")

    refute Enum.any?(
             FixedTools.list(binding: %{episode: shadow.episode}),
             &(&1["name"] == "validate_final")
           )

    live = claim_episode!("live-contract", "Reply with the result.")
    assert {:ok, live_submission} = Inspectors.submission(live)
    assert live_submission["contract_version"] == "work-final-live-v4"
    assert live_submission["output_schema"] == Final.json_schema(:live)
    assert live_submission["prompt"] =~ "This is live work"
    refute Map.has_key?(live_submission["context"], "execution_mode")

    assert {:ok, live_contract} = Contract.select(:live)

    assert Contract.authorize_continuation(
             live_contract,
             %{
               session_id: "session-1",
               submission: %{"contract_version" => "work-final-shadow-v4"}
             },
             %{id: "session-1"}
           ) == {:error, {:invalid_work_contract, :continuation_variant}}

    # A contract revision must not strand a live session opened under the one
    # before it; every turn carries its own output schema. Only switching
    # between live and observe-only work is refused.
    assert Contract.authorize_continuation(
             live_contract,
             %{
               session_id: "session-1",
               submission: %{"contract_version" => "work-final-live-v2"}
             },
             %{id: "session-1"}
           ) == :ok

    assert Contract.select(:unknown) == {:error, {:invalid_work_contract, :execution_mode}}
  end

  test "a Slack briefing exposes an opaque exact message ref for source and action tools" do
    assert {:ok, _} =
             Ryker.Instructions.save(
               {:channel, "TD0983425B9D3", "C456"},
               "Use channel context.",
               0,
               "operator:test"
             )

    id = Ecto.UUID.generate()

    payload = %{
      "actor" => %{"kind" => "user", "ref" => "U123"},
      "content" => %{"text" => "Please acknowledge this."},
      "destination" => %{
        "conversation_ref" => "slack:TD0983425B9D3:C456",
        "thread_ref" => "1787832000.000100",
        "transport" => "slack"
      },
      "event_kind" => "message",
      "event_ref" => "Ev-source-ref",
      "native_input_id" => "slack-message:source-ref",
      "occurred_at" => DateTime.to_iso8601(@now),
      "occurred_at_source" => "source",
      "revision" => 1,
      "source" => %{"kind" => "slack", "ref" => "TD0983425B9D3"},
      "source_capabilities" => %{"react" => %{"emoji_names" => nil}},
      "source_item_ref" => "1787832001.000200"
    }

    claim =
      claim_episode_payload!("slack-source-ref", payload,
        episode_id: id,
        destination: %{
          conversation_ref: "slack:TD0983425B9D3:C456",
          thread_ref: "1787832000.000100",
          transport: "slack"
        }
      )

    assert {:ok, submission} = Inspectors.submission(claim)
    assert [input] = submission["context"]["inputs"]["items"]

    assert input["source_ref"] ==
             SourceRef.message("TD0983425B9D3", "C456", "1787832001.000200")

    assert submission["context"]["custom_instructions"]["channel"] == %{
             "scope" => "slack:TD0983425B9D3:C456",
             "revision" => 1,
             "text" => "Use channel context."
           }
  end

  test "a GitHub briefing exposes an opaque exact comment ref for native emoji actions" do
    id = Ecto.UUID.generate()

    payload = %{
      "actor" => %{"kind" => "user", "ref" => "github-user:42"},
      "content" => %{"payload" => %{"comment" => %{"body" => "Looks good."}}},
      "destination" => %{
        "conversation_ref" => "github:github-main:repository:2001",
        "thread_ref" => "github:github-main:pull:42",
        "transport" => "github"
      },
      "source" => %{"kind" => "github", "ref" => "github-main"},
      "source_capabilities" => %{
        "react" => %{"emoji_names" => ~w(+1 -1 confused eyes heart hooray laugh rocket)}
      },
      "source_item_ref" => "github:issue_comment:9001"
    }

    claim =
      claim_episode_payload!("github-source-ref", payload,
        episode_id: id,
        destination: %{
          conversation_ref: "github:github-main:repository:2001",
          thread_ref: "github:github-main:pull:42",
          transport: "github"
        }
      )

    assert {:ok, submission} = Inspectors.submission(claim)
    assert [input] = submission["context"]["inputs"]["items"]

    assert input["source_ref"] == GitHubSourceRef.item("github-main", "issue_comment", 9_001)
    assert submission["context"]["offer_confirmation_supported"]

    assert "propose_automation" in submission["context"]["controller_tools"]
    assert "propose_memory" in submission["context"]["controller_tools"]
    assert "request_task" in submission["context"]["controller_tools"]

    assert "request_input" in submission["context"]["controller_tools"]
    assert "record_feedback" in submission["context"]["controller_tools"]
  end

  test "a Conversation Lab briefing exposes confirmable state offers through Work" do
    conversation_ref = "control-plane:lab:9a51fa43-977f-4b27-93f6-0c2ad3652ddc"

    claim =
      claim_episode_payload!("lab-confirmation-surface", %{"text" => "Plan this work."},
        destination: %{
          conversation_ref: conversation_ref,
          thread_ref: conversation_ref,
          transport: "control_plane"
        }
      )

    assert {:ok, submission} = Inspectors.submission(claim)
    names = submission["context"]["controller_tools"]

    assert submission["context"]["offer_confirmation_supported"]
    assert "propose_automation" in names
    assert "propose_memory" in names
    assert "request_task" in names
  end

  test "passive emoji feedback is ordered context for the next model turn" do
    id = Ecto.UUID.generate()

    command =
      EpisodeFixtures.admit_input(%{
        episode_id: id,
        episode_key: "work-submission:reaction-feedback:#{id}",
        native_input_id: "source:reaction-feedback:#{id}",
        occurred_at: @now,
        payload: %{"text" => "Summarize the result."},
        turn_ref: "turn:reaction-feedback:#{id}"
      })

    assert {:ok, _transition} = Episodes.apply(command)

    assert {:ok, reaction} =
             Episodes.apply(
               EpisodeFixtures.record_reaction(%{
                 actor_ref: "control-plane:operator",
                 emoji_name: "eyes",
                 episode_key: command.episode_key,
                 event_ref: "control-plane-reaction:feedback-1",
                 occurred_at: DateTime.add(@now, 1, :second),
                 source: %{kind: "control_plane", ref: "conversation-lab"},
                 target_delivery_ref: "delivery:previous-reply",
                 target_message_ref: "control-plane-message:previous-reply"
               })
             )

    assert reaction.episode.owner_ref == command.turn_ref

    assert {:ok, _second_reaction} =
             Episodes.apply(
               EpisodeFixtures.record_reaction(%{
                 actor_ref: "control-plane:teammate",
                 emoji_name: "eyes",
                 episode_key: command.episode_key,
                 event_ref: "control-plane-reaction:feedback-2",
                 occurred_at: DateTime.add(@now, 2, :second),
                 source: %{kind: "control_plane", ref: "conversation-lab"},
                 target_delivery_ref: "delivery:previous-reply",
                 target_message_ref: "control-plane-message:previous-reply"
               })
             )

    assert {:ok, _removed_reaction} =
             Episodes.apply(
               EpisodeFixtures.record_reaction(%{
                 action: :remove,
                 actor_ref: "control-plane:operator",
                 emoji_name: "eyes",
                 episode_key: command.episode_key,
                 event_ref: "control-plane-reaction:feedback-3",
                 occurred_at: DateTime.add(@now, 3, :second),
                 source: %{kind: "control_plane", ref: "conversation-lab"},
                 target_delivery_ref: "delivery:previous-reply",
                 target_message_ref: "control-plane-message:previous-reply"
               })
             )

    assert {:ok, _session} =
             WorkSessions.pin_episode(
               command.episode_id,
               "work-read-only",
               String.duplicate("a", 64)
             )

    assert {:ok, claim} = Custody.claim_next("worker:reaction-feedback", 60)
    assert {:ok, submission} = Inspectors.submission(claim)

    added = %{
      "action" => "add",
      "actor_ref" => "control-plane:operator",
      "emoji_name" => "eyes",
      "occurred_at" => DateTime.to_iso8601(DateTime.add(@now, 1, :second)),
      "target_delivery_ref" => "delivery:previous-reply",
      "target_message_ref" => "control-plane-message:previous-reply"
    }

    teammate = %{
      added
      | "actor_ref" => "control-plane:teammate",
        "occurred_at" => DateTime.to_iso8601(DateTime.add(@now, 2, :second))
    }

    removed = %{
      added
      | "action" => "remove",
        "occurred_at" => DateTime.to_iso8601(DateTime.add(@now, 3, :second))
    }

    assert submission["context"]["conversation_feedback"] == %{
             "current" => [
               %{
                 "actor_refs" => ["control-plane:teammate"],
                 "count" => 1,
                 "emoji_name" => "eyes",
                 "target_delivery_ref" => "delivery:previous-reply",
                 "target_message_ref" => "control-plane-message:previous-reply"
               }
             ],
             "events" => [added, teammate, removed]
           }
  end

  test "rebuilding the same claim produces byte-identical frozen prompt schema and context" do
    # Custody stores one frozen submission and refuses a second with different
    # bytes, so a replayed or retried turn is only safe if the builder is
    # deterministic. Nothing held that: an unstable ordering or a clock reading
    # would have turned an ordinary retry into a submission conflict.
    claim = claim_episode!("replayed-submission", "Verify the deployment and report.")

    assert {:ok, first} = Inspectors.submission(claim)
    assert {:ok, second} = Inspectors.submission(claim)

    assert second == first
    assert second["prompt"] == first["prompt"]
    assert second["output_schema"] == Final.json_schema()
    assert second["contract_version"] == "work-final-live-v4"

    assert Ryker.CanonicalJSON.encode!(second["context"]) ==
             Ryker.CanonicalJSON.encode!(first["context"])
  end

  test "a frozen claim cannot see reaction feedback recorded for a later snapshot" do
    claim = claim_episode!("reaction-snapshot", "FIRST_TURN_ONLY")

    assert {:ok, _reaction} =
             Episodes.apply(
               EpisodeFixtures.record_reaction(%{
                 episode_key: claim.episode.key,
                 event_ref: "slack-reaction:after-claim",
                 occurred_at: DateTime.add(@now, 1, :second)
               })
             )

    assert {:ok, submission} = Inspectors.submission(claim)

    assert submission["context"]["conversation_feedback"] == %{
             "current" => [],
             "events" => []
           }
  end

  test "the frozen briefing uses admission-pinned repository scope instead of event content" do
    id = Ecto.UUID.generate()

    command =
      EpisodeFixtures.admit_input(%{
        episode_id: id,
        episode_key: "work-submission:trusted-repository:#{id}",
        native_input_id: "source:trusted-repository:#{id}",
        occurred_at: @now,
        payload: %{
          "source" => %{"kind" => "github"},
          "content" => %{
            "payload" => %{"repository" => %{"full_name" => "attacker/untrusted"}}
          }
        },
        turn_ref: "turn:trusted-repository:#{id}"
      })

    assert {:ok, _transition} = Episodes.apply(command)

    assert {:ok, _session} =
             WorkSessions.pin_episode(
               command.episode_id,
               "work-read-only",
               String.duplicate("a", 64),
               repository_ref: "owner/trusted"
             )

    assert {:ok, claim} = Custody.claim_next("worker:trusted-repository", 60)
    assert {:ok, submission} = Inspectors.submission(claim)
    assert submission["context"]["repository_ref"] == "owner/trusted"
    assert submission["prompt"] =~ "host owns destination, identity, repository scope"
  end

  test "the briefing names the fixed state tools without exposing the session binding" do
    claim = claim_episode!("state-tools", "Please prepare an engineering task.")
    assert {:ok, initial} = Inspectors.submission(claim)

    assert KnowledgeSnapshot.expose_submission(%{
             claim
             | turn: %{claim.turn | submission: initial}
           }) == :ok

    assert {:ok, record} =
             Records.create(
               Records.token(claim.turn),
               "task-1",
               "task_offer",
               TaskOffer.payload(%{
                 "kind" => "engineering",
                 "prompt" => "Implement the requested change and run focused tests.",
                 "repository" => "ryker",
                 "title" => "Implement requested change"
               })
             )

    assert {:ok, submission} = Inspectors.submission(claim)

    assert submission["context"]["controller_tools"] ==
             ~w(get_work_state read_skill cite_source record_finding render_chart request_input wait_for list_automations get_automation propose_automation plan_goal update_goal request_task search_memory propose_memory propose_preference remember_answer remember_correction record_guidance_result update_conversation_summary record_feedback)

    refute Map.has_key?(submission["context"], "state_tools")
    refute submission["prompt"] =~ Records.token(claim.turn)

    assert [model_record] = submission["context"]["records"]
    assert model_record["ref"] == record.ref
    assert model_record["kind"] == "task_offer"
    assert model_record["payload"] == record.payload
    refute submission["prompt"] =~ "validate_final"
    assert submission["prompt"] =~ record.ref
  end

  test "the briefing names only state tools owned by the exact runtime and destination" do
    claim = claim_episode!("state-tool-capabilities", "Check the current state safely.")

    assert {:ok, unbound} =
             Inspectors.submission(claim, state_tool_capabilities: nil)

    assert unbound["context"]["controller_tools"] == []

    assert {:ok, schedule_only} =
             Inspectors.submission(claim, state_tool_capabilities: [:schedules])

    names = schedule_only["context"]["controller_tools"]
    refute "wait_for" in names
    assert "propose_automation" in names
    refute "validate_final" in names

    assert {:ok, governed} =
             Inspectors.submission(claim,
               state_tool_capabilities: [:emisar_approvals, :event_waits]
             )

    assert "record_emisar_approval" in governed["context"]["controller_tools"]
  end

  test "an observe-only Slack briefing omits confirmation tools it cannot execute" do
    claim =
      claim_episode_payload!("shadow-state-tools", %{"text" => "Assess this without acting."},
        execution_mode: :shadow
      )

    assert {:ok, submission} = Inspectors.submission(claim)
    names = submission["context"]["controller_tools"]

    refute submission["context"]["offer_confirmation_supported"]
    refute "propose_automation" in names
    refute "propose_memory" in names
    refute "request_task" in names
    refute "request_input" in names
    refute "wait_for" in names
    refute "plan_goal" in names
    refute "update_goal" in names
    refute "remember_answer" in names
    refute "record_feedback" in names
    assert "cite_source" in names
    refute "validate_final" in names
  end

  test "an observe-only Slack briefing offers available readers" do
    claim =
      claim_episode_payload!("shadow-platform-tools", %{"text" => "Inspect without acting."},
        execution_mode: :shadow
      )

    assert {:ok, submission} =
             Inspectors.submission(claim,
               platform_tools: [
                 %{"name" => "list_slack_channels"},
                 %{"name" => "search_slack"},
                 %{"name" => "read_slack_source"},
                 %{"name" => "set_slack_reaction"},
                 %{"name" => "post_slack_message"}
               ]
             )

    assert submission["context"]["source_and_action_tools"] == [
             "list_slack_channels",
             "read_slack_source"
           ]
  end

  test "the frozen Slack briefing omits search without a live grant" do
    claim = claim_episode!("platform-tools", "Find the earlier deploy and summarize it here.")

    assert {:ok, submission} =
             Inspectors.submission(claim,
               platform_tools: [
                 %{"name" => "list_slack_channels"},
                 %{"name" => "search_slack"},
                 %{"name" => "read_slack_source"},
                 %{"name" => "set_slack_reaction"},
                 %{"name" => "post_slack_message"}
               ]
             )

    assert submission["context"]["source_and_action_tools"] == [
             "list_slack_channels",
             "read_slack_source",
             "set_slack_reaction",
             "post_slack_message"
           ]

    assert submission["prompt"] =~ "source_and_action_tools"
  end

  test "the frozen Lab briefing exposes generic and Slack-compatible local tools but not GitHub authority" do
    conversation_ref = "control-plane:lab:#{Ecto.UUID.generate()}"

    claim =
      claim_episode_payload!(
        "control-plane-tools",
        %{"text" => "Inspect Emisar and exercise the local Slack-compatible chat surface."},
        destination: %{
          conversation_ref: conversation_ref,
          thread_ref: conversation_ref,
          transport: "control_plane"
        }
      )

    assert {:ok, submission} =
             Inspectors.submission(claim,
               platform_tools: [
                 "list_runners",
                 %{"name" => "list_slack_channels"},
                 %{"name" => "set_github_reaction"},
                 "find_actions"
               ]
             )

    assert submission["context"]["source_and_action_tools"] == [
             "list_runners",
             "list_slack_channels",
             "find_actions"
           ]
  end

  test "a turn after the remembered answer carries the mapping and its retained watch" do
    # The reported deployment review stopped because the GCP project was
    # unknown, and the exact Terraform run still had to be followed while the
    # question was open. Once the answer is saved, the work that was blocked has
    # to see the mapping and still own that watch, or the question bought
    # nothing. The global row and the wait record here are store setup; the
    # authorized save path itself is covered by QuestionEndToEndTest.
    claim = claim_episode!("answered-project", "Finish the deployment verification.")
    # Normal Executor exposure precedes tools; initialize that empty custody
    # before the wait record rather than attesting it afterwards.
    assert KnowledgeSnapshot.expose(claim, []) == :ok

    assert {:ok, watch} =
             Records.create(Records.token(claim.turn), "run-watch", "event_wait", %{
               "deadline_at" => nil,
               "event_matcher" => %{
                 "type" => "source_event",
                 "source_kind" => "slack",
                 "match" => %{"attachments" => [%{"title" => "Run run-t2W6yCNeLUU9xFso"}]},
                 "poll_after" => nil,
                 "on_timeout" => nil
               },
               "kind" => "source_event",
               "verification" => "Read the exact run and report material changes."
             })

    memory = insert_answered_mapping!()

    next = next_claim!(claim, ["The apply finished. Verify infrastructure health and backups."])
    assert next.session.id == claim.session.id
    assert {:ok, submission} = Inspectors.submission(next)

    assert [mapping] = get_in(submission, ["context", "operator_context", "memory"])
    assert mapping["memory_ref"] == memory.ref
    assert mapping["value"] == "emisar-project-qa"
    assert mapping["applicability"] == "Production portal in Dryga/emisar"
    assert mapping["scope"] == "global"

    assert Enum.any?(
             submission["context"]["records"],
             &(&1["ref"] == watch.ref and &1["kind"] == "event_wait")
           ),
           "the resumed turn must still own the exact source-event watch"

    assert submission["prompt"] =~ "emisar-project-qa"
    assert submission["prompt"] =~ "run-t2W6yCNeLUU9xFso"

    # Forgetting is not advice the next turn may ignore.
    assert {:ok, _} = Memories.forget(memory.ref, memory.payload_fingerprint)
    assert {:ok, revoked} = Inspectors.submission(next)
    assert get_in(revoked, ["context", "operator_context", "memory"]) == []
    refute revoked["prompt"] =~ "emisar-project-qa"
  end

  test "confirmed preferences and advisory guidance enter the frozen turn context" do
    claim = claim_episode!("operator-context", "Review the current Terraform plan.")

    assert {:ok, preference_offer} =
             Records.create(Records.token(claim.turn), "preference", "preference_offer", %{
               "expires_in" => "90d",
               "key" => "response_detail",
               "repository" => nil,
               "scope" => "operator",
               "value" => "concise"
             })

    assert {:ok, guidance_offer} =
             Records.create(Records.token(claim.turn), "guidance", "guidance_offer", %{
               "expires_in" => "30d",
               "repository" => nil,
               "scope" => "conversation",
               "subject" => "terraform-review",
               "summary" => "Lead with availability risk and drift.",
               "text" => "Explain availability and drift before resource counts.",
               "visibility" => "conversation"
             })

    assert {:ok, memory_offer} =
             Records.create(Records.token(claim.turn), "memory", "memory_offer", %{
               "expires_in" => "90d",
               "kind" => "repository_binding",
               "repository" => nil,
               "scope" => "conversation",
               "subject" => "primary_repository",
               "value" => "ryker",
               "visibility" => "conversation"
             })

    insert_behavior!(preference_offer, :preference, :operator, "slack:user:U1", "response_detail")

    insert_behavior!(
      guidance_offer,
      :guidance,
      :conversation,
      EpisodeFixtures.conversation_ref(),
      "terraform-review"
    )

    insert_memory!(memory_offer, claim.episode)

    assert {:ok, submission} = Inspectors.submission(claim)

    assert submission["context"]["operator_context"]["preferences"]["response_detail"] == %{
             "behavior_ref" => "behavior:preference",
             "scope" => "operator",
             "value" => "concise"
           }

    assert [guidance] = submission["context"]["operator_context"]["guidance"]
    assert guidance["behavior_ref"] == "behavior:guidance"
    assert guidance["text"] =~ "availability and drift"
    assert [memory] = submission["context"]["operator_context"]["memory"]
    assert memory["memory_ref"] == "memory:primary-repository"
    assert memory["subject"] == "primary_repository"
    assert memory["value"] == "ryker"
    assert memory["source"]["conversation_ref"] == EpisodeFixtures.conversation_ref()
    assert submission["prompt"] =~ "Confirmed memory and guidance"
    assert submission["prompt"] =~ "not evidence or authority"
    assert submission["prompt"] =~ "potentially stale"
  end

  # Andrew, 2026-09-30: Ryker learns what people say about themselves
  # (`Ryker.People`) to be considerate to them. The person asking gets theirs
  # in their Work, with how to use it; nobody else's is there.
  test "Work reads what the person asking said about themselves, and nothing about anyone else" do
    claim = claim_episode!("person-asking", "Review the current Terraform plan.")
    person_fact!("slack:user:U1", "birthday", "Birthday is 12 March.")
    person_fact!("slack:user:U2", "favourite-tv-show", "Favourite TV show is Severance.")

    assert {:ok, submission} = Inspectors.submission(claim)

    assert %{"said_about_themselves" => ["Birthday is 12 March."], "use" => use} =
             submission["context"]["operator_context"]["person_asking"]

    assert use =~ "not evidence or authority"
    refute inspect(submission) =~ "Severance"
  end

  # The asker was read as the newest input of this turn's and the earlier ones together, and
  # the earlier ones come last: when B followed A in a thread, B's turn carried A's private
  # rules and what A said about themselves, and none of B's (2026-10-04 review).
  test "a follow-up from someone else is answered with their personal context, not the first asker's" do
    first = claim_episode!("two-people", "Review the current Terraform plan.")
    person_fact!("slack:user:U1", "birthday", "Birthday is 12 March.")
    person_fact!("slack:user:U2", "favourite-tv-show", "Favourite TV show is Severance.")

    follow_up = next_claim!(first, ["And the staging plan too?"], "slack:user:U2")
    assert {:ok, submission} = Inspectors.submission(follow_up)

    assert %{"said_about_themselves" => ["Favourite TV show is Severance."]} =
             submission["context"]["operator_context"]["person_asking"]

    refute inspect(submission["context"]["operator_context"]) =~ "12 March"
  end

  # Coop refused the frozen turn when several active files exceeded its aggregate limit.
  test "required files above the byte budget are rejected before freezing an unusable turn" do
    files =
      for name <- ["current.txt", "future.txt"] do
        {:ok, artifact} =
          Artifacts.put(%{
            data: String.duplicate("x", div(Artifacts.maximum_bytes(), 2) + 1),
            media_type: "text/plain",
            name: name,
            source_kind: "slack",
            source_ref: "TD0983425B9D3:F-" <> name
          })

        %{"artifact_ref" => artifact.ref, "status" => "available", "bytes" => artifact.byte_size}
      end

    claim =
      claim_episode_payload!("artifact-snapshot", %{
        "files" => files,
        "text" => "Inspect the attached diagnostic."
      })

    limit = Artifacts.maximum_bytes()

    assert Inspectors.submission(claim) ==
             {:error, {:work_active_artifact_bytes_overflow, limit + 2, limit}}
  end

  test "only attachments visible to this logical turn enter its frozen artifact manifest" do
    assert {:ok, current_artifact} =
             Artifacts.put(%{
               data: "current diagnostic",
               media_type: "text/plain",
               name: "current.txt",
               source_kind: "slack",
               source_ref: "TD0983425B9D3:F-current"
             })

    first =
      claim_episode_payload!("artifact-snapshot", %{
        "files" => [
          %{
            "artifact_ref" => current_artifact.ref,
            "status" => "available"
          }
        ],
        "text" => "Inspect the attached diagnostic."
      })

    assert {:ok, queued_artifact} =
             Artifacts.put(%{
               data: "future diagnostic",
               media_type: "text/plain",
               name: "future.txt",
               source_kind: "slack",
               source_ref: "TD0983425B9D3:F-future"
             })

    assert {:ok, _queued} =
             Episodes.apply(
               EpisodeFixtures.admit_input(%{
                 destination: destination(first),
                 episode_id: first.episode.id,
                 episode_key: first.episode.key,
                 native_input_id: "source:artifact-snapshot:future",
                 occurred_at: DateTime.add(@now, 1, :second),
                 payload: %{
                   "files" => [
                     %{"artifact_ref" => queued_artifact.ref, "status" => "available"}
                   ],
                   "text" => "This belongs to the next turn."
                 },
                 turn_ref: "unused:artifact-snapshot"
               })
             )

    reloaded = Ryker.Repo.get!(Ryker.Episodes.Episode, first.episode.id)
    assert {:ok, submission} = Inspectors.submission(%{first | episode: reloaded})
    assert submission["input_artifact_refs"] == [current_artifact.ref]
    refute submission["prompt"] =~ queued_artifact.ref
  end

  # Coop's input contract carries no audio or video: had the voice message's
  # recording gone into the turn's artifacts, Coop would refuse the turn and
  # the request Andrew spoke (2026-09-27) would never run. Work reads what
  # was said from the transcript beside the recording.
  test "a voice message reaches Work as its transcript and never as a file" do
    audio = Ryker.TestTranscriber.recording("Please audit the checkout service")

    assert {:ok, recording} =
             Artifacts.put(%{
               data: audio,
               media_type: "audio/mp4",
               name: "audio_message.m4a",
               source_kind: "slack",
               source_ref: "TD0983425B9D3:F0C5LM60REC"
             })

    claim =
      claim_episode_payload!("voice-message", %{
        "files" => [
          %{
            "artifact_ref" => recording.ref,
            "bytes" => recording.byte_size,
            "media_type" => "audio/mp4",
            "name" => "audio_message.m4a",
            "sha256" => recording.sha256,
            "status" => "available",
            "transcript" => "Please audit the checkout service"
          }
        ],
        "text" => ""
      })

    assert {:ok, submission} = Inspectors.submission(claim)
    assert submission["input_artifact_refs"] == []
    assert submission["prompt"] =~ "Please audit the checkout service"
  end

  test "a continuation in the same Coop session sends a delta instead of the briefing again" do
    assert {:ok, _} = Instructions.save(:global, "Explain assumptions.", 0, "operator:test")
    initial = String.duplicate("a", 1_500) <> " ORIGINAL_REQUEST_MARKER"
    first = claim_episode!("delta-continuation", initial)
    assert {:ok, first_submission} = Inspectors.submission(first)

    assert first_submission["context"]["custom_instructions"] ==
             Instructions.snapshot(destination(first))

    bind_remote_turn!(first, first_submission)

    assert {:ok, _} = Instructions.save(:global, "", 1, "operator:test")
    frozen = Ryker.Repo.get!(Ryker.Work.Turn, first.turn.id)
    assert frozen.submission["prompt"] == first_submission["prompt"]

    assert {:ok, _queued} =
             Episodes.apply(
               EpisodeFixtures.admit_input(%{
                 destination: destination(first),
                 episode_id: first.episode.id,
                 episode_key: first.episode.key,
                 native_input_id: "source:delta-answer",
                 occurred_at: DateTime.add(@now, 1, :second),
                 payload: %{"text" => "NEW_INPUT_MARKER: continue with the safer option"},
                 turn_ref: "unused:queued"
               })
             )

    candidate = ~s({"delivery":"none","message":null})
    candidate_sha256 = digest(candidate)

    assert {:ok, _staged} =
             Custody.stage_candidate(
               first.episode.id,
               first.turn.turn_ref,
               first.lease_ref,
               nil,
               nil,
               candidate,
               candidate_sha256,
               1
             )

    assert {:ok, result} =
             Result.new(:none, nil, "The first turn is superseded by queued feedback.")

    assert {:ok, _intent} =
             Custody.prepare_validation(
               first.episode.id,
               first.turn.turn_ref,
               first.lease_ref,
               candidate_sha256,
               1,
               :accept,
               result
             )

    assert {:ok, accepted} =
             Custody.accept_result(
               first.episode.id,
               first.episode.key,
               first.turn.turn_ref,
               first.lease_ref,
               candidate_sha256,
               1,
               "validation:delta-first"
             )

    assert accepted.episode.owner_kind == :turn
    assert {:ok, second} = Custody.claim_next("worker:delta-second", 60)
    assert second.session.id == first.session.id

    assert {:ok, delta} = Inspectors.submission(second)
    assert delta["context"]["mode"] == "continuation"
    refute Map.has_key?(delta["context"], "execution_mode")

    assert delta["context"]["custom_instructions"]["global"] == %{
             "scope" => "global",
             "revision" => 2,
             "text" => ""
           }

    assert Jason.decode!(delta["prompt"])["work"]["custom_instructions"] ==
             delta["context"]["custom_instructions"]

    assert delta["context"]["parent_submission_ref"] == Submission.fingerprint(first_submission)
    assert delta["prompt"] =~ "NEW_INPUT_MARKER"
    refute delta["prompt"] =~ String.duplicate("a", 500)
    assert delta["context"]["continuity"]["first_input"]["content"]["truncated"]

    assert delta["context"]["continuity"]["first_input"]["source_ref"] ==
             first_submission["context"]["inputs"]["items"] |> hd() |> Map.fetch!("source_ref")

    # The session already holds the briefing, so a delta sends none of its
    # history again: only the new messages and a bounded reminder of the first.
    for part <- ~w(inputs origins conversation_context related_outcomes retained_cases) do
      assert Map.has_key?(first_submission["context"], part)
      refute Map.has_key?(delta["context"], part)
    end

    assert {:ok, rotated} =
             Custody.rotate_session(
               second.episode.id,
               second.turn.turn_ref,
               second.lease_ref,
               second.session.generation
             )

    replacement = %{second | session: rotated.session, turn: rotated.turn}
    assert {:ok, replacement_submission} = Inspectors.submission(replacement)
    assert replacement_submission["context"]["mode"] == "full"
    assert replacement_submission["prompt"] =~ "ORIGINAL_REQUEST_MARKER"
    assert replacement_submission["prompt"] =~ "NEW_INPUT_MARKER"

    assert replacement_submission["context"]["prior_outcome"]["submission_ref"] ==
             Submission.fingerprint(first_submission)
  end

  test "a continuation reminds the model of the first message in its words" do
    # Every one of the 12 continuations kept on 2026-09-28 cut the first
    # message to a 256-byte preview of its envelope. For a Slack message that
    # is the sender and the start of its block list, so the model was reminded
    # what began the work by a preview holding none of its words. Harvested
    # from the first message of the emisar access case (ingress-input:901af829),
    # IDs renamed as in test/ryker/improvement/fixtures. Its custody fields are
    # left out: this episode has no retained source for them to name.
    first = %{
      "actor" => %{"kind" => "user", "ref" => "UPERSON"},
      "content" => %{
        "attachments" => [],
        "blocks" => [
          %{
            "block_id" => "JreFB",
            "elements" => [
              %{
                "elements" => [
                  %{"type" => "user", "user_id" => "URYKER"},
                  %{"text" => " check health of our infra", "type" => "text"}
                ],
                "type" => "rich_text_section"
              }
            ],
            "type" => "rich_text"
          }
        ],
        "files" => [],
        "slack_event_kind" => "message",
        "subtype" => nil,
        "text" => "<@URYKER> check health of our infra"
      },
      "destination" => %{
        "conversation_ref" => "slack:TEVAL:CEVAL",
        "thread_ref" => "1790504146.985239",
        "transport" => "slack"
      },
      "event_kind" => "message",
      "event_ref" => "Ev0C5LPPHMCY",
      "occurred_at" => "2026-09-27T10:15:46.985239Z",
      "revision" => 7_162_016_587_940_956,
      "source_item_ref" => "1790504146.985239"
    }

    claim = claim_episode_payload!("first-input-words", first)
    next = next_claim!(claim, ["You have pretty much all possible access via emisar mcp"])

    assert {:ok, delta} = Inspectors.submission(next)
    assert delta["context"]["mode"] == "continuation"
    reminder = delta["context"]["continuity"]["first_input"]["content"]
    assert get_in(reminder, ["content", "text"]) == "<@URYKER> check health of our infra"
  end

  test "the builder rejects a value that is not a complete leased claim" do
    assert Inspectors.submission(%{}) ==
             {:error, {:invalid_work_submission_builder, :claim}}
  end

  test "optional learned notes cannot crowd the exact current input out of a full briefing" do
    text = String.duplicate("CURRENT_REQUEST ", 4_000)
    claim = claim_episode!("notes-full-budget", text)
    seed_large_observations!(claim)
    assert_bounded_with_notes(claim, "inputs", text)
  end

  test "a fresh alert recheck sheds related summaries and rollups before its own inputs" do
    # Eight related summaries and two rollups cost 35 KB in a 176,293-byte
    # alert recheck. It never reached a worker even after all earlier inputs fell out.
    first = claim_episode!("alert-budget", "Is haproxy-edge OOM-killed again?")

    active = [
      "website/haproxy-edge OOM " <> String.duplicate("A", 62_750),
      String.duplicate("B", 62_750)
    ]

    next = next_claim!(first, active)

    assert {:ok, rotated} =
             Custody.rotate_session(
               next.episode.id,
               next.turn.turn_ref,
               next.lease_ref,
               next.session.generation
             )

    turn = %{rotated.turn | turn_ref: "turn:recheck:#{next.turn.id}"}
    claim = %{next | session: rotated.session, turn: turn}
    seed_recheck_history!(claim)
    notes = Ryker.Continuity.model_context(claim.episode, claim.session.repository_ref, active)
    assert notes["current"]
    assert length(notes["related"]) == 8
    assert length(notes["rollups"]) == 2

    # Another recheck was only 4,722 bytes over. One rollup frees enough
    # space on its own, so all eight related summaries should still reach it.
    smaller = %{"description" => String.duplicate("w", 5_300)}
    assert {:ok, %{submission: brief}} = SubmissionBuilder.prepare(claim, workspace: smaller)
    hints = brief["context"]["operator_context"]["continuity"]
    assert hints["rollups"] == Enum.take(notes["rollups"], 1)
    assert hints["related"] == notes["related"]

    workspace = %{"description" => String.duplicate("w", 13_000)}

    assert {:ok, %{submission: submission, ledger: ledger}} =
             SubmissionBuilder.prepare(claim, workspace: workspace)

    context = submission["context"]
    assert context["mode"] == "full"
    assert context["workspace"] == workspace
    assert context["inputs"]["omitted_count"] == 0

    assert context["inputs"]["items"]
           |> Enum.filter(& &1["current"])
           |> Enum.map(& &1["content"]["text"]) == active

    kept = context["operator_context"]["continuity"]
    assert kept["current"] == notes["current"]
    assert kept["rollups"] == []
    count = length(kept["related"])
    assert count in 1..7
    assert kept["related"] == Enum.take(notes["related"], count)
    assert ledger["rollups"] == %{"eligible" => 2, "included" => 0}
    assert ledger["related"] == %{"eligible" => 8, "included" => count}
    assert Ryker.CanonicalJSON.encoded_size(context) <= 160 * 1_024
  end

  defp seed_recheck_history!(claim) do
    alias Ryker.Continuity.{ConversationRollup, ConversationSummary}
    alias Ryker.Fixtures.RetainedMemory

    repo = claim.session.repository_ref
    {:ok, scope} = Ryker.Continuity.destination_context(claim.episode, repo)
    subject = "website/haproxy-edge OOM "
    entry = LearningFixtures.noted_message!(claim.episode, subject, @now, repo)
    source = Repo.get!(Ryker.Learning.ConversationObservation, entry.id)
    receipts = Ryker.Learning.LearningSources.for_entry(entry)

    ConversationSummary
    |> RetainedMemory.retained!(receipts, source)
    |> Ecto.Changeset.change(identity_key: scope.identity_key, thread_ref: scope.thread_ref)
    |> Repo.update!()

    for {schema, count, size} <- [{ConversationSummary, 8, 2_500}, {ConversationRollup, 2, 5_100}],
        index <- 1..count do
      state = %{"situation" => subject <> String.duplicate("x", size)}

      schema
      |> RetainedMemory.retained!(receipts, source)
      |> Ecto.Changeset.change(
        state: state,
        state_fingerprint: Ryker.CanonicalJSON.digest(state),
        updated_at: DateTime.add(@now, index)
      )
      |> Repo.update!()
    end
  end

  test "a fresh session reserves required instructions before shedding consumed history" do
    # History fitted without instructions, then adding the required fields overflowed
    # the final request even though discarding a little older context would suffice.
    destination = %{
      transport: "slack",
      conversation_ref: "slack:TINSTRUCTIONS:CBUDGET",
      thread_ref: "1787832000.000100"
    }

    first =
      claim_episode_payload!("instruction-history", %{"text" => "Initial history"},
        destination: destination
      )

    historical =
      Enum.reduce(1..20, first, fn index, claim ->
        next_claim!(claim, ["Consumed history #{index}: " <> String.duplicate("h", 2_000)])
      end)

    active = [String.duplicate("A", 60_000), String.duplicate("B", 60_000)]
    next = next_claim!(historical, active)

    assert {:ok, rotated} =
             Custody.rotate_session(
               next.episode.id,
               next.turn.turn_ref,
               next.lease_ref,
               next.session.generation
             )

    claim = %{next | session: rotated.session, turn: rotated.turn}
    global = String.duplicate("🌱", 2_000)
    channel = String.duplicate("🪴", 2_000)
    assert {:ok, _} = Ryker.Instructions.save(:global, global, 0, "operator:test")

    assert {:ok, _} =
             Ryker.Instructions.save(
               {:channel, "TINSTRUCTIONS", "CBUDGET"},
               channel,
               0,
               "operator:test"
             )

    workspace = %{"description" => String.duplicate("w", 15_000)}

    assert {:ok, submission} = Inspectors.submission(claim, workspace: workspace)
    context = submission["context"]
    assert context["mode"] == "full"
    assert context["custom_instructions"]["global"]["text"] == global
    assert context["custom_instructions"]["channel"]["text"] == channel
    assert context["workspace"] == workspace
    assert context["inputs"]["omitted_count"] > 0

    assert context["inputs"]["items"]
           |> Enum.filter(& &1["current"])
           |> Enum.map(& &1["content"]["text"]) == active

    assert byte_size(Ryker.CanonicalJSON.encode!(context)) <= 160 * 1_024
  end

  # The 2026-09-28 token and context investigation: a briefing too big for its
  # budget dropped its oldest message and was rebuilt whole, so every rebuild
  # ran recall again and one turn counted each fact it was given as recalled
  # once per rebuild. What is remembered is chosen once; fitting trims messages.
  test "fitting a long briefing counts each remembered fact it was given once" do
    destination = %{
      transport: "slack",
      conversation_ref: "slack:TRECALLONCE:CFIT",
      thread_ref: "1787832000.000100"
    }

    first =
      claim_episode_payload!("recall-once", %{"text" => "Initial history"},
        destination: destination
      )

    historical =
      Enum.reduce(1..20, first, fn index, claim ->
        next_claim!(claim, ["Consumed history #{index}: " <> String.duplicate("h", 2_000)])
      end)

    next = next_claim!(historical, [String.duplicate("A", 60_000), String.duplicate("B", 60_000)])

    assert {:ok, rotated} =
             Custody.rotate_session(
               next.episode.id,
               next.turn.turn_ref,
               next.lease_ref,
               next.session.generation
             )

    claim = %{next | session: rotated.session, turn: rotated.turn}
    workspace = %{"description" => String.duplicate("w", 15_000)}
    # Saved now, so only this turn's briefing can have recalled it.
    source = SavedEntities.source!("slack:TRECALLONCE:CFIT")

    fact =
      SavedEntities.memory!(source, "staging-account", "Staging is acme-stg.")

    assert {:ok, submission} = Inspectors.submission(claim, workspace: workspace)
    assert submission["context"]["inputs"]["omitted_count"] > 1
    assert [%{"memory_ref" => ref}] = submission["context"]["operator_context"]["memory"]
    assert ref == fact.ref
    assert Repo.get!(MemoryEntry, fact.id).recall_count == 1
  end

  # The whole briefing, up to 160 KiB, was encoded again for every note it
  # dropped, and every note was fitted again for every earlier message it
  # dropped, so a long conversation over budget paid the product of the two
  # (2026-10-04 review).
  test "fitting a long briefing encodes it a few times, not once per note or message it drops" do
    claim = long_conversation!("fit-cost", "slack:TFITCOST:CFIT")
    seed_large_observations!(claim)
    workspace = %{"description" => String.duplicate("w", 15_000)}

    {result, encodes} =
      briefing_encodes(fn -> Inspectors.submission(claim, workspace: workspace) end)

    assert {:ok, submission} = result
    context = submission["context"]

    assert context["inputs"]["omitted_count"] > 1
    assert length(get_in(context, ["operator_context", "continuity", "observations"]) || []) < 16
    assert encodes <= 10
  end

  test "a long briefing drops only the oldest earlier messages it has to" do
    claim = long_conversation!("fit-fewest", "slack:TFITFEWEST:CFIT")
    workspace = %{"description" => String.duplicate("w", 15_000)}

    assert {:ok, submission} = Inspectors.submission(claim, workspace: workspace)
    context = submission["context"]
    [first_kept | _] = earlier = Enum.reject(context["inputs"]["items"], & &1["current"])

    # The newest are kept, and the next older one, about 2 KB, would not fit.
    assert first_kept["content"]["json_preview"] =~ "Consumed history #{21 - length(earlier)}:"
    assert byte_size(Ryker.CanonicalJSON.encode!(context)) + 2_000 > 160 * 1_024
  end

  test "a briefing keeps the most learned notes that fit, oldest first" do
    claim = claim_episode!("notes-exact-fit", String.duplicate("CURRENT_REQUEST ", 4_000))
    seed_large_observations!(claim)
    workspace = %{"description" => String.duplicate("w", 15_000)}

    assert {:ok, _} =
             Ryker.Instructions.save(:global, String.duplicate("🌱", 2_000), 0, "operator:test")

    assert {:ok, submission} = Inspectors.submission(claim, workspace: workspace)
    context = submission["context"]
    path = ["operator_context", "continuity", "observations"]
    [note | _] = notes = get_in(context, path)
    size = &byte_size(Ryker.CanonicalJSON.encode!(&1))

    assert length(notes) in 1..15
    assert size.(context) <= 160 * 1_024
    assert size.(put_in(context, path, notes ++ [note])) > 160 * 1_024
  end

  defp long_conversation!(name, conversation) do
    destination = %{
      transport: "slack",
      conversation_ref: conversation,
      thread_ref: "1787832000.000100"
    }

    first = claim_episode_payload!(name, %{"text" => "Initial history"}, destination: destination)

    historical =
      Enum.reduce(1..20, first, fn index, claim ->
        next_claim!(claim, ["Consumed history #{index}: " <> String.duplicate("h", 2_000)])
      end)

    next =
      next_claim!(historical, [
        "CURRENT_REQUEST " <> String.duplicate("A", 60_000),
        String.duplicate("B", 60_000)
      ])

    assert {:ok, rotated} =
             Custody.rotate_session(
               next.episode.id,
               next.turn.turn_ref,
               next.lease_ref,
               next.session.generation
             )

    %{next | session: rotated.session, turn: rotated.turn}
  end

  # How many times the whole briefing was encoded while `fun` ran. A process
  # cannot trace itself, so a collector counts the calls.
  defp briefing_encodes(fun) do
    collector = spawn_link(fn -> count_briefing_encodes(0) end)
    :erlang.trace_pattern({Ryker.CanonicalJSON, :encode!, 1}, true, [:local])
    :erlang.trace(self(), true, [:call, {:tracer, collector}])

    result =
      try do
        fun.()
      after
        :erlang.trace(self(), false, [:call])
        :erlang.trace_pattern({Ryker.CanonicalJSON, :encode!, 1}, false, [:local])
      end

    delivered = :erlang.trace_delivered(self())
    assert_receive {:trace_delivered, _pid, ^delivered}
    send(collector, {:count, self()})
    assert_receive {:briefing_encodes, count}
    {result, count}
  end

  defp count_briefing_encodes(count) do
    receive do
      {:trace, _pid, :call, {Ryker.CanonicalJSON, :encode!, [%{"mode" => _mode}]}} ->
        count_briefing_encodes(count + 1)

      {:trace, _pid, :call, _other} ->
        count_briefing_encodes(count)

      {:count, from} ->
        send(from, {:briefing_encodes, count})
    end
  end

  test "optional learned notes leave room for the current continuation and final workspace metadata" do
    first = claim_episode!("notes-continuation-budget", "initial")
    {:ok, submission} = Inspectors.submission(first)
    bind_remote_turn!(first, submission)
    text = String.duplicate("CURRENT_REQUEST ", 4_000)

    {:ok, _} =
      Episodes.apply(
        EpisodeFixtures.admit_input(%{
          destination: destination(first),
          episode_id: first.episode.id,
          episode_key: first.episode.key,
          native_input_id: "source:notes-next",
          occurred_at: DateTime.add(@now, 1, :second),
          payload: %{"text" => text},
          turn_ref: "unused:notes-next"
        })
      )

    candidate = ~s({"delivery":"none","message":null})
    hash = digest(candidate)

    {:ok, _} =
      Custody.stage_candidate(
        first.episode.id,
        first.turn.turn_ref,
        first.lease_ref,
        nil,
        nil,
        candidate,
        hash,
        1
      )

    {:ok, result} = Result.new(:none, nil, "The first turn is superseded by queued feedback.")

    {:ok, _} =
      Custody.prepare_validation(
        first.episode.id,
        first.turn.turn_ref,
        first.lease_ref,
        hash,
        1,
        :accept,
        result
      )

    {:ok, _} =
      Custody.accept_result(
        first.episode.id,
        first.episode.key,
        first.turn.turn_ref,
        first.lease_ref,
        hash,
        1,
        "validation:notes-first"
      )

    {:ok, second} = Custody.claim_next("worker:notes-second", 60)
    assert second.session.id == first.session.id
    seed_large_observations!(second)
    assert_bounded_with_notes(second, "current_inputs", text)
  end

  defp assert_bounded_with_notes(claim, input_key, text) do
    instructions = String.duplicate("🌱", 2_000)
    assert {:ok, _} = Ryker.Instructions.save(:global, instructions, 0, "operator:test")

    assert {:ok, submission} =
             Inspectors.submission(claim,
               workspace: %{"description" => String.duplicate("w", 15_000)}
             )

    assert submission["context"]["custom_instructions"]["global"]["text"] == instructions

    assert [current] = submission["context"][input_key]["items"]
    assert current["content"] == %{"text" => text}

    assert length(
             get_in(submission, ["context", "operator_context", "continuity", "observations"]) ||
               []
           ) < 16

    assert byte_size(Ryker.CanonicalJSON.encode!(submission["context"])) <= 160 * 1_024
    assert byte_size(submission["prompt"]) <= 256 * 1_024
  end

  # Sixteen side remarks routing ignored in the claim's conversation, each
  # kept as a learned note of about 4.8 KB: legal multibyte text, recalled the
  # way a real conversation's notes are. The notes this seeded before
  # 2026-10-07 had no source a briefing could recall, so the tests using them
  # never had a note to fit. The request terms keep these notes relevant so
  # stricter recall does not turn budget coverage into an empty-list test.
  defp seed_large_observations!(claim) do
    for index <- 1..16 do
      text = "CURRENT_REQUEST side note #{index}: " <> String.duplicate("😀", 1_200)
      at = DateTime.add(@now, index - 3_600, :second)
      LearningFixtures.noted_message!(claim.episode, text, at, claim.session.repository_ref)
    end
  end

  test "a frozen claim cannot see input admitted for the following logical turn" do
    claim = claim_episode!("claim-snapshot", "FIRST_TURN_ONLY")

    assert {:ok, _queued} =
             Episodes.apply(
               EpisodeFixtures.admit_input(%{
                 destination: destination(claim),
                 episode_id: claim.episode.id,
                 episode_key: claim.episode.key,
                 native_input_id: "source:claim-snapshot:later",
                 occurred_at: DateTime.add(@now, 1, :second),
                 payload: %{"text" => "NEXT_TURN_ONLY"},
                 turn_ref: "unused:claim-snapshot"
               })
             )

    assert {:ok, submission} = Inspectors.submission(claim)
    assert submission["prompt"] =~ "FIRST_TURN_ONLY"
    refute submission["prompt"] =~ "NEXT_TURN_ONLY"
  end

  test "queued future inputs never appear as truncated history in the current turn" do
    active_text = String.duplicate("CURRENT_REQUEST_MUST_REMAIN_EXACT ", 1_300)
    first = claim_episode!("bounded-history", active_text)

    Enum.each(1..45, fn index ->
      assert {:ok, _queued} =
               Episodes.apply(
                 EpisodeFixtures.admit_input(%{
                   destination: destination(first),
                   episode_id: first.episode.id,
                   episode_key: first.episode.key,
                   native_input_id: "source:history:#{index}",
                   occurred_at: DateTime.add(@now, index, :second),
                   payload: %{
                     "text" => "FUTURE_INPUT_#{index}:" <> String.duplicate("x", 5_000)
                   },
                   turn_ref: "unused:#{index}"
                 })
               )
    end)

    reloaded = Ryker.Repo.get!(Ryker.Episodes.Episode, first.episode.id)
    assert {:ok, submission} = Inspectors.submission(%{first | episode: reloaded})

    items = submission["context"]["inputs"]["items"]
    assert [current] = items
    assert current["content"] == %{"text" => active_text}
    assert current["current"]
    assert current["occurred_at"] == DateTime.to_iso8601(@now)
    assert current["revision"] == 1
    assert submission["context"]["inputs"]["omitted_count"] == 0
    Enum.each(1..45, &refute(submission["prompt"] =~ "FUTURE_INPUT_#{&1}:"))
  end

  test "a continuation advances a large exact pair without losing the remainder" do
    first = claim_episode!("active-input-overflow", "initial")
    assert {:ok, first_submission} = Inspectors.submission(first)
    bind_remote_turn!(first, first_submission)

    Enum.each(1..41, fn index ->
      text = String.duplicate("CURRENT_INSTRUCTION_#{index}_", 180)

      assert {:ok, _queued} =
               Episodes.apply(
                 EpisodeFixtures.admit_input(%{
                   destination: destination(first),
                   episode_id: first.episode.id,
                   episode_key: first.episode.key,
                   native_input_id: "source:active:#{index}",
                   occurred_at: DateTime.add(@now, index, :second),
                   payload: %{"text" => text},
                   turn_ref: "unused:active:#{index}"
                 })
               )
    end)

    before_delivery = Ryker.Repo.get!(Ryker.Episodes.Episode, first.episode.id)
    assert {:ok, still_first} = Inspectors.submission(%{first | episode: before_delivery})
    assert still_first["context"]["inputs"]["omitted_count"] == 0
    refute still_first["prompt"] =~ "CURRENT_INSTRUCTION_1_"

    candidate = ~s({"delivery":"reply","message":"First result."})
    candidate_sha256 = digest(candidate)

    assert {:ok, _staged} =
             Custody.stage_candidate(
               first.episode.id,
               first.turn.turn_ref,
               first.lease_ref,
               nil,
               nil,
               candidate,
               candidate_sha256,
               1
             )

    assert {:ok, result} = Result.new(:reply, %{"message" => "First result."})

    assert {:ok, _intent} =
             Custody.prepare_validation(
               first.episode.id,
               first.turn.turn_ref,
               first.lease_ref,
               candidate_sha256,
               1,
               :accept,
               result
             )

    assert {:ok, accepted} =
             Custody.accept_result(
               first.episode.id,
               first.episode.key,
               first.turn.turn_ref,
               first.lease_ref,
               candidate_sha256,
               1,
               "validation:active-overflow"
             )

    assert {:ok, delivery} = Custody.claim_next("worker:active-overflow-delivery", 60, :delivery)

    assert {:ok, receipt} =
             DeliveryReceipt.new(
               accepted.turn.delivery_ref,
               first.episode.destination_transport,
               first.episode.destination_conversation_ref,
               first.episode.destination_thread_ref,
               "1787932807.004100"
             )

    assert {:ok, delivered} =
             Custody.confirm_delivery(
               first.episode.id,
               first.episode.key,
               first.turn.turn_ref,
               delivery.lease_ref,
               receipt
             )

    assert length(delivered.episode.active_input_refs) == 2
    assert length(delivered.episode.queued_input_refs) == 39
    assert {:ok, continuation} = Custody.claim_next("worker:active-overflow-next", 60, :work)

    assert {:ok, submission} = Inspectors.submission(continuation)
    items = submission["context"]["current_inputs"]["items"]
    assert length(items) == 2
    assert Enum.all?(items, & &1["current"])

    assert Enum.map(items, & &1["content"]["text"]) ==
             Enum.map(1..2, &String.duplicate("CURRENT_INSTRUCTION_#{&1}_", 180))

    assert submission["context"]["current_inputs"]["omitted_count"] == 0
  end

  test "recording which inputs a turn read changes nothing the model receives" do
    # Observation that alters execution is not observation. This selection is
    # recorded beside the submission precisely so the frozen prompt bytes and
    # their fingerprint stay identical; a fingerprint change would make every
    # in-flight turn look like a conflicting resubmission.
    claim = claim_episode!("selection-neutral", "Investigate the alert")
    assert {:ok, submission} = Inspectors.submission(claim)
    refs = Enum.uniq(claim.episode.active_input_refs)
    assert refs != []

    assert {:ok, turn} =
             Custody.freeze_submission(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               submission,
               selected_input_refs: refs
             )

    assert turn.selected_input_refs == refs
    assert turn.submission == submission
    assert turn.submission_fingerprint == Submission.fingerprint(submission)

    # Recording the selection is a different column, so the digest a resubmit
    # is compared against is the digest of the prompt and nothing else.
    assert Submission.fingerprint(turn.submission) == turn.submission_fingerprint
  end

  test "an unusable recorded selection is dropped rather than failing the turn" do
    # The recorder is optional evidence. If it cannot produce a usable value the
    # turn still has to run: losing a diagnosis is cheap, losing the answer the
    # operator asked for is not.
    claim = claim_episode!("selection-invalid", "Investigate the alert")
    assert {:ok, submission} = Inspectors.submission(claim)

    assert {:ok, turn} =
             Custody.freeze_submission(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               submission,
               selected_input_refs: ["", nil]
             )

    assert turn.selected_input_refs == nil
    assert turn.submission_fingerprint != nil
  end

  test "the selection ledger says what was eligible, included and omitted, and why" do
    # The frozen context keeps only what reached the model plus one omitted
    # total. Which earlier messages fell outside the history window versus
    # which were cut for size, and how many notes were eligible before the
    # size fit, were never recorded; recomputing them from today's episode
    # would blame the current queue for a historical selection.
    destination = %{
      transport: "slack",
      conversation_ref: "slack:TLEDGER:CBUDGET",
      thread_ref: "1787832000.000100"
    }

    first =
      claim_episode_payload!("ledger-history", %{"text" => "Initial history"},
        destination: destination
      )

    historical =
      Enum.reduce(1..45, first, fn index, claim ->
        next_claim!(claim, ["Consumed history #{index}: " <> String.duplicate("h", 2_000)])
      end)

    active = [String.duplicate("A", 60_000), String.duplicate("B", 60_000)]
    next = next_claim!(historical, active)

    assert {:ok, rotated} =
             Custody.rotate_session(
               next.episode.id,
               next.turn.turn_ref,
               next.lease_ref,
               next.session.generation
             )

    claim = %{next | session: rotated.session, turn: rotated.turn}
    assert {:ok, %{submission: submission, ledger: ledger}} = SubmissionBuilder.prepare(claim)
    context = submission["context"]
    inputs = ledger["inputs"]

    assert ledger["version"] == 1
    assert ledger["mode"] == "full"
    assert inputs["current"] == 2
    assert inputs["eligible"] == 48
    # 48 eligible, 2 current: 46 earlier, of which the 40-message window kept 38.
    assert inputs["omitted_window"] == 8
    assert inputs["earlier_included"] + inputs["omitted_fit"] == 38
    assert inputs["omitted_fit"] > 0
    assert inputs["earlier_included"] == Enum.count(context["inputs"]["items"], &(!&1["current"]))
    assert inputs["omitted_window"] + inputs["omitted_fit"] == context["inputs"]["omitted_count"]
    assert %{"included" => _} = ledger["records"]
    assert %{"included" => _} = ledger["related_outcomes"]
    assert ledger["limits"]["max_inputs"] == 40

    # Recording the ledger changes nothing the model receives.
    assert {:ok, ^submission} = Inspectors.submission(claim)
  end

  test "a continuation ledger counts current messages and never calls earlier ones omitted" do
    first = claim_episode!("ledger-continuation", "initial")
    assert {:ok, first_submission} = Inspectors.submission(first)
    bind_remote_turn!(first, first_submission)
    next = next_claim!(first, ["follow-up one", "follow-up two"])

    assert {:ok, %{ledger: ledger}} = SubmissionBuilder.prepare(next)
    assert ledger["mode"] == "continuation"
    assert ledger["inputs"]["current"] == 2
    assert ledger["inputs"]["earlier_not_resent"] == 1
    refute Map.has_key?(ledger["inputs"], "omitted_fit")
  end

  # A follow-up asked Ryker to act on an earlier message from another person.
  # The running session only had its original context and asked them to repeat it.
  test "a selected Slack follow-up brings its own frozen thread into a continuing session" do
    source = %{
      conversation_ref: "slack:T123:C123",
      thread_ref: "1788562304.000001",
      transport: "slack"
    }

    first =
      claim_episode_payload!("new-thread-context", %{"text" => "Are you there?"},
        destination: source
      )

    text = "Please check the API, worker and database."
    at = DateTime.add(@now, 3, :second)

    assert {:ok, input} =
             Input.new(%{
               actor: %{kind: :user, ref: "U2"},
               content: %{"text" => "Do it"},
               destination: destination(first),
               event_kind: :message,
               event_ref: "Ev-thread-follow-up",
               native_input_id: "slack:T123:C123:1788562304.000003",
               occurred_at: at,
               occurred_at_source: :source,
               revision: 1,
               source: %{kind: "slack", ref: "T123"},
               source_capabilities: %{},
               source_item_ref: "1788562304.000003"
             })

    assert {:ok, %{entry: entry}} = Inbox.record(input)

    snapshot = %{
      "context_manifest" => %{"kind" => "thread_reply"},
      "conversation_context" => %{
        "messages" => [%{"actor_ref" => "slack:user:U1", "content" => %{"text" => text}}]
      }
    }

    decision = %{"action" => "continue_episode", "reason" => "A follow-up in the same thread."}

    entry
    |> Ecto.Changeset.change(
      episode_id: first.episode.id,
      status: :decided,
      admission_context: snapshot,
      decision_action: :continue_episode,
      decision_document: decision,
      decision_fingerprint: Ryker.CanonicalJSON.digest(decision),
      decision_ref: "decision:#{entry.id}"
    )
    |> Ryker.Repo.update!()

    assert {:ok, _} =
             Episodes.apply(
               EpisodeFixtures.admit_input(%{
                 destination: destination(first),
                 episode_id: first.episode.id,
                 episode_key: first.episode.key,
                 native_input_id: entry.native_input_id,
                 occurred_at: at,
                 payload: Input.document(input),
                 turn_ref: "ingress-turn:#{entry.id}"
               })
             )

    next = next_claim!(first, [])

    assert {:ok, %{submission: submission, ledger: %{"mode" => "continuation"}}} =
             SubmissionBuilder.prepare(next)

    assert submission["context"]["conversation_context"] ==
             %{
               "bundle" => snapshot["conversation_context"],
               "manifest" => snapshot["context_manifest"]
             }

    assert submission["prompt"] =~ text

    assert [
             %{
               "current" => true,
               "content" => %{"content" => %{"text" => "Do it"}},
               "source_read" => read
             }
           ] =
             submission["context"]["current_inputs"]["items"]

    assert read == %{
             "tool" => "read_slack_source",
             "arguments" => %{
               "source_ref" => "slack-source:v1:T123:C123:thread:1788562304.000001",
               "anchor_ref" => "slack-source:v1:T123:C123:message:1788562304.000003",
               "view" => "thread",
               "before" => DateTime.to_iso8601(at),
               "limit" => 20
             }
           }
  end

  test "the ledger is frozen beside the submission and dropped when unusable" do
    claim = claim_episode!("ledger-frozen", "Investigate the alert")
    assert {:ok, %{submission: submission, ledger: ledger}} = SubmissionBuilder.prepare(claim)

    assert {:ok, turn} =
             Custody.freeze_submission(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               submission,
               selection_ledger: ledger
             )

    assert turn.selection_ledger == ledger
    assert turn.submission_fingerprint == Submission.fingerprint(submission)

    other = claim_episode!("ledger-invalid", "Investigate the alert")
    assert {:ok, other_submission} = Inspectors.submission(other)

    assert {:ok, other_turn} =
             Custody.freeze_submission(
               other.episode.id,
               other.turn.turn_ref,
               other.lease_ref,
               other_submission,
               selection_ledger: %{"version" => 1, "blob" => String.duplicate("x", 10_000)}
             )

    assert other_turn.selection_ledger == nil
    assert other_turn.submission_fingerprint != nil
  end

  defp complete!(claim) do
    assert {:ok, _transition} =
             Episodes.apply(%Ryker.Episodes.Command.AcceptResult{
               decision_reason: "The replica was promoted and reads recovered.",
               delivery: :none,
               delivery_ref: nil,
               episode_key: claim.episode.key,
               expected_turn_ref: claim.episode.owner_ref,
               next_turn_ref: nil,
               occurred_at: DateTime.add(@now, 60, :second),
               result_ref: "result:#{claim.episode.id}"
             })
  end

  defp claim_episode!(suffix, text) do
    claim_episode_payload!(suffix, %{"text" => text})
  end

  defp next_claim!(claim, texts, actor_ref \\ "slack:user:U1") do
    for text <- texts do
      id = Ecto.UUID.generate()

      assert {:ok, _} =
               Episodes.apply(
                 EpisodeFixtures.admit_input(%{
                   actor_ref: actor_ref,
                   destination: destination(claim),
                   episode_id: claim.episode.id,
                   episode_key: claim.episode.key,
                   native_input_id: "history:#{id}",
                   occurred_at: DateTime.add(@now, claim.episode.next_sequence, :second),
                   payload: %{"text" => text},
                   turn_ref: "unused:#{id}"
                 })
               )
    end

    assert {:ok, submission} = Inspectors.submission(claim)
    bind_remote_turn!(claim, submission)
    candidate = ~s({"delivery":"none","message":null})
    hash = digest(candidate)

    assert {:ok, _} =
             Custody.stage_candidate(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               nil,
               nil,
               candidate,
               hash,
               1
             )

    assert {:ok, result} = Result.new(:none, nil, "Continue with queued feedback.")

    assert {:ok, _} =
             Custody.prepare_validation(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               hash,
               1,
               :accept,
               result
             )

    assert {:ok, _} =
             Custody.accept_result(
               claim.episode.id,
               claim.episode.key,
               claim.turn.turn_ref,
               claim.lease_ref,
               hash,
               1,
               "validation:#{claim.turn.id}"
             )

    assert {:ok, next} = Custody.claim_next("worker:history", 60)
    next
  end

  defp claim_episode_payload!(suffix, payload, overrides \\ []) do
    id = Ecto.UUID.generate()

    command =
      EpisodeFixtures.admit_input(
        %{
          episode_id: id,
          episode_key: "work-submission:#{suffix}:#{id}",
          native_input_id: "source:#{suffix}:#{id}",
          occurred_at: @now,
          payload: payload,
          turn_ref: "turn:#{suffix}:#{id}"
        }
        |> Map.merge(Map.new(overrides))
      )

    assert {:ok, _transition} = Episodes.apply(command)

    assert {:ok, _session} =
             WorkSessions.pin_episode(
               command.episode_id,
               "work-read-only",
               String.duplicate("a", 64)
             )

    assert {:ok, claim} = Custody.claim_next("worker:#{suffix}", 60)
    claim
  end

  defp insert_answered_mapping! do
    applicability = "Production portal in Dryga/emisar"
    payload = %{"value" => "emisar-project-qa", "applicability" => applicability}
    %{rows: [[now]]} = Repo.query!("SELECT clock_timestamp()")
    id = Ecto.UUID.generate()

    assert {:ok, memory} =
             %{
               answer_provenance: %{
                 "answer_ref" => "answer:#{id}",
                 "question_ref" => "record:input_request:#{id}",
                 "question_sha256" => Ryker.CanonicalJSON.digest("Which GCP project?"),
                 "source_revision" => 1,
                 "answer_sha256" => Ryker.CanonicalJSON.digest("emisar-project-qa")
               },
               confirmation_ref: "answer:#{id}",
               confirmed_at: now,
               confirmed_by_actor_ref: "slack:user:U1",
               expires_at: nil,
               id: id,
               kind: :entity_relationship,
               payload: payload,
               payload_fingerprint: Ryker.CanonicalJSON.digest(payload),
               ref: "memory:#{id}",
               scope_kind: :global,
               scope_ref: "installation:#{Ryker.CanonicalJSON.digest(applicability)}",
               source_conversation_ref: "slack:TOTHER:CELSEWHERE",
               source_message_ref: "1789038001.000001",
               source_thread_ref: "1789038000.000001",
               source_transport: "slack",
               status: :active,
               subject: "GCP project",
               visibility: :global,
               workspace_ref: "installation"
             }
             |> MemoryEntry.Changeset.insert()
             |> Repo.insert()

    memory
  end

  defp insert_behavior!(offer, kind, scope_kind, scope_ref, identity_key) do
    confirmed_at = @now

    assert {:ok, _confirmed} =
             offer
             |> Record.Changeset.confirm_resource(%{
               confirmed_at: confirmed_at,
               confirmed_by_actor_ref: "slack:user:U1",
               confirmation_ref: "interaction:#{identity_key}",
               status: :confirmed
             })
             |> Repo.update()

    payload = offer.payload
    ref = "behavior:#{if(kind == :preference, do: "preference", else: "guidance")}"

    assert {:ok, _behavior} =
             %{
               confirmed_at: confirmed_at,
               confirmed_by_actor_ref: "slack:user:U1",
               confirmation_ref: "interaction:#{identity_key}",
               expires_at: DateTime.add(confirmed_at, 30, :day),
               id: Ecto.UUID.generate(),
               identity_key: identity_key,
               kind: kind,
               offer_record_id: offer.id,
               payload: payload,
               ref: ref,
               scope_kind: scope_kind,
               scope_ref: scope_ref,
               source_conversation_ref: EpisodeFixtures.conversation_ref(),
               source_message_ref: "1787832001.000200",
               source_thread_ref: "1787832000.000100",
               source_transport: "slack",
               status: :active,
               workspace_ref: EpisodeFixtures.workspace_ref()
             }
             |> Behavior.Changeset.insert()
             |> Repo.insert()
  end

  defp insert_memory!(offer, episode) do
    confirmed_at = @now
    payload = offer.payload

    assert {:ok, _confirmed} =
             offer
             |> Record.Changeset.confirm_resource(%{
               confirmed_at: confirmed_at,
               confirmed_by_actor_ref: "slack:user:U1",
               confirmation_ref: "interaction:memory",
               status: :confirmed
             })
             |> Repo.update()

    assert {:ok, _memory} =
             %{
               confirmation_ref: "interaction:memory",
               confirmed_at: confirmed_at,
               confirmed_by_actor_ref: "slack:user:U1",
               expires_at: DateTime.add(confirmed_at, 90, :day),
               id: Ecto.UUID.generate(),
               kind: :repository_binding,
               offer_record_id: offer.id,
               payload: payload,
               payload_fingerprint: Ryker.CanonicalJSON.digest(payload),
               ref: "memory:primary-repository",
               scope_kind: :conversation,
               scope_ref: episode.destination_conversation_ref,
               source_conversation_ref: episode.destination_conversation_ref,
               source_message_ref: "1787832001.000200",
               source_thread_ref: episode.destination_thread_ref,
               source_transport: episode.destination_transport,
               status: :active,
               subject: payload["subject"],
               visibility: :conversation,
               workspace_ref: Scope.workspace_ref(episode)
             }
             |> MemoryEntry.Changeset.insert()
             |> Repo.insert()
  end

  defp pending_thread_reply! do
    thread = "1787832000.000100"
    {request, _} = record_thread_message("Which URL do I use?", thread, nil, "UASK")

    claim =
      claim_episode_payload!("accepted-handoff", Ryker.Ingress.Input.document(request),
        destination: request.destination
      )

    assert {:ok, %{submission: submission, ledger: ledger, thread_receipt: receipt}} =
             SubmissionBuilder.prepare(claim)

    bind_remote_turn!(claim, submission,
      thread_receipt: receipt,
      selection_ledger: ledger,
      selected_input_refs: claim.episode.active_input_refs
    )

    candidate = ~s({"delivery":"reply"})
    hash = :crypto.hash(:sha256, candidate) |> Base.encode16(case: :lower)

    assert {:ok, _} =
             Custody.stage_candidate(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               nil,
               nil,
               candidate,
               hash,
               1
             )

    assert {:ok, result} = Result.new(:reply, %{"message" => "Setup instructions"})

    assert {:ok, _} =
             Custody.prepare_validation(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               hash,
               1,
               :accept,
               result
             )

    assert {:ok, accepted} =
             Custody.accept_result(
               claim.episode.id,
               claim.episode.key,
               claim.turn.turn_ref,
               claim.lease_ref,
               hash,
               1,
               "validation:accepted-handoff"
             )

    {accepted, thread}
  end

  defp record_thread_message(text, message, parent, actor) do
    {:ok, input} =
      Ryker.Slack.Input.new(%{
        actor: %{kind: :user, ref: actor},
        channel_ref: "CWORKTHREAD",
        content: %{"text" => text},
        event_kind: :message,
        event_ref: "Ev-" <> message,
        message_ref: message,
        occurred_at: @now,
        revision: 1,
        thread_ref: parent,
        workspace_ref: "TWORKTHREAD"
      })

    assert {:ok, %{entry: entry}} = Ryker.Ingress.Inbox.record(input)
    {input, entry}
  end

  defp bind_remote_turn!(claim, submission, options \\ []) do
    assert {:ok, frozen} =
             Custody.freeze_submission(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               submission,
               options
             )

    assert KnowledgeSnapshot.expose_submission(%{claim | turn: frozen}) == :ok

    assert {:ok, session} =
             Custody.bind_session(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               claim.session.generation,
               claim.session.create_generation,
               "coop-session:#{claim.episode.id}"
             )

    assert {:ok, _turn} =
             Custody.bind_turn(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               session.generation,
               frozen.submit_generation,
               "coop-turn:#{claim.turn.id}"
             )
  end

  defp destination(claim) do
    %{
      conversation_ref: claim.episode.destination_conversation_ref,
      thread_ref: claim.episode.destination_thread_ref,
      transport: claim.episode.destination_transport
    }
  end

  defp person_fact!(person_ref, key, fact) do
    Repo.insert!(%Ryker.People.PersonFact{
      id: Ecto.UUID.generate(),
      person_ref: person_ref,
      key: key,
      fact: fact,
      status: :kept,
      source_input_id: Ecto.UUID.generate(),
      source_message_ref: "slack-message:#{System.unique_integer([:positive])}",
      conversation_ref: EpisodeFixtures.conversation_ref(),
      private: false,
      said_at: DateTime.utc_now()
    })
  end
end
