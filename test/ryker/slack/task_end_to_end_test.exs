defmodule Ryker.Slack.TaskEndToEndTest do
  use Ryker.DataCase, async: false
  import Ecto.Query
  import Plug.Conn
  import Plug.Test
  alias Ryker.Delivery.Adapters
  alias Ryker.Delivery.Dispatcher, as: DeliveryDispatcher
  alias Ryker.Episodes
  alias Ryker.Fixtures.Episodes, as: EpisodeFixtures
  alias Ryker.Fixtures.Publication, as: PublicationFixture
  alias Ryker.Fixtures.TaskOffer
  alias Ryker.Fixtures.WorkSessions
  alias Ryker.GitHub.{Auth, Binding, Router}
  alias Ryker.GitHub.Client, as: GitHubClient
  alias Ryker.GitHub.Publisher, as: GitHubPublisher
  alias Ryker.Ingress.WorkProfile
  alias Ryker.Inspectors
  alias Ryker.Knowledge.KnowledgeSnapshot
  alias Ryker.Publication.{Dispatcher, FollowupDispatcher, LifecycleEvent, Publication}
  alias Ryker.Records
  alias Ryker.Records.Record
  alias Ryker.Records.TaskOffers
  alias Ryker.Repo
  alias Ryker.Slack.{Gateway, InteractionHandler, Operators, Publisher, Renderer, TaskCard}
  alias Ryker.Slack.{TaskCardProjection, TaskCardWorker, WorkControls}
  alias Ryker.TestSupport.{FakeSlackAPI, FakeWorkCoopAPI, GitHubRequester}
  alias Ryker.Work.{Custody, Executor, Session, Turn}

  @now ~U[2026-08-31 13:00:00.000000Z]
  @github_secret String.duplicate("s", 32)
  @read_policy_digest String.duplicate("a", 64)
  @write_policy_digest String.duplicate("b", 64)
  @retained Jason.decode!(File.read!("testdata/slack/legacy_task_records.json"))

  defmodule Directory do
    @behaviour Ryker.Slack.MemberDirectory

    @impl true
    def user_allowed(_client, "U123", "T123"), do: {:ok, true}
    def user_allowed(_client, _actor_ref, "T123"), do: {:ok, false}
  end

  defmodule PublicationCoop do
    def get_session({agent, _publisher}, _session_id), do: {:ok, Agent.get(agent, & &1.session)}

    def run_review({agent, _publisher}, _session_id, key, expected_revision) do
      Agent.get_and_update(agent, fn state ->
        response = %{
          "operation" => %{
            "id" => state.review["operation_id"],
            "method" => "RunReview",
            "resource_id" => state.review["session_id"],
            "resource_type" => "review",
            "state" => "succeeded"
          },
          "review" => state.review
        }

        {{:ok, response},
         %{state | review_calls: state.review_calls ++ [{key, expected_revision}]}}
      end)
    end

    def publish_review({_coop, agent}, _session_id, _review_key, _review_id, _key, body) do
      Agent.get_and_update(agent, fn state ->
        receipt = %{
          "branch_ref" => "refs/heads/" <> body["branch"],
          "candidate_tree" => body["candidate_tree"],
          "commit_sha" => body["candidate_head"],
          "pull_request_number" => 91,
          "pull_request_url" => "https://github.com/acme/ryker/pull/91",
          "repository" => "ryker"
        }

        {{:ok, receipt}, %{state | requests: state.requests ++ [body]}}
      end)
    end
  end

  defmodule FollowupStatusAPI do
    def get_publication_status(_client, _repository, _number), do: {:error, :not_used}
  end

  # Two accepted offers shared one message; the first progress update erased
  # the other Start task button (2026-10-29). Each offer owns its message for
  # its whole lifetime, including a lost post response and a duplicate click.
  test "starting one of two offers preserves the other offer and its own task" do
    claim = claim_episode!()
    assert KnowledgeSnapshot.expose(claim, []) == :ok

    offers =
      for title <- ["Fix parser retries", "Fix severity parsing"] do
        assert {:ok, offer} =
                 Records.create(
                   Records.token(claim.turn),
                   String.replace(title, " ", "-"),
                   "task_offer",
                   TaskOffer.payload(%{"title" => title})
                 )

        offer
      end

    reply = task_offer_reply(hd(offers).ref) |> Jason.decode!()
    reply = put_in(reply, ["outcome", "record_refs"], Enum.map(offers, & &1.ref))
    {:ok, work_api} = FakeWorkCoopAPI.start_link([Jason.encode!(reply)])
    assert {:ok, _accepted} = Executor.run(claim, executor_options(work_api))
    {:ok, slack_api} = FakeSlackAPI.start_link(render: true)
    assert {:ok, {:delivered, :message, _ref}} = deliver_once(adapters!(slack_api))

    refute Jason.encode!(hd(FakeSlackAPI.state(slack_api).posts).document) =~
             "ryker_start_engineering_task"

    for _offer <- offers do
      assert {:ok, {:created, _ref}} = TaskCardWorker.run_once(card_options(slack_api))
    end

    # Native chat.update had already tagged the shared reply with this card's
    # old entity ref. Repair must never rediscover it as the independent message.
    pending = Repo.get_by!(TaskCard, record_id: hd(offers).id)

    Agent.update(slack_api, fn state ->
      %{
        state
        | messages:
            Map.put(state.messages, {"C456", "1788268000.000100", pending.ref}, "1.000001")
      }
    end)

    # Slack accepted the first post but its response was lost. The other
    # offer still posts while that card waits, and the retry finds its copy.
    Agent.update(slack_api, &%{&1 | lose: [:post_message]})
    assert {:ok, {:deferred, lost_ref}} = TaskCardWorker.run_once(card_options(slack_api))
    assert {:ok, {:updated, _ref}} = TaskCardWorker.run_once(card_options(slack_api))
    lost_card = Repo.get_by!(TaskCard, ref: lost_ref)

    Repo.update_all(from(card in TaskCard, where: card.id == ^lost_card.id),
      set: [next_attempt_at: DateTime.add(Repo.now!(), -1, :second)]
    )

    assert {:ok, {:updated, ^lost_ref}} = TaskCardWorker.run_once(card_options(slack_api))
    assert length(FakeSlackAPI.state(slack_api).posts) == 3

    [first, second] =
      Enum.map(offers, &Repo.get_by!(TaskCard, record_id: &1.id))

    assert first.message_ref != second.message_ref
    assert first.message_ref != "1.000001"
    assert second.message_ref != "1.000001"

    [first_offer, second_offer] = offers

    sibling_updates =
      Enum.count(FakeSlackAPI.state(slack_api).updates, &(&1.message_ref == second.message_ref))

    first_click = task_interaction("U123", first_offer.ref)
    first_click = put_in(first_click, ["payload", "container", "message_ts"], first.message_ref)

    assert Gateway.handle_envelope(first_click, gateway_settings()) ==
             {:ack, {:interaction, :confirmed}}

    assert Gateway.handle_envelope(first_click, gateway_settings()) ==
             {:ack, {:interaction, :duplicate}}

    refresh_card!(first, slack_api)

    state = FakeSlackAPI.state(slack_api)

    assert Enum.any?(state.posts, fn post ->
             post.message_ref == second.message_ref and
               Jason.encode!(post.document) =~ second_offer.ref
           end)

    assert Enum.count(state.updates, &(&1.message_ref == second.message_ref)) == sibling_updates
    assert Repo.get!(Record, second_offer.id).status == :open
    assert {:ok, sibling_projection} = TaskCardProjection.build(second)
    assert {:ok, sibling_payload} = Renderer.render(sibling_projection.document)
    assert Jason.encode!(sibling_payload) =~ "ryker_start_engineering_task"

    assert length(
             Repo.all(from(card in TaskCard, where: card.record_id in ^Enum.map(offers, & &1.id)))
           ) == 2

    crossed = task_interaction("U123", second_offer.ref)
    crossed = put_in(crossed, ["payload", "container", "message_ts"], first.message_ref)

    assert Gateway.handle_envelope(crossed, gateway_settings()) ==
             {:ack, {:interaction, :invalid}}

    second_click = put_in(crossed, ["payload", "container", "message_ts"], second.message_ref)

    assert Gateway.handle_envelope(second_click, gateway_settings()) ==
             {:ack, {:interaction, :confirmed}}

    assert Repo.get!(Record, first_offer.id).confirmed_episode_id !=
             Repo.get!(Record, second_offer.id).confirmed_episode_id
  end

  test "a confirmed Slack task checks readiness automatically and repairs GitHub review in the same session" do
    claim = claim_episode!()
    # Structural records are installed before the fake provider runs; initialize
    # their empty external-source custody at the real pre-disclosure boundary.
    assert KnowledgeSnapshot.expose(claim, []) == :ok

    assert {:ok, offer} =
             Records.create(
               Records.token(claim.turn),
               "parser-task",
               "task_offer",
               TaskOffer.payload(%{
                 "authority_limits" => ["Only change parser-owned files."],
                 "instruction_ref" => "slack-message:task-e2e",
                 "kind" => "engineering",
                 "prompt" => "Fix parser retry handling and run focused tests.",
                 "repository" => "ryker",
                 "source_refs" => ["slack-message:task-e2e"],
                 "success_checks" => ["The parser retry regression passes."],
                 "title" => "Fix parser retries"
               })
             )

    {:ok, work_api} = FakeWorkCoopAPI.start_link([task_offer_reply(offer.ref)])
    assert {:ok, accepted} = Executor.run(claim, executor_options(work_api))
    assert accepted.turn.status == :delivery_pending

    {:ok, slack_api} =
      FakeSlackAPI.start_link(
        observer: self(),
        render: true,
        message_ref: &("1788268001." <> String.pad_leading(Integer.to_string(&1 + 199), 6, "0"))
      )

    adapters = adapters!(slack_api)

    assert {:ok, {:delivered, :message, delivery_ref}} = deliver_once(adapters)

    assert_receive {
      :slack_posted,
      "C456",
      "1788268000.000100",
      offer_document,
      ^delivery_ref,
      "1788268001.000200"
    }

    refute Jason.encode!(offer_document) =~ "ryker_start_engineering_task"
    assert {:ok, {:created, card_ref}} = TaskCardWorker.run_once(card_options(slack_api))
    assert {:ok, {:updated, ^card_ref}} = TaskCardWorker.run_once(card_options(slack_api))

    card_delivery_ref = TaskCard.delivery_ref(Repo.get_by!(TaskCard, ref: card_ref))

    assert_receive {:slack_posted, "C456", "1788268000.000100", independent_offer,
                    ^card_delivery_ref, "1788268001.000201"}

    rendered_offer = Jason.encode!(independent_offer)
    assert rendered_offer =~ "ryker_start_engineering_task"
    assert rendered_offer =~ offer.ref
    assert rendered_offer =~ "Fix parser retries"
    assert rendered_offer =~ "ryker"

    assert Gateway.handle_envelope(
             task_interaction("U-NOT-A-MEMBER", offer.ref),
             gateway_settings()
           ) == {:ack, {:interaction, :denied}}

    assert Gateway.handle_envelope(task_interaction("U123", offer.ref), gateway_settings()) ==
             {:ack, {:interaction, :confirmed}}

    confirmed = Repo.get!(Record, offer.id)
    assert confirmed.status == :confirmed
    assert confirmed.confirmed_by_actor_ref == "slack:user:U123"
    assert confirmed.confirmation_ref == "interaction:task-e2e"

    assert task_episode = Ryker.Inspectors.episode("task-offer:#{offer.ref}")
    assert task_episode.id == confirmed.confirmed_episode_id
    assert task_episode.linked_episode_id == claim.episode.id
    assert task_episode.destination_transport == "slack"
    assert task_episode.destination_conversation_ref == "slack:T123:C456"
    assert task_episode.destination_thread_ref == "1788268000.000100"

    task_session = Repo.get_by!(Session, episode_id: task_episode.id)
    assert task_session.policy == "ryker-contributor"
    assert task_session.policy_digest == @write_policy_digest
    assert task_session.repository_ref == "ryker"
    # The task keeps the environment of the conversation it was confirmed in.
    assert task_session.environment_ref == "production"

    assert task_session.workspace_task == %{
             "authority_limits" => ["Only change parser-owned files."],
             "instruction_ref" => "slack-message:task-e2e",
             "offer_ref" => offer.ref,
             "prompt" => "Fix parser retry handling and run focused tests.",
             "source_refs" => ["slack-message:task-e2e"],
             "success_checks" => ["The parser retry regression passes."],
             "title" => "Fix parser retries"
           }

    assert {:ok, task_claim} = Custody.claim_next("task-e2e-child-work", 60, :work)
    assert task_claim.episode.id == task_episode.id
    assert task_claim.session.id == task_session.id
    assert task_claim.session.policy == "ryker-contributor"
    assert KnowledgeSnapshot.expose(task_claim, []) == :ok

    assert {:ok, {:updated, ^card_ref}} = TaskCardWorker.run_once(card_options(slack_api))

    assert_receive {
      :slack_updated,
      "C456",
      "1788268001.000201",
      updated_document,
      ^card_delivery_ref
    }

    updated_json = Jason.encode!(updated_document)
    assert updated_json =~ "Fix parser retries"
    assert updated_json =~ "ryker_stop_work"

    card = Repo.get_by!(TaskCard, ref: card_ref)
    assert {:ok, projection} = TaskCardProjection.build(card)
    task_card = projection.document["task_card"]
    assert task_card["status"] == "working"
    assert task_card["title"] == "Fix parser retries"
    assert task_card["repository"] == "ryker"
    assert "stop" in task_card["controls"]

    assert %TaskCard{
             episode_id: task_episode_id,
             message_ref: "1788268001.000201",
             thread_ref: "1788268000.000100"
           } = card

    assert task_episode_id == task_episode.id
    assert length(FakeSlackAPI.state(slack_api).posts) == 2
    assert length(FakeSlackAPI.state(slack_api).updates) == 1

    # A subtask must refresh the original card while the model turn is still
    # pending, without waiting for final delivery or posting another message.
    [retained_goal | _] = @retained["portal_goals"]["goals"]

    goal =
      retained_goal
      |> Map.take(~w(id requested_outcome completion_contract))
      |> Map.merge(%{
        "authority" => "read_only",
        "kind" => "check",
        "required" => false,
        "stage" => "implementation"
      })

    assert {:ok, _} = Records.create(Records.token(task_claim.turn), "live-goal", "goal", goal)

    for state <- ["working", "completed"] do
      assert {:ok, _} =
               Records.create(
                 Records.token(task_claim.turn),
                 "live-goal-#{state}",
                 "goal_state",
                 %{"goal_id" => goal["id"], "state" => state}
               )

      refresh_card!(card, slack_api)
      assert_receive {:slack_updated, "C456", "1788268001.000201", live_card, ^card_delivery_ref}
      rendered = Jason.encode!(live_card)

      # The worker has not bound its Coop session yet, so Workspace setup is the
      # stage waiting; the plan still counts its own subtask truthfully.
      assert rendered =~ "*◷ Workspace setup* · waiting for a worker"

      if state == "completed",
        do: assert(rendered =~ "✓ Implementation · 1/1 subtasks"),
        else: assert(rendered =~ "▸ Implementation · 0/1 subtasks")

      assert length(FakeSlackAPI.state(slack_api).posts) == 2
    end

    refresh_card!(card, slack_api)
    assert length(FakeSlackAPI.state(slack_api).updates) == 3

    {:ok, task_api} =
      FakeWorkCoopAPI.start_link([writable_task_reply()],
        workspace_task: native_task_binding(task_session),
        changes: [FakeWorkCoopAPI.initial_changes(), workspace_changes()]
      )

    FakeWorkCoopAPI.update(task_api, fn state ->
      state
      |> put_in([:session, "id"], "remote_task_work")
      |> put_in([:session, "policy_digest"], @write_policy_digest)
    end)

    assert {:ok, %{status: :accepted, turn: %{status: :settled}} = task_accepted} =
             Executor.run(task_claim, executor_options(task_api))

    # Confirmed coding tasks stalled behind another readiness permission click.
    # Queue the trusted check atomically with acceptance, before Slack delivery
    # or retention can close the completed session. This is not a publish grant.
    ready_offer =
      Repo.get_by!(Record,
        episode_id: task_episode.id,
        turn_id: task_accepted.turn.id,
        kind: "publication_offer",
        operation_id: "host:publication:ready"
      )

    automatic_review = Repo.get_by(Publication, record_id: ready_offer.id)

    assert match?(%Publication{status: :review_pending}, automatic_review),
           "a confirmed task must queue readiness without another user interaction"

    assert automatic_review.episode_id == task_episode.id
    assert automatic_review.session_id == task_session.id
    assert automatic_review.repository == task_session.repository_ref
    assert automatic_review.review_requested_by_actor_ref == confirmed.confirmed_by_actor_ref

    assert automatic_review.offer_message_ref == task_episode.destination_thread_ref

    assert automatic_review.approval_ref == nil

    assert {:ok, _duplicate} =
             Custody.accept_result(
               task_episode.id,
               task_episode.key,
               task_claim.turn.turn_ref,
               task_claim.lease_ref,
               task_accepted.turn.candidate_sha256,
               task_accepted.turn.candidate_attempt,
               task_accepted.turn.validation_receipt
             )

    assert [same_review] = Repo.all(from(p in Publication, where: p.record_id == ^ready_offer.id))
    assert same_review.id == automatic_review.id

    assert deliver_once(adapters) == {:ok, :idle}
    assert task_accepted.turn.delivery_document == nil

    Repo.update_all(from(saved in TaskCard, where: saved.id == ^card.id),
      set: [card_checked_at: nil]
    )

    assert {:ok, {:updated, ^card_ref}} = TaskCardWorker.run_once(card_options(slack_api))

    card = Repo.get!(TaskCard, card.id)
    assert {:ok, ready_projection} = TaskCardProjection.build(card)
    ready_card = ready_projection.document["task_card"]
    assert ready_card["status"] == "reviewing"

    # The session is bound and the model result accepted, so the earlier stages
    # keep their completed disposition while the host review runs.
    assert Enum.map(ready_card["stages"], &{&1["stage"], &1["state"]}) == [
             {"workspace_setup", "completed"},
             {"planning", "completed"},
             {"implementation", "completed"},
             {"self_review", "running"},
             {"draft_pr", "pending"},
             {"ci", "pending"},
             {"review_and_merge", "pending"}
           ]

    assert ready_card["publication"]["publication_ref"] == automatic_review.ref
    # While the check runs the change can only be dropped.
    assert ready_card["publication"]["controls"] == ["discard"]

    publication = Repo.get!(Publication, automatic_review.id)
    assert publication.episode_id == task_episode.id
    assert publication.repository == "ryker"
    assert publication.status == :review_pending

    task_session = Repo.get!(Session, task_session.id)
    review = review_document(task_session)

    {:ok, publication_coop} =
      Agent.start_link(fn ->
        %{
          review: review,
          review_calls: [],
          # Publication must review the real task session too. Reconstructing a
          # host-only ref here hid a readiness rejection for every engineering task.
          session:
            Map.merge(FakeWorkCoopAPI.state(task_api).session, %{
              "revision" => 7,
              "state" => "open"
            })
        }
      end)

    {:ok, draft_publisher} = Agent.start_link(fn -> %{requests: []} end)

    publication_options =
      publication_options(publication_coop, draft_publisher, adapters)

    assert {:ok, {:executed, %{phase: :reviewed}}} =
             Dispatcher.run_once(publication_options)

    assert {:ok, {:executed, %{phase: :delivered}}} =
             Dispatcher.run_once(publication_options)

    # The confirmed task named this repository and this scope, so its reviewed
    # candidate becomes a draft on the grant already given. Nobody is asked to
    # press a button that could not change the candidate, the repository or the
    # scope, and the card offers no publication click to press.
    authorized = Repo.get!(Publication, publication.id)
    assert authorized.status == :publish_pending
    assert authorized.approval_ref == "host:publication:draft:#{authorized.id}"
    assert authorized.approved_by_actor_ref == confirmed.confirmed_by_actor_ref
    assert authorized.approved_at

    card = refresh_card!(card, slack_api)
    assert {:ok, reviewed_projection} = TaskCardProjection.build(card)
    reviewed_card = reviewed_projection.document["task_card"]
    assert reviewed_card["status"] == "reviewing"
    assert reviewed_card["publication"]["controls"] == []

    assert {:ok, reviewed_rendered} = Renderer.render(reviewed_projection.document)
    reviewed_blocks = Jason.encode!(reviewed_rendered)
    refute reviewed_blocks =~ "ryker_task_publish"
    refute reviewed_blocks =~ "Readiness review complete"

    assert {:ok, {:executed, %{phase: :published}}} =
             Dispatcher.run_once(publication_options)

    assert {:ok, {:executed, %{phase: :delivered}}} =
             Dispatcher.run_once(publication_options)

    published = Repo.get!(Publication, publication.id)
    assert published.status == :published
    assert published.pull_request_url == "https://github.com/acme/ryker/pull/91"
    assert published.publication_receipt["candidate_tree"] == review["candidate_tree"]

    card = refresh_card!(card, slack_api)
    assert {:ok, published_projection} = TaskCardProjection.build(card)
    published_card = published_projection.document["task_card"]
    assert published_card["status"] == "published"
    assert published_card["publication"]["pull_request_number"] == 91

    assert [request] = Agent.get(draft_publisher, & &1.requests)
    assert request["candidate_head"] == review["candidate_head"]
    assert request["candidate_tree"] == review["candidate_tree"]
    assert request["pull_request_number"] == 0
    refute Map.has_key?(request, "patch")

    PublicationFixture.answer_publication!(writable_task_reply())
    assert {:ok, {:delivered, :message, _published_reply}} = deliver_once(adapters)

    response =
      github_review_post(
        published.pull_request_number,
        "Please cover the nil retry state before merge."
      )

    assert response.status == 202

    assert %{"publication_event_ref" => event_ref, "status" => "recorded"} =
             Jason.decode!(response.resp_body)

    assert %LifecycleEvent{
             episode_id: lifecycle_episode_id,
             publication_id: lifecycle_publication_id,
             wakeup_state: :pending
           } = Repo.get_by!(LifecycleEvent, ref: event_ref)

    assert lifecycle_episode_id == task_episode.id
    assert lifecycle_publication_id == published.id

    assert {:ok, {:executed, %{phase: :delivery}}} =
             FollowupDispatcher.run_once(
               executor_options: [
                 adapters: adapters,
                 api: FollowupStatusAPI,
                 client: :not_used
               ],
               interval_seconds: 120,
               lease_seconds: 60,
               retry_base_seconds: 1,
               retry_max_seconds: 60,
               worker_ref: "task-e2e-github-review-followup"
             )

    # The task's card shows the task continuing, so the review feedback is
    # settled on the card and nothing is posted under it: each GitHub event
    # had posted the same notice, four in a row on 2026-09-28.
    refute_post_containing("GitHub review feedback arrived")

    assert Repo.get_by!(LifecycleEvent, ref: event_ref).delivery_receipt["message_ref"] ==
             card.message_ref

    assert resumed = Ryker.Inspectors.episode(task_episode.key)
    assert resumed.id == task_episode.id
    assert resumed.state == :working
    assert resumed.destination_transport == "slack"
    assert resumed.destination_conversation_ref == "slack:T123:C456"
    assert resumed.destination_thread_ref == "1788268000.000100"

    assert {:ok, correction_claim} =
             Custody.claim_next("task-e2e-github-review-work", 60, :work)

    assert correction_claim.episode.id == task_episode.id
    assert correction_claim.session.id == task_session.id

    {:ok, correction_api} =
      FakeWorkCoopAPI.start_link([review_feedback_reply()],
        workspace_task: native_task_binding(task_session),
        changes: [workspace_changes()]
      )

    FakeWorkCoopAPI.update(correction_api, fn state ->
      # Resume the session returned by task creation, including its stable task
      # ref. Rebuilding it from the host's external ref creates a different authority.
      remote_session =
        Map.merge(FakeWorkCoopAPI.state(task_api).session, %{
          "revision" => 9,
          "state" => "open"
        })

      %{state | session: remote_session, submit_count: 1, turn: nil}
    end)

    assert {:ok, correction_submission} = Inspectors.submission(correction_claim)

    assert {:ok, correction_turn} =
             Custody.freeze_submission(
               correction_claim.episode.id,
               correction_claim.turn.turn_ref,
               correction_claim.lease_ref,
               correction_submission
             )

    correction_claim = %{correction_claim | turn: correction_turn}

    assert {:ok, correction_execution} =
             Executor.run(correction_claim, executor_options(correction_api))

    assert correction_execution.turn.status == :settled
    assert correction_execution.turn.session_id == task_session.id
    assert Repo.aggregate(from(s in Session, where: s.execution_kind == :work), :count, :id) == 2

    assert [current_review] =
             correction_execution.turn.submission["context"]["current_inputs"]["items"]

    assert current_review["content"]["content"]["event_name"] ==
             "pull_request_review_comment"

    assert current_review["content"]["content"]["payload"]["comment"]["body"] ==
             "Please cover the nil retry state before merge."

    assert deliver_once(adapters) == {:ok, :idle}
    assert correction_execution.turn.delivery_document == nil
    refute_post_containing("Covered the nil retry state")

    # A completed correction must not mint another Publication and replace the
    # existing PR link with a fresh Create draft PR control. It re-arms the
    # publication this task already owns, so the corrected candidate runs its
    # checks again and lands on the pull request that is already open. Before
    # this, readiness refused the second publication outright: the correction
    # never reached the PR and the operator had to retype the whole task.
    assert [same_publication] =
             Repo.all(from(p in Publication, where: p.episode_id == ^task_episode.id))

    assert same_publication.id == publication.id
    assert same_publication.status == :review_pending
    assert same_publication.review_generation == published.review_generation + 1
    assert same_publication.pull_request_number == 91
    assert same_publication.pull_request_url == published.pull_request_url
    assert same_publication.branch_ref == published.branch_ref
    assert is_nil(same_publication.approval_ref)
    assert {:ok, after_correction} = TaskCardProjection.build(Repo.get!(TaskCard, card.id))

    assert after_correction.document["task_card"]["publication"]["pull_request_url"] ==
             same_publication.pull_request_url

    for phase <- [:reviewed, :delivered, :published, :delivered] do
      assert {:ok, {:executed, %{phase: ^phase}}} = Dispatcher.run_once(publication_options)
    end

    updated = Repo.get!(Publication, publication.id)
    assert updated.status == :published
    assert updated.pull_request_url == "https://github.com/acme/ryker/pull/91"

    # The correction is answered where the review asked for it, in the review
    # comment's own thread on GitHub, not in the task's Slack thread (Andrew,
    # 2026-09-28).
    final_answer = PublicationFixture.answer_publication!(review_feedback_reply())

    {:ok, github} =
      GitHubRequester.start([
        {:ok, %{body: [], headers: [], status: 200}},
        {:ok, %{body: %{"id" => 9_300}, headers: [], status: 201}}
      ])

    assert {:ok, {:delivered, :message, final_delivery_ref}} =
             deliver_once(adapters_with_github!(slack_api, github))

    assert [
             {:get, "/repos/acme/ryker/pulls/91/comments?per_page=100&page=1", nil, _},
             {:post, "/repos/acme/ryker/pulls/91/comments/9000/replies", %{"body" => reply_body},
              _}
           ] = GitHubRequester.requests(github)

    assert reply_body =~ "Covered the nil retry state and updated the published review branch."
    refute reply_body =~ "task card"
    refute reply_body =~ "prepared the change"
    refute_post_containing("Covered the nil retry state")

    assert %Turn{status: :settled, external_receipt: final_receipt} =
             Repo.get!(Turn, final_answer.turn.id)

    assert final_receipt["transport"] == "github"
    assert final_receipt["thread_ref"] == "github:task-e2e:pull:91:review-thread:9000"
    assert final_receipt["delivery_ref"] == final_delivery_ref

    assert [_first_review, corrected_review] =
             Agent.get(publication_coop, & &1.review_calls)

    assert {"ryker:publication:review:#{publication.id}:g2", 7} == corrected_review

    # The corrected candidate is handed to the publisher with the pull request
    # this publication already owns, so the recorded client updates PR 91
    # instead of opening a second draft for the same task.
    assert [_first_request, corrected_request] = Agent.get(draft_publisher, & &1.requests)
    assert corrected_request["expected_head"] == published.commit_sha
    assert updated.commit_sha == corrected_request["candidate_head"]
    assert corrected_request["pull_request_number"] == 91
    assert "refs/heads/" <> corrected_request["branch"] == published.branch_ref

    assert [one_publication] =
             Repo.all(from(p in Publication, where: p.episode_id == ^task_episode.id))

    assert one_publication.id == publication.id
  end

  defp claim_episode! do
    episode_id = Ecto.UUID.generate()

    assert {:ok, _transition} =
             Episodes.apply(
               EpisodeFixtures.admit_input(%{
                 destination: %{
                   conversation_ref: "slack:T123:C456",
                   thread_ref: "1788268000.000100",
                   transport: "slack"
                 },
                 episode_id: episode_id,
                 episode_key: "task-e2e:#{episode_id}",
                 native_input_id: "slack-message:task-e2e",
                 occurred_at: @now,
                 payload: %{"text" => "Please propose a task to fix parser retries."},
                 turn_ref: "turn:task-e2e:#{episode_id}"
               })
             )

    assert {:ok, _session} =
             WorkSessions.pin_episode(episode_id, "conversation-read-only", @read_policy_digest)

    assert {:ok, claim} = Custody.claim_next("task-e2e-parent-work", 60, :work)
    claim
  end

  defp task_interaction(actor_ref, offer_ref) do
    %{
      "envelope_id" => "task-e2e",
      "payload" => %{
        "actions" => [
          %{
            "action_id" => "ryker_start_engineering_task",
            "type" => "button",
            "value" => offer_ref
          }
        ],
        "container" => %{
          "channel_id" => "C456",
          "is_ephemeral" => false,
          "message_ts" => "1788268001.000201",
          "thread_ts" => "1788268000.000100",
          "type" => "message"
        },
        "team" => %{"id" => "T123"},
        "type" => "block_actions",
        "user" => %{"id" => actor_ref}
      },
      "type" => "interactive"
    }
  end

  defp gateway_settings do
    %{
      client: :directory,
      directory: Directory,
      identity: %{workspace_ref: "T123"},
      interaction_audit: fn _interaction, _outcome -> {:ok, %{}} end,
      interaction_handler: InteractionHandler,
      interaction_options: %{
        client: :directory,
        confirm_task_offer: &TaskOffers.confirm/1,
        directory: Directory,
        operators: chosen_operators(["U123"]),
        approve_task_publication: &WorkControls.approve_publication/1,
        records: Records,
        # The channel works in the production environment, which changes ryker.
        conversation_environment: fn "T123", "C456" -> "production" end,
        environments: %{
          "production" => %{
            contributor_policies: %{
              "ryker" => %{
                digest: @write_policy_digest,
                environment_ref: "production",
                name: "ryker-contributor",
                repository_context: %{
                  "context_ref" => "production",
                  "parallel_goal_limit" => 3,
                  "primary_repository" => "ryker",
                  "read_only_repositories" => []
                },
                repository_ref: "ryker"
              }
            },
            work_profile: %WorkProfile{
              environment_ref: "production",
              parallel_goal_limit: 3,
              policy: "conversation-read-only",
              policy_digest: @read_policy_digest,
              repository_ref: "ryker"
            }
          }
        }
      }
    }
  end

  defp adapters!(slack_api) do
    assert {:ok, adapters} =
             Adapters.new(%{
               "slack" => %{
                 binding: %{workspaces: %{"T123" => %{api: FakeSlackAPI, client: slack_api}}},
                 message_publisher: Publisher,
                 reaction_publisher: Publisher
               }
             })

    adapters
  end

  defp adapters_with_github!(slack_api, github) do
    assert {:ok, client} =
             GitHubClient.new(
               http: github,
               requester: GitHubRequester,
               ryker_actor_id: github_binding!().ryker_actor_id
             )

    assert {:ok, adapters} =
             Adapters.new(%{
               "github" => %{
                 binding: %{
                   bindings: %{
                     "task-e2e" => %{
                       api: GitHubClient,
                       client: client,
                       repository_full_name: "acme/ryker",
                       repository_id: 99
                     }
                   }
                 },
                 message_publisher: GitHubPublisher,
                 reaction_publisher: GitHubPublisher
               },
               "slack" => %{
                 binding: %{workspaces: %{"T123" => %{api: FakeSlackAPI, client: slack_api}}},
                 message_publisher: Publisher,
                 reaction_publisher: Publisher
               }
             })

    adapters
  end

  defp deliver_once(adapters) do
    DeliveryDispatcher.run_once(
      adapters: adapters,
      kind: :message,
      lease_seconds: 60,
      retry_base_seconds: 1,
      retry_max_seconds: 60,
      worker_ref: "task-e2e-delivery"
    )
  end

  defp publication_options(coop, publisher, adapters) do
    [
      executor_options: [
        adapters: adapters,
        api: PublicationCoop,
        client: {coop, publisher},
        repositories: %{"ryker" => %{base_branch: "main", branch_prefix: "ryker"}}
      ],
      lease_seconds: 60,
      retry_base_seconds: 1,
      retry_max_seconds: 60,
      worker_ref: "task-e2e-publication"
    ]
  end

  defp refresh_card!(card, slack_api) do
    Repo.update_all(from(saved in TaskCard, where: saved.id == ^card.id),
      set: [card_checked_at: nil]
    )

    assert {:ok, {:updated, card_ref}} = TaskCardWorker.run_once(card_options(slack_api))
    assert card_ref == card.ref
    Repo.get!(TaskCard, card.id)
  end

  defp card_options(slack_api) do
    %{
      api: FakeSlackAPI,
      check_interval_seconds: 60,
      client: slack_api,
      interval_ms: 1_000,
      lease_seconds: 60,
      retry_base_seconds: 1,
      worker_ref: "task-e2e-card"
    }
  end

  defp executor_options(api) do
    [
      api: FakeWorkCoopAPI,
      client: api,
      max_block_ms: 1_000,
      max_polls: 20,
      monotonic_ms: fn -> 0 end,
      poll_interval_ms: 0,
      sleep: fn _milliseconds -> :ok end
    ]
  end

  defp task_offer_reply(offer_ref) do
    Jason.encode!(%{
      "decision_reason" => nil,
      "delivery" => "reply",
      "message" => "I prepared a repository-scoped task for your confirmation.",
      "outcome" => %{
        "artifact_refs" => [],
        "record_refs" => [offer_ref],
        "state" => "complete"
      }
    })
  end

  defp writable_task_reply do
    Jason.encode!(%{
      "decision_reason" => nil,
      "delivery" => "reply",
      "message" => "The parser retry fix is committed and ready for review.",
      "outcome" => %{
        "artifact_refs" => [],
        "record_refs" => [],
        "state" => "complete"
      }
    })
  end

  defp review_feedback_reply do
    Jason.encode!(%{
      "decision_reason" => nil,
      "delivery" => "reply",
      "message" => "Covered the nil retry state and updated the published review branch.",
      "outcome" => %{
        "artifact_refs" => [],
        "record_refs" => [],
        "state" => "complete"
      }
    })
  end

  defp github_review_post(pull_request_number, message) do
    payload = %{
      "action" => "created",
      "comment" => %{
        "body" => message,
        "created_at" => DateTime.to_iso8601(@now),
        "id" => 9_003,
        "in_reply_to_id" => 9_000,
        "line" => 17,
        "path" => "lib/parser.ex",
        "updated_at" => DateTime.to_iso8601(@now)
      },
      "installation" => %{"id" => 41},
      "pull_request" => %{"number" => pull_request_number},
      "repository" => %{"full_name" => "acme/ryker", "id" => 99},
      "sender" => %{"id" => 7, "login" => "octocat", "type" => "User"}
    }

    body = Jason.encode!(payload)

    conn(:post, "/v1/github", body)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-github-delivery", "task-e2e-review-feedback")
    |> put_req_header("x-github-event", "pull_request_review_comment")
    |> put_req_header("x-hub-signature-256", Auth.signature(@github_secret, body))
    |> Router.call(
      Router.init(
        bindings: %{"task-e2e" => github_binding!()},
        bot_login: "ryker-test",
        repository_access: fn _binding, _payload -> :ok end,
        secret: Ryker.Secret.new(@github_secret)
      )
    )
  end

  defp github_binding! do
    assert {:ok, binding} =
             Binding.new(%{
               installation_id: 41,
               name: "task-e2e",
               repository_full_name: "acme/ryker",
               repository_id: 99,
               ryker_actor_id: 99
             })

    binding
  end

  # Without taking anything from the mailbox: no post so far says `text`.
  defp refute_post_containing(text) do
    {:messages, messages} = Process.info(self(), :messages)

    refute Enum.any?(messages, fn
             {:slack_posted, _channel, _thread, document, _delivery_ref, _message_ref} ->
               Jason.encode!(document) =~ text

             _other ->
               false
           end),
           "a Slack post said #{inspect(text)}"
  end

  defp native_task_binding(session) do
    %{
      "offer_ref" => session.workspace_task["offer_ref"],
      "id" => "task-binding-e2e",
      "queue_id" => "queue-e2e",
      "task_id" => "task-e2e",
      "draft_sha256" => String.duplicate("d", 64)
    }
  end

  defp workspace_changes do
    %{
      "base_commit" => "base-commit",
      "committed" => [%{"path" => "lib/parser.ex", "status" => "modified"}],
      "conflicts" => [],
      "fork_head" => "task-commit",
      "fork_tree" => "task-tree",
      "parent_head" => "base-commit",
      "parent_divergence" => %{
        "ahead" => 1,
        "base_to_fork" => 1,
        "base_to_parent" => 0,
        "behind" => 0,
        "diverged" => false
      },
      "patch_bytes" => 0,
      "patch_has_more" => false,
      "patch_next_offset" => 0,
      "patch_offset" => 0,
      "staged" => [],
      "truncated" => false,
      "unstaged" => [],
      "untracked" => []
    }
  end

  defp review_document(session) do
    %{
      "candidate_head" => String.duplicate("6", 40),
      "candidate_tree" => String.duplicate("7", 40),
      "creation_base" => String.duplicate("1", 40),
      "gate" => "passed",
      "not_publishable_reasons" => [],
      "operation_id" => "operation:review:#{session.id}",
      "parent_head" => String.duplicate("5", 40),
      "parent_tree" => String.duplicate("4", 40),
      "candidate_retained" => true,
      "patch_truncated" => false,
      "job_digest" => session.worker_job_digest,
      "policy_findings" => [],
      "publishable" => true,
      "pull_request" => nil,
      "rebase" => "clean",
      "session_id" => session.coop_session_id,
      "session_revision" => 7,
      "source_head" => String.duplicate("2", 40),
      "source_tree" => String.duplicate("3", 40)
    }
  end

  # The people chosen to manage Ryker, with the workspace's admins left out.
  defp chosen_operators(people),
    do: Operators.new(people, false, "T123")
end
