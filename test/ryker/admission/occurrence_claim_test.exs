defmodule Ryker.Admission.OccurrenceClaimTest do
  use Ryker.DataCase, async: true
  alias Ryker.Admission
  alias Ryker.Admission.{Decision, Occurrences}
  alias Ryker.Episodes
  alias Ryker.Episodes.{Command, CorrelationClaims}
  alias Ryker.Ingress.{Inbox, Input}
  alias Ryker.Inspectors

  @moduletag isolation: "REPEATABLE READ"

  @now ~U[2026-09-11 12:00:00.000000Z]

  test "one authenticated occurrence reported twice gets one active owner" do
    # A conversation lock cannot protect an occurrence that arrives in two
    # conversations: each admission holds a different lock, sees an empty
    # candidate set and creates its own active work for the same object.
    first = record!("eval", 4120, "Please review pull request 4120")
    second = record!("eval", 4120, "Reminder: pull request 4120 is still open")

    assert {:ok, result} = admit(first)
    assert result.status == :applied

    owner = Inspectors.correlation_owner("github:eval", "github:eval", "github:pull:4120")
    assert owner.episode_id == result.episode.id
    assert owner.lifecycle_state == :active

    assert {:error, {:admission_rejected, :occurrence_claimed, details}} = admit(second)
    assert details[:owner_episode_id] == result.episode.id
  end

  # A competing review already had the PR. Replaying a frozen start decision
  # eight times could never attach the second request to the winning owner.
  test "a lost occurrence race refreshes routing instead of replaying the rejected start" do
    {:ok, owner} = admit(record!("eval", 4120, "Please review pull request 4120"))
    entry = record!("eval", 4120, "Reminder: pull request 4120 is still open")
    ref = Inbox.ref(entry)

    start =
      Jason.encode!(%{
        "action" => "start_episode",
        "episode_ref" => nil,
        "messages" => nil,
        "reactions" => nil,
        "relation" => "unrelated",
        "reason" => "This pull request needs a review.",
        "repository" => nil,
        "repository_source" => nil,
        "work_class" => "standard"
      })

    {:ok, fake} = Ryker.TestSupport.FakeCoopAPI.start_link([start])

    opts = [
      api: Ryker.TestSupport.FakeCoopAPI,
      client: fake,
      max_polls: 10,
      now: fn -> @now end,
      policy: "admission-read-only",
      policy_digest: String.duplicate("a", 64),
      poll_interval_ms: 0,
      sleep: fn _ -> :ok end
    ]

    settings = [executor_options: opts, now: fn -> @now end, worker_ref: "router"]

    assert {:ok, {:deferred, ^ref, {:admission_rejected, :occurrence_claimed, details}}} =
             Admission.Dispatcher.run_once(settings)

    assert {:ok, %{execution_generation: 2, status: :pending, admission_context: nil}} =
             Inbox.fetch(ref)

    assert details[:owner_episode_id] == owner.episode.id
    assert Ryker.TestSupport.FakeCoopAPI.state(fake).session["state"] == "closed"

    now = fn -> DateTime.add(@now, 61, :second) end
    {:ok, retry} = Ryker.TestSupport.FakeCoopAPI.start_link([start])
    next = Keyword.merge(opts, client: retry, now: now)

    assert {:ok, {:blocked, ^ref, {:admission_rejected, :occurrence_claimed, _}}} =
             Admission.Dispatcher.run_once(
               Keyword.merge(settings, executor_options: next, now: now)
             )

    assert {:ok, %{execution_generation: 2, status: :blocked}} = Inbox.fetch(ref)
  end

  test "a different object in the same repository is its own occurrence" do
    first = record!("eval", 4120, "Please review pull request 4120")
    second = record!("eval", 4121, "Please review pull request 4121")

    assert {:ok, first_result} = admit(first)
    assert {:ok, second_result} = admit(second)
    refute first_result.episode.id == second_result.episode.id
  end

  test "a Slack message reference is a clue, never an exclusive claim" do
    {:ok, input} =
      Ryker.Slack.Input.new(%{
        actor: %{kind: :app, ref: "A123"},
        channel_ref: "CDEVOPS",
        content: %{"text" => "Run run-TobiKjYqqj17v2YB needs confirmation"},
        event_kind: :message,
        event_ref: "Ev-1789000000",
        message_ref: "1789000000.000100",
        occurred_at: @now,
        revision: 1,
        thread_ref: nil,
        workspace_ref: "TOCCURRENCE"
      })

    assert Occurrences.for_input(input) == []
  end

  test "one recovered run leaves the incident's other run firing" do
    # A rollout reported by two runs looked resolved the moment either one
    # succeeded, so the still-pending half stopped being worked. Each
    # adapter-authenticated run is now its own signal with its own lifecycle.
    {:ok, started} = admit(lifecycle!("deployment-run:a", "pending"))
    {:ok, joined} = continue(lifecycle!("deployment-run:b", "pending"), started.episode)
    assert joined.episode.id == started.episode.id

    {:ok, _recovered} =
      continue(lifecycle!("deployment-run:a", "succeeded"), started.episode)

    assert [
             %{occurrence_ref: "deployment-run:a", lifecycle_state: :terminal},
             %{occurrence_ref: "deployment-run:b", lifecycle_state: :active}
           ] =
             started.episode.id
             |> CorrelationClaims.for_episode()
             |> Enum.sort_by(& &1.occurrence_ref)

    refute CorrelationClaims.all_terminal?(started.episode.id)
  end

  test "a finished episode releases its occurrence so the next report is new work" do
    # The claim fences concurrent active work, not the identity forever: a
    # later comment on a pull request whose episode already finished was
    # rejected until its attempts ran out and an operator had to unblock it.
    {:ok, first} = admit(record!("eval", 5001, "Please review pull request 5001"))

    {:ok, _transition} =
      Episodes.apply(%Command.CancelEpisode{
        cancel_ref: "cancel:#{first.episode.id}",
        episode_key: first.episode.key,
        expected_owner: %{kind: first.episode.owner_kind, ref: first.episode.owner_ref},
        occurred_at: DateTime.add(@now, 60, :second),
        reason: "The author withdrew the request."
      })

    assert [%{status: :retired}] = CorrelationClaims.for_episode(first.episode.id)

    {:ok, second} = admit(record!("eval", 5001, "Reopened: pull request 5001 needs review"))
    refute second.episode.id == first.episode.id
  end

  # A recovery behind an unstarted alert can cost a whole extra investigation.
  # Only a same-work routing decision for the same sender can combine them.
  test "an unclaimed alert and its admitted recovery share the first investigation" do
    {:ok, started} = admit(alert!(1, "New incident for Service"))

    {:ok, joined} =
      continue(alert!(2, "Automatically resolved Service incident"), started.episode)

    assert joined.episode.queued_input_refs == []
    assert length(joined.episode.active_input_refs) == 2
  end

  test "a recovery arriving after a worker takes the alert stays queued" do
    {:ok, started} = admit(alert!(1, "New incident for Service"))

    {:ok, _session} =
      Ryker.Fixtures.WorkSessions.pin_episode(
        started.episode.id,
        "work-read-only",
        String.duplicate("a", 64)
      )

    {:ok, _claim} = Ryker.Work.Custody.claim_next("running", 60, :work)

    {:ok, joined} =
      continue(alert!(2, "Automatically resolved Service incident"), started.episode)

    assert joined.episode.active_input_refs == started.episode.active_input_refs
    assert length(joined.episode.queued_input_refs) == 1
  end

  # A recovery arrived during a source outage. The first submission still saw
  # only the alert, leaving the recovery queued behind the obsolete request.
  test "the first source retry sees the same app's admitted recovery" do
    {:ok, started} = admit(alert!(1, "New incident for Service"))
    wait_for_source!(started.episode)

    {:ok, joined} =
      continue(alert!(2, "Automatically resolved Service incident"), started.episode)

    assert joined.episode.queued_input_refs == []
    assert length(joined.episode.active_input_refs) == 2

    {:ok, claim} = Ryker.Work.Custody.claim_next("retry", 60, :work)
    :ok = Ryker.Knowledge.KnowledgeSnapshot.expose(claim, [])
    assert {:ok, submission} = Inspectors.submission(claim)
    assert length(submission["context"]["inputs"]["items"]) == 2
  end

  test "an independent app cannot expand another sender's opening while source is down" do
    {:ok, started} = admit(alert!(1, "New incident for Service"))
    wait_for_source!(started.episode)

    {:ok, joined} =
      continue(alert!(2, "Automatically resolved Service incident", "ASECOND"), started.episode)

    assert joined.episode.active_input_refs == started.episode.active_input_refs
    assert length(joined.episode.queued_input_refs) == 1
  end

  defp wait_for_source!(episode) do
    {:ok, _session} =
      Ryker.Fixtures.WorkSessions.pin_episode(
        episode.id,
        "work-read-only",
        String.duplicate("a", 64)
      )

    {:ok, claim} = Ryker.Work.Custody.claim_next("source", 60, :work)

    {:ok, turn} =
      Ryker.Work.Custody.wait_for_capacity(
        episode.id,
        episode.owner_ref,
        claim.lease_ref,
        60,
        "coop_worker_source_unavailable",
        "source unavailable"
      )

    Repo.update!(Ecto.Changeset.change(turn, next_attempt_at: @now))
  end

  defp alert!(n, text, actor \\ "AFIRST") do
    {:ok, input} =
      Ryker.Slack.Input.new(%{
        actor: %{kind: :app, ref: actor},
        channel_ref: "CDEVOPS",
        content: %{"text" => text},
        event_kind: :message,
        event_ref: "notice-#{n}",
        message_ref: "178900000#{n}.000100",
        occurred_at: DateTime.add(@now, n - 5, :second),
        revision: 1,
        thread_ref: nil,
        workspace_ref: "TOCCURRENCE"
      })

    {:ok, %{entry: entry}} =
      Inbox.record(input, slack_audience: :ambient, slack_bot_user_ref: "UROUTER")

    entry
  end

  defp admit(entry) do
    {:ok, context} =
      Admission.context(Inbox.ref(entry),
        now: @now,
        continuation_window: 30 * 60,
        history_window: 30 * 24 * 60 * 60,
        candidate_limit: 20
      )

    {:ok, decision} =
      Decision.parse(%{
        "action" => "start_episode",
        "episode_ref" => nil,
        "messages" => nil,
        "reactions" => nil,
        "relation" => "unrelated",
        "reason" => "This pull request needs a review.",
        "repository" => nil,
        "repository_source" => nil,
        "work_class" => "standard"
      })

    Admission.commit(context, decision, "occurrence-test:#{entry.id}")
  end

  defp continue(entry, episode) do
    {:ok, context} =
      Admission.context(Inbox.ref(entry),
        now: @now,
        continuation_window: 30 * 60,
        history_window: 30 * 24 * 60 * 60,
        candidate_limit: 20
      )

    candidate = Enum.find(context.candidates, &(&1.episode.id == episode.id))
    assert candidate, "the owning episode was not offered as a candidate"

    {:ok, decision} =
      Decision.parse(%{
        "action" => "continue_episode",
        "episode_ref" => candidate.ref,
        "messages" => nil,
        "reactions" => nil,
        "relation" => "same_work",
        "reason" => "This run belongs to the rollout already being tracked.",
        "repository" => nil,
        "repository_source" => nil,
        "work_class" => "standard"
      })

    Admission.commit(context, decision, "occurrence-test:#{entry.id}")
  end

  defp lifecycle!(run_ref, state) do
    unique = System.unique_integer([:positive])

    {:ok, input} =
      Input.new(%{
        actor: %{kind: :system, ref: "webhook-route:deployments"},
        content: %{
          "event_type" => "responder.publication_lifecycle.v1",
          "payload" => %{
            "environment" => "production",
            "kind" => "deployment",
            "references" => ["release/rollout"],
            "repository" => "ryker",
            "run_ref" => run_ref,
            "state" => state,
            "target" => "ryker"
          }
        },
        destination: %{
          conversation_ref: "slack:TOCCURRENCE:CDEPLOYS",
          thread_ref: nil,
          transport: "slack"
        },
        event_kind: :event,
        event_ref: "lifecycle-event-#{unique}",
        native_input_id: "webhook-item:#{run_ref}:#{state}",
        occurred_at: DateTime.add(@now, unique, :second),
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

    {:ok, %{entry: entry}} = Inbox.record(input)
    entry
  end

  defp record!(binding, item_id, text) do
    unique = System.unique_integer([:positive])

    {:ok, input} =
      Input.new(%{
        actor: %{kind: :user, ref: "octocat"},
        content: %{"text" => text},
        destination: %{
          conversation_ref: "github:#{binding}:repository:99",
          thread_ref: "github:pull:#{item_id}",
          transport: "github"
        },
        event_kind: :message,
        event_ref: "gh-event-#{unique}",
        native_input_id: "github:#{binding}:pull:#{item_id}:comment:#{unique}",
        occurred_at: DateTime.add(@now, unique, :second),
        occurred_at_source: :source,
        revision: 1,
        source: %{kind: "github", ref: binding},
        source_capabilities: %{},
        source_item_ref: "github:pull:#{item_id}"
      })

    {:ok, %{entry: entry}} = Inbox.record(input)
    entry
  end
end
