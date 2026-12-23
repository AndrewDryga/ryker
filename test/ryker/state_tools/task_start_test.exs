defmodule Ryker.StateTools.TaskStartTest do
  use Ryker.DataCase, async: false
  alias Ryker.Fixtures.{Corrections, TaskOffer}
  alias Ryker.GitHub
  alias Ryker.Records.Record
  alias Ryker.Slack.{Renderer, TaskCard, TaskCardProjection}
  alias Ryker.StateTools.FixedTools
  alias Ryker.Work.Session

  # A direct request still needed a second human action before any work could
  # start (2026-10-30). The words are from the harvested engineering scenario;
  # the surrounding custody and tool arguments exercise the new host contract.
  test "a current member's request starts exactly one task without a button" do
    request = request!()
    assert {:ok, result} = call(request)
    assert result["status"] == "started"
    # The card already had delivery custody when the requester also got a start announcement.
    assert result["task_card_delivery"] == "pending"
    record = Repo.get_by!(Record, ref: result["record_ref"])
    assert record.status == :confirmed
    assert record.confirmation_ref == request.arguments["instruction_ref"]
    session = Repo.get_by!(Session, episode_id: record.confirmed_episode_id)
    assert session.repository_ref == "ryker"
    assert session.policy == "ryker-contributor"
    assert session.workspace_task["instruction_ref"] == record.confirmation_ref

    card = Repo.get_by!(TaskCard, record_id: record.id)
    assert card.thread_ref == request.binding.episode.destination_thread_ref
    assert {:ok, projection} = TaskCardProjection.build(card)
    assert {:ok, rendered} = Renderer.render(projection.document)
    refute Jason.encode!(rendered) =~ "ryker_start_engineering_task"

    # A retry sees the receipt once Slack accepts the post.
    card |> Ecto.Changeset.change(message_ref: "1787832001.000200") |> Repo.update!()
    assert {:ok, repeated} = call(request)
    assert repeated["task_card_delivery"] == "delivered"
    assert repeated["record_ref"] == result["record_ref"]

    card
    |> Ecto.Changeset.change(status: :blocked, last_error_code: "slack_api_error")
    |> Repo.update!()

    assert {:ok, %{"task_card_delivery" => "unavailable"}} = call(request)
    assert Repo.aggregate(TaskCard, :count) == 1
    assert Repo.aggregate(Session, :count) == 2
  end

  # A handoff can reach Ryker while the permission lookup is still in flight.
  # Starting from the old draft would create a second person's engineering task.
  test "an unseen thread message holds a new task until the running session reads it" do
    request = request!()

    assert {:ok, %{thread_receipt: %{} = receipt}} =
             Ryker.Work.SubmissionBuilder.prepare(request.source.claim)

    request.binding.turn |> Ecto.Changeset.change(thread_receipt: receipt) |> Repo.update!()

    authorize_after_handoff = fn entry, repository ->
      attributes =
        Map.merge(request.source.attributes, %{
          content: %{"text" => "I’m doing it rn"},
          event_ref: "handoff:#{entry.id}",
          message_ref: "1791926114.866679"
        })

      {:ok, input} = Ryker.Slack.Input.new(attributes)
      {:ok, _} = Ryker.Ingress.Inbox.record(input)
      authorize(entry, repository)
    end

    assert {:error, "work_validation_state_changed" <> _} = call(request, authorize_after_handoff)
    refute Repo.exists?(Record)
    refute Repo.exists?(TaskCard)
    assert Repo.aggregate(Session, :count) == 1
  end

  # GitHub task preparation was first refused outright in production. A fresh
  # permission lookup must also not revive settings revoked while it waits.
  for phase <- [:during_permission_lookup, :before_settings_fence] do
    @phase phase
    test "GitHub authority revoked #{@phase} cannot start a task" do
      actor = "control-plane:local"
      {:ok, settings} = Ryker.Settings.initialize(actor)

      {:ok, settings} =
        Ryker.Settings.save_github(
          %{enabled: true, app_id: 12_345, app_slug: "ryker-test"},
          settings.installation.revision,
          actor
        )

      {:ok, binding} =
        GitHub.Binding.new(
          name: "widget",
          repository_full_name: "acme/widget",
          repository_id: 99,
          installation_id: 41,
          ryker_actor_id: 4321
        )

      text = "Make a new PR to fix that"

      payload = %{
        "action" => "created",
        "installation" => %{"id" => 41},
        "repository" => %{"id" => 99, "full_name" => "acme/widget"},
        "sender" => %{"id" => 7, "login" => "writer", "type" => "User"},
        "pull_request" => %{"number" => 42},
        "comment" => %{
          "id" => 7002,
          "in_reply_to_id" => 7001,
          "body" => text,
          "created_at" => "2026-11-06T02:22:09Z",
          "updated_at" => "2026-11-06T02:22:09Z"
        }
      }

      {:ok, input} =
        GitHub.Input.normalize(
          %{
            delivery_ref: "task-authority-fence",
            event_ref: "task-authority-fence",
            event_name: "pull_request_review_comment",
            payload: payload
          },
          binding
        )

      source = Corrections.correction!(input: input, text: text)

      arguments =
        TaskOffer.payload(%{
          "prompt" => text,
          "instruction_ref" => source.arguments["source_event_ref"]
        })
        |> Map.put("start", true)

      request = %{binding: source.binding, arguments: arguments}
      {:ok, policy} = authorize(nil, nil)

      options = %{
        configuration: GitHub.TaskAccess.authority_configuration(settings),
        bindings: %{"widget" => %{binding: binding, repository: "ryker", policy: policy}},
        repository_access: fn _, _ ->
          {:ok, _} =
            Ryker.Settings.save_github(
              %{enabled: false},
              Ryker.Settings.fetch!().installation.revision,
              actor
            )

          :ok
        end
      }

      check = fn
        {:policy, entry}, repository ->
          assert Repo.in_transaction?()
          GitHub.TaskAccess.policy(entry, repository, options)

        entry, repository ->
          if @phase == :during_permission_lookup do
            GitHub.TaskAccess.authorize(entry, repository, options)
          else
            fresh = %{options | repository_access: fn _, _ -> :ok end}
            assert GitHub.TaskAccess.authorize(entry, repository, fresh) == {:ok, policy}

            {:ok, _} =
              Ryker.Settings.save_github(
                %{enabled: false},
                Ryker.Settings.fetch!().installation.revision,
                actor
              )

            {:ok, policy}
          end
      end

      assert {:error, "task_instruction_not_authorized:" <> _detail} = call(request, check)
      assert Repo.aggregate(Record, :count) == 0
      assert Repo.aggregate(Session, :count) == 1
    end
  end

  test "an authorized verification task keeps its purpose in the frozen task" do
    request = put_in(request!().arguments["purpose"], "verification")
    assert {:ok, started} = call(request)
    record = Repo.get_by!(Record, ref: started["record_ref"])
    session = Repo.get_by!(Session, episode_id: record.confirmed_episode_id)
    assert record.payload["purpose"] == "verification"
    assert session.workspace_task["purpose"] == "verification"
  end

  test "a delivered partial verification ends without turning the missing check into success" do
    # A check returned its blocker to the incident but kept showing active
    # progress beside a reference to a different task's already merged PR.
    request = request!(actor_kind: :bot, repository_ref: "ryker")
    proactive_channel!(request, :proactive)

    check =
      request
      |> put_in([:arguments, "purpose"], "verification")
      |> put_in([:arguments, "return_to_incident"], true)

    assert {:ok, started} = call(check)
    offer = Repo.get_by!(Record, ref: started["record_ref"])
    card = Repo.get_by!(TaskCard, record_id: offer.id)

    parent =
      Corrections.accept!(
        request.binding,
        incident_reply("Checking the batching path.", [offer.ref])
      )

    Corrections.deliver!(request.binding, parent)
    child = incident_claim!(offer.confirmed_episode_id)
    token = child.state_token
    detail = "The overlap and its control were not run."

    for {id, state, description} <- [
          {"measure", "completed", "The normal-return control exited 0."},
          {"verify", "blocked", detail}
        ] do
      assert {:ok, _} =
               Ryker.Records.create(token, "plan-#{id}", "goal", %{
                 "authority" => "read_only",
                 "id" => id,
                 "kind" => "check",
                 "required" => true,
                 "stage" => "self_review",
                 "requested_outcome" => "Verify the candidate",
                 "completion_contract" => "The full check passes on the candidate.",
                 "prerequisite_goal_ids" => [],
                 "read_only_repositories" => [],
                 "writable_repository" => nil
               })

      if id == "measure" do
        # A cited earlier attempt is no longer the reason the check stopped.
        assert {:ok, _} =
                 Ryker.Records.create(token, "earlier-attempt", "goal_state", %{
                   "goal_id" => id,
                   "state" => "blocked",
                   "detail" => "The required check cannot run on this worker."
                 })
      end

      assert {:ok, _} =
               Ryker.Records.create(token, "result-#{id}", "goal_state", %{
                 "goal_id" => id,
                 "state" => state,
                 "detail" => description
               })
    end

    blocked = Repo.get_by!(Record, episode_id: child.episode.id, operation_id: "result-verify")
    earlier = Repo.get_by!(Record, episode_id: child.episode.id, operation_id: "earlier-attempt")

    reply =
      put_in(incident_reply(detail, [earlier.ref, blocked.ref]), ["outcome", "state"], "blocked")

    accepted = Corrections.accept!(child, reply)
    assert accepted.turn.status == :delivery_pending
    settled = Corrections.deliver!(child, accepted)
    assert settled.episode.state == :complete
    assert is_nil(settled.episode.owner_ref)
    assert settled.turn.delivery_document["outcome"]["state"] == "blocked"
    refute Repo.get_by(Record, episode_id: child.episode.id, kind: "publication_offer")

    assert {:ok, projected} = TaskCardProjection.build(card)
    task = projected.document["task_card"]
    assert task["status"] == "verification_incomplete"
    assert task["verification"] == detail
    refute Enum.any?(task["controls"], &(&1 in ~w(stop resume close)))
    refute Enum.any?(task["stages"], &(&1["current"] or &1["your_turn"]))
    assert {:ok, rendered} = Renderer.render(projected.document)
    blocks = Jason.encode!(rendered["blocks"])
    assert blocks =~ "Verification stopped"
    assert length(String.split(blocks, detail)) == 2
    refute blocks =~ ~r/◷|▸|○ Implementation|Draft PR|Review and merge|your turn/
    assert {:ok, chat} = Ryker.Delivery.ChatCard.project(offer)
    assert {"Verification stopped", detail} in chat.details

    # If a later refresh cannot show the source, it must still replace the message.
    assert {:ok, hidden} = TaskCardProjection.build(%{card | channel_ref: "COTHER"})
    assert {:ok, neutral} = Renderer.render(hidden.document)
    refute Jason.encode!(neutral) =~ detail

    resumed = incident_claim!(request.binding.episode.id)
    [input] = Ryker.Records.TaskInstruction.current_inputs(resumed)
    assert input["content"]["incident_verification"]["state"] == "blocked"
    assert [outcome] = resumed.turn.submission["context"]["related_outcomes"]
    assert outcome["source_turn_ref"] == child.turn.id
    assert outcome["state"] == "blocked"
    refute outcome["verified"]
    # Only the original incident can receive this check through its explicit return.
    assert Ryker.Records.Outcomes.recall(resumed.episode, "ryker") == []
  end

  # Seven automatic repairs were counted while the suspected serialization bottleneck
  # had no executable check. The check needs its result delivered to the investigation.
  test "a proactive incident can run a disposable check and receive its result" do
    request = request!(actor_kind: :bot)
    proactive_channel!(request, :proactive)

    check =
      request
      |> put_in([:arguments, "purpose"], "verification")
      |> put_in([:arguments, "return_to_incident"], true)

    assert {:ok, started} = call(check)
    offer = Repo.get_by!(Record, ref: started["record_ref"])
    session = Repo.get_by!(Session, episode_id: offer.confirmed_episode_id)
    assert session.workspace_task["return_to_incident"] == true
    assert session.workspace_task["purpose"] == "verification"
    assert {:ok, ^started} = call(check)
    assert Repo.aggregate(TaskCard, :count) == 1
  end

  # Repeated auto-repair checks were the only new inputs for much of the incident.
  test "a timer can start only a bounded check under its original live proactive source" do
    request = request!(actor_kind: :bot, repository_ref: "ryker")
    channel = proactive_channel!(request, :proactive)
    deadline = DateTime.add(Repo.now!(), 3600, :second)

    {:ok, wait} =
      Ryker.Records.create(request.binding.state_token, "incident-timer", "event_wait", %{
        "deadline_at" => DateTime.to_iso8601(deadline),
        "event_matcher" => %{
          "type" => "after",
          "delay" => "10m",
          "on_timeout" => "Check backend health."
        },
        "kind" => "after",
        "verification" => "Check backend health."
      })

    accepted =
      Corrections.accept!(
        request.binding,
        incident_reply("Checking backend health.", [wait.ref]),
        wait.continuation
      )

    Corrections.deliver!(request.binding, accepted)
    assert {:ok, _} = Ryker.Waits.EventWaits.resume_at(wait.id, wait.episode_id, deadline)
    resumed = incident_claim!(wait.episode_id)
    [input] = Ryker.Records.TaskInstruction.current_inputs(resumed)

    fix =
      %{request | binding: resumed}
      |> put_in([:arguments, "instruction_ref"], input["source_event_id"])

    assert {:error, _} = call(fix)

    check =
      fix
      |> put_in([:arguments, "purpose"], "verification")
      |> put_in([:arguments, "return_to_incident"], true)

    assert {:ok, started} = call(check)
    record = Repo.get_by!(Record, ref: started["record_ref"])
    assert record.payload["instruction_ref"] == request.arguments["instruction_ref"]
    channel |> Ecto.Changeset.change(participation: :mentions) |> Repo.update!()
    assert {:error, _} = call(check)
  end

  for {finding_status, state, evidence_basis} <- [
        {"explained", "complete", :measured},
        {"explained", "complete", :reported},
        {"unexplained", "complete", :measured},
        {"unexplained", "blocked", :measured}
      ] do
    @finding_status finding_status
    @state state
    @evidence_basis evidence_basis
    test "incident authority for a #{@state} sibling check with an #{@finding_status} finding from #{@evidence_basis} evidence" do
      request = request!(actor_kind: :bot, repository_ref: "ryker")
      channel = proactive_channel!(request, :proactive)

      check =
        request
        |> put_in([:arguments, "purpose"], "verification")
        |> put_in([:arguments, "return_to_incident"], true)

      assert {:ok, started} = call(check)
      offer = Repo.get_by!(Record, ref: started["record_ref"])

      parent_receipt =
        Corrections.accept!(
          request.binding,
          incident_reply("Checking the batching path.", [offer.ref])
        )

      Corrections.deliver!(request.binding, parent_receipt)

      child = incident_claim!(offer.confirmed_episode_id)
      token = Ryker.Records.token(child.turn)
      # The measured time waiting for the global lock came from the retained benchmark.
      measurement = "Measured global lock wait was 46.754 seconds."

      source =
        if @evidence_basis == :measured,
          do: Ryker.Fixtures.Cases.read_log!(child.turn, measurement),
          else: "logs:unread"

      assert {:ok, evidence} =
               Ryker.Records.create(token, "check-measurement", "evidence", %{
                 "claim_id" => "append-time",
                 "source_type" => "repository",
                 "source_name" => "Isolated check",
                 "source_id" => source,
                 "source_excerpt" => measurement,
                 "observation" => measurement
               })

      assert {:ok, finding} =
               Ryker.Records.create(token, "check-finding", "finding", %{
                 "status" => @finding_status,
                 "what" => "Concurrent batch append timing",
                 "cause_evidence" =>
                   if(@finding_status == "explained", do: [evidence.ref], else: [])
               })

      settled =
        Corrections.accept!(
          child,
          put_in(
            incident_reply("Concurrent batch append timing.", [finding.ref]),
            ["outcome", "state"],
            @state
          )
        )

      resumed = incident_claim!(request.binding.episode.id)
      Corrections.deliver!(child, settled)
      [input] = Ryker.Records.TaskInstruction.current_inputs(resumed)
      assert input["content"]["incident_verification"]["turn_id"] == child.turn.id

      assert Map.keys(input["content"]["incident_verification"]) |> Enum.sort() ==
               ~w(offer_ref state turn_id)

      outcomes = resumed.turn.submission["context"]["related_outcomes"] || []
      outcome = List.first(outcomes)

      if @evidence_basis == :reported do
        assert finding.finding_timeline_at
        refute outcome
      else
        assert [^outcome] = outcomes
        assert outcome["source_turn_ref"] == child.turn.id
        assert outcome["state"] == @state
        assert outcome["result"]["message"] == "Concurrent batch append timing."
        assert Enum.any?(outcome["records"], &(&1["ref"] == finding.ref))
      end

      fix =
        %{request | binding: resumed}
        |> put_in([:arguments, "instruction_ref"], input["source_event_id"])

      assert {:error, _} = call(put_in(fix.arguments["repository"], "unrelated"))

      if @finding_status == "explained" and @evidence_basis == :measured do
        assert {:error, _} = call(put_in(fix.arguments["purpose"], "verification"))
        assert {:error, _} = call(put_in(fix.arguments["offer_ref"], offer.ref))
        assert Enum.any?(outcome["records"], &(&1["ref"] == evidence.ref))
        assert {:ok, first_fix} = call(fix)
        assert first_fix["record_ref"] != offer.ref
        assert {:ok, ^first_fix} = call(fix)
        assert Repo.aggregate(TaskCard, :count) == 2
        inaccessible_session = %{resumed.session | repository_ref: nil, repository_context: nil}

        assert [] ==
                 Ryker.Records.DerivedContext.filter(
                   [Ryker.Records.DerivedContext.outcome(outcome)],
                   resumed.episode,
                   nil,
                   inaccessible_session
                 )

        hidden_mount = %{
          "context_ref" => "test",
          "primary_repository" => "ryker",
          "read_only_repositories" => ["restricted"],
          "parallel_goal_limit" => 1
        }

        Repo.update!(Ecto.Changeset.change(child.session, repository_context: hidden_mount))
        assert {:error, _} = call(fix)
        Repo.update!(Ecto.Changeset.change(Repo.reload!(child.session), repository_context: nil))
        channel |> Ecto.Changeset.change(participation: :mentions) |> Repo.update!()
        assert {:error, _} = call(fix)
        channel |> Ecto.Changeset.change(participation: :proactive) |> Repo.update!()

        {1, _} =
          evidence.id
          |> Record.Query.by_id()
          |> Record.Query.transition(:dismissed)
          |> Repo.update_all([])

        assert {:error, _} = call(fix)
      else
        assert {:error, _} = call(fix)
        assert Repo.aggregate(TaskCard, :count) == 1
      end
    end
  end

  defp incident_reply(message, refs) do
    %{
      "delivery" => "reply",
      "decision_reason" => nil,
      "message" => message,
      "outcome" => %{"state" => "complete", "record_refs" => refs, "artifact_refs" => []}
    }
  end

  defp incident_claim!(episode_id) do
    assert {:ok, claim} = Ryker.Work.Custody.claim_next("incident-check", 60, :work)
    assert claim.episode.id == episode_id
    :ok = Ryker.Knowledge.KnowledgeSnapshot.expose(claim, [])
    {:ok, submission} = Ryker.Inspectors.submission(claim)

    {:ok, turn} =
      Ryker.Work.Custody.freeze_submission(
        episode_id,
        claim.turn.turn_ref,
        claim.lease_ref,
        submission,
        selected_input_refs: claim.episode.active_input_refs
      )

    claim |> Map.put(:turn, turn) |> Map.put(:state_token, Ryker.Records.token(turn))
  end

  test "a selected review action freezes its exact findings and PR head in the linked task" do
    target = Ryker.Fixtures.GitHubActions.publication_target()
    reference = "github-action:" <> Ecto.UUID.generate()

    {:ok, input} =
      Ryker.Ingress.Input.new(%{
        actor: %{kind: :user, ref: "github-user:123"},
        content: %{
          "event_name" => "ryker_action",
          "request" => "Fix the selected findings.",
          "payload" => %{
            "action" => "fix_review",
            "sender" => %{"id" => 123, "login" => "example-writer", "type" => "User"},
            "repository" => %{"id" => 17, "full_name" => "example/repository"},
            "installation" => %{"id" => 41}
          },
          "action_evidence" => %{
            "head" => target["head_commit"],
            "app_actor_id" => 30,
            "branch" => "human/fix",
            "base_branch" => "main",
            "pull_request_number" => 7,
            "findings" => target["findings"]
          }
        },
        destination: %{
          transport: "github",
          conversation_ref: "github:github-main:repository:17",
          thread_ref: "github:github-main:pull:7"
        },
        event_kind: :message,
        event_ref: reference,
        native_input_id: reference,
        source: %{kind: "github", ref: "github-main"},
        source_capabilities: %{},
        source_item_ref: reference,
        occurred_at: DateTime.utc_now(),
        occurred_at_source: :ingress,
        revision: 1
      })

    request = request!(input: input)
    assert {:ok, started} = call(request)
    record = Repo.get_by!(Record, ref: started["record_ref"])
    session = Repo.get_by!(Session, episode_id: record.confirmed_episode_id)
    assert session.repository_source == %{"kind" => "commit", "sha" => target["head_commit"]}
    assert session.publication_target["findings"] == target["findings"]
    assert session.publication_target["authorization"] == target["authorization"]
    refute Map.has_key?(session.workspace_task, "publication_target")

    [event] =
      Ryker.Inspectors.episode_events(
        Repo.get!(Ryker.Episodes.Episode, record.confirmed_episode_id).key
      )

    assert event.payload["payload"]["publication_target"] == session.publication_target
    assert {:ok, repeated} = call(request)
    assert repeated["record_ref"] == started["record_ref"]
  end

  test "an existing implementation proposal cannot be restarted as verification" do
    request = request!()
    assert {:ok, offered} = call(put_in(request.arguments["start"], false))

    changed =
      request
      |> put_in([:arguments, "offer_ref"], offered["record_ref"])
      |> put_in([:arguments, "purpose"], "verification")

    assert {:error, "task_offer_purpose_mismatch:" <> _detail} = call(changed)
    assert Repo.aggregate(Session, :count) == 1
  end

  # The source acknowledgement can still be pending when a started task
  # finishes. Requiring its delivery receipt would silently strand checks.
  for rootless <- [false, true] do
    @rootless rootless
    test "a started task queues checks before acknowledgement with rootless=#{rootless}" do
      request = request!()
      assert {:ok, started} = call(request)
      task = Repo.get_by!(Record, ref: started["record_ref"])
      assert {:ok, claim} = Ryker.Work.Custody.claim_next("task-checks", 60)
      assert claim.episode.id == task.confirmed_episode_id

      # A webhook route can name a channel without a Slack source message.
      episode =
        if @rootless, do: %{claim.episode | destination_thread_ref: nil}, else: claim.episode

      session = claim.session |> Session.Changeset.bind("coop-task-checks") |> Repo.update!()

      assert {:ok, _offer} =
               Ryker.Records.create(
                 Ryker.Records.token(claim.turn),
                 "host:publication:ready",
                 "publication_offer",
                 %{"title" => task.payload["title"], "body" => task.payload["prompt"]}
               )

      completed = %{claim.turn | continuation: %{"kind" => "complete"}, accepted_at: Repo.now!()}

      assert Repo.transaction(fn ->
               Ryker.Publication.Custody.ensure_task_review_in_transaction(
                 episode,
                 session,
                 completed
               )
             end) == {:ok, :ok}

      publication = Repo.get_by!(Ryker.Publication.Publication, episode_id: claim.episode.id)
      assert publication.status == :review_pending
      assert publication.review_requested_by_actor_ref == task.confirmed_by_actor_ref
      assert publication.destination_thread_ref == episode.destination_thread_ref
      refute Repo.get!(Ryker.Work.Turn, task.turn_id).external_receipt
    end
  end

  test "a channel-routed webhook task owns its posted card thread without rewriting its origin" do
    {request, _assignment} =
      automated_request!(true, %{"source_kind" => "webhook", "filter" => %{}}, rootless: true)

    assert {:ok, started} = call(request)
    task = Repo.get_by!(Record, ref: started["record_ref"])
    episode = Repo.get!(Ryker.Episodes.Episode, task.confirmed_episode_id)
    assert is_nil(episode.destination_thread_ref)
    card = Repo.get_by!(TaskCard, record_id: task.id)
    assert is_nil(card.thread_ref)
    assert is_nil(card.message_ref)

    assert {:ok, claim} = Ryker.Work.Custody.claim_next("webhook-task", 60, :work)
    assert claim.episode.id == episode.id
    assert Ryker.Knowledge.KnowledgeSnapshot.expose(claim, []) == :ok
    assert {:ok, submission} = Ryker.Inspectors.submission(claim)
    claim = %{claim | turn: %{claim.turn | submission: submission}}

    pinned = Ryker.Fixtures.WorkerJob.pin!(claim.session)
    claim = %{claim | session: pinned}

    assert {:ok, _offer} =
             Ryker.Records.create(
               Ryker.Records.token(claim.turn),
               "host:publication:ready",
               "publication_offer",
               %{"title" => task.payload["title"], "body" => task.payload["prompt"]}
             )

    document = %{
      "decision_reason" => nil,
      "delivery" => "reply",
      "message" => "The requested work is ready.",
      "outcome" => %{"state" => "complete", "record_refs" => [], "artifact_refs" => []}
    }

    accepted = Corrections.accept!(claim, document)

    # Pending card deliveries stay out of the candidate pool: eight of them
    # must not hide unrelated ready work behind the claim scan's eight slots.
    refute episode.id in Repo.all(
             Ryker.Work.OwningTurn.Query.claimable_episode_ids(Repo.now!(), :delivery)
           )

    # The result survives a delayed Slack post without spending delivery attempts.
    assert Ryker.Work.Custody.claim_next("before-card", 60, :delivery) == {:ok, nil}
    assert Repo.get!(Ryker.Work.Turn, accepted.turn.id).delivery_attempt_count == 0
    # Review and its internal outcome can run before Slack posts the card.
    assert {:ok, review_claim} = Ryker.Publication.Custody.claim_next("before-card-review", 60)
    session = Repo.get!(Session, claim.session.id)

    review =
      Ryker.Fixtures.Publication.harvested_refusal()
      # Adapt the older transport envelope, preserving its actual review verdict.
      |> Map.drop(~w(patch_artifact_id patch_bytes patch_digest policy_digest))
      |> Map.put("candidate_retained", true)
      |> Map.put("session_id", session.coop_session_id)
      |> Map.put("job_digest", session.worker_job_digest)

    assert {:ok, frozen} =
             Ryker.Publication.Custody.freeze_review_revision(
               review_claim.publication.ref,
               review_claim.lease_ref,
               review["session_revision"]
             )

    assert {:ok, reviewed} =
             Ryker.Publication.Custody.store_review(
               frozen.ref,
               review_claim.lease_ref,
               frozen.review_generation,
               review,
               nil
             )

    assert reviewed.status == :review_ready
    assert is_nil(accepted.turn.delivery_document)
    assert {:ok, outcome_claim} = Ryker.Publication.Custody.claim_next("before-card-outcome", 60)

    assert {:ok, settled} =
             Ryker.Publication.Custody.settle_task_phase(reviewed.ref, outcome_claim.lease_ref)

    assert is_nil(settled.review_delivery_receipt)

    # The review resumes the model, whose answer still waits for the root card.
    # Local completion must not become an extra canned reply in the channel.
    response = Ryker.Fixtures.Publication.answer_publication!(Jason.encode!(document))
    assert Ryker.Work.Custody.claim_next("response-before-card", 60, :delivery) == {:ok, nil}

    assert {:ok, leased_card} = Ryker.Slack.TaskCards.claim_next("root-card", 60, 60)
    root = "1792535722.000100"

    assert {:ok, _card} =
             Ryker.Slack.TaskCards.mark(
               leased_card.id,
               leased_card.lease_ref,
               String.duplicate("a", 64),
               1,
               root
             )

    assert {:ok, delivery} = Ryker.Work.Custody.claim_next("after-card", 60, :delivery)
    assert delivery.turn.delivery_target["thread_ref"] == root
    assert delivery.turn.delivery_document == response.turn.delivery_document
    assert delivery.turn.submission == response.turn.submission
    assert is_nil(Repo.get!(Ryker.Episodes.Episode, episode.id).destination_thread_ref)

    assert Repo.get!(Ryker.Work.Turn, accepted.turn.id).delivery_document == nil
    assert Ryker.Publication.Custody.claim_next("after-card-outcome", 60) == {:ok, nil}

    destination = %{
      transport: "slack",
      conversation_ref: episode.destination_conversation_ref,
      thread_ref: root
    }

    search =
      Ryker.Admission.CandidateSearch.search(%{
        scope: Ryker.Admission.CorrelationScope.for_destination(destination),
        transport: "slack",
        thread_ref: root,
        text: "Please continue.",
        identifiers: [],
        native_input_id: "slack-message:new-reply",
        execution_mode: :live,
        repository_ref: nil,
        work_scope: %{environment_ref: nil, emisar_connection_ref: nil},
        occurrences: [],
        candidate_limit: 20,
        history_cutoff: DateTime.add(Repo.now!(), -3600, :second),
        now: Repo.now!()
      })

    assert Enum.any?(search.selected, &(&1.episode.id == episode.id and &1.origin_in_thread))
  end

  test "approval of an existing proposal starts its exact saved scope without another task" do
    request = request!()
    assert {:ok, proposed} = call(put_in(request.arguments["start"], false))
    offer = Repo.get_by!(Record, ref: proposed["record_ref"])

    start = %{
      request
      | arguments:
          Map.merge(request.arguments, %{
            "offer_ref" => offer.ref,
            "prompt" => "A different brief must not replace the saved proposal."
          })
    }

    assert {:ok, result} = call(start)
    assert result["record_ref"] == offer.ref
    assert Repo.get!(Record, offer.id).payload == offer.payload
    assert Repo.aggregate(Record, :count) == 1
    assert Repo.aggregate(Session, :count) == 2
  end

  test "a proposal without a start instruction remains inert" do
    request = request!()

    assert {:ok, result} =
             call(%{request | arguments: Map.put(request.arguments, "start", false)})

    assert Repo.get_by!(Record, ref: result["record_ref"]).status == :open
    assert Repo.aggregate(Session, :count) == 1
  end

  test "one instruction cannot start different saved proposals for the same repository" do
    request = request!()

    offers =
      for ref <- ["input:first-proposal", "input:second-proposal"] do
        proposal = %{
          request
          | arguments: Map.merge(request.arguments, %{"start" => false, "instruction_ref" => ref})
        }

        assert {:ok, proposed} = call(proposal)
        proposed["record_ref"]
      end

    [first, second] = offers
    assert {:ok, started} = call(put_in(request.arguments["offer_ref"], first))
    assert {:ok, ^started} = call(request)

    assert {:error, "task_instruction_not_authorized:" <> _} =
             call(put_in(request.arguments["offer_ref"], second))

    assert Repo.aggregate(Session, :count) == 2
    assert Repo.get_by!(Record, ref: second).status == :open
  end

  # A proven incident fix used to stop at a proposal even after the operator
  # enabled proactive work for its channel. The channel is the standing opt-in.
  test "a proactive channel starts a bot-triggered fix once without a repository grant" do
    request = request!(actor_kind: :bot)
    proactive_channel!(request, :proactive)
    assert {:ok, result} = call(request)
    assert result["status"] == "started"
    record = Repo.get_by!(Record, ref: result["record_ref"])

    assert record.confirmed_by_actor_ref ==
             "system:proactive:" <> request.binding.episode.destination_conversation_ref

    assert {:ok, ^result} = call(request)
    assert Repo.aggregate(TaskCard, :count) == 1
  end

  for mode <- [:mentions, :shadow] do
    @participation mode
    test "#{mode} does not authorize an autonomous bot-triggered fix" do
      request = request!(actor_kind: :bot)
      proactive_channel!(request, @participation)
      assert {:error, "task_instruction_not_authorized:" <> _} = call(request)
      refute Repo.exists?(Record)
    end
  end

  test "turning proactive mode off while a fix is authorized prevents its start" do
    request = request!(actor_kind: :bot)
    configuration = proactive_channel!(request, :proactive)

    authorize = fn source, repository ->
      configuration |> Ecto.Changeset.change(participation: :mentions) |> Repo.update!()
      authorize(source, repository)
    end

    assert {:error, "task_instruction_not_authorized:" <> _} = call(request, authorize)
    refute Repo.exists?(Record)
  end

  test "a proactive fix cannot start with a repository policy replaced during authorization" do
    request = request!(actor_kind: :bot)
    proactive_channel!(request, :proactive)

    authorize = fn source, repository ->
      {:ok, policy} = authorize(source, repository)
      digest = if Repo.in_transaction?(), do: String.duplicate("c", 64), else: policy.digest
      {:ok, %{policy | digest: digest}}
    end

    assert {:error, "task_instruction_not_authorized:" <> _} = call(request, authorize)
    refute Repo.exists?(Record)
  end

  test "bots, unrelated sources and denied members cannot start work" do
    request = request!(actor_kind: :bot)
    assert {:error, _} = call(request)
    refute Repo.exists?(Record)
  end

  test "the host must authorize the exact repository and current member" do
    request = request!()
    assert {:error, _} = call(request, fn _, _ -> {:error, :unauthorized} end)
    refute Repo.exists?(Record)
    assert Repo.aggregate(Session, :count) == 1
  end

  test "a reference from another request cannot authorize this task" do
    request = request!()
    request = put_in(request.arguments["instruction_ref"], Ecto.UUID.generate())
    assert {:error, _} = call(request)
    refute Repo.exists?(Record)
  end

  test "a granted standing assignment starts one task for its matching event" do
    {request, assignment} = automated_request!(true)
    assert {:ok, result} = call(request)
    record = Repo.get_by!(Record, ref: result["record_ref"])
    assert record.confirmed_by_actor_ref == "system:assignment:" <> assignment.ref
    assert record.payload["assignment_ref"] == assignment.ref
    assert {:ok, ^result} = call(request)
  end

  # Run lists are presentation windows, not authority. Later matching inputs
  # must not remove the exact grant of the input already frozen for Work.
  test "later runs cannot displace a frozen input's matching task grant" do
    {request, assignment} = automated_request!(true)

    [{run, _}] =
      Repo.all(
        Ryker.Behaviors.StandingAssignmentRun.Query.decided_for_episode(
          request.binding.episode.id
        )
      )

    for index <- 1..6 do
      Repo.insert!(%Ryker.Behaviors.StandingAssignmentRun{
        assignment_id: assignment.id,
        episode_id: run.episode_id,
        ref: "later-run:#{index}",
        source_input_ref: "later-input:#{index}",
        source_event_ref: "later-event:#{index}",
        outcome: :decided,
        decision_action: :continue_episode,
        decision_ref: "later-decision:#{index}",
        inserted_at: DateTime.add(run.inserted_at, index, :second)
      })
    end

    assert {:ok, %{"status" => "started"}} = call(request)
  end

  test "another input cannot borrow a rule grant by reusing its external event ID" do
    {request, _assignment} = automated_request!(true)

    [{run, _}] =
      Repo.all(
        Ryker.Behaviors.StandingAssignmentRun.Query.decided_for_episode(
          request.binding.episode.id
        )
      )

    run |> Ecto.Changeset.change(source_input_ref: "inbox:another-source") |> Repo.update!()
    assert {:error, "task_instruction_not_authorized:" <> _} = call(request)
  end

  for changed_trigger <- [
        %{"filter" => %{"bot_id" => "unmatched-bot"}},
        %{"source_kind" => "github", "filter" => %{}}
      ] do
    @changed_trigger changed_trigger
    test "a newly granted trigger must still match its earlier input: #{inspect(changed_trigger)}" do
      # Standing runs predate a later rule edit, but the frozen submission
      # sees the current grant. That grant must match this input itself.
      {request, _assignment} = automated_request!(true, @changed_trigger)
      assert {:error, "task_instruction_not_authorized:" <> _} = call(request)
    end
  end

  test "an old confirmed proposal cannot stand in for a new task start" do
    request = request!()
    assert {:ok, started} = call(request)
    record = Repo.get_by!(Record, ref: started["record_ref"])
    # A retained confirmed offer belongs to an earlier authorization, not
    # the current input. Keep its actual task and scope while arranging that state.
    record |> Ecto.Changeset.change(confirmation_ref: Ecto.UUID.generate()) |> Repo.update!()

    assert {:error, "task_instruction_not_authorized:" <> _} =
             call(put_in(request.arguments["offer_ref"], record.ref))

    assert Repo.aggregate(Session, :count) == 2
  end

  test "an existing read-only assignment never acquires permission to start tasks" do
    {request, _assignment} = automated_request!(false)
    assert {:error, "task_instruction_not_authorized:" <> _} = call(request)

    refute Repo.exists?(
             Ryker.Records.Record.Query.by_kind(Ryker.Records.Record.Query.all(), "task_offer")
           )
  end

  test "revoking an assignment while a start is being authorized prevents that start" do
    {request, assignment} = automated_request!(true)

    authorize = fn source, repository ->
      assignment |> Ecto.Changeset.change(status: :disabled) |> Repo.update!()
      authorize(source, repository)
    end

    assert {:error, "task_instruction_not_authorized:" <> _} = call(request, authorize)

    refute Repo.exists?(
             Ryker.Records.Record.Query.by_kind(Ryker.Records.Record.Query.all(), "task_offer")
           )
  end

  test "an edit withdrawing a request prevents a start from its old words" do
    request = request!()

    authorize = fn entry, repository ->
      attributes =
        Map.merge(request.source.attributes, %{
          content: %{"text" => "Do not make that change."},
          event_kind: :edit,
          event_ref: "edit:#{entry.id}",
          revision: 2
        })

      {:ok, input} = Ryker.Slack.Input.new(attributes)
      {:ok, _} = Ryker.Ingress.Inbox.record(input)
      authorize(entry, repository)
    end

    assert {:error, "task_instruction_not_authorized:" <> _} = call(request, authorize)
    refute Repo.exists?(Record)
  end

  defp automated_request!(granted, changed_trigger \\ %{}, options \\ []) do
    source = Corrections.correction!()
    assignment = Corrections.assignment!(source)

    payload =
      assignment.payload
      |> Map.merge(%{
        "start_tasks" => granted,
        "repository" => "ryker",
        "filter" => %{"bot_id" => "B0TENANTBT1"}
      })
      |> Map.merge(changed_trigger)

    assignment = assignment |> Ecto.Changeset.change(payload: payload) |> Repo.update!()
    later = Corrections.later!(source, Keyword.put(options, :assignment, assignment))
    context = later.turn.submission["context"]
    inputs = get_in(context, ["inputs", "items"]) || get_in(context, ["current_inputs", "items"])

    arguments =
      TaskOffer.payload(%{"instruction_ref" => hd(inputs)["source_event_id"]})
      |> Map.merge(%{"start" => true, "assignment_ref" => assignment.ref})

    {%{binding: later, arguments: arguments}, assignment}
  end

  defp request!(options \\ []) do
    scenario =
      Jason.decode!(File.read!("testdata/scenarios/rivals-engineering-task-offer/scenario.json"))

    text = hd(scenario["events"])["payload"]["text"]
    source = Corrections.correction!(Keyword.put(options, :text, text))

    arguments =
      TaskOffer.payload(%{
        "prompt" => text,
        "instruction_ref" => source.arguments["source_event_ref"]
      })

    %{binding: source.binding, arguments: Map.put(arguments, "start", true), source: source}
  end

  defp proactive_channel!(request, participation) do
    {workspace, channel} =
      {request.source.entry.source_ref, request.source.attributes.channel_ref}

    assert {:ok, settings} = Ryker.Settings.initialize("control-plane:local")

    assert {:ok, _settings} =
             Ryker.Settings.save_slack(
               %{
                 enabled: true,
                 workspace_ref: workspace,
                 bot_ref: "A0123456789",
                 bot_user_ref: "U0123456789",
                 operators: ["UOPERATOR"]
               },
               settings.installation.revision,
               "control-plane:local"
             )

    Repo.insert!(%Ryker.Slack.ChannelConfiguration{
      workspace_ref: workspace,
      channel_ref: channel,
      participation: participation,
      alert_policy: :reply,
      revision: 1,
      actor_ref: "control-plane:local",
      saved_at: Repo.now!()
    })
  end

  defp call(request, authorize \\ &authorize/2) do
    FixedTools.call("request_task", request.arguments,
      binding: request.binding,
      task_authorizer: authorize
    )
  end

  defp authorize(_binding, _entry) do
    {:ok,
     %{name: "ryker-contributor", digest: String.duplicate("b", 64), repository_ref: "ryker"}}
  end
end
