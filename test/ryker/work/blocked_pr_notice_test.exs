defmodule Ryker.Work.BlockedPRNoticeTest do
  use Ryker.DataCase, async: true
  alias Ryker.Delivery.{Dispatcher, PlatformAction, PlatformActionCustody}
  alias Ryker.Episodes
  alias Ryker.Fixtures.Episodes, as: EpisodeFixtures
  alias Ryker.Fixtures.{GitHubComments, WorkSessions}
  alias Ryker.GitHub.Publisher
  alias Ryker.Ingress.{Inbox, Input}
  alias Ryker.Repo
  alias Ryker.Work.{Cancellation, Custody, OperationKeys}

  @conversation "github:github-main:repository:2001"
  @pull "github:github-main:pull:42"
  @thread @pull <> ":review-thread:8002"

  # An inline request on a Slack task ran seven times in an hour. The working
  # indicator cleared, and the person had to ask again to learn what happened.
  test "a worker that stops before answering tells the requesting review thread once" do
    command = request!()
    assert {:ok, claim} = Custody.claim_next("worker:work", 60)
    assert {:ok, _} = block(claim)
    assert PlatformActionCustody.claim_next("publisher", 60) == {:ok, nil}
    blocked = settle!(command)

    assert {:ok, %{action: action}} = PlatformActionCustody.claim_next("publisher", 60)
    assert {:ok, request} = PlatformActionCustody.request(action)
    assert request.transport == "github"
    assert request.conversation_ref == @conversation
    assert request.thread_ref == @thread
    assert request.document["message"] =~ "stopped"
    assert request.document["message"] =~ "timed out"
    assert request.document["message"] =~ "retry"
    refute request.document["message"] =~ "worker-private-detail"
    assert PlatformActionCustody.model_actions(command.episode_id) == []

    assert {:ok, _} =
             Custody.retry_blocked(command.episode_key, Custody.recovery_fingerprint(blocked))

    assert {:ok, again} = Custody.claim_next("worker:again", 60)
    assert {:ok, _} = block(again)
    settle!(%{command | turn_ref: again.turn.turn_ref})
    assert PlatformActionCustody.claim_next("publisher", 60) == {:ok, nil}
  end

  test "a top-level review gets one GitHub notice even if GitHub loses the first response" do
    command = request!(thread: @pull, item: "pull_request_review")
    stop_worker!(command)

    {:ok, api} =
      Agent.start_link(fn ->
        %{marker: nil, body: nil, creates: 0, updates: 0, lose_response: true}
      end)

    binding = %{
      bindings: %{
        "github-main" => %{
          api: GitHubComments,
          client: api,
          repository_full_name: "octo/example",
          repository_id: 2001
        }
      }
    }

    adapters = %{
      "github" => %{binding: binding, message_publisher: Publisher, reaction_publisher: Publisher}
    }

    options = [
      adapters: adapters,
      kind: :action,
      worker_ref: "publisher",
      retry_base_seconds: 1,
      retry_max_seconds: 1
    ]

    assert {:ok, {:deferred, :action, ref, {:delivery_uncertain, :socket_closed}}} =
             Dispatcher.run_once(options)

    Repo.update_all(PlatformAction.Query.by_action_ref(ref), set: [next_attempt_at: Repo.now!()])
    assert {:ok, {:delivered, :action, ^ref}} = Dispatcher.run_once(options)
    assert %{creates: 1, body: body} = Agent.get(api, & &1)
    assert body =~ "timed out"
    assert body =~ Publisher.marker(ref)
  end

  test "a person's explicit stop does not report a worker failure" do
    command = request!()
    assert {:ok, _} = Custody.claim_next("worker:work", 60)

    assert {:ok, _} =
             Custody.request_stop(
               command.episode_id,
               command.episode_key,
               command.turn_ref,
               "stop:1",
               "Stopped by operator"
             )

    settle!(command)
    assert PlatformActionCustody.claim_next("publisher", 60) == {:ok, nil}
  end

  test "an exhausted worker server error gives the requester its safe cause" do
    command = request!()
    assert {:ok, claim} = Custody.claim_next("worker:work", 60)

    assert {:ok, _} =
             block(
               claim,
               {:work_retry_exhausted,
                {:coop_error, 500, "internal_error", "worker-private-detail"}}
             )

    settle!(command)
    assert {:ok, %{action: action}} = PlatformActionCustody.claim_next("publisher", 60)
    assert {:ok, request} = PlatformActionCustody.request(action)
    assert request.document["message"] =~ "My worker kept returning server errors"
    refute request.document["message"] =~ "worker-private-detail"
  end

  test "a comment deleted before settlement gets no blocker reply" do
    command = request!()
    assert {:ok, claim} = Custody.claim_next("worker:work", 60)
    assert {:ok, _} = block(claim)

    assert {:ok, input} =
             Input.new(%{
               actor: %{kind: :user, ref: "github-user:7"},
               content: %{},
               event_kind: :delete,
               destination: %{
                 conversation_ref: @conversation,
                 thread_ref: @thread,
                 transport: "github"
               },
               event_ref: "delivery:delete",
               native_input_id: command.native_input_id,
               source_item_ref: command.payload["source_item_ref"],
               occurred_at: DateTime.utc_now(),
               occurred_at_source: :source,
               revision: 2,
               source: %{kind: "github", ref: "github-main"},
               source_capabilities: %{}
             })

    assert {:ok, _} = Inbox.record(input, execution_mode: :live)
    settle!(command)
    assert PlatformActionCustody.claim_next("publisher", 60) == {:ok, nil}
  end

  for {name, options} <- [
        {"bot comment", [actor: "github:bot:7"]},
        {"issue comment", [thread: "github:github-main:issue:42", item: "issue_comment"]},
        {"shadow request", [execution_mode: :shadow]}
      ] do
    test "a blocked #{name} produces no PR notice" do
      command = request!(unquote(options))
      stop_worker!(command)
      assert PlatformActionCustody.claim_next("publisher", 60) == {:ok, nil}
    end
  end

  defp request!(options \\ []) do
    item = Keyword.get(options, :item, "pull_request_review_comment")

    command =
      EpisodeFixtures.admit_input(%{
        actor_ref: Keyword.get(options, :actor, "github:user:github-user:7"),
        execution_mode: Keyword.get(options, :execution_mode, :live),
        native_input_id: "github:github-main:repository:2001:#{item}:8002",
        payload: %{
          "event_kind" => "message",
          "destination" => %{
            "transport" => "github",
            "conversation_ref" => @conversation,
            "thread_ref" => Keyword.get(options, :thread, @thread)
          },
          "source" => %{"kind" => "github", "ref" => "github-main"},
          "source_item_ref" => "github:#{item}:8002"
        }
      })

    assert {:ok, _} = Episodes.apply(command)

    assert {:ok, _} =
             WorkSessions.pin_episode(
               command.episode_id,
               "work-read-only",
               String.duplicate("a", 64)
             )

    command
  end

  defp block(
         claim,
         reason \\ {:work_turn_terminal, "failed", "acp_quiet", "worker-private-detail"}
       ) do
    {code, detail} = Ryker.ErrorDetail.describe(reason, :work_execution_failed)

    Custody.request_block(
      claim.episode.id,
      claim.episode.key,
      claim.turn.turn_ref,
      claim.lease_ref,
      "#{code}: #{detail}"
    )
  end

  defp stop_worker!(command) do
    assert {:ok, claim} = Custody.claim_next("worker:work", 60)
    assert {:ok, _} = block(claim)
    settle!(command)
  end

  defp settle!(command) do
    assert {:ok, claim} = Custody.claim_next("worker:stop", 60, :work)

    assert {:ok, receipt} =
             Cancellation.absent_receipt(
               OperationKeys.create(claim.session),
               nil,
               nil,
               nil,
               nil
             )

    assert {:ok, %{turn: %{status: :blocked} = blocked}} =
             Custody.settle_cancellation(
               command.episode_id,
               command.episode_key,
               command.turn_ref,
               claim.lease_ref,
               receipt
             )

    blocked
  end
end
