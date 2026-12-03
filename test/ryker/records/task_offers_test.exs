defmodule Ryker.Records.TaskOffersTest do
  use Ryker.DataCase, async: false
  import Ryker.TestHelpers, only: [digest: 1]
  import Ecto.Query
  import Phoenix.LiveViewTest, only: [render_component: 2]
  alias Ryker.ControlPlane.{EpisodePage, EpisodeProjection, TaskProgress}
  alias Ryker.Episodes
  alias Ryker.Fixtures.Episodes, as: EpisodeFixtures
  alias Ryker.Fixtures.Publication, as: PublicationFixture
  alias Ryker.Fixtures.TaskOffer
  alias Ryker.Fixtures.WorkSessions
  alias Ryker.Knowledge.KnowledgeSnapshot
  alias Ryker.Publication.Publication
  alias Ryker.Records
  alias Ryker.Records.Record
  alias Ryker.Records.TaskOffers
  alias Ryker.Repo
  alias Ryker.Slack.{Renderer, TaskCard, TaskCardProjection, TaskCards, TaskCardWorker}
  alias Ryker.Slack.WorkRecord
  alias Ryker.Work.{Cancellation, Custody, DeliveryReceipt, Result, Session, Submission, Turn}

  @now ~U[2026-08-28 12:00:00.000000Z]
  @policy_digest String.duplicate("b", 64)

  defmodule CardAPI do
    def update_message(agent, channel_ref, message_ref, document, delivery_ref) do
      Agent.update(
        agent,
        &Map.update!(&1, :updates, fn updates ->
          updates ++ [{channel_ref, message_ref, document, delivery_ref}]
        end)
      )

      :ok
    end
  end

  defmodule FailingCardAPI do
    def update_message(_client, _channel_ref, _message_ref, _document, _delivery_ref),
      do: {:error, :slack_unavailable}
  end

  test "the exact delivered offer creates one linked policy-pinned task episode" do
    fixture = delivered_offer!("confirm")

    assert {:ok, confirmation} = TaskOffers.confirm(confirmation(fixture))
    assert confirmation.status == :confirmed
    assert confirmation.episode.linked_episode_id == fixture.episode.id
    assert confirmation.episode.destination_transport == "slack"
    assert confirmation.episode.destination_conversation_ref == "slack:T123:C456"
    assert confirmation.episode.destination_thread_ref == "1787832000.000100"
    assert confirmation.session.policy == "ryker-contributor"
    assert confirmation.session.policy_digest == @policy_digest
    assert confirmation.session.repository_ref == "ryker"

    offer = fixture.record.payload

    assert confirmation.session.workspace_task == %{
             "authority_limits" => offer["authority_limits"],
             "instruction_ref" => offer["instruction_ref"],
             "offer_ref" => fixture.record.ref,
             "prompt" => "Change the parser and run focused tests.",
             "source_refs" => offer["source_refs"],
             "success_checks" => offer["success_checks"],
             "title" => "Fix parser retries"
           }

    record = Repo.get!(Record, fixture.record.id)
    assert record.status == :confirmed
    assert record.confirmed_episode_id == confirmation.episode.id
    assert record.confirmed_by_actor_ref == "slack:user:U123"
    assert record.confirmation_ref == "interaction:confirm"

    assert [event] = Ryker.Inspectors.episode_events(confirmation.episode.key)
    assert event.kind == :input_admitted
    assert event.payload["payload"]["task"] == fixture.record.payload

    assert %Session{} =
             Repo.get_by(Session,
               episode_id: confirmation.episode.id,
               policy: "ryker-contributor"
             )

    assert {:ok, duplicate} =
             fixture
             |> confirmation()
             |> Map.put(:confirmation_ref, "interaction:confirm-retry")
             |> TaskOffers.confirm()

    assert duplicate.status == :duplicate
    assert duplicate.episode.id == confirmation.episode.id
    assert Repo.aggregate(Session, :count, :id) == 2
  end

  # A cached Start button may still be visible after another person takes the work.
  # Retire the instruction they actually settled and preserve every sibling and earlier start.
  test "an accepted withdrawal retires only the named open offer and makes its old button stale" do
    first = Ecto.UUID.generate()
    sibling = Ecto.UUID.generate()

    fixture =
      delivered_offers!("withdraw", [
        Map.put(default_task_offer(), "instruction_ref", first),
        Map.put(default_task_offer(), "instruction_ref", sibling)
      ])

    [old, other] = fixture.records
    retired = Map.put(fixture, :record, old)
    remaining = Map.put(fixture, :record, other)

    settled = fn ref ->
      raw =
        Jason.encode!(%{
          "delivery" => "none",
          "message" => nil,
          "decision_reason" => "The requester withdrew this change.",
          "outcome" => %{"state" => "complete", "artifact_refs" => [], "record_refs" => []},
          "settled_inputs" => [%{"source_event_id" => ref, "update_id" => Ecto.UUID.generate()}]
        })

      Repo.transaction(fn ->
        TaskOffers.settle_in_transaction(fixture.episode, %Ryker.Work.Turn{
          episode_id: fixture.episode.id,
          id: Ecto.UUID.generate(),
          candidate: raw,
          thread_receipt: %{},
          status: :settled
        })
      end)
    end

    assert settled.(first) == {:ok, :ok}
    assert settled.(first) == {:ok, :ok}
    assert Repo.get!(Record, old.id).status == :dismissed
    assert Repo.get!(Record, other.id).status == :open
    assert TaskOffers.confirm(confirmation(retired)) == {:error, :task_offer_stale}
    card = Repo.get_by!(TaskCard, record_id: old.id)

    assert {:ok, %{document: %{"message" => "This task offer is no longer available."}}} =
             Ryker.Slack.TaskCardProjection.build(card)

    assert {:ok, started} = TaskOffers.confirm(confirmation(remaining))
    assert settled.(sibling) == {:ok, :ok}
    assert {:ok, replay} = TaskOffers.confirm(confirmation(remaining))
    assert replay.episode.id == started.episode.id
  end

  test "a confirmed offer carries the worker's selector into the new linked session" do
    branch = %{"kind" => "branch", "name" => "feature/payments"}

    fixture = delivered_offers!("confirm-source", [sourced_task_offer("ryker", branch)])

    fixture = Map.put(fixture, :record, hd(fixture.records))

    assert {:ok, confirmation} = TaskOffers.confirm(confirmation(fixture))
    assert confirmation.status == :confirmed
    assert confirmation.session.repository_ref == "ryker"
    assert confirmation.session.repository_source == branch
    refute Map.has_key?(confirmation.session.workspace_task, "repository_source")

    # The proposing session keeps its own source; confirmation never rebinds it.
    assert Repo.get_by!(Session, episode_id: fixture.episode.id).repository_source == nil
  end

  test "a confirmed offer without a selector starts the linked session from the default" do
    fixture = delivered_offer!("confirm-default-source")
    assert {:ok, confirmation} = TaskOffers.confirm(confirmation(fixture))
    assert confirmation.session.repository_source == %{"kind" => "default"}
  end

  test "a selector outside the union or outside the placed repository cannot become work" do
    # A durable record can only hold a selector the union accepts, so the
    # malformed shapes are refused when the worker proposes them; confirmation
    # still re-validates what it reads rather than trusting the row.
    malformed =
      delivered_offers!("confirm-malformed-source", [sourced_task_offer("ryker", nil)])

    malformed = Map.put(malformed, :record, hd(malformed.records))

    {1, nil} =
      Repo.update_all(
        from(record in Record, where: record.id == ^malformed.record.id),
        set: [
          payload:
            Map.put(malformed.record.payload, "repository_source", %{
              "kind" => "branch",
              "name" => "refs/heads/main"
            })
        ]
      )

    assert TaskOffers.confirm(confirmation(malformed)) ==
             {:error, :task_offer_repository_source_mismatch}

    unscoped =
      delivered_offers!("confirm-unscoped-source", [
        sourced_task_offer("ryker", nil)
        |> Map.put("kind", "incident")
        |> Map.put("repository", nil)
      ])

    unscoped = Map.put(unscoped, :record, hd(unscoped.records))

    {1, nil} =
      Repo.update_all(
        from(record in Record, where: record.id == ^unscoped.record.id),
        set: [
          payload: Map.put(unscoped.record.payload, "repository_source", %{"kind" => "default"})
        ]
      )

    # A task placed without any repository cannot keep a selector: there is
    # nothing for it to select inside.
    assert TaskOffers.confirm(confirmation(unscoped)) ==
             {:error, :task_offer_repository_source_mismatch}

    assert Repo.get!(Record, malformed.record.id).status == :open
    assert Repo.get!(Record, unscoped.record.id).status == :open
  end

  test "one parent can coordinate independent writable children without crossing repositories" do
    fixture =
      delivered_offers!("multi-repository", [
        %{
          "kind" => "engineering",
          "prompt" => "Change the API contract and run its focused tests.",
          "repository" => "backend",
          "title" => "Update the API contract"
        },
        %{
          "kind" => "engineering",
          "prompt" => "Adopt the API contract and run its focused tests.",
          "repository" => "frontend",
          "title" => "Adopt the API contract"
        }
      ])

    [backend_offer, frontend_offer] = fixture.records

    assert {:ok, backend} =
             fixture
             |> Map.put(:record, backend_offer)
             |> confirmation()
             |> put_in([:policy, :name], "backend-contributor")
             |> TaskOffers.confirm()

    assert {:ok, frontend} =
             fixture
             |> Map.put(:record, frontend_offer)
             |> confirmation()
             |> Map.put(:confirmation_ref, "interaction:confirm:frontend")
             |> put_in([:policy, :name], "frontend-contributor")
             |> TaskOffers.confirm()

    assert backend.episode.linked_episode_id == fixture.episode.id
    assert frontend.episode.linked_episode_id == fixture.episode.id
    refute backend.episode.id == frontend.episode.id
    assert backend.session.repository_ref == "backend"
    assert frontend.session.repository_ref == "frontend"
    assert backend.session.policy == "backend-contributor"
    assert frontend.session.policy == "frontend-contributor"

    assert Repo.get!(Record, backend_offer.id).confirmed_episode_id == backend.episode.id
    assert Repo.get!(Record, frontend_offer.id).confirmed_episode_id == frontend.episode.id
  end

  # A confirmed task changes exactly the repository its confirmed policy places
  # it in, as that repository's working copy with the environment's other
  # repositories read-only beside it, and pins the environment's Emisar
  # account. Any repository of the environment may be that one; a policy that
  # places the task elsewhere, or the environment's own name, is a mismatch.
  # Before, only the environment's first repository could be changed, so a
  # confirmed task on any other one was refused.
  test "a task changes exactly the repository its confirmed policy places it in" do
    fixture =
      delivered_offers!("environment", [
        %{
          "kind" => "engineering",
          "prompt" => "Update the service using the infrastructure contract.",
          "repository" => "service",
          "title" => "Update the service"
        },
        %{
          "kind" => "engineering",
          "prompt" => "Update the platform.",
          "repository" => "platform",
          "title" => "Update the platform"
        },
        %{
          "kind" => "engineering",
          "prompt" => "Update the infrastructure contract.",
          "repository" => "infrastructure",
          "title" => "Update the infrastructure"
        }
      ])

    [service_offer, environment_offer, infrastructure_offer] = fixture.records
    repositories = ["service", "infrastructure", "runbooks"]

    context = fn primary ->
      %{
        "context_ref" => "platform",
        "parallel_goal_limit" => 2,
        "primary_repository" => primary,
        "read_only_repositories" => List.delete(repositories, primary)
      }
    end

    policy = fn primary ->
      %{
        digest: @policy_digest,
        environment_ref: "platform",
        name: "platform-#{primary}-contributor",
        repository_context: context.(primary),
        repository_ref: primary
      }
    end

    confirm = fn record, confirmation_ref, policy ->
      fixture
      |> Map.put(:record, record)
      |> confirmation()
      |> Map.put(:confirmation_ref, confirmation_ref)
      |> Map.put(:policy, policy)
      |> TaskOffers.confirm()
    end

    assert confirm.(service_offer, "interaction:confirm:service", %{
             policy.("service")
             | environment_ref: "Platform"
           }) == {:error, {:invalid_task_offer_confirmation, :environment_ref}}

    assert {:ok, confirmed} =
             confirm.(service_offer, "interaction:confirm:service", policy.("service"))

    assert confirmed.session.environment_ref == "platform"
    assert confirmed.session.repository_ref == "service"
    assert confirmed.session.repository_context == context.("service")
    assert confirmed.episode.linked_episode_id == fixture.episode.id

    # The infrastructure task runs in the same environment with infrastructure
    # as its working copy and the service read-only beside it.
    assert {:ok, infrastructure} =
             confirm.(
               infrastructure_offer,
               "interaction:confirm:infrastructure",
               policy.("infrastructure")
             )

    assert infrastructure.session.repository_ref == "infrastructure"
    assert infrastructure.session.policy == "platform-infrastructure-contributor"

    assert infrastructure.session.repository_context["read_only_repositories"] ==
             ["service", "runbooks"]

    # A policy placing the task in another repository is not this task's, and
    # the environment's own name is no repository at all.
    assert confirm.(environment_offer, "interaction:confirm:platform", policy.("service")) ==
             {:error, :task_offer_repository_mismatch}

    assert Repo.get!(Record, environment_offer.id).status == :open

    malformed = put_in(policy.("service"), [:repository_context, "primary_repository"], "other")

    assert confirm.(environment_offer, "interaction:confirm:malformed", malformed) ==
             {:error, {:invalid_task_offer_confirmation, :repository_context}}
  end

  test "crossed and undelivered controls cannot create work" do
    fixture = delivered_offer!("crossed")
    assert TaskCards.check_offer_delivery(%{}, %{}) == {:error, :not_delivered}
    assert TaskCards.confirm_offer(%{}) == {:error, :invalid_task_card_record}

    crossed =
      fixture
      |> confirmation()
      |> put_in([:target, :message_ref], "1787832999.999999")

    assert TaskOffers.confirm(crossed) == {:error, :task_offer_delivery_mismatch}
    assert Repo.get!(Record, fixture.record.id).status == :open
    assert Repo.aggregate(Session, :count, :id) == 1

    Repo.update_all(Record, set: [status: :dismissed])

    assert TaskOffers.confirm(confirmation(fixture)) == {:error, :task_offer_stale}
    assert Repo.aggregate(Session, :count, :id) == 1
  end

  test "a top-level offer makes its exact delivered card the task thread root" do
    fixture = delivered_offer!("top-level", nil)

    assert {:ok, confirmation} = TaskOffers.confirm(confirmation(fixture))
    assert confirmation.episode.destination_thread_ref == fixture.receipt["message_ref"]
  end

  test "a confirmed Slack task repairs and updates one durable card on the delivered offer" do
    fixture = delivered_offer!("card")
    assert {:ok, confirmation} = TaskOffers.confirm(confirmation(fixture))
    agent = start_supervised!({Agent, fn -> %{updates: []} end})
    options = card_worker_options(agent)

    card_ref = Repo.get_by!(TaskCard, record_id: fixture.record.id).ref
    card = Repo.get_by!(TaskCard, ref: card_ref)
    assert card.record_id == fixture.record.id
    assert card.episode_id == confirmation.episode.id
    assert card.channel_ref == "C456"
    assert card.thread_ref == "1787832000.000100"
    assert card.message_ref == "1787832001.000200"

    assert {:ok, {:updated, ^card_ref}} = TaskCardWorker.run_once(options)

    card_delivery_ref = TaskCard.delivery_ref(card)

    assert [
             {"C456", "1787832001.000200", %{"task_card" => task}, ^card_delivery_ref}
           ] = Agent.get(agent, & &1.updates)

    assert task["title"] == "Fix parser retries"
    assert task["repository"] == "ryker"
    # A session exists but no turn does, so no worker has been asked for
    # anything yet. Since 07df8ca0 the card says so instead of "Working".
    assert task["status"] == "queued"
    assert task["controls"] == ["close", "timeline", "evidence", "handoff"]

    stored = Repo.get!(TaskCard, card.id)
    assert stored.card_fingerprint =~ ~r/\A[0-9a-f]{64}\z/
    assert task["ui_revision"] == 9
    assert stored.card_ui_revision == task["ui_revision"]

    assert Enum.map(task["stages"], &{&1["stage"], &1["state"]}) == [
             {"workspace_setup", "waiting"},
             {"planning", "pending"},
             {"implementation", "pending"},
             {"self_review", "pending"},
             {"draft_pr", "pending"},
             {"ci", "pending"},
             {"review_and_merge", "pending"}
           ]

    refute stored.lease_ref

    assert TaskCardWorker.run_once(options) == {:ok, :idle}
    assert Agent.get(agent, &length(&1.updates)) == 1

    assert {:ok, claim} = Custody.claim_next("task-card-progress", 60, :work)
    assert claim.episode.id == confirmation.episode.id
    assert KnowledgeSnapshot.expose(claim, []) == :ok

    assert {:ok, _progress} =
             Records.create(Records.token(claim.turn), "task-progress", "progress", %{
               "next_due_at" => nil,
               "phase" => "verifying",
               "summary" => "The focused parser tests pass; the full repository gate is running."
             })

    stored
    |> Ecto.Changeset.change(card_checked_at: DateTime.add(stored.card_checked_at, -10, :second))
    |> Repo.update!()

    Agent.update(agent, &Map.put(&1, :updates, []))
    options = Map.put(options, :check_interval_seconds, 1)
    assert {:ok, {:updated, ^card_ref}} = TaskCardWorker.run_once(options)

    assert [{_, _, %{"task_card" => progress_task}, _}] = Agent.get(agent, & &1.updates)

    assert progress_task["summary"] ==
             "The focused parser tests pass; the full repository gate is running."

    assert {:ok, _bound} =
             Custody.bind_session(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               claim.session.generation,
               claim.session.create_generation,
               "coop-session:task-card-progress"
             )

    assert {:ok, bound_projection} = TaskCardProjection.build(stored)
    assert "view_diff" in bound_projection.document["task_card"]["controls"]
  end

  test "task cards explain waits, terminal work, and blocked custody from durable state" do
    waiting = confirmed_card!("waiting")
    assert {:ok, waiting_claim} = Custody.claim_next("task-card:waiting", 60, :work)
    assert KnowledgeSnapshot.expose(waiting_claim, []) == :ok

    assert {:ok, question} =
             Records.create(
               Records.token(waiting_claim.turn),
               "task-question",
               "input_request",
               %{
                 "choices" => ["Production", "Staging"],
                 "question" => "Which environment should receive the parser fix?"
               }
             )

    assert {:ok, _wait} =
             Episodes.apply(
               EpisodeFixtures.start_wait(%{
                 episode_key: waiting.episode.key,
                 expected_turn_ref: waiting.episode.owner_ref,
                 wait_ref: question.ref
               })
             )

    assert {:ok, waiting_projection} = TaskCardProjection.build(waiting.card)
    waiting_task = waiting_projection.document["task_card"]
    assert waiting_task["status"] == "waiting_for_input"
    assert waiting_task["action_needed"] =~ "Which environment"
    assert {:ok, question_message} = Renderer.render(waiting_projection.document)
    assert question_message["text"] =~ "Action needed"
    assert inspect(question_message["blocks"]) =~ "Which environment"
    refute "stop" in waiting_task["controls"]

    event_wait = confirmed_card!("event-wait")

    assert {:ok, _event_wait} =
             Episodes.apply(
               EpisodeFixtures.start_wait(%{
                 deadline_at: DateTime.add(@now, 3_600, :second),
                 episode_key: event_wait.episode.key,
                 expected_turn_ref: event_wait.episode.owner_ref,
                 kind: :event,
                 wait_ref: "event-wait:#{event_wait.episode.id}"
               })
             )

    assert {:ok, event_projection} = TaskCardProjection.build(event_wait.card)
    assert event_projection.document["task_card"]["status"] == "waiting_for_event"
    assert is_nil(event_projection.document["task_card"]["action_needed"])

    complete = confirmed_card!("complete")

    assert {:ok, _complete} =
             Episodes.apply(
               EpisodeFixtures.accept_result(%{
                 decision_reason: "The requested work is already complete.",
                 delivery: :none,
                 delivery_ref: nil,
                 episode_key: complete.episode.key,
                 expected_turn_ref: complete.episode.owner_ref,
                 result_ref: "result:task-card:complete"
               })
             )

    assert {:ok, complete_projection} = TaskCardProjection.build(complete.card)
    assert complete_projection.document["task_card"]["status"] == "completed"
    refute "close" in complete_projection.document["task_card"]["controls"]

    cancelled = confirmed_card!("cancelled")

    assert {:ok, _cancelled} =
             Episodes.apply(
               EpisodeFixtures.cancel_episode(%{
                 cancel_ref: "cancel:task-card:#{cancelled.episode.id}",
                 episode_key: cancelled.episode.key,
                 expected_owner: %{kind: :turn, ref: cancelled.episode.owner_ref}
               })
             )

    assert {:ok, cancelled_projection} = TaskCardProjection.build(cancelled.card)
    assert cancelled_projection.document["task_card"]["status"] == "cancelled"

    assert TaskCardProjection.build(%TaskCard{
             id: Ecto.UUID.generate(),
             episode_id: Ecto.UUID.generate(),
             record_id: Ecto.UUID.generate()
           }) == {:error, :task_card_source_not_found}

    assert TaskCardProjection.build(:invalid) == {:error, :invalid_task_card}
  end

  # Andrew's 2026-09-09 hosted-runner bump. The worker answered — it had changed
  # the pin and was asking whether to proceed without the full gate — the host
  # could not snapshot its working copy, and the session was then closed. The
  # card said "Task work is blocked and needs operator attention. Open the
  # episode for details." for two days while that answer sat retained and unread,
  # and the record projection behind it printed
  # "invalid_work_executor: {:invalid_work_executor, :workspace_checkpoint_api}".
  test "a held workspace names what to restore instead of an executor error" do
    fixture = held_workspace_card!("held-workspace")

    assert {:ok, projection} = TaskCardProjection.build(fixture.card)
    task = projection.document["task_card"]

    refute task["action_needed"] =~ "invalid_work_executor"
    refute task["action_needed"] =~ "Open the episode for details"
    assert task["action_needed"] =~ "The worker finished"
    assert task["action_needed"] =~ "couldn't save its working copy"
    assert task["action_needed"] =~ "Nothing was published."
    assert task["action_needed"] =~ "Keep its working copy and task notes"
    assert task["action_needed"] =~ "the worker session is closed"

    # The retained answer is the worker's own report, never independent proof.
    assert task["action_needed"] =~ "not a check result"
    assert task["action_needed"] =~ "lacks Docker"

    # The workspace stage owns the cause; nothing above it claims completion it
    # never reached, and no publication stage invents one either.
    assert Enum.map(task["stages"], &{&1["stage"], &1["state"]}) == [
             {"workspace_setup", "failed"},
             {"planning", "running"},
             {"implementation", "pending"},
             {"self_review", "pending"},
             {"draft_pr", "pending"},
             {"ci", "pending"},
             {"review_and_merge", "pending"}
           ]

    assert stage(task, "workspace_setup")["detail"] == "no saved snapshot · session closed"
    assert task["publication"] == nil

    # No snapshot exists, so there is no changes page to open and nothing to
    # publish; recovery is the only thing this state can offer.
    assert task["controls"] == ["close", "timeline", "evidence", "handoff", "recovery"]

    assert {:ok, rendered} = Renderer.render(projection.document)
    json = Jason.encode!(rendered)
    assert json =~ "Review recovery"
    refute json =~ "View diff"
    refute json =~ "ryker_task_publish"
    refute json =~ "Create draft PR"
    refute json =~ "Retry"
    refute json =~ "Resume in another workspace"

    # The full brief and the complete retained answer belong one control away.
    target = %{
      conversation_ref: fixture.episode.destination_conversation_ref,
      message_ref: fixture.card.message_ref,
      thread_ref: fixture.card.thread_ref,
      transport: "slack"
    }

    assert {:ok, recovery} = WorkRecord.build(fixture.card.ref, target, :recovery)
    assert recovery["message"] =~ "The worker finished, but its workspace could not be saved"
    assert recovery["message"] =~ "Keep the working copy and task notes"
    assert recovery["message"] =~ "its own report and not a check result"
    assert recovery["message"] =~ "Can this task resume in a Docker-capable workspace"
    refute recovery["message"] =~ "invalid_work_executor"

    # A refresh repaints the one durable card and its one Slack message.
    agent = start_supervised!({Agent, fn -> %{updates: []} end})

    Repo.get!(TaskCard, fixture.card.id)
    |> Ecto.Changeset.change(card_checked_at: nil)
    |> Repo.update!()

    assert {:ok, {:updated, card_ref}} =
             TaskCardWorker.run_once(card_worker_options(agent))

    assert card_ref == fixture.card.ref

    card_delivery_ref = TaskCard.delivery_ref(fixture.card)

    assert [{"C456", message_ref, %{"task_card" => repainted}, ^card_delivery_ref}] =
             Agent.get(agent, & &1.updates)

    assert message_ref == fixture.card.message_ref
    assert Repo.aggregate(TaskCard, :count, :id) == 1
    assert repainted["action_needed"] =~ "Keep its working copy and task notes"
  end

  # Found live 2026-09-12 on episode e231a79d, in #test: the Workspace setup row
  # rendered `{:work_retry_exhausted, {:coop_operation_failed, …}}` at the
  # operator while the card's own action line said "Task work is blocked and
  # needs operator attention. Open the episode for details." One card leaked a
  # host term and named nothing to do, about an error whose own sentence was the
  # fix. The detail is harvested from that turn.
  test "a card for work that never started names the condition it can act on" do
    fixture =
      never_started_card!(
        "never-started",
        ~S|work_retry_exhausted: {:work_retry_exhausted, {:coop_operation_failed, "invalid_request", "invalid_request: policy \"emisar-standard-v1\" has no operator-configured remote, so only its default source can be selected"}}|
      )

    assert {:ok, projection} = TaskCardProjection.build(fixture.card)
    task = projection.document["task_card"]

    assert stage(task, "workspace_setup")["state"] == "failed"

    assert stage(task, "workspace_setup")["detail"] == "work never started"

    assert stage(task, "workspace_setup")["reason"] ==
             ~S|The worker rejected the operation: invalid_request: policy "emisar-standard-v1" has no operator-configured remote, so only its default source can be selected|

    assert task["action_needed"] ==
             ~S|The worker rejected the operation: invalid_request: policy "emisar-standard-v1" has no operator-configured remote, so only its default source can be selected| <>
               "\nCorrect the condition the worker named, then retry this task."

    refute task["action_needed"] =~ "Open the episode for details"

    assert {:ok, rendered} = Renderer.render(projection.document)
    json = Jason.encode!(rendered)

    assert json =~
             "*! Workspace setup* · work never started\\n    The worker rejected the operation"

    assert json =~ "has no operator-configured remote"
    refute json =~ "work_retry_exhausted"
    refute json =~ "coop_operation_failed"
    refute json =~ "{:"

    # A worker that answers with a flood is still untrusted text: the card stays
    # inside its own bound and keeps the step the operator needs. The settled
    # turn keeps its shape throughout; only the words the host saved differ.
    saved!(
      fixture,
      ~s|work_retry_exhausted: {:coop_operation_failed, "invalid_request", "#{String.duplicate("b", 4_000)}"}|
    )

    assert {:ok, flooded} = TaskCardProjection.build(fixture.card)
    flooded_task = flooded.document["task_card"]

    assert String.length(flooded_task["action_needed"]) <= 2_000
    assert flooded_task["action_needed"] =~ "Correct the condition the worker named"
    assert String.length(stage(flooded_task, "workspace_setup")["reason"]) == 500
    assert {:ok, _bounded} = Renderer.render(flooded.document)

    # An error the host genuinely cannot characterise still never prints the term
    # it could not read. It printed the host's own error code instead, and a
    # Slack card carries no codes (Andrew, 2026-09-30; 2026-10-04 review): it
    # says where the cause is written. The notice used to end "Open the episode
    # for details", pointing a Slack reader at a page bound to loopback.
    saved!(fixture, "work_execution_failed: {:work_execution_failed, :unknown}")

    assert {:ok, unreadable} = TaskCardProjection.build(fixture.card)
    unreadable_task = unreadable.document["task_card"]

    assert unreadable_task["action_needed"] ==
             "Task work stopped and needs a person. The cause is on Ryker's Failures page."

    refute unreadable_task["action_needed"] =~ "Open the episode for details"

    assert stage(unreadable_task, "workspace_setup")["detail"] == "work never started"

    assert {:ok, generic} = Renderer.render(unreadable.document)
    refute Jason.encode!(generic) =~ "work_execution_failed"
  end

  # Andrew, 2026-09-28, of a task's page: "this is basically a task timeline?
  # if yes then design it's header properly not like a bunch of random text
  # that you can't digest". It read like a conversation's: "Conversation span:
  # Not measured", "Received 0", a follow-up status and a worker checklist
  # that said "To do" beside "Completed".
  test "a task's page leads with where the task stands, in its Slack card's words" do
    fixture = confirmed_card!("task-page")
    {:ok, snapshot} = EpisodeProjection.fetch(fixture.episode.key)
    assert %{stages: stages} = snapshot.task

    document =
      render_component(&EpisodePage.render/1,
        snapshot: snapshot,
        requests: nil,
        params: %{}
      )
      |> LazyHTML.from_fragment()

    assert document
           |> LazyHTML.query(".episode-initial-label")
           |> LazyHTML.text()
           |> String.trim() ==
             "Task"

    rows = LazyHTML.query(document, ".task-progress li")
    assert Enum.count(rows) == length(stages)

    assert rows |> Enum.at(0) |> LazyHTML.text() =~ "Workspace setup"

    assert LazyHTML.query(document, ".metric-group-label") |> Enum.map(&LazyHTML.text/1) == [
             "Time",
             "Cost"
           ]

    text = LazyHTML.text(document)

    for gone <- ["Conversation span", "Received", "Follow-up status", "Worker evidence"],
        do: refute(text =~ gone, gone)

    # Where the task was asked is a link in its header, not a section.
    assert Enum.any?(
             LazyHTML.query(document, ".episode-location a") |> Enum.map(&LazyHTML.text/1),
             &(&1 =~ "Asked in")
           )

    refute text =~ "Before the first message"

    # A pull request that could not be made says why on its own row: the page
    # has no publication line to say it on, as the Slack card does.
    stage = %{"stage" => "draft_pr", "state" => "failed", "reason" => nil}
    blocked = %{"blocked_reason" => "the repository's checks failed on the committed change."}

    assert TaskProgress.draft_reason(stage, blocked)["reason"] ==
             "PR creation failed: the repository's checks failed on the committed change."
  end

  test "task-card refresh failures defer exact custody and workers reject unsafe options" do
    fixture = delivered_offer!("defer")
    assert {:ok, _confirmation} = TaskOffers.confirm(confirmation(fixture))
    agent = start_supervised!({Agent, fn -> %{updates: []} end})
    options = card_worker_options(agent)

    card_ref = Repo.get_by!(TaskCard, record_id: fixture.record.id).ref

    failing = %{options | api: FailingCardAPI}
    assert {:ok, {:deferred, ^card_ref}} = TaskCardWorker.run_once(failing)

    deferred = Repo.get_by!(TaskCard, ref: card_ref)
    assert deferred.last_error_code == "slack_unavailable"
    assert deferred.next_attempt_at
    refute deferred.lease_ref

    valid = TaskCardWorker.options!(Map.put(options, :name, :task_card_worker_test))
    assert valid.name == :task_card_worker_test

    {:ok, worker} = start_supervised({TaskCardWorker, valid})
    assert Process.alive?(worker)

    for invalid <- [
          :invalid,
          [],
          [api: CardAPI, api: FailingCardAPI],
          Map.delete(options, :api),
          Map.put(options, :interval_ms, 10),
          Map.put(options, :lease_seconds, 0),
          Map.put(options, :unknown, true)
        ] do
      assert_raise ArgumentError, fn -> TaskCardWorker.options!(invalid) end
    end
  end

  test "task cards project review, approval, publication, and blocked work from canonical custody" do
    review = confirmed_card!("publication-review")
    publication = publication!(review, "review")

    # A change being checked can always be dropped (Andrew, 2026-09-28).
    assert_task_publication(review.card, "reviewing", :review_pending, ["discard"])

    # Ryker's own wait on a review Coop is still running clears by itself (Andrew, 2026-09-30:
    # "Action needed: ... coop_worker_command_timeout. again!!").
    publication =
      update_publication!(publication, %{
        last_error_code: "coop_unavailable",
        last_error_detail: "The review worker is temporarily unavailable.",
        next_attempt_at: DateTime.add(@now, 300, :second)
      })

    assert_task_publication(review.card, "reviewing", :review_pending, ["discard"])

    publication =
      update_publication!(publication, %{
        last_error_code: "publication_coop_protocol_error",
        last_error_detail: "{:publication_coop_protocol_error, :review}",
        next_attempt_at: DateTime.add(@now, 300, :second)
      })

    assert_task_publication(review.card, "action_required", :review_pending, ["retry", "discard"])

    publication =
      update_publication!(publication, %{
        last_error_code: nil,
        last_error_detail: nil,
        next_attempt_at: nil
      })

    publication =
      update_publication!(publication, %{
        review_document: %{"gate" => "passed", "publishable" => true},
        review_fingerprint: digest("review:ready"),
        review_expected_revision: 3,
        reviewed_at: @now,
        status: :review_ready
      })

    assert_task_publication(review.card, "reviewing", :review_ready, [])

    publication =
      update_publication!(publication, %{
        review_delivery_receipt: %{"message_ref" => "review-message"},
        review_delivery_receipt_fingerprint: digest("review:receipt"),
        status: :reviewed
      })

    assert_task_publication(review.card, "ready_to_publish", :reviewed, [
      "publish",
      "update",
      "discard"
    ])

    publication =
      update_publication!(publication, %{
        approval_ref: "approval:publish",
        approved_at: DateTime.add(@now, 1, :second),
        approved_by_actor_ref: "slack:user:U123",
        status: :publish_pending
      })

    assert_task_publication(review.card, "reviewing", :publish_pending, [])

    publication =
      update_publication!(publication, %{
        last_error_code: "publication_branch_already_exists",
        last_error_detail: "The branch changed before the first exact publication completed."
      })

    assert_task_publication(review.card, "action_required", :publish_pending, ["discard"])

    publication =
      update_publication!(publication, %{
        branch_ref: "refs/heads/ryker/task-card",
        commit_sha: String.duplicate("a", 40),
        expected_remote_head_sha: String.duplicate("b", 40),
        github_repository: "emisar/ryker",
        pull_request_number: 91,
        pull_request_url: "https://github.com/emisar/ryker/pull/91"
      })

    assert_task_publication(review.card, "action_required", :publish_pending, [
      "open",
      "update",
      "discard"
    ])

    publication =
      update_publication!(publication, %{
        expected_remote_head_sha: nil,
        last_error_code: nil,
        last_error_detail: nil,
        publication_receipt: %{"pull_request" => 91},
        publication_receipt_fingerprint: digest("publication:receipt"),
        published_at: DateTime.add(@now, 2, :second),
        pull_request_number: 91,
        pull_request_url: "https://github.com/emisar/ryker/pull/91",
        status: :published_ready
      })

    assert_task_publication(review.card, "reviewing", :published_ready, ["open"])

    publication =
      update_publication!(publication, %{
        published_delivery_receipt: %{"message_ref" => "published-message"},
        published_delivery_receipt_fingerprint: digest("published:receipt"),
        status: :published
      })

    assert_task_publication(review.card, "published", :published, ["open"])

    _publication =
      update_publication!(publication, %{
        expected_remote_head_sha: String.duplicate("b", 40)
      })

    assert {:ok, stale_projection} = TaskCardProjection.build(review.card)
    stale_task = stale_projection.document["task_card"]
    assert stale_task["status"] == "action_required"
    assert stale_task["action_needed"] =~ "head changed"

    assert stale_task["publication"]["controls"] == ["open", "update", "discard"]

    assert {:ok, _complete} =
             Episodes.apply(
               EpisodeFixtures.accept_result(%{
                 decision_reason: "The pull request is published.",
                 delivery: :none,
                 delivery_ref: nil,
                 episode_key: review.episode.key,
                 expected_turn_ref: review.episode.owner_ref,
                 result_ref: "result:publication-review-complete"
               })
             )

    blocked = confirmed_card!("publication-blocked")

    blocked_publication =
      blocked
      |> publication!("blocked")
      |> update_publication!(%{
        last_error_detail: "The branch protection review could not be verified.",
        review_document: %{"gate" => "failed", "publishable" => false},
        review_fingerprint: digest("review:blocked"),
        review_delivery_receipt: %{"message_ref" => "blocked-message"},
        review_delivery_receipt_fingerprint: digest("blocked:receipt"),
        reviewed_at: @now,
        status: :blocked
      })

    assert blocked_publication.status == :blocked
    assert {:ok, projection} = TaskCardProjection.build(blocked.card)
    task = projection.document["task_card"]
    assert task["status"] == "action_required"

    # The review names the cause, so the card does, rather than sending the
    # reader to a page their Slack client cannot open or echoing the saved
    # detail; it says it once, on the publication's line, not again as Action
    # needed (Andrew, 2026-09-28).
    assert task["publication"]["blocked_reason"] ==
             "the repository's checks failed on the committed change."

    assert task["action_needed"] == nil
    refute task["publication"]["blocked_reason"] =~ "branch protection"
    assert task["publication"]["controls"] == ["update", "discard"]
  end

  # 2026-09-28, #test: Coop's trusted review refused the committed change with
  # `gate: "failed"` and `not_publishable_reasons: ["gate_failed"]`, and this
  # card said "Draft pull-request work is blocked; no cause was recorded." A
  # refusal never sets the publication's own error code, which was all the card
  # read, so it told the person there was nothing to go on while the review on
  # that same publication named the cause.
  test "a blocked draft names the cause its review recorded" do
    fixture = confirmed_card!("review-refused")

    publication =
      fixture
      |> publication!("review-refused")
      |> update_publication!(%{
        review_document: PublicationFixture.harvested_refusal(),
        review_fingerprint: digest("review:refused"),
        review_delivery_receipt: %{"message_ref" => "refused-message"},
        review_delivery_receipt_fingerprint: digest("refused:receipt"),
        reviewed_at: @now,
        status: :blocked
      })

    assert {:ok, projection} = TaskCardProjection.build(fixture.card)
    task = projection.document["task_card"]

    assert task["publication"]["blocked_reason"] ==
             "the repository's checks failed on the committed change."

    assert task["action_needed"] == nil
    assert task["publication"]["controls"] == ["update", "discard"]

    assert {:ok, rendered} = Renderer.render(projection.document)
    card = Jason.encode!(rendered)

    assert card =~
             ":warning: *PR creation failed:* the repository's checks failed on the committed change."

    refute card =~ "no cause was recorded"
    refute card =~ "Action needed"
    refute card =~ "gate_failed"

    # A refusal that names nothing at all:
    update_publication!(publication, %{
      review_document:
        Map.merge(PublicationFixture.harvested_refusal(), %{
          "gate" => "passed",
          "not_publishable_reasons" => []
        })
    })

    # One naming nothing at all still says what failed, and no more.
    assert {:ok, unexplained} = TaskCardProjection.build(fixture.card)
    assert unexplained.document["task_card"]["publication"]["blocked_reason"] == nil
    assert unexplained.document["task_card"]["action_needed"] == nil
    assert {:ok, rendered} = Renderer.render(unexplained.document)
    assert Jason.encode!(rendered) =~ ":warning: *PR creation failed.*"
  end

  # Andrew's request, 2026-09-28: while Ryker's own fix round runs on a refused
  # change, the Slack card said "Draft pull-request work is blocked" under an
  # Action needed banner, sending the channel to intervene in work already
  # under way. It follows the fix instead, and once the rounds are spent it
  # says so in one plain line.
  test "the Slack task card follows the automatic fix and says when it stopped" do
    fixture = confirmed_card!("fixing")

    publication =
      fixture
      |> publication!("fixing")
      |> update_publication!(%{
        fix_review_generation: 1,
        fix_rounds: 1,
        review_document: PublicationFixture.harvested_refusal(),
        review_fingerprint: digest("review:fixing"),
        review_delivery_receipt: %{"message_ref" => "fixing-message"},
        review_delivery_receipt_fingerprint: digest("fixing:receipt"),
        reviewed_at: @now,
        status: :blocked
      })

    assert {:ok, projection} = TaskCardProjection.build(fixture.card)
    task = projection.document["task_card"]
    assert task["status"] == "queued"
    assert task["action_needed"] == nil
    assert task["publication"]["controls"] == ["discard"]
    assert {:ok, rendered} = Renderer.render(projection.document)
    card = Jason.encode!(rendered)
    assert card =~ "Fixing: the repository's checks failed · attempt 1 of 3"
    refute card =~ "Draft pull-request work is blocked"
    refute card =~ "PR creation is blocked"

    update_publication!(publication, %{fix_rounds: 3, fix_review_generation: nil})
    assert {:ok, stopped} = TaskCardProjection.build(fixture.card)
    task = stopped.document["task_card"]
    assert task["status"] == "action_required"

    assert task["publication"]["blocked_reason"] ==
             "I tried to fix it 3 times; the repository's checks still fail."

    assert task["action_needed"] == nil
    assert task["publication"]["controls"] == ["update", "discard"]
  end

  test "task cards expose event verification and stop-in-progress without losing their thread" do
    event_wait = confirmed_card!("event-record")
    assert {:ok, claim} = Custody.claim_next("task-card:event-record", 60, :work)
    assert KnowledgeSnapshot.expose(claim, []) == :ok

    deadline = ~U[2099-08-28 13:00:00.000000Z]

    assert {:ok, wait_record} =
             Records.create(Records.token(claim.turn), "task-event-wait", "event_wait", %{
               "deadline_at" => DateTime.to_iso8601(deadline),
               "event_matcher" => %{"deployment" => "ryker"},
               "kind" => "deployment_health",
               "verification" => "Verify every production allocation is healthy."
             })

    assert {:ok, _later_watch} =
             Records.create(Records.token(claim.turn), "other-event-wait", "event_wait", %{
               "deadline_at" => DateTime.to_iso8601(deadline),
               "event_matcher" => %{"deployment" => "other"},
               "kind" => "deployment_health",
               "verification" => "Check another deployment."
             })

    # Older active waits must survive a full page of newer progress records.
    {:ok, progress} =
      Records.create(Records.token(claim.turn), "recent-progress", "progress", %{
        "phase" => "verifying",
        "summary" => "Running the checks."
      })

    attrs =
      Map.take(progress, [
        :episode_id,
        :turn_id,
        :kind,
        :status,
        :payload,
        :payload_fingerprint,
        :inserted_at,
        :updated_at
      ])

    rows =
      for n <- 1..64 do
        Map.merge(attrs, %{
          id: Repo.generate_id(),
          operation_id: "more-progress-#{n}",
          ref: "record:progress:#{n}"
        })
      end

    assert {64, _} = Repo.insert_all(Record, rows)

    refute Enum.any?(
             Records.retained_records(event_wait.episode.id),
             &(&1["ref"] == wait_record.ref)
           )

    assert {:ok, _waiting} =
             Episodes.apply(
               EpisodeFixtures.start_wait(%{
                 deadline_at: deadline,
                 episode_key: event_wait.episode.key,
                 expected_turn_ref: event_wait.episode.owner_ref,
                 kind: :event,
                 wait_ref: wait_record.ref
               })
             )

    assert {:ok, projection} = TaskCardProjection.build(event_wait.card)
    # The exporter card labeled a check Ryker owned as a person's "Action needed".
    assert is_nil(projection.document["task_card"]["action_needed"])
    assert {:ok, message} = Renderer.render(projection.document)

    for surface <- [message["text"], inspect(message["blocks"])] do
      assert surface =~ "production allocation"
      refute surface =~ "Action needed"
      refute surface =~ "another deployment"
    end

    source = Repo.get!(Record, event_wait.card.record_id)
    assert {:ok, chat} = Ryker.Delivery.ChatCard.project(source)
    assert {"Verification", "Verify every production allocation is healthy."} in chat.details
    refute List.keymember?(chat.details, "Action needed", 0)

    stopping = confirmed_card!("stopping")
    assert {:ok, stopping_claim} = Custody.claim_next("task-card:stopping", 60, :work)

    assert {:ok, %{status: :pending}} =
             Custody.request_block(
               stopping.episode.id,
               stopping.episode.key,
               stopping_claim.turn.turn_ref,
               stopping_claim.lease_ref,
               "A protocol mismatch requires safe remote cleanup."
             )

    assert {:ok, projection} = TaskCardProjection.build(stopping.card)
    task = projection.document["task_card"]
    assert task["status"] == "stopping"
    refute "close" in task["controls"]
  end

  defp delivered_offer!(suffix, thread_ref \\ "1787832000.000100") do
    fixture = delivered_offers!(suffix, [default_task_offer()], thread_ref)
    Map.put(fixture, :record, hd(fixture.records))
  end

  defp delivered_offers!(suffix, payloads, thread_ref \\ "1787832000.000100") do
    episode_id = Ecto.UUID.generate()

    command =
      EpisodeFixtures.admit_input(%{
        destination: %{
          conversation_ref: "slack:T123:C456",
          thread_ref: thread_ref,
          transport: "slack"
        },
        episode_id: episode_id,
        episode_key: "task-offer-source:#{suffix}:#{episode_id}",
        native_input_id: "slack-message:task-offer:#{suffix}:#{episode_id}",
        occurred_at: @now,
        turn_ref: "turn:task-offer:#{suffix}:#{episode_id}"
      })

    assert {:ok, transition} = Episodes.apply(command)

    assert {:ok, _session} =
             WorkSessions.pin_episode(episode_id, "ryker-read", String.duplicate("a", 64))

    assert {:ok, claim} = Custody.claim_next("worker:task-offer:#{suffix}", 60, :work)

    # These existing structural task fixtures disclose no external knowledge;
    # attest that explicitly instead of treating missing lineage as authority.
    assert KnowledgeSnapshot.expose(claim, []) == :ok

    records =
      payloads
      |> Enum.with_index(1)
      |> Enum.map(fn {payload, index} ->
        assert {:ok, record} =
                 Records.create(
                   Records.token(claim.turn),
                   "task-offer-#{index}",
                   "task_offer",
                   TaskOffer.payload(payload)
                 )

        record
      end)

    assert {:ok, submission} =
             Submission.new(
               %{"episode_id" => episode_id},
               "Handle the task offer source.",
               %{"type" => "object"},
               "work-final-live-v3"
             )

    assert {:ok, _turn} =
             Custody.freeze_submission(
               episode_id,
               claim.turn.turn_ref,
               claim.lease_ref,
               submission
             )

    assert {:ok, session} =
             Custody.bind_session(
               episode_id,
               claim.turn.turn_ref,
               claim.lease_ref,
               claim.session.generation,
               claim.session.create_generation,
               "coop-session:task-offer:#{suffix}"
             )

    assert {:ok, turn} =
             Custody.bind_turn(
               episode_id,
               claim.turn.turn_ref,
               claim.lease_ref,
               session.generation,
               claim.turn.submit_generation,
               "coop-turn:task-offer:#{suffix}"
             )

    candidate = ~s({"delivery":"reply","message":"I can prepare that change."})
    sha256 = digest(candidate)

    assert {:ok, _turn} =
             Custody.stage_candidate(
               episode_id,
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
               "message" => "I can prepare that change.",
               "outcome" => %{
                 "artifact_refs" => [],
                 "record_refs" => Enum.map(records, & &1.ref),
                 "state" => "complete"
               }
             })

    assert {:ok, _turn} =
             Custody.prepare_validation(
               episode_id,
               turn.turn_ref,
               claim.lease_ref,
               sha256,
               1,
               :accept,
               result
             )

    assert {:ok, accepted} =
             Custody.accept_result(
               episode_id,
               transition.episode.key,
               turn.turn_ref,
               claim.lease_ref,
               sha256,
               1,
               "validation-receipt:task-offer:#{suffix}"
             )

    assert {:ok, delivery_claim} =
             Custody.claim_next("delivery:task-offer:#{suffix}", 60, :delivery)

    assert delivery_claim.turn.id == accepted.turn.id

    assert {:ok, receipt} =
             DeliveryReceipt.new(
               accepted.turn.delivery_ref,
               "slack",
               "slack:T123:C456",
               thread_ref,
               "1787832001.000200"
             )

    assert {:ok, settled} =
             Custody.confirm_delivery(
               episode_id,
               transition.episode.key,
               turn.turn_ref,
               delivery_claim.lease_ref,
               receipt
             )

    for {record, index} <- Enum.with_index(records) do
      Repo.insert!(%TaskCard{
        record_id: record.id,
        ref: "task-card:#{record.id}",
        workspace_ref: "T123",
        channel_ref: "C456",
        thread_ref: thread_ref,
        message_ref: "1787832001." <> String.pad_leading(Integer.to_string(index + 200), 6, "0")
      })
    end

    %{episode: settled.episode, receipt: receipt, records: records}
  end

  defp default_task_offer do
    TaskOffer.payload(%{
      "prompt" => "Change the parser and run focused tests.",
      "title" => "Fix parser retries"
    })
  end

  defp sourced_task_offer(repository, repository_source) do
    %{
      "authority_limits" => ["do not deploy"],
      "instruction_ref" => "input:review:1",
      "kind" => "engineering",
      "prompt" => "Review the selected source and report findings.",
      "repository" => repository,
      "repository_source" => repository_source,
      "source_refs" => [],
      "success_checks" => ["findings are reported"],
      "title" => "Review the selected source"
    }
  end

  defp card_worker_options(agent) do
    %{
      api: CardAPI,
      check_interval_seconds: 60,
      client: agent,
      interval_ms: 1_000,
      lease_seconds: 60,
      retry_base_seconds: 1,
      worker_ref: "task-card-test"
    }
  end

  test "a blocked candidate keeps its goal and can resume on an ordinary human update" do
    # A required exporter check with no active runner was presented as a watched
    # event requiring the requester to type a specific instruction.
    fixture = confirmed_card!("unavailable-check")
    {:ok, claim} = Custody.claim_next("task-card:unavailable", 60, :work)
    assert KnowledgeSnapshot.expose(claim, []) == :ok
    token = Records.token(claim.turn)

    goal = %{
      "authority" => "read_only",
      "id" => "verify",
      "kind" => "check",
      "required" => true,
      "stage" => "self_review",
      "requested_outcome" => "Verify the candidate",
      "completion_contract" => "The full check passes on the candidate.",
      "prerequisite_goal_ids" => [],
      "read_only_repositories" => [],
      "writable_repository" => nil
    }

    for {id, parent, prerequisites} <- [
          {"checks", nil, []},
          {"verify", "checks", []},
          {"publish", nil, ["checks"]},
          {"lint", nil, []}
        ] do
      attrs = goal |> Map.merge(%{"id" => id, "prerequisite_goal_ids" => prerequisites})
      attrs = if parent, do: Map.put(attrs, "parent_goal_id", parent), else: attrs
      assert {:ok, _} = Records.create(token, "plan-#{id}", "goal", attrs)
    end

    detail = "The candidate's full type check exhausted the available memory."

    {:ok, blocked} =
      Records.create(token, "blocked-verification", "goal_state", %{
        "state" => "blocked",
        "goal_id" => "verify",
        "detail" => detail
      })

    goals = Map.new(Records.open_required_goals(fixture.episode.id), &{&1["id"], &1})
    assert goals["verify"]["blocked_ref"] == blocked.ref
    assert goals["checks"]["blocked_by_dependency"] && goals["publish"]["blocked_by_dependency"]
    refute goals["lint"]["blocked_by_dependency"]

    # An excluded prerequisite is satisfied. Its blocked child can no longer
    # prevent an independent downstream check from starting.
    assert {:ok, _} =
             Records.create(token, "exclude-suite", "goal_state", %{
               "goal_id" => "checks",
               "state" => "excluded",
               "detail" => "Only the separately recorded candidate verification is required."
             })

    remaining = Map.new(Records.open_required_goals(fixture.episode.id), &{&1["id"], &1})
    refute remaining["publish"]["blocked_by_dependency"]

    assert {:ok, _} =
             Records.create(token, "start-downstream", "goal_state", %{
               "goal_id" => "publish",
               "state" => "working",
               "detail" => "The prerequisite is satisfied."
             })

    {:ok, _} =
      Episodes.apply(
        EpisodeFixtures.start_wait(%{
          episode_key: fixture.episode.key,
          expected_turn_ref: fixture.episode.owner_ref,
          kind: :event,
          wait_ref: blocked.ref
        })
      )

    episode = Repo.get!(Episodes.Episode, fixture.episode.id)
    assert episode.owner_deadline_at == nil
    assert {:ok, _} = Ryker.Waits.EventSubscriptions.reconcile()
    refute Repo.get_by(Ryker.Waits.EventSubscription, episode_id: episode.id)

    delivered = %{
      claim.turn
      | delivered_at: @now,
        delivery_document: %{"outcome" => %{"state" => "blocked", "record_refs" => [blocked.ref]}},
        continuation: %{
          "kind" => "wait",
          "wait_kind" => "event",
          "wait_ref" => blocked.ref,
          "deadline_at" => nil
        }
    }

    assert Ryker.Slack.Monitoring.snapshot(delivered) == :not_found

    assert {:ok, projection} = TaskCardProjection.build(fixture.card)
    task = projection.document["task_card"]
    assert task["status"] == "blocked"
    assert task["verification"] == detail
    assert task["action_needed"] == nil
    assert {:ok, message} = Renderer.render(projection.document)
    assert inspect(message["blocks"]) =~ "Verification blocked"
    refute inspect(message["blocks"]) =~ "Action needed"
    source = Repo.get!(Record, fixture.card.record_id)
    assert {:ok, chat} = Ryker.Delivery.ChatCard.project(source)
    assert {"Verification blocked", detail} in chat.details
    {:ok, page} = EpisodeProjection.fetch(fixture.episode.key)
    assert page.trace.stopped.headline == "Verification blocked"
    assert page.episode.next_action == "verification blocked"

    {:ok, human} =
      Ryker.Slack.Input.new(%{
        actor: %{kind: :user, ref: "U123"},
        channel_ref: "C456",
        content: %{"text" => "The larger runner is available."},
        event_kind: :message,
        event_ref: "Ev-worker-available",
        message_ref: "1787832100.000100",
        occurred_at: DateTime.add(episode.updated_at, 1),
        revision: 1,
        thread_ref: "1787832000.000100",
        workspace_ref: "T123"
      })

    assert Ryker.Waits.Inputs.resumable?(episode, human)
    refute Ryker.Waits.Inputs.resumable?(episode, %{human | actor: %{kind: :bot, ref: "B123"}})
    refute Repo.get_by(Record, episode_id: episode.id, kind: "publication_offer")
  end

  defp confirmed_card!(suffix) do
    fixture = delivered_offer!(suffix)
    assert {:ok, confirmation} = TaskOffers.confirm(confirmation(fixture))
    card = Repo.get_by!(TaskCard, record_id: fixture.record.id)
    %{card: card, episode: confirmation.episode}
  end

  defp stage(task, stage), do: Enum.find(task["stages"], &(&1["stage"] == stage))

  # A task the retry ladder gave up on before any worker turn was bound, taken
  # through the genuine custody path the dispatcher uses: request_block with the
  # exhausted reason, then settlement on an absent-turn receipt because no
  # remote session was ever created. Nothing is held, and coop_turn_id is nil.
  defp never_started_card!(suffix, detail) do
    fixture = confirmed_card!(suffix)
    assert {:ok, claim} = Custody.claim_next("task-card:#{suffix}", 60, :work)
    assert claim.episode.id == fixture.episode.id
    assert KnowledgeSnapshot.expose(claim, []) == :ok

    assert {:ok, _requested} =
             Custody.request_block(
               claim.episode.id,
               claim.episode.key,
               claim.turn.turn_ref,
               claim.lease_ref,
               detail
             )

    assert {:ok, blocking} = Custody.claim_next("task-card:#{suffix}:block", 60, :work)

    assert {:ok, receipt} =
             Cancellation.absent_receipt(
               "ryker:work:create:#{claim.session.id}:g#{claim.session.create_generation}",
               nil,
               nil,
               nil,
               nil
             )

    assert {:ok, settled} =
             Custody.settle_cancellation(
               claim.episode.id,
               claim.episode.key,
               claim.turn.turn_ref,
               blocking.lease_ref,
               receipt
             )

    assert settled.turn.status == :blocked
    assert settled.turn.coop_turn_id == nil
    assert settled.turn.last_error_detail == detail

    fixture
  end

  # The same settled blocked turn with different saved words.
  defp saved!(fixture, detail) do
    {1, _rows} =
      Repo.update_all(
        from(turn in Turn, where: turn.episode_id == ^fixture.episode.id),
        set: [last_error_detail: detail]
      )
  end

  # The harvested hosted-runner turn: a completed worker whose working copy the
  # host could not snapshot, on a session that was then closed. Its exact final
  # output is testdata/work/hosted-runner-waiting.json.
  defp held_workspace_card!(suffix) do
    fixture = confirmed_card!(suffix)
    harvested = "testdata/work/hosted-runner-waiting.json" |> File.read!() |> Jason.decode!()

    assert {:ok, claim} = Custody.claim_next("task-card:#{suffix}", 60, :work)
    :ok = Ryker.Knowledge.KnowledgeSnapshot.expose(claim, [])
    assert claim.episode.id == fixture.episode.id
    assert KnowledgeSnapshot.expose(claim, []) == :ok

    assert {:ok, submission} =
             Submission.new(
               %{"episode_id" => claim.episode.id},
               "Bump the internal hosted runner.",
               %{"type" => "object"},
               "work-final-live-v3"
             )

    assert {:ok, frozen} =
             Custody.freeze_submission(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               submission
             )

    assert {:ok, session} =
             Custody.bind_session(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               claim.session.generation,
               claim.session.create_generation,
               "coop-session:#{suffix}"
             )

    assert {:ok, _bound} =
             Custody.bind_turn(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               session.generation,
               frozen.submit_generation,
               "coop-turn:#{suffix}"
             )

    candidate = Jason.encode!(harvested["candidate"])
    sha256 = digest(candidate)

    assert {:ok, _staged} =
             Custody.stage_candidate(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               nil,
               nil,
               candidate,
               sha256,
               1
             )

    assert {:ok, result} =
             Result.new(:reply, harvested["candidate"], nil, %{
               "deadline_at" => nil,
               "kind" => "wait",
               "wait_kind" => "input",
               "wait_ref" => hd(harvested["candidate"]["outcome"]["record_refs"])
             })

    assert {:ok, _validated} =
             Custody.prepare_validation(
               claim.episode.id,
               claim.turn.turn_ref,
               claim.lease_ref,
               sha256,
               1,
               :accept,
               result
             )

    assert {:ok, _blocked} =
             Custody.request_block(
               claim.episode.id,
               claim.episode.key,
               claim.turn.turn_ref,
               claim.lease_ref,
               harvested["last_error_detail"]
             )

    assert {:ok, closing} = Custody.claim_next("task-card:close:#{suffix}", 60, :work)

    assert {:ok, receipt} =
             Cancellation.terminal_receipt(
               session.coop_session_id,
               "coop-turn:#{suffix}",
               "completed",
               nil,
               "closed",
               "ryker:work:cancel-close:#{claim.turn.id}:g1"
             )

    assert {:ok, _closed} =
             Custody.settle_cancellation(
               claim.episode.id,
               claim.episode.key,
               claim.turn.turn_ref,
               closing.lease_ref,
               receipt
             )

    fixture
  end

  defp publication!(fixture, suffix) do
    record = Repo.get!(Record, fixture.card.record_id)
    session = Repo.get_by!(Session, episode_id: fixture.episode.id)

    %{
      body: "Publish the reviewed parser retry fix.",
      destination_conversation_ref: fixture.episode.destination_conversation_ref,
      destination_thread_ref: fixture.episode.destination_thread_ref,
      destination_transport: fixture.episode.destination_transport,
      episode_id: fixture.episode.id,
      id: Ecto.UUID.generate(),
      offer_message_ref: "offer-message:#{suffix}",
      record_id: record.id,
      ref: "publication:task-card:#{suffix}:#{record.id}",
      repository: "ryker",
      review_request_ref: "review-request:#{suffix}:#{record.id}",
      review_requested_at: @now,
      review_requested_by_actor_ref: "slack:user:U123",
      session_id: session.id,
      status: :review_pending,
      title: "Fix parser retries"
    }
    |> Publication.Changeset.insert()
    |> Repo.insert!()
  end

  defp update_publication!(publication, attributes) do
    publication |> Publication.Changeset.update(attributes) |> Repo.update!()
  end

  defp assert_task_publication(card, status, publication_status, controls) do
    assert {:ok, projection} = TaskCardProjection.build(card)
    task = projection.document["task_card"]
    assert task["status"] == status
    assert task["publication"]["status"] == Atom.to_string(publication_status)
    assert task["publication"]["controls"] == controls
    assert task["publication"]["recovery_generation"] == 1
  end

  defp confirmation(fixture) do
    %{
      actor_ref: "slack:user:U123",
      confirmation_ref: "interaction:confirm",
      occurred_at: DateTime.add(@now, 2, :second),
      policy: %{digest: @policy_digest, name: "ryker-contributor"},
      record_ref: fixture.record.ref,
      target: %{
        conversation_ref: fixture.receipt["conversation_ref"],
        message_ref: Repo.get_by!(TaskCard, record_id: fixture.record.id).message_ref,
        thread_ref: fixture.receipt["thread_ref"],
        transport: fixture.receipt["transport"]
      }
    }
  end
end
