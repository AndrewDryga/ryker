defmodule Ryker.Admission.ClarificationTest do
  use Ryker.DataCase, async: false
  import Phoenix.LiveViewTest
  alias Ryker.Admission
  alias Ryker.Admission.Decision
  alias Ryker.ControlPlane
  alias Ryker.Delivery
  alias Ryker.Episodes
  alias Ryker.Ingress
  alias Ryker.Repo
  alias Ryker.Slack
  alias Ryker.Work
  alias __MODULE__.{QuestionReader, UncalledPublisher}

  @moduletag isolation: "REPEATABLE READ"

  test "routing retries an undeliverable question on the same Slack request" do
    # The operator retried the reminder after the first fix. Routing got the
    # cadence right, but the question still disappeared before Slack saw it.
    at = DateTime.add(Repo.now!(), -30)
    prior = input!("Check the deployment", at: at)

    assert {:ok, previous} =
             Admission.commit(
               context!(prior),
               decision!("reply", nil, "unrelated"),
               "reply:#{prior.id}"
             )

    edit =
      input!("Deployment status changed",
        message: prior.source_item_ref,
        event_kind: :edit,
        revision: 2,
        at: DateTime.add(at, 1)
      )

    assert {:ok, _} =
             Admission.commit(
               context!(edit),
               decision!("ignore", nil, "unrelated"),
               "ignore:#{edit.id}"
             )

    entry =
      input!(
        "Check every open PR in our repos. Remind the owner if it has been open more than 10 days. Send only one reminder per PR."
      )

    question = "Should I check once, or keep checking for PRs that reach 10 days?"
    decision = decision!("ask", nil, "unrelated", [question])
    context = context!(entry)

    assert Enum.any?(context.candidates, &(&1.episode.id == previous.episode.id))
    assert is_nil(context.source_dependencies)

    input_ref = Ingress.Inbox.ref(entry)

    assert {:ok,
            {:deferred, ^input_ref,
             {:admission_rejected,
              {:clarification_context_unavailable, :source_receipts_unavailable}}}} =
             dispatch(decision)

    assert {:ok, %{status: :pending, episode_id: nil} = deferred} = Ingress.Inbox.fetch(input_ref)
    assert {:ok, nil} == Delivery.RoutingResponseCustody.claim_next("unsendable-question", 60)

    assert {:ok, {:decided, %{result: recovered}}} =
             dispatch(decision, fn -> deferred.next_attempt_at end)

    assert recovered.episode.id == entry.id
    assert recovered.episode.state == :waiting_for_input
    assert recovered.entry.admission_context["candidates"] == []

    {:ok, slack} =
      Ryker.TestSupport.FakeSlackAPI.start_link(
        message_ref: fn _ -> slack_timestamp(Repo.now!()) end
      )

    options = [
      kind: :routing,
      worker_ref: "recovered-question",
      adapters: %{
        "slack" => %{
          binding: %{
            workspaces: %{"TCLARIFY" => %{api: Ryker.TestSupport.FakeSlackAPI, client: slack}}
          },
          message_publisher: Slack.Publisher
        }
      }
    ]

    assert {:ok, {:delivered, :routing, _}} = Delivery.Dispatcher.run_once(options)
    assert {:ok, :idle} == Delivery.Dispatcher.run_once(options)

    assert [%{document: %{"message" => ^question}, thread: thread}] =
             Ryker.TestSupport.FakeSlackAPI.state(slack).posts

    assert thread == entry.destination_thread_ref
  end

  # Older versions threaded a DM question. The reply's saved thread stays authoritative.
  test "a reply in an earlier DM question's saved thread resumes that question" do
    entry = input!("Check the deployment", channel: "DCLARIFY")

    decision = %{
      decision!("ask", nil, "unrelated", ["Which deployment?"])
      | reply_placement: "thread"
    }

    assert {:ok, result} = Admission.commit(context!(entry), decision, "ask:#{entry.id}")
    delivered = deliver!()
    assert delivered.thread_ref == entry.source_item_ref

    result.entry
    |> Ingress.Inbox.Entry.Changeset.decide(
      %{decision | reply_placement: nil},
      result.entry.decision_ref,
      result.episode.id
    )
    |> Repo.update!()

    in_thread =
      input!("The last one",
        channel: "DCLARIFY",
        thread: delivered.thread_ref,
        at: DateTime.add(Repo.now!(), 2)
      )

    inline = input!("The other one", channel: "DCLARIFY", at: DateTime.add(Repo.now!(), 3))

    assert Admission.Clarifications.resumable?(result.episode, context!(in_thread).input)
    refute Admission.Clarifications.resumable?(result.episode, context!(inline).input)
  end

  test "a still-open candidate with expired source receipts stays out of routing" do
    # An authority check can still find the old request. Its retained words
    # have expired and must not enter today's clarification or its retry.
    Ryker.Config.put_override(:retention, %{conversation_memory_seconds: 3600})
    prior = input!("Check the previous deployment", at: DateTime.add(Repo.now!(), -30))

    assert {:ok, previous} =
             Admission.commit(
               context!(prior),
               decision!("reply", nil, "unrelated"),
               "reply:#{prior.id}"
             )

    Repo.query!(
      "UPDATE conversation_observations SET updated_at = $1 WHERE source_input_id = $2",
      [
        ~U[2020-01-01 00:00:00.000000Z],
        Ecto.UUID.dump!(prior.id)
      ]
    )

    entry = input!("Check our open pull requests")
    context = context!(entry)

    refute Enum.any?(context.candidates, &(&1.episode.id == previous.episode.id))
    assert [_ | _] = context.source_dependencies
  end

  test "an unrelated candidate without a source receipt cannot swallow a Slack question" do
    # A repository-wide PR reminder reached the input wait, then was stopped
    # before Slack received anything. One such failure loses the whole request.
    prior_at = DateTime.add(Repo.now!(), -30)
    entry = input!("Check every open PR in our repos and remind the owner after 10 days.")

    assert {:ok, prior} =
             Ingress.Input.new(%{
               actor: %{kind: :system, ref: "event-wait-poll_fallback"},
               content: %{"kind" => "poll_fallback_due"},
               destination: %{
                 conversation_ref: entry.destination_conversation_ref,
                 thread_ref: slack_timestamp(prior_at),
                 transport: "slack"
               },
               event_kind: :event,
               event_ref: "test-poll-fallback",
               native_input_id: "test-poll-fallback",
               occurred_at: prior_at,
               occurred_at_source: :ingress,
               revision: 1,
               source: %{kind: "system", ref: "ryker"},
               source_capabilities: %{},
               source_item_ref: nil
             })

    assert {:ok, _} =
             Episodes.apply(%Episodes.Command.AdmitInput{
               actor_ref: Ingress.Input.actor_ref(prior),
               destination: prior.destination,
               episode_id: Repo.generate_id(),
               episode_key: "unrelated-wakeup",
               native_input_id: prior.native_input_id,
               occurred_at: prior.occurred_at,
               payload: Ingress.Input.document(prior),
               revision: prior.revision,
               turn_ref: "turn:unrelated-wakeup"
             })

    question = "Which repository should I use as the working repository for this check?"

    assert {:ok, asked} =
             Admission.commit(
               context!(entry),
               decision!("ask", nil, "unrelated", [question]),
               "ask:#{entry.id}"
             )

    assert asked.episode.state == :waiting_for_input

    {:ok, slack} =
      Ryker.TestSupport.FakeSlackAPI.start_link(
        message_ref: fn _ -> slack_timestamp(Repo.now!()) end
      )

    assert {:ok, {:delivered, :routing, _}} =
             Delivery.Dispatcher.run_once(
               kind: :routing,
               worker_ref: "reminder-question",
               adapters: %{
                 "slack" => %{
                   binding: %{
                     workspaces: %{
                       "TCLARIFY" => %{api: Ryker.TestSupport.FakeSlackAPI, client: slack}
                     }
                   },
                   message_publisher: Slack.Publisher,
                   reaction_publisher: Slack.Publisher
                 }
               }
             )

    assert [%{document: %{"message" => ^question}, thread: thread}] =
             Ryker.TestSupport.FakeSlackAPI.state(slack).posts

    assert thread == entry.destination_thread_ref
    assert Repo.get!(Episodes.Episode, asked.episode.id).state == :waiting_for_input
  end

  # The input is harvested from the 2026-10-25 routing result, with no tenant
  # identity retained. The new ask decision is a proposed contract adapter.
  # The routing result in that review already knew which question
  # to ask. Starting another model to phrase it spent a turn with no discovery.
  test "a routing question waits durably without starting Work and retries send it once" do
    entry = input!("Investigate why this service keeps restarting.")
    context = context!(entry)
    decision = decision!("ask", nil, "unrelated", ["Which service is restarting?"])
    assert {:ok, result} = Admission.commit(context, decision, "clarify:#{entry.id}")
    assert result.episode.state == :waiting_for_input
    assert result.entry.episode_id == result.episode.id
    assert Repo.aggregate(Work.Session, :count) == 0
    assert Repo.aggregate(Work.Turn, :count) == 0

    Repo.insert!(%Admission.Attempt{
      input_id: entry.id,
      generation: 1,
      policy: "routing-test",
      policy_digest: String.duplicate("a", 64),
      phase: "committed",
      response: %{"assistant_message" => Jason.encode!(Decision.document(decision))}
    })

    assert {:ok, timeline} = ControlPlane.ModelRequests.timeline(result.episode.key, %{})
    request = Enum.find(timeline.items, &(&1.kind == :request and &1.phase == :result))
    html = render_component(&ControlPlane.EpisodeRequest.render/1, request: request)
    assert html =~ "Clarification requested"
    assert html =~ "Ask a question before starting work"

    assert html
           |> LazyHTML.from_fragment()
           |> LazyHTML.query(".routing-answers")
           |> LazyHTML.text() =~ "Which service is restarting?"

    assert {:ok, duplicate} = Admission.commit(context, decision, "clarify:#{entry.id}")
    assert duplicate.status == :duplicate
    assert Repo.aggregate(Delivery.RoutingResponse, :count) == 1
    assert {:ok, nil} == Work.Custody.claim_next("clarification-check", 60, :work)
  end

  # The user had already asked Ryker twice before routing mistook this pending
  # conversation for a repository choice. A short answer must also retire the wait.
  test "a conversational retry resumes the original clarification without a repository choice" do
    profile = profile("clarify-env", nil)
    root_at = DateTime.add(Repo.now!(), -20)
    root = slack_timestamp(root_at)

    entry =
      input!("<@UBOT> he told you to write a joke, do your job", thread: root, profile: profile)

    question = "What was the joke request? I can’t see it in the thread."

    assert {:ok, asked} =
             Admission.commit(
               context!(entry),
               decision!("ask", nil, "unrelated", [question]),
               "ask:#{entry.id}"
             )

    delivered = deliver!()

    retry =
      input!("Check again",
        thread: entry.destination_thread_ref,
        at: DateTime.add(delivered.delivered_at, 1),
        profile: profile
      )

    guest_request = %{
      "ts" => slack_timestamp(DateTime.add(root_at, 1)),
      "thread_ts" => root,
      "user" => "UGUEST",
      "text" => "<@UBOT> make a dark joke about github"
    }

    context = context!(retry, source_reader: {QuestionReader, [guest_request]})
    candidate = Enum.find(context.candidates, &(&1.episode.id == asked.episode.id))

    answer = %{
      decision!("continue_episode", candidate.ref, "same_work")
      | work_class: :conversational
    }

    assert context.repository_choices != []
    assert {:ok, {:decided, %{result: resumed}}} = dispatch(answer)
    assert resumed.episode.id == asked.episode.id
    assert resumed.episode.state == :working
    assert resumed.entry.episode_id == asked.episode.id
    assert resumed.entry.decision_document["repository"] == nil

    assert {:ok, claim} = Work.Custody.claim_next("conversational-retry", 60, :work)
    assert claim.session.policy =~ "-conversational"
    assert {:ok, %{submission: submission}} = Work.SubmissionBuilder.prepare(claim)

    assert Enum.any?(
             submission["context"]["conversation_context"]["bundle"]["messages"],
             &(get_in(&1, ["content", "text"]) == guest_request["text"])
           )

    inputs =
      Enum.map(submission["context"]["inputs"]["items"], &get_in(&1, ~w(content content text)))

    assert inputs == [entry.content["text"], retry.content["text"]]

    assert Repo.aggregate(Work.Turn, :count) == 1
    assert Repo.aggregate(Delivery.RoutingResponse, :count) == 1
    assert {:ok, nil} == Work.Custody.claim_next("second-worker", 60, :work)

    later =
      input!("Thanks",
        thread: entry.destination_thread_ref,
        at: DateTime.add(Repo.now!(), 2),
        profile: profile
      )

    refute Enum.any?(context!(later).candidates, &Admission.Clarifications.waiting?(&1.episode))
  end

  test "two frozen conversational follow-ups cannot consume the same clarification twice" do
    entry = input!("<@UBOT> he told you to write a joke, do your job")

    assert {:ok, asked} =
             Admission.commit(
               context!(entry),
               decision!("ask", nil, "unrelated", ["What was the joke request?"]),
               "ask:#{entry.id}"
             )

    delivery = deliver!()

    attempts =
      for offset <- [1, 2] do
        reply =
          input!("Check again",
            thread: entry.destination_thread_ref,
            at: DateTime.add(delivery.delivered_at, offset)
          )

        context = context!(reply)
        candidate = Enum.find(context.candidates, &(&1.episode.id == asked.episode.id))
        decision = decision!("continue_episode", candidate.ref, "same_work")
        {context, %{decision | work_class: :conversational}, "follow-up:#{reply.id}"}
      end

    [{first, answer, first_ref}, {second, stale_answer, second_ref}] = attempts
    assert {:ok, %{episode: %{state: :working}}} = Admission.commit(first, answer, first_ref)

    assert {:error, {:admission_rejected, :context_stale, _, _}} =
             Admission.commit(second, stale_answer, second_ref)

    assert length(Episodes.Origins.for_episode(asked.episode.id)) == 2
  end

  test "a delivered question's answer continues the original request with its original instruction" do
    question = "Should I investigate lantern-api or prism-api?"

    original =
      "Investigate why this service keeps restarting. " <>
        String.duplicate("Preserve existing data. ", 100) <>
        "Do not restart or deploy anything; report the cause only. " <>
        String.duplicate("Use read-only evidence. ", 100)

    entry = input!(original)

    assert {:ok, asked} =
             Admission.commit(
               context!(entry),
               decision!("ask", nil, "unrelated", [question]),
               "ask:#{entry.id}"
             )

    delivered = deliver!()

    answer =
      input!("the second one",
        thread: entry.destination_thread_ref,
        at: DateTime.add(delivered.delivered_at, 1)
      )

    context = context!(answer)
    refute Jason.encode!(context.conversation_context) =~ "Which service is restarting?"
    candidate = Enum.find(context.candidates, &(&1.episode.id == asked.episode.id))
    assert candidate.outcome == "Routing clarification: awaiting the person's answer"
    assert Admission.Candidate.for_model(candidate)["clarification_question"] == question

    assert {:ok, continued} =
             Admission.commit(
               context,
               decision!("continue_episode", candidate.ref, "same_work"),
               "answer:#{answer.id}"
             )

    assert continued.episode.id == asked.episode.id
    assert continued.episode.state == :working
    assert length(Episodes.Origins.for_episode(continued.episode.id)) == 2

    assert {:ok, _session} =
             Ryker.Fixtures.WorkSessions.pin_episode(
               continued.episode.id,
               "work-read-only",
               String.duplicate("a", 64)
             )

    assert {:ok, claim} = Work.Custody.claim_next("clarified-work", 60, :work)
    assert {:ok, %{submission: submission}} = Work.SubmissionBuilder.prepare(claim)
    assert submission["context"]["routing_clarification"]["question"] == question

    assert Ryker.Knowledge.KnowledgeSnapshot.authorize_submission(
             claim.episode,
             claim.session,
             submission
           ) == :ok

    original_input =
      Enum.find(
        submission["context"]["inputs"]["items"],
        &(get_in(&1, ["content", "content", "text"]) == original)
      )

    assert original_input
    assert original_input["source_dependencies"] != nil
    assert original_input["routing_note"]["decision"] == "ask"

    assert Jason.encode!(submission["context"]) =~ "the second one"
  end

  test "the delivery worker retires obsolete questions without crashing" do
    entry = input!("Investigate why this service keeps restarting.")

    assert {:ok, asked} =
             Admission.commit(
               context!(entry),
               decision!("ask", nil, "unrelated", ["Which service is restarting?"]),
               "ask:#{entry.id}"
             )

    assert {:ok, _} =
             Episodes.apply(%Episodes.Command.CancelEpisode{
               cancel_ref: "cancel:#{entry.id}",
               episode_key: asked.episode.key,
               expected_owner: %{kind: asked.episode.owner_kind, ref: asked.episode.owner_ref},
               occurred_at: Repo.now!(),
               reason: "No longer needed."
             })

    state = %{
      poll_interval_ms: 250,
      idle_interval_ms: 60_000,
      kind: :routing,
      dispatcher_options: [
        kind: :routing,
        worker_ref: "cancelled-worker",
        adapters: %{
          "slack" => %{
            binding: nil,
            message_publisher: UncalledPublisher,
            reaction_publisher: UncalledPublisher
          }
        }
      ]
    }

    assert Delivery.Worker.poll(state) == 0
    assert Repo.one!(Delivery.RoutingResponse).status == :cancelled
  end

  test "choosing a repository starts the original instruction once in that checkout through routing" do
    # An untracked quick question left its short answer to start a second task.
    profile = profile("clarify-env", nil)
    entry = input!("Investigate why this service keeps restarting.", profile: profile)
    question = "Should I investigate lantern-api or prism-api?"
    ask = decision!("ask", nil, "unrelated", [question])
    assert {:ok, {:decided, %{result: asked}}} = dispatch(ask)
    assert asked.episode.state == :waiting_for_input
    refute Repo.exists?(Work.Session.Query.latest_of_episode(asked.episode.id))
    chatter = input!("Thanks", thread: entry.destination_thread_ref, profile: profile)
    assert {:ok, {:decided, %{result: quiet}}} = dispatch(decision!("ignore", nil, "unrelated"))
    assert quiet.entry.id == chatter.id
    assert Repo.get!(Episodes.Episode, asked.episode.id).owner_ref == asked.episode.owner_ref

    {:ok, api} =
      Ryker.TestSupport.FakeSlackAPI.start_link(
        message_ref: fn _ -> slack_timestamp(Repo.now!()) end
      )

    options = [
      kind: :routing,
      worker_ref: "repo-question",
      adapters: %{
        "slack" => %{
          binding: %{
            workspaces: %{"TCLARIFY" => %{api: Ryker.TestSupport.FakeSlackAPI, client: api}}
          },
          message_publisher: Slack.Publisher,
          reaction_publisher: Slack.Publisher
        }
      }
    ]

    assert {:ok, {:delivered, :routing, _}} = Delivery.Dispatcher.run_once(options)
    assert [%{document: _}] = Ryker.TestSupport.FakeSlackAPI.state(api).posts

    answer = input!("prism-api", thread: entry.destination_thread_ref, profile: profile)

    {:ok, context} =
      Admission.context(Ingress.Inbox.ref(answer),
        now: Repo.now!(),
        continuation_window: 1800,
        history_window: 2_592_000,
        embedder: nil
      )

    candidate = Enum.find(context.candidates, &(&1.episode.id == asked.episode.id))
    continue = %{decision!("continue_episode", candidate.ref, "same_work") | repository: "prism"}
    assert {:ok, {:decided, %{result: resumed}}} = dispatch(continue)
    assert resumed.episode.id == asked.episode.id
    assert resumed.episode.state == :working
    assert Repo.aggregate(Episodes.Episode, :count) == 1
    assert [session] = Repo.all(Work.Session.Query.latest_of_episode(asked.episode.id))
    assert session.repository_ref == "prism"
    assert session.repository_context["primary_repository"] == "prism"
    assert {:ok, claim} = Work.Custody.claim_next("repo-answer", 60, :work)
    assert {:ok, %{submission: submission}} = Work.SubmissionBuilder.prepare(claim)
    assert submission["context"]["routing_clarification"]["question"] == question
    assert submission["context"]["repository_ref"] == "prism"

    inputs =
      Enum.map(
        submission["context"]["inputs"]["items"],
        &get_in(&1, ["content", "content", "text"])
      )

    assert inputs == [entry.content["text"], answer.content["text"]]
    assert Repo.aggregate(Work.Turn, :count) == 1
    assert Work.Custody.claim_next("second-worker", 60, :work) == {:ok, nil}
  end

  defp dispatch(decision, now \\ &Repo.now!/0) do
    result = decision |> Decision.document() |> Jason.encode!()
    {:ok, api} = Ryker.TestSupport.FakeCoopAPI.start_link([result])

    Admission.Dispatcher.run_once(
      executor_options: [
        api: Ryker.TestSupport.FakeCoopAPI,
        client: api,
        policy: "routing-test",
        policy_digest: String.duplicate("a", 64),
        sleep: fn _ -> :ok end,
        poll_interval_ms: 0,
        max_polls: 10
      ],
      now: now,
      worker_ref: "clarification-dispatch",
      lease_seconds: 60
    )
  end

  # A lost HTTP response must not consume a real answer while publication is
  # still uncertain, or mistake the later reconciliation time for posting time.
  test "an answer before reconciliation resumes the original request exactly once" do
    entry = input!("Investigate why this service keeps restarting.")

    assert {:ok, asked} =
             Admission.commit(
               context!(entry),
               decision!("ask", nil, "unrelated", ["Which service is restarting?"]),
               "early-answer-question:#{entry.id}"
             )

    posted_at = Repo.now!()
    microseconds = DateTime.to_unix(posted_at, :microsecond)

    message_ref =
      "#{div(microseconds, 1_000_000)}.#{Integer.mod(microseconds, 1_000_000) |> Integer.to_string() |> String.pad_leading(6, "0")}"

    {:ok, api} =
      Ryker.TestSupport.FakeSlackAPI.start_link(
        lose: [:post_message],
        message_ref: fn _ -> message_ref end
      )

    adapters = %{
      "slack" => %{
        binding: %{
          workspaces: %{"TCLARIFY" => %{api: Ryker.TestSupport.FakeSlackAPI, client: api}}
        },
        message_publisher: Slack.Publisher,
        reaction_publisher: Slack.Publisher
      }
    }

    options = [kind: :routing, worker_ref: "early-answer", adapters: adapters]

    assert {:ok, {:deferred, :routing, ref, {:delivery_uncertain, :socket_closed}}} =
             Delivery.Dispatcher.run_once(options)

    answer = input!("lantern-api", thread: entry.destination_thread_ref)
    context = context!(answer)
    candidate = Enum.find(context.candidates, &(&1.episode.id == asked.episode.id))
    decision = decision!("continue_episode", candidate.ref, "same_work")
    decision_ref = "early-answer:#{answer.id}"

    assert Admission.commit(context, decision, decision_ref) ==
             {:error, {:admission_wait, :routing_question_delivery}}

    assert {:ok, pending} = Ingress.Inbox.claim_next("answer-before-receipt", Repo.now!(), 60)
    assert pending.entry.id == answer.id

    assert {:ok, parked} =
             Ingress.Inbox.wait(
               Ingress.Inbox.ref(answer),
               pending.lease_ref,
               Repo.now!(),
               60_000,
               "routing_question_delivery_wait",
               "Awaiting the question receipt"
             )

    assert DateTime.compare(parked.next_attempt_at, Repo.now!()) == :gt
    assert length(Episodes.Origins.for_episode(asked.episode.id)) == 1
    assert Repo.aggregate(Work.Session, :count) == 0

    Repo.one!(Delivery.RoutingResponse)
    |> Ecto.Changeset.change(next_attempt_at: DateTime.add(Repo.now!(), -1))
    |> Repo.update!()

    assert {:ok, {:delivered, :routing, ^ref}} = Delivery.Dispatcher.run_once(options)

    assert DateTime.compare(Repo.one!(Delivery.RoutingResponse).delivered_at, answer.occurred_at) ==
             :gt

    assert DateTime.compare(
             Repo.get!(Ingress.Inbox.Entry, answer.id).next_attempt_at,
             Repo.now!()
           ) != :gt

    assert {:ok, continued} = Admission.commit(context, decision, decision_ref)
    assert continued.episode.id == asked.episode.id
    assert continued.episode.state == :working
    assert {:ok, %{status: :duplicate}} = Admission.commit(context, decision, decision_ref)
    assert length(Episodes.Origins.for_episode(asked.episode.id)) == 2
    assert {:ok, detail} = ControlPlane.EpisodeProjection.fetch(asked.episode.key)
    messages = detail.trace.case_file.conversation
    question_index = Enum.find_index(messages, &(&1[:title] == "Clarification"))
    answer_index = Enum.find_index(messages, &(&1.text == answer.content["text"]))
    assert is_integer(question_index) and is_integer(answer_index)
    assert question_index < answer_index
    assert Enum.find(messages, &(&1[:title] == "Clarification")).at == posted_at
    assert length(Ryker.TestSupport.FakeSlackAPI.state(api).posts) == 1
  end

  # A Slack post may succeed before its HTTP response is lost. Cancelling the
  # request must not erase that post's identity or send the stale question again.
  for rearmed? <- [false, true] do
    @rearmed rearmed?
    test "a stale question reconciles an uncertain post after pruning (operator rearmed: #{@rearmed})" do
      entry = input!("Investigate why this service keeps restarting.")
      question = "Which service is restarting?"

      assert {:ok, asked} =
               Admission.commit(
                 context!(entry),
                 decision!("ask", nil, "unrelated", [question]),
                 "uncertain:#{entry.id}"
               )

      {:ok, api} =
        Ryker.TestSupport.FakeSlackAPI.start_link(
          lose: [:post_message],
          message_ref: fn _ -> "1792900001.000001" end
        )

      adapters = %{
        "slack" => %{
          binding: %{
            workspaces: %{"TCLARIFY" => %{api: Ryker.TestSupport.FakeSlackAPI, client: api}}
          },
          message_publisher: Slack.Publisher,
          reaction_publisher: Slack.Publisher
        }
      }

      options = [
        kind: :routing,
        worker_ref: "uncertain-question",
        adapters: adapters,
        max_attempts: if(@rearmed, do: 1, else: 8)
      ]

      status = if @rearmed, do: :blocked, else: :deferred

      assert {:ok, {^status, :routing, ref, {:delivery_uncertain, :socket_closed}}} =
               Delivery.Dispatcher.run_once(options)

      # Recognition must already work while the send is uncertain, not only
      # after a successful receipt, because provider fill can race the retry.
      later =
        input!("Another request",
          thread: entry.destination_thread_ref,
          at: DateTime.add(Repo.now!(), 2)
        )

      provider = [
        %{
          "ts" => "1792900001.000001",
          "text" => question,
          "thread_ts" => entry.destination_thread_ref,
          "bot_id" => "BQUESTION",
          "metadata" => %{"event_type" => "ryker_delivery", "event_payload" => %{"id" => ref}}
        }
      ]

      captured = Admission.ConversationContext.capture(later, reader: {QuestionReader, provider})
      refute Jason.encode!(captured.bundle) =~ question

      response = Repo.one!(Delivery.RoutingResponse)

      unless @rearmed do
        response
        |> Ecto.Changeset.change(next_attempt_at: DateTime.add(Repo.now!(), -1))
        |> Repo.update!()
      end

      if @rearmed do
        assert {:ok, blocked} = ControlPlane.EpisodeProjection.fetch(asked.episode.key)
        assert blocked.trace.stopped.headline == "Question delivery needs attention"
        assert blocked.trace.stopped.reason =~ "could not confirm"
        assert blocked.trace.case_file.reply_status == "Question delivery unconfirmed"

        assert {:ok, %{attempt_count: 0, retry_generation: 1}} =
                 Delivery.RoutingResponseCustody.retry(ref)
      end

      assert {:ok, _} =
               Episodes.apply(%Episodes.Command.CancelEpisode{
                 cancel_ref: "cancel:#{entry.id}",
                 episode_key: asked.episode.key,
                 expected_owner: %{kind: asked.episode.owner_kind, ref: asked.episode.owner_ref},
                 occurred_at: Repo.now!(),
                 reason: "No longer needed."
               })

      assert {:ok, {:delivered, :routing, ^ref}} = Delivery.Dispatcher.run_once(options)
      delivered = Repo.one!(Delivery.RoutingResponse)
      assert delivered.status == :delivered
      assert Repo.aggregate(Delivery.RoutingQuestionReceipt, :count) == 2
      assert length(Ryker.TestSupport.FakeSlackAPI.state(api).posts) == 1
      assert Repo.get!(Episodes.Episode, asked.episode.id).state == :cancelled

      Repo.delete!(delivered)
      Repo.delete!(Repo.get!(Ingress.Inbox.Entry, entry.id))

      later =
        input!("Another request",
          thread: entry.destination_thread_ref,
          at: DateTime.add(Repo.now!(), 2)
        )

      provider = [
        %{
          "ts" => "1792900001.000001",
          "text" => question,
          "thread_ts" => entry.destination_thread_ref,
          "bot_id" => "BQUESTION"
        }
      ]

      captured = Admission.ConversationContext.capture(later, reader: {QuestionReader, provider})
      refute Jason.encode!(captured.bundle) =~ question
      assert Jason.encode!(captured.bundle) =~ "Ryker asked for clarification"
    end
  end

  for delivery <- [:before_edit, :before_routing_edit, :after_routing_edit] do
    @delivery delivery
    test "editing the original starts Work on the replacement instruction (question delivery: #{@delivery})" do
      entry = input!("Investigate why this service keeps restarting.")

      assert {:ok, asked} =
               Admission.commit(
                 context!(entry),
                 decision!("ask", nil, "unrelated", ["Which service is restarting?"]),
                 "ask:#{entry.id}"
               )

      if @delivery == :before_edit, do: deliver!()

      edited =
        input!("Investigate lantern-api restarts. Do not restart or deploy anything.",
          message: entry.source_item_ref,
          event_kind: :edit,
          revision: 2,
          at: DateTime.add(Repo.now!(), 1)
        )

      if @delivery == :before_routing_edit, do: retire_edited_question!()
      context = context!(edited)
      candidate = Enum.find(context.candidates, &(&1.episode.id == asked.episode.id))

      assert {:ok, continued} =
               Admission.commit(
                 context,
                 decision!("continue_episode", candidate.ref, "same_work"),
                 "edit:#{edited.id}"
               )

      assert continued.episode.state == :working

      if @delivery == :after_routing_edit do
        retire_edited_question!()
        assert Repo.get!(Episodes.Episode, continued.episode.id).state == :working
      end

      assert {:ok, _} =
               Ryker.Fixtures.WorkSessions.pin_episode(
                 continued.episode.id,
                 "work-read-only",
                 String.duplicate("a", 64)
               )

      assert {:ok, claim} = Work.Custody.claim_next("edited-question", 60, :work)
      assert {:ok, %{submission: submission}} = Work.SubmissionBuilder.prepare(claim)
      assert submission["context"]["routing_clarification"] == nil
      assert Jason.encode!(submission["context"]) =~ edited.content["text"]

      assert Ryker.Knowledge.KnowledgeSnapshot.authorize_submission(
               claim.episode,
               claim.session,
               submission
             ) == :ok
    end
  end

  defp retire_edited_question! do
    assert {:ok, {:cancelled, :routing, _ref}} =
             Delivery.Dispatcher.run_once(
               kind: :routing,
               worker_ref: "edited-question-delivery",
               adapters: %{
                 "slack" => %{
                   binding: nil,
                   message_publisher: UncalledPublisher,
                   reaction_publisher: UncalledPublisher
                 }
               }
             )
  end

  test "a new question retains personal ancestry inherited through an older question" do
    correction = Ryker.Fixtures.Corrections.correction!()
    entry = input!("Investigate why this service keeps restarting.")

    fact =
      Repo.insert!(%Ryker.People.PersonFact{
        person_ref: Ryker.People.person_ref(entry),
        key: "z-personal",
        fact: correction.arguments["instruction"],
        status: :kept,
        source_input_id: entry.id,
        source_message_ref: entry.source_item_ref,
        conversation_ref: entry.destination_conversation_ref,
        private: true,
        said_at: entry.occurred_at
      })

    question = "Which service? Remember: " <> fact.fact

    assert {:ok, first} =
             Admission.commit(
               context!(entry),
               decision!("ask", nil, "unrelated", [question]),
               "ask:#{entry.id}"
             )

    delivered = deliver!()
    # Fill the real 12-fact profile with the harvested generic request text.
    # Its earlier keys omit the original fact; no source or model result is fabricated.
    for index <- 1..12 do
      Repo.insert!(%Ryker.People.PersonFact{
        person_ref: fact.person_ref,
        key: "a-#{String.pad_leading(Integer.to_string(index), 2, "0")}",
        fact: entry.content["text"],
        status: :kept,
        source_input_id: entry.id,
        source_message_ref: entry.source_item_ref,
        conversation_ref: entry.destination_conversation_ref,
        private: true,
        said_at: entry.occurred_at
      })
    end

    next =
      input!("Investigate why this other service keeps restarting.",
        thread: entry.destination_thread_ref,
        at: DateTime.add(delivered.delivered_at, 1)
      )

    context = context!(next)
    refute fact.fact in context.person_asking
    candidate = Enum.find(context.candidates, &(&1.episode.id == first.episode.id))
    assert candidate.clarification["question"] == question

    assert {:ok, second} =
             Admission.commit(
               context,
               decision!("ask", candidate.ref, "history_only", [question]),
               "ask:#{next.id}"
             )

    delivered = deliver!()
    # The normalized content-free receipts do not depend on older prompt bodies.
    Repo.query!(
      "UPDATE ingress_inbox_entries SET admission_context = NULL, admission_context_fingerprint = NULL WHERE id = $1",
      [Ecto.UUID.dump!(entry.id)]
    )

    answer =
      input!("lantern-api",
        thread: entry.destination_thread_ref,
        at: DateTime.add(delivered.delivered_at, 1)
      )

    context = context!(answer)
    candidate = Enum.find(context.candidates, &(&1.episode.id == second.episode.id))

    assert {:ok, continued} =
             Admission.commit(
               context,
               decision!("continue_episode", candidate.ref, "same_work"),
               "answer:#{answer.id}"
             )

    assert {:ok, _} =
             Ryker.Fixtures.WorkSessions.pin_episode(
               continued.episode.id,
               "work-read-only",
               String.duplicate("a", 64)
             )

    assert {:ok, claim} = Work.Custody.claim_next("inherited-question", 60, :work)
    assert {:ok, %{submission: submission}} = Work.SubmissionBuilder.prepare(claim)

    assert Map.has_key?(
             submission["context"]["routing_clarification"]["personal_source_dependencies"],
             fact.id
           )

    claim = %{claim | turn: %{claim.turn | submission: submission}}
    assert Ryker.Knowledge.KnowledgeSnapshot.expose_submission(claim) == :ok
    assert Ryker.People.forget_fact(fact.id, Ryker.CanonicalJSON.digest(fact.fact)) == {:ok, 1}

    assert {:error, {:work_knowledge_context_stale, _, _}} =
             Ryker.Knowledge.KnowledgeSnapshot.authorize_submission(
               claim.episode,
               claim.session,
               submission
             )

    assert {:error, {:work_knowledge_context_stale, _, _}} =
             Ryker.Knowledge.KnowledgeSnapshot.authorize_session(
               claim.episode,
               claim.session
             )
  end

  test "a question's personal fact remains under custody even when absent from the current profile" do
    # Harvested correction prose is an opaque fact here. The regression is
    # solely its disclosure role: generated questions must not launder a fact
    # into a native transcript after the current profile no longer contains it.
    correction = Ryker.Fixtures.Corrections.correction!()
    entry = input!("Investigate why this service keeps restarting.")

    fact =
      Repo.insert!(%Ryker.People.PersonFact{
        person_ref: Ryker.People.person_ref(entry),
        key: "review-style",
        fact: correction.arguments["instruction"],
        status: :kept,
        source_input_id: entry.id,
        source_message_ref: entry.source_item_ref,
        conversation_ref: entry.destination_conversation_ref,
        private: true,
        said_at: entry.occurred_at
      })

    assert {:ok, asked} =
             Admission.commit(
               context!(entry),
               decision!("ask", nil, "unrelated", ["Which service is restarting?"]),
               "ask:#{entry.id}"
             )

    delivered = deliver!()

    answer =
      input!("lantern-api",
        thread: entry.destination_thread_ref,
        at: DateTime.add(delivered.delivered_at, 1)
      )

    context = context!(answer)
    candidate = Enum.find(context.candidates, &(&1.episode.id == asked.episode.id))

    assert {:ok, continued} =
             Admission.commit(
               context,
               decision!("continue_episode", candidate.ref, "same_work"),
               "answer:#{answer.id}"
             )

    assert {:ok, _} =
             Ryker.Fixtures.WorkSessions.pin_episode(
               continued.episode.id,
               "work-read-only",
               String.duplicate("a", 64)
             )

    assert {:ok, claim} = Work.Custody.claim_next("question-facts", 60, :work)
    assert {:ok, %{submission: submission}} = Work.SubmissionBuilder.prepare(claim)
    # Isolate ancestry inherited through the question, not a direct re-recall
    # of the same fact in the current profile.
    submission =
      update_in(submission, ["context", "operator_context"], &Map.delete(&1, "person_asking"))

    claim = %{claim | turn: %{claim.turn | submission: submission}}
    assert Ryker.Knowledge.KnowledgeSnapshot.expose_submission(claim) == :ok
    assert Ryker.People.forget_fact(fact.id, Ryker.CanonicalJSON.digest(fact.fact)) == {:ok, 1}

    assert {:error, {:work_knowledge_context_stale, _, _}} =
             Ryker.Knowledge.KnowledgeSnapshot.authorize_submission(
               claim.episode,
               claim.session,
               submission
             )

    assert {:error, {:work_knowledge_context_stale, _, _}} =
             Ryker.Knowledge.KnowledgeSnapshot.authorize_session(
               claim.episode,
               claim.session
             )
  end

  test "provider history cannot resurrect question prose after its input and delivery are pruned" do
    entry = input!("Investigate why this service keeps restarting.")

    assert {:ok, _} =
             Admission.commit(
               context!(entry),
               decision!("ask", nil, "unrelated", ["Which service is restarting?"]),
               "ask:#{entry.id}"
             )

    delivery = deliver!()
    Repo.delete_all(Delivery.RoutingResponse.Query.by_input_id(entry.id))
    Repo.delete_all(Ingress.Inbox.Entry.Query.by_id(entry.id))
    assert Repo.aggregate(Delivery.RoutingQuestionReceipt, :count) == 2

    later =
      input!("the second one",
        thread: entry.destination_thread_ref,
        at: DateTime.add(delivery.delivered_at, 1)
      )

    provider = [
      %{
        "ts" => delivery.external_receipt["message_ref"],
        "text" => "Which service is restarting?",
        "thread_ts" => entry.destination_thread_ref,
        "bot_id" => "BQUESTION"
      }
    ]

    captured = Admission.ConversationContext.capture(later, reader: {QuestionReader, provider})
    refute Jason.encode!(captured.bundle) =~ "Which service is restarting?"
    assert Jason.encode!(captured.bundle) =~ "Ryker asked for clarification"
  end

  defmodule QuestionReader do
    def read_messages(messages, _, _, _), do: {:ok, %{"messages" => messages, "cursor" => ""}}
  end

  test "reply cannot bypass the repository choice on an unstarted clarification" do
    entry =
      input!("Investigate why this service keeps restarting.",
        profile: profile("clarify-env", nil)
      )

    assert {:ok, asked} =
             Admission.commit(
               context!(entry),
               decision!("ask", nil, "unrelated", ["Which service is restarting?"]),
               "ask:#{entry.id}"
             )

    delivered = deliver!()

    answer =
      input!("prism-api",
        thread: entry.destination_thread_ref,
        at: DateTime.add(delivered.delivered_at, 1),
        profile: profile("clarify-env", nil)
      )

    context = context!(answer)
    candidate = Enum.find(context.candidates, &(&1.episode.id == asked.episode.id))

    assert Admission.validate(context, decision!("reply", candidate.ref, "same_work")) ==
             {:error, {:admission_rejected, :clarification_requires_continuation}}

    assert Repo.aggregate(Work.Session, :count) == 0
  end

  test "withdrawing earlier thread evidence withdraws the question from future model briefings" do
    prior = input!("The service is restarting.")

    entry =
      input!("Investigate why this service keeps restarting.",
        thread: prior.destination_thread_ref
      )

    assert {:ok, asked} =
             Admission.commit(
               context!(entry),
               decision!("ask", nil, "unrelated", ["Which service is restarting?"]),
               "ask:#{entry.id}"
             )

    deliver!()
    assert %{"question" => _} = Admission.Clarifications.work_document(asked.episode)

    input!("",
      message: prior.source_item_ref,
      event_kind: :delete,
      revision: 2,
      at: DateTime.add(Repo.now!(), 1)
    )

    answer =
      input!("lantern-api",
        thread: entry.destination_thread_ref,
        at: DateTime.add(Repo.now!(), 2)
      )

    candidate = Enum.find(context!(answer).candidates, &(&1.episode.id == asked.episode.id))
    assert is_nil(candidate.clarification)
    assert is_nil(Admission.Clarifications.work_document(asked.episode))
  end

  test "an edited original cannot send the obsolete queued question" do
    entry = input!("Investigate why this service keeps restarting.")

    assert {:ok, _asked} =
             Admission.commit(
               context!(entry),
               decision!("ask", nil, "unrelated", ["Which service is restarting?"]),
               "ask:#{entry.id}"
             )

    input!("Withdrawn. No investigation needed.",
      message: entry.source_item_ref,
      event_kind: :edit,
      revision: 2,
      at: DateTime.add(entry.occurred_at, 1)
    )

    assert {:ok, claim} = Delivery.RoutingResponseCustody.claim_next("obsolete-question", 60)

    assert Delivery.RoutingResponseCustody.request(claim.response) ==
             {:error, :routing_question_stale}
  end

  test "operational retention preserves an unanswered question and its delivery proof" do
    entry = input!("Investigate why this service keeps restarting.")

    assert {:ok, asked} =
             Admission.commit(
               context!(entry),
               decision!("ask", nil, "unrelated", ["Which service is restarting?"]),
               "ask:#{entry.id}"
             )

    delivered = deliver!()
    old = ~U[2020-01-01 00:00:00.000000Z]

    Repo.query!("UPDATE ingress_inbox_entries SET updated_at = $1 WHERE id = $2", [
      old,
      Ecto.UUID.dump!(entry.id)
    ])

    Repo.query!("UPDATE delivery_routing_responses SET updated_at = $1 WHERE input_id = $2", [
      old,
      Ecto.UUID.dump!(entry.id)
    ])

    settings = %{
      audit_data_seconds: 60,
      closed_work_seconds: 60,
      conversation_memory_seconds: 86_400,
      episode_history_seconds: 60,
      operational_data_seconds: 60,
      routing_examples_enabled: false,
      routing_examples_seconds: 86_400,
      work_examples_enabled: false,
      work_examples_seconds: 86_400
    }

    assert {:ok, _} = Ryker.Retention.Data.prune(settings)
    retained = Repo.fetch!(Ingress.Inbox.Entry.Query.by_id(entry.id))
    assert retained.operational_pruned_at == nil
    assert Repo.exists?(Delivery.RoutingResponse.Query.by_input_id(entry.id))

    answer =
      input!("lantern-api",
        thread: entry.destination_thread_ref,
        at: DateTime.add(delivered.delivered_at, 1)
      )

    context = context!(answer)
    candidate = Enum.find(context.candidates, &(&1.episode.id == asked.episode.id))

    assert {:ok, continued} =
             Admission.commit(
               context,
               decision!("continue_episode", candidate.ref, "same_work"),
               "answer:#{answer.id}"
             )

    assert continued.episode.state == :working
  end

  for invalid <- [:undelivered, :other_actor, :other_thread, :bot, :before_delivery],
      class <- [:standard, :conversational] do
    @invalid invalid
    @class class
    test "#{invalid} input cannot consume a routing question with #{class} Work" do
      entry = input!("Investigate why this service keeps restarting.")

      assert {:ok, asked} =
               Admission.commit(
                 context!(entry),
                 decision!("ask", nil, "unrelated", ["Which service is restarting?"]),
                 "ask:#{entry.id}"
               )

      delivered = if @invalid != :undelivered, do: deliver!()

      at =
        if delivered do
          offset = if @invalid == :before_delivery, do: -1, else: 1
          DateTime.add(delivered.delivered_at, offset)
        else
          Repo.now!()
        end

      answer =
        input!("lantern-api",
          thread:
            if(@invalid == :other_thread,
              do: "1792900100.000001",
              else: entry.destination_thread_ref
            ),
          at: at,
          actor: if(@invalid == :other_actor, do: "UOTHER", else: "UASKER"),
          kind: if(@invalid == :bot, do: :bot, else: :user)
        )

      context = context!(answer)
      candidate = Enum.find(context.candidates, &(&1.episode.id == asked.episode.id))
      decision = %{decision!("continue_episode", candidate.ref, "same_work") | work_class: @class}

      result =
        Admission.commit(
          context,
          decision,
          "answer:#{answer.id}"
        )

      if @invalid == :undelivered do
        assert result == {:error, {:admission_wait, :routing_question_delivery}}
        assert Repo.get!(Ingress.Inbox.Entry, answer.id).status == :pending
      else
        assert {:error, {:admission_rejected, :relation_not_allowed, _}} = result
        assert Repo.get!(Episodes.Episode, asked.episode.id).state == :waiting_for_input
        assert length(Episodes.Origins.for_episode(asked.episode.id)) == 1
        assert Repo.get!(Ingress.Inbox.Entry, answer.id).status == :pending
      end

      assert Repo.aggregate(Work.Session, :count) == 0
    end
  end

  test "automated notifications cannot ask a human clarification" do
    entry = input!("Investigate why this service keeps restarting.", kind: :bot)
    decision = decision!("ask", nil, "unrelated", ["Which service is restarting?"])

    assert Admission.validate(context!(entry), decision) ==
             {:error, {:admission_rejected, :action_not_allowed, submitted: :ask}}
  end

  test "the request distinguishes sending, failed delivery, and waiting for its asker" do
    entry = input!("Investigate why this service keeps restarting.")

    assert {:ok, asked} =
             Admission.commit(
               context!(entry),
               decision!("ask", nil, "unrelated", ["Which service is restarting?"]),
               "ask:#{entry.id}"
             )

    assert {:ok, sending} = ControlPlane.EpisodeProjection.fetch(asked.episode.key)
    assert sending.trace.stopped.headline == "Sending a question"
    refute sending.trace.stopped.reason =~ "asked a question"
    assert {:ok, claim} = Delivery.RoutingResponseCustody.claim_next("failed-question", 60)

    assert {:ok, _} =
             Delivery.RoutingResponseCustody.block(
               claim.response.delivery_ref,
               claim.lease_ref,
               "not_in_channel",
               "Slack refused the question."
             )

    assert {:ok, blocked} = ControlPlane.EpisodeProjection.fetch(asked.episode.key)
    assert blocked.trace.stopped.headline == "Question delivery needs attention"
    assert blocked.trace.stopped.href =~ "/failures/"
    assert {:ok, failure} = Ryker.Operator.Delivery.fetch(claim.response.delivery_ref)
    assert failure.kind == :clarification
    assert failure.episode_id == asked.episode.id
    assert {:ok, _} = Delivery.RoutingResponseCustody.retry(claim.response.delivery_ref)
    deliver!()
    assert {:ok, waiting} = ControlPlane.EpisodeProjection.fetch(asked.episode.key)
    assert waiting.trace.stopped.headline == "Waiting for an answer"
    assert waiting.trace.stopped.reason =~ "original requester"

    assert Enum.any?(
             waiting.trace.case_file.conversation,
             &(&1.actor == "Ryker" and &1.text == "Which service is restarting?")
           )

    refute waiting.trace.case_file.awaiting_reply
  end

  test "Chat uses the same tracked clarification and resumes the same request" do
    assert {:ok, profile} =
             Ingress.WorkProfile.new(%{
               policy: "work-read-only",
               policy_digest: String.duplicate("a", 64),
               repository_ref: nil
             })

    conversation = Ecto.UUID.generate()

    assert {:ok, %{entry: entry}} =
             ControlPlane.ConversationLab.send_message(
               conversation,
               "Investigate why this service keeps restarting.",
               profile
             )

    assert {:ok, asked} =
             Admission.commit(
               context!(entry),
               decision!("ask", nil, "unrelated", ["Which service is restarting?"]),
               "ask:#{entry.id}"
             )

    assert Enum.find(ControlPlane.ConversationProjection.index(), &(&1.id == conversation)).status ==
             :working

    assert {:ok, claim} = Delivery.RoutingResponseCustody.claim_next("chat-question-failure", 60)

    assert {:ok, _} =
             Delivery.RoutingResponseCustody.block(
               claim.response.delivery_ref,
               claim.lease_ref,
               "connection_failed",
               "Chat delivery could not be saved."
             )

    assert Enum.find(ControlPlane.ConversationProjection.index(), &(&1.id == conversation)).status ==
             :attention

    assert {:ok, snapshot} = ControlPlane.ConversationProjection.fetch(conversation)
    message = Enum.find(snapshot.messages, &(&1.actor == :operator))
    assert message.execution.state == "question_blocked"
    assert message.execution.question_delivery_ref == claim.response.delivery_ref
    assert {:ok, _} = Delivery.RoutingResponseCustody.retry(claim.response.delivery_ref)
    delivered = deliver!()

    assert Enum.find(ControlPlane.ConversationProjection.index(), &(&1.id == conversation)).status ==
             :waiting_for_requester

    assert {:ok, %{entry: answer}} =
             ControlPlane.ConversationLab.send_message(conversation, "lantern-api", profile,
               now: fn -> DateTime.add(delivered.delivered_at, 1) end
             )

    context = context!(answer)
    candidate = Enum.find(context.candidates, &(&1.episode.id == asked.episode.id))

    assert {:ok, continued} =
             Admission.commit(
               context,
               decision!("continue_episode", candidate.ref, "same_work"),
               "answer:#{answer.id}"
             )

    assert continued.episode.id == asked.episode.id
    assert continued.episode.state == :working
  end

  test "a stopped request cannot send its queued clarification" do
    entry = input!("Investigate why this service keeps restarting.")

    assert {:ok, asked} =
             Admission.commit(
               context!(entry),
               decision!("ask", nil, "unrelated", ["Which service is restarting?"]),
               "ask:#{entry.id}"
             )

    assert {:ok, claim} = Delivery.RoutingResponseCustody.claim_next("stopped-question", 60)
    assert {:ok, _request} = Delivery.RoutingResponseCustody.request(claim.response)
    episode = asked.episode

    assert {:ok, _stopped} =
             Episodes.apply(%Episodes.Command.CancelEpisode{
               cancel_ref: "cancel:#{entry.id}",
               episode_key: episode.key,
               expected_owner: %{kind: episode.owner_kind, ref: episode.owner_ref},
               occurred_at: Repo.now!(),
               reason: "No longer needed."
             })

    assert Delivery.RoutingResponseCustody.before_slack_write(claim) ==
             {:error, :routing_question_stale}

    assert is_nil(Repo.get!(Delivery.RoutingResponse, claim.response.id).first_write_started_at)

    assert Delivery.RoutingResponseCustody.request(claim.response) ==
             {:error, :routing_question_stale}

    # This is the first claim, before a publisher was ever called. Retire it
    # under that same fence; a second claim cannot assume an earlier worker
    # never reached Slack merely because it left no receipt.
    assert {:ok, %{status: :cancelled}} =
             Delivery.RoutingResponseCustody.cancel_question(
               claim.response.delivery_ref,
               claim.lease_ref
             )

    assert Delivery.Dispatcher.run_once(
             kind: :routing,
             worker_ref: "stopped-question-dispatch",
             adapters: %{
               "slack" => %{
                 binding: nil,
                 message_publisher: UncalledPublisher,
                 reaction_publisher: UncalledPublisher
               }
             }
           ) == {:ok, :idle}

    assert Repo.one!(Delivery.RoutingResponse).status == :cancelled
  end

  for profile <- [nil, :multiple] do
    @deletion_profile profile
    test "a delayed deletion of the original cancels its question without Work for #{@deletion_profile} repositories" do
      # Slack can deliver the deletion after routing asks its question even
      # when the source timestamp predates that wait. The deleted request
      # otherwise leaves an undeliverable question waiting forever.
      profile = if @deletion_profile, do: profile("clarify-env", nil)

      entry =
        input!("Investigate why this service keeps restarting.",
          profile: profile,
          at: DateTime.add(Repo.now!(), -60)
        )

      assert {:ok, asked} =
               Admission.commit(
                 context!(entry),
                 decision!("ask", nil, "unrelated", ["Which service is restarting?"]),
                 "ask:#{entry.id}"
               )

      deletion =
        input!("",
          message: entry.source_item_ref,
          event_kind: :delete,
          revision: 2,
          at: DateTime.add(entry.occurred_at, 1),
          profile: profile
        )

      context = context!(deletion)
      candidate = Enum.find(context.candidates, &(&1.episode.id == asked.episode.id))

      assert {:ok, stopped} =
               Admission.commit(
                 context,
                 decision!("continue_episode", candidate.ref, "same_work"),
                 "delete:#{deletion.id}",
                 work_policy: %{
                   name: "work-read-only",
                   digest: String.duplicate("a", 64),
                   repository_ref: nil
                 }
               )

      assert stopped.episode.state == :cancelled
      assert Repo.aggregate(Work.Session, :count) == 0
      assert Repo.aggregate(Work.Turn, :count) == 0
    end
  end

  defmodule UncalledPublisher do
    def transport, do: "slack"
    def publish_message(_, _), do: raise("obsolete question must not be published")
    def publish_reaction(_, _), do: raise("obsolete question must not be published")
  end

  test "clarification defers the working repository until the answer and cannot rebind it later" do
    profile = profile("clarify-env", nil)
    entry = input!("Investigate why this service keeps restarting.", profile: profile)

    assert {:ok, asked} =
             Admission.commit(
               context!(entry),
               decision!("ask", nil, "unrelated", ["Which service is restarting?"]),
               "ask:#{entry.id}"
             )

    assert Repo.aggregate(Work.Session, :count) == 0
    delivered = deliver!()

    answer =
      input!("prism-api",
        thread: entry.destination_thread_ref,
        at: DateTime.add(delivered.delivered_at, 1),
        profile: profile
      )

    context = context!(answer)
    candidate = Enum.find(context.candidates, &(&1.episode.id == asked.episode.id))
    decision = decision!("continue_episode", candidate.ref, "same_work")

    assert Admission.validate(context, decision) ==
             {:error, {:admission_rejected, :repository_required, allowed: ["lantern", "prism"]}}

    assert {:ok, restored} = Ingress.WorkProfile.restore(entry.work_profile)
    assert {:ok, policy} = Ingress.WorkProfile.policy_for(restored, :standard, "prism")

    assert {:ok, continued} =
             Admission.commit(context, %{decision | repository: "prism"}, "answer:#{answer.id}",
               work_policy: policy
             )

    session = Repo.fetch!(Work.Session.Query.latest_of_episode(continued.episode.id))
    assert session.repository_ref == "prism"
    assert session.environment_ref == "clarify-env"

    followup =
      input!("Check its logs",
        thread: entry.destination_thread_ref,
        at: DateTime.add(answer.occurred_at, 1),
        profile: profile
      )

    context = context!(followup)
    candidate = Enum.find(context.candidates, &(&1.episode.id == asked.episode.id))
    decision = decision!("continue_episode", candidate.ref, "same_work")

    assert Admission.validate(context, %{decision | repository: "lantern"}) ==
             {:error, {:admission_rejected, :repository_not_available}}
  end

  for {environment, connection} <- [
        {"other-env", "emisar-one"},
        {"clarify-env", "emisar-two"},
        {nil, nil}
      ] do
    @environment environment
    @connection connection
    test "an unstarted question is not disclosed to #{@environment}/#{@connection}" do
      entry =
        input!("Investigate why this service keeps restarting.",
          profile: profile("clarify-env", "emisar-one")
        )

      assert {:ok, asked} =
               Admission.commit(
                 context!(entry),
                 decision!("ask", nil, "unrelated", ["Which service is restarting?"]),
                 "ask:#{entry.id}"
               )

      foreign = if @environment, do: profile(@environment, @connection)
      answer = input!("prism-api", thread: entry.destination_thread_ref, profile: foreign)
      assert Enum.all?(context!(answer).candidates, &(&1.episode.id != asked.episode.id))
    end
  end

  defp profile(environment, connection) do
    %{
      environment_ref: environment,
      emisar_connection_ref: connection,
      parallel_goal_limit: 2,
      repositories: ["lantern", "prism"],
      policies:
        Map.new(["lantern", "prism"], fn repository ->
          {repository,
           Map.new([:conversational, :standard, :deep], fn class ->
             {class,
              %{
                policy: "#{repository}-#{class}",
                policy_digest: String.duplicate("b", 64),
                authority_digest: String.duplicate("e", 64)
              }}
           end)}
        end)
    }
  end

  defp decision!(action, ref, relation, messages \\ nil) do
    assert {:ok, decision} =
             Decision.parse(%{
               "action" => action,
               "episode_ref" => ref,
               "messages" => messages,
               "reactions" => nil,
               "reason" => "The service is not identified in the supplied context.",
               "relation" => relation,
               "repository" => nil,
               "repository_source" => nil,
               "work_class" =>
                 case action do
                   action when action in ["ask", "ignore", "quick_reply"] -> nil
                   "reply" -> "conversational"
                   _ -> "standard"
                 end
             })

    decision
  end

  defp input!(text, options \\ []) do
    at = Keyword.get_lazy(options, :at, &Repo.now!/0)
    ts = Keyword.get_lazy(options, :message, fn -> slack_timestamp(at) end)

    assert {:ok, input} =
             Slack.Input.new(%{
               actor: %{
                 kind: Keyword.get(options, :kind, :user),
                 ref: Keyword.get(options, :actor, "UASKER")
               },
               channel_ref: Keyword.get(options, :channel, "CCLARIFY"),
               content: %{"text" => text},
               event_kind: Keyword.get(options, :event_kind, :message),
               event_ref: "clarification-#{Ecto.UUID.generate()}",
               message_ref: ts,
               occurred_at: at,
               revision: Keyword.get(options, :revision, 1),
               thread_ref: Keyword.get(options, :thread),
               workspace_ref: "TCLARIFY"
             })

    assert {:ok, %{entry: entry}} =
             Ingress.Inbox.record(input, work_profile: Keyword.get(options, :profile))

    entry
  end

  defp context!(entry, options \\ []) do
    assert {:ok, context} =
             Admission.context(
               Ingress.Inbox.ref(entry),
               options ++
                 [
                   now: DateTime.add(entry.occurred_at, 2),
                   continuation_window: 1800,
                   history_window: 2_592_000,
                   embedder: nil
                 ]
             )

    snapshot = Admission.Context.snapshot(context)

    frozen =
      entry
      |> Ingress.Inbox.Entry.Changeset.bind_context(
        snapshot,
        Ryker.CanonicalJSON.digest(snapshot)
      )
      |> Repo.update!()

    %{context | input_entry: frozen}
  end

  defp slack_timestamp(at) do
    {micros, _precision} = at.microsecond
    "#{DateTime.to_unix(at)}.#{String.pad_leading(Integer.to_string(micros), 6, "0")}"
  end

  defp deliver! do
    assert {:ok, claim} = Delivery.RoutingResponseCustody.claim_next("clarification-delivery", 60)
    response = claim.response
    assert {:ok, _request} = Delivery.RoutingResponseCustody.request(response)

    assert {:ok, delivered} =
             Delivery.RoutingResponseCustody.confirm_delivery(
               response.delivery_ref,
               claim.lease_ref,
               %{
                 "delivery_ref" => response.delivery_ref,
                 "transport" => response.transport,
                 "conversation_ref" => response.conversation_ref,
                 "thread_ref" => response.thread_ref,
                 "message_ref" => slack_timestamp(Repo.now!())
               }
             )

    delivered
  end
end
