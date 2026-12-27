defmodule Ryker.Schedules.SchedulesTest do
  use Ryker.DataCase, async: false
  import Ryker.TestHelpers, only: [digest: 1, eventually: 2]
  import Ecto.Query
  alias Ryker.Behaviors.Automations
  alias Ryker.Episodes
  alias Ryker.Episodes.Episode
  alias Ryker.Fixtures.Episodes, as: EpisodeFixtures
  alias Ryker.Fixtures.WorkSessions
  alias Ryker.Inspectors
  alias Ryker.Records
  alias Ryker.Records.Record
  alias Ryker.Repo
  alias Ryker.Schedules
  alias Ryker.Schedules.Schedule
  alias Ryker.Schedules.ScheduleOccurrence
  alias Ryker.Schedules.ScheduleRecurrence
  alias Ryker.Schedules.ScheduleWorker
  alias Ryker.Slack.{AppHomeProjection, Renderer, ReplyRecords}
  alias Ryker.Work.{Custody, DeliveryReceipt, Result, Session, Submission}

  @now ~U[2026-08-28 12:00:00.000000Z]
  @policy %{digest: String.duplicate("c", 64), name: "ryker-scheduled-read"}

  # Schedules, a schedule's page and the request that offered it all show the
  # schedule. Until 2026-09-26 they heard of a change from a trigger's NOTIFY
  # and a five-second poll; the context now announces each change it commits,
  # and a lease renewal, which no page shows, stays quiet.
  test "a confirmed and paused schedule reaches the schedule pages and the request that offered it" do
    fixture = delivered_offer!("announced")
    episode_id = fixture.episode.id
    :ok = Schedules.subscribe_schedules()
    :ok = Episodes.subscribe_episode(episode_id)

    assert {:ok, %{schedule: %{id: id, ref: ref, revision: revision}}} =
             Schedules.confirm(confirmation(fixture, "announced"))

    assert_received {:schedule_updated, ^id}
    assert_received {:episode_updated, ^episode_id}

    :ok = Schedules.subscribe_schedule(ref)
    assert {:ok, _paused} = Schedules.set_status(ref, :paused, revision)
    assert_received {:schedule_updated, ^id}
    assert_received {:schedule_updated, ^id}
  end

  test "the exact delivered offer creates one durable schedule and dispatches fresh linked work" do
    fixture = delivered_offer!("confirmed")

    assert {:ok, confirmation} = Schedules.confirm(confirmation(fixture, "confirm"))
    assert confirmation.status == :confirmed
    assert confirmation.schedule.source_episode_id == fixture.episode.id
    assert confirmation.schedule.destination_transport == "slack"
    assert confirmation.schedule.destination_conversation_ref == "slack:T123:C456"
    assert confirmation.schedule.destination_thread_ref == "1787832000.000100"
    assert confirmation.schedule.authority == :read_only
    assert confirmation.schedule.status == :active

    record = Repo.get!(Record, fixture.record.id)
    assert record.status == :confirmed
    assert record.confirmed_episode_id == nil
    assert record.confirmed_by_actor_ref == "slack:user:U123"

    assert {:ok, duplicate} = Schedules.confirm(confirmation(fixture, "confirm-retry"))
    assert duplicate.status == :duplicate
    assert duplicate.schedule.id == confirmation.schedule.id
    assert Repo.aggregate(Schedule, :count, :id) == 1

    due_at = DateTime.add(Repo.now!(), -60, :second)
    make_due!(confirmation.schedule, due_at)

    assert {:ok, claim} = Schedules.claim_due("schedule-worker:one", 60)
    assert claim.schedule.id == confirmation.schedule.id

    assert {:ok, dispatched} =
             Schedules.dispatch(claim.schedule.ref, claim.lease_ref, &policy/1, 900)

    assert dispatched.status == :dispatched
    assert dispatched.occurrence.status == :dispatched
    assert dispatched.occurrence.scheduled_for == due_at
    assert dispatched.episode.linked_episode_id == fixture.episode.id
    assert dispatched.episode.destination_transport == "slack"
    assert dispatched.episode.destination_conversation_ref == "slack:T123:C456"
    assert dispatched.episode.destination_thread_ref == "1787832000.000100"

    assert %Session{
             policy: "ryker-scheduled-read",
             policy_digest: digest,
             repository_ref: nil
           } =
             Repo.get_by!(Session, episode_id: dispatched.episode.id)

    assert digest == @policy.digest

    assert [event] = Ryker.Inspectors.episode_events(dispatched.episode.key)
    assert event.kind == :input_admitted
    assert event.payload["payload"]["content"]["kind"] == "scheduled_task"

    assert event.payload["payload"]["content"]["schedule"]["schedule_ref"] ==
             confirmation.schedule.ref

    assert event.payload["payload"]["content"]["schedule"]["task"] ==
             "Inspect current service health."

    assert {:ok, _} =
             Ryker.Instructions.save(:global, "Global schedule default", 0, "operator:test")

    assert {:ok, _} =
             Ryker.Instructions.save(
               {:channel, "T123", "C456"},
               "Scheduled channel default",
               0,
               "operator:test"
             )

    assert {:ok, scheduled_work} = Custody.claim_next("schedule-instructions-proof", 60, :work)
    assert scheduled_work.episode.id == dispatched.episode.id
    assert {:ok, submission} = Inspectors.submission(scheduled_work)

    assert submission["context"]["custom_instructions"]["global"]["text"] ==
             "Global schedule default"

    assert submission["context"]["custom_instructions"]["channel"]["text"] ==
             "Scheduled channel default"

    assert %{"recent_runs" => [run]} = Automations.detail(dispatched.schedule, 10)
    assert run["run_ref"] == dispatched.occurrence.ref
    assert run["episode_id"] == dispatched.episode.id
    assert run["episode_state"] == "working"
    assert run["outcome"] == "dispatched"

    make_due!(dispatched.schedule, DateTime.add(Repo.now!(), -30, :second))
    assert {:ok, overlap_claim} = Schedules.claim_due("schedule-worker:two", 60)

    assert {:ok, overlap} =
             Schedules.dispatch(
               overlap_claim.schedule.ref,
               overlap_claim.lease_ref,
               &policy/1,
               900
             )

    assert overlap.status == :overlap
    assert Repo.aggregate(ScheduleOccurrence, :count, :id) == 1

    assert Schedules.set_home_status(
             confirmation.schedule.ref,
             :paused,
             confirmation.schedule.revision,
             "slack:user:U123",
             "interaction:schedule:elsewhere",
             %{conversation_prefix: "slack:T999:", transport: "slack"}
           ) == {:error, :schedule_scope_mismatch}

    assert Repo.get!(Schedule, confirmation.schedule.id).status == :active

    assert {:ok, paused} =
             Schedules.set_status(
               confirmation.schedule.ref,
               :paused,
               confirmation.schedule.revision
             )

    assert paused.status == :paused
    assert paused.revision == confirmation.schedule.revision + 1

    assert {:ok, unchanged} =
             Schedules.set_status(confirmation.schedule.ref, :paused, paused.revision)

    assert unchanged.revision == paused.revision

    assert {:ok, resumed} =
             Schedules.set_status(confirmation.schedule.ref, :active, paused.revision)

    assert resumed.status == :active
    assert resumed.revision == paused.revision + 1

    assert {:ok, deleted} =
             Schedules.set_status(confirmation.schedule.ref, :deleted, resumed.revision)

    assert deleted.status == :deleted
    assert deleted.revision == resumed.revision + 1

    assert Schedules.set_status(confirmation.schedule.ref, :active, deleted.revision) ==
             {:error, :schedule_terminal}
  end

  # A schedule keeps running where it was set up: each run pins the
  # environment of the conversation that created it, and with it that
  # environment's Emisar account, as the work that offered it did.
  # get_automation, which a model calls, sorted every Work turn in the
  # database to find each run's latest (2026-10-04 review).
  test "an automation's recent runs read only those runs' own turns" do
    fixture = delivered_offer!("recent-runs")
    assert {:ok, %{schedule: schedule}} = Schedules.confirm(confirmation(fixture, "recent-runs"))
    make_due!(schedule, DateTime.add(Repo.now!(), -60, :second))
    assert {:ok, claim} = Schedules.claim_due("schedule-worker:recent-runs", 60)

    assert {:ok, %{episode: run}} =
             Schedules.dispatch(claim.schedule.ref, claim.lease_ref, &policy/1, 900)

    assert {:ok, %{episode: %{id: claimed}}} = Custody.claim_next("recent-runs", 60, :work)
    assert claimed == run.id
    assert Repo.aggregate(Ryker.Work.Turn, :count) > 1

    {sql, params} = Repo.to_sql(:all, ScheduleOccurrence.Query.recent_runs(schedule.id, 10))

    %{rows: [[[%{"Plan" => plan}]]]} =
      Repo.query!("EXPLAIN (ANALYZE, FORMAT JSON) " <> sql, params)

    assert rows_read(plan, "episode_work_turns") == 1

    assert [%{"episode_id" => episode_id}] =
             Repo.all(ScheduleOccurrence.Query.recent_runs(schedule.id, 10))

    assert episode_id == run.id
  end

  test "a schedule runs in the environment of the conversation that created it" do
    {:ok, settings} = Ryker.Settings.initialize("control-plane:local")

    {:ok, settings} =
      Ryker.Settings.put_emisar_connection(
        %{
          ref: "production",
          display_name: "Production",
          rpc_url: "https://emisar.example/api/mcp/rpc",
          account_ref: "account-production",
          verified_at: @now
        },
        settings.installation.revision,
        "control-plane:local"
      )

    {:ok, settings} =
      Ryker.Settings.put_repository(
        %{ref: "shared-infra"},
        settings.installation.revision,
        "control-plane:local"
      )

    {:ok, _settings} =
      Ryker.Settings.put_environment(
        %{
          ref: "production",
          display_name: "Production",
          emisar_connection_ref: "production",
          repositories: ["shared-infra"]
        },
        settings.installation.revision,
        "control-plane:local"
      )

    fixture = delivered_offer!("environment", environment_ref: "production")
    assert {:ok, confirmation} = Schedules.confirm(confirmation(fixture, "environment"))
    assert confirmation.schedule.environment_ref == "production"

    make_due!(confirmation.schedule, DateTime.add(Repo.now!(), -60, :second))
    assert {:ok, claim} = Schedules.claim_due("schedule-worker:environment", 60)

    assert {:ok, dispatched} =
             Schedules.dispatch(claim.schedule.ref, claim.lease_ref, &policy/1, 900)

    assert %Session{environment_ref: "production", emisar_connection_ref: "production"} =
             Repo.get_by!(Session, episode_id: dispatched.episode.id)

    session = Repo.get_by!(Session, episode_id: dispatched.episode.id)
    assert {:ok, claimed_work} = Custody.claim_next("audit-scheduled-context", 60)
    assert claimed_work.session.id == session.id

    assert {:ok, briefing} =
             Inspectors.submission(claimed_work, connected: %{github: true, slack: true})

    assert briefing["context"]["connected"]["repositories"] == ["shared-infra"]
  end

  test "a scheduled check never substitutes a default environment after its own is removed" do
    {:ok, _} = Ryker.Settings.initialize("control-plane:local")

    {:ok, _} =
      Ryker.Settings.put_environment(
        %{ref: "removed", display_name: "Removed"},
        :current,
        "control-plane:local"
      )

    {:ok, _} =
      Ryker.Settings.put_environment(
        %{ref: "other", display_name: "Other", is_default: true},
        :current,
        "control-plane:local"
      )

    fixture = delivered_offer!("removed-environment", environment_ref: "removed")
    assert {:ok, confirmed} = Schedules.confirm(confirmation(fixture, "removed-environment"))

    assert {:ok, _} =
             Ryker.Settings.delete_environment("removed", :current, "control-plane:local")

    make_due!(confirmed.schedule, DateTime.add(Repo.now!(), -60, :second))
    assert {:ok, claim} = Schedules.claim_due("removed-environment", 60)

    assert Schedules.dispatch(claim.schedule.ref, claim.lease_ref, &policy/1, 900) ==
             {:error, :schedule_environment_unavailable}

    assert Repo.all(ScheduleOccurrence.Query.recent_runs(confirmed.schedule.id, 10)) == []
  end

  test "a scheduled check in an environment without repositories retains its bare placement" do
    {:ok, _} = Ryker.Settings.initialize("control-plane:local")

    {:ok, _} =
      Ryker.Settings.put_environment(
        %{ref: "bare", display_name: "Bare"},
        :current,
        "control-plane:local"
      )

    fixture = delivered_offer!("bare-environment", environment_ref: "bare")
    assert {:ok, confirmed} = Schedules.confirm(confirmation(fixture, "bare-environment"))
    make_due!(confirmed.schedule, DateTime.add(Repo.now!(), -60, :second))
    assert {:ok, claim} = Schedules.claim_due("bare-environment", 60)

    assert {:ok, dispatched} =
             Schedules.dispatch(claim.schedule.ref, claim.lease_ref, &policy/1, 900)

    assert %Session{environment_ref: "bare", repository_ref: nil, repository_context: nil} =
             Repo.get_by!(Session, episode_id: dispatched.episode.id)
  end

  # A schedule runs with write access to the repository its offer names. An
  # offer whose repository the conversation's environment does not let it
  # write is refused when someone confirms it, as settings may have changed
  # since it was made (2026-10-04 review).
  test "a schedule offer naming a repository its environment cannot write is not confirmed" do
    {:ok, settings} = Ryker.Settings.initialize("control-plane:local")

    settings =
      Enum.reduce(~w(ryker elsewhere), settings, fn ref, settings ->
        {:ok, settings} =
          Ryker.Settings.put_repository(
            %{ref: ref, display_name: "acme/#{ref}", github_repository: "acme/#{ref}"},
            settings.installation.revision,
            "control-plane:local"
          )

        settings
      end)

    {:ok, _settings} =
      Ryker.Settings.put_environment(
        %{ref: "production", display_name: "Production", repositories: ["ryker"]},
        settings.installation.revision,
        "control-plane:local"
      )

    foreign =
      delivered_offer!("foreign-repository",
        environment_ref: "production",
        repository: "elsewhere"
      )

    assert Schedules.confirm(confirmation(foreign, "foreign-repository")) ==
             {:error, :schedule_repository_not_writable}

    own = delivered_offer!("own-repository", environment_ref: "production", repository: "ryker")
    assert {:ok, %{schedule: schedule}} = Schedules.confirm(confirmation(own, "own-repository"))
    assert {schedule.repository, schedule.authority} == {"ryker", :repository_write}
    make_due!(schedule, DateTime.add(Repo.now!(), -5, :second))
    episodes = Repo.aggregate(Episode, :count, :id)

    # Losing the policy after confirmation crashed the dispatcher instead of backing off.
    opts =
      Ryker.Schedules.ScheduleRuntime.options!(%{
        worker_ref: "schedule-worker:repository",
        repositories: %{},
        governed_operation_policy: @policy,
        read_only_policy: @policy
      })

    assert Ryker.Schedules.ScheduleDispatcher.run_once(opts.dispatcher_options) ==
             {:ok, {:deferred, :schedule_policy_unavailable}}

    deferred = Repo.get!(Schedule, schedule.id)
    assert deferred.failure_count == 1
    assert is_nil(deferred.lease_ref)
    assert Repo.aggregate(Episode, :count, :id) == episodes
  end

  # The lease can outlive the automation and used to start an extra episode.
  test "a schedule that expires before dispatch creates no new work" do
    fixture = delivered_offer!("expired")
    assert {:ok, %{schedule: schedule}} = Schedules.confirm(confirmation(fixture, "expired"))
    make_due!(schedule, DateTime.add(Repo.now!(), -5, :second))
    assert {:ok, claim} = Schedules.claim_due("schedule-worker:expired", 60)
    expire!(schedule)
    assert {:ok, result} = Schedules.dispatch(claim.schedule.ref, claim.lease_ref, &policy/1, 900)
    assert {result.status, Repo.aggregate(Episode, :count, :id)} == {:expired, 1}
  end

  # The confirmed offer message is rebuilt from its records on every repaint;
  # the schedule it created, with its current revision and status, must travel
  # with the record or the message can neither describe nor remove it.
  test "a confirmed schedule offer carries its saved schedule through the reply projection" do
    fixture = delivered_offer!("projection")
    assert {:ok, confirmation} = Schedules.confirm(confirmation(fixture, "projection"))
    record = Repo.get!(Record, fixture.record.id)

    assert [%{"presentation" => %{"entity" => entity}}] =
             ReplyRecords.documents("slack", fixture.episode.id, [record])

    assert entity["kind"] == "schedule"
    assert entity["ref"] == confirmation.schedule.ref
    assert entity["revision"] == confirmation.schedule.revision
    assert entity["status"] == "active"
    assert entity["removable"] == true
    assert entity["notice"] == "Schedule saved"
    assert entity["title"] == "Daily service health"
    assert entity["instructions"] == "Inspect current service health."
    assert entity["saved_by"] == "slack:user:U123"

    assert ["When", "Every day at 13:00 UTC"] in entity["facts"]
    assert ["Channel", %{"channel_ref" => "C456"}] in entity["facts"]
    assert ["Expires", "No expiry"] in entity["facts"]
    assert ["Access", "Read-only"] in entity["facts"]
    assert Enum.any?(entity["facts"], &match?(["Next run", _], &1))

    assert {:ok, deleted} =
             Schedules.set_status(
               confirmation.schedule.ref,
               :deleted,
               confirmation.schedule.revision
             )

    assert [%{"presentation" => %{"entity" => gone}}] =
             ReplyRecords.documents("slack", fixture.episode.id, [record])

    assert gone["status"] == "deleted"
    assert gone["removable"] == false
    assert gone["revision"] == deleted.revision
    assert gone["notice"] == "Schedule deleted"
    refute Enum.any?(gone["facts"], &match?(["Next run", _], &1))

    assert [%{"status" => "open"} = open] =
             ReplyRecords.documents("slack", fixture.episode.id, [%{record | status: :open}])

    refute Map.has_key?(open, "presentation")
  end

  # The delete dialog was a hand-written Card Lab specimen with no test behind
  # it, and it is the last thing an operator reads before a destructive press:
  # it has to name this schedule, say what stops, and say what survives. A card
  # state nobody drives from a real record is only a claim — the 2026-09-12
  # audit found one such claim ("the parked state clears native activity") was
  # false, and a thread had been told "is working..." every 90 seconds ever
  # since.
  test "deleting a saved schedule is confirmed against that schedule by name" do
    fixture = delivered_offer!("delete-dialog")
    assert {:ok, confirmation} = Schedules.confirm(confirmation(fixture, "delete-dialog"))
    schedule = confirmation.schedule
    record = Repo.get!(Record, fixture.record.id)

    assert [document] = ReplyRecords.documents("slack", fixture.episode.id, [record])
    assert {:ok, rendered} = Renderer.render(%{"message" => "Saved.", "records" => [document]})

    assert [delete] = List.last(rendered["blocks"])["elements"]
    assert delete["action_id"] == "ryker_delete_schedule"
    assert delete["style"] == "danger"
    assert delete["value"] == "schedule-control:#{schedule.ref}:1"
    assert delete["text"]["text"] == "Delete schedule"
    assert delete["confirm"]["title"]["text"] == "Delete schedule?"

    assert delete["confirm"]["text"]["text"] ==
             ~s(Stop future runs of "Daily service health". Already-started work and its history remain.)

    assert delete["confirm"]["confirm"]["text"] == "Delete schedule"
    assert delete["confirm"]["deny"]["text"] == "Cancel"

    # A paused schedule is still removable, and the control follows its revision.
    assert {:ok, paused} = Schedules.set_status(schedule.ref, :paused, schedule.revision)
    assert [paused_document] = ReplyRecords.documents("slack", fixture.episode.id, [record])

    assert {:ok, rendered} =
             Renderer.render(%{"message" => "Saved.", "records" => [paused_document]})

    assert [paused_delete] = List.last(rendered["blocks"])["elements"]
    assert paused_delete["value"] == "schedule-control:#{schedule.ref}:#{paused.revision}"
    assert paused_delete["confirm"]["title"]["text"] == "Delete schedule?"

    # Once it is gone there is nothing left to confirm.
    assert {:ok, _deleted} = Schedules.set_status(schedule.ref, :deleted, paused.revision)
    assert [deleted_document] = ReplyRecords.documents("slack", fixture.episode.id, [record])

    assert {:ok, rendered} =
             Renderer.render(%{"message" => "Saved.", "records" => [deleted_document]})

    refute Enum.any?(rendered["blocks"], &(&1["type"] == "actions"))
    assert inspect(rendered) =~ "Schedule deleted"

    # The deleted card read "Schedule deleted · saved by @Andrew · <when it was saved>", as if
    # that person had deleted it then (manual test, 2026-10-09); Ryker records no deleter.
    footer =
      rendered["blocks"]
      |> Enum.filter(&(&1["type"] == "context"))
      |> Enum.map(&hd(&1["elements"])["text"])
      |> Enum.find(&(&1 =~ "Schedule deleted"))

    assert footer == "Schedule deleted"
  end

  test "a stale skipped occurrence is recorded without starting work" do
    fixture = delivered_offer!("misfire")
    assert {:ok, confirmation} = Schedules.confirm(confirmation(fixture, "misfire"))

    make_due!(confirmation.schedule, DateTime.add(Repo.now!(), -3_600, :second))

    assert {:ok, claim} = Schedules.claim_due("schedule-worker:misfire", 60)
    assert {:ok, missed} = Schedules.dispatch(claim.schedule.ref, claim.lease_ref, &policy/1, 60)
    assert missed.status == :missed
    assert missed.occurrence.status == :missed
    assert missed.occurrence.child_episode_id == nil
    assert missed.occurrence.missed_reason == "outside_misfire_grace"
    assert Repo.aggregate(Episode, :count, :id) == 1
  end

  test "crossed and undelivered controls cannot activate a schedule" do
    fixture = delivered_offer!("crossed")

    crossed =
      fixture
      |> confirmation("crossed")
      |> put_in([:target, :message_ref], "1787832999.999999")

    assert Schedules.confirm(crossed) == {:error, :schedule_offer_delivery_mismatch}
    assert Repo.get!(Record, fixture.record.id).status == :open
    assert Repo.aggregate(Schedule, :count, :id) == 0

    Repo.update_all(Record, set: [status: :dismissed])
    assert Schedules.confirm(confirmation(fixture, "stale")) == {:error, :schedule_offer_stale}
  end

  test "schedule leases renew, defer bounded failures, and reject invalid policy authority" do
    fixture = delivered_offer!("lease")
    assert {:ok, confirmed} = Schedules.confirm(confirmation(fixture, "lease"))
    make_due!(confirmed.schedule, DateTime.add(Repo.now!(), -1, :second))

    assert {:ok, claim} = Schedules.claim_due("schedule-worker:lease", 60)
    assert {:ok, renewed} = Schedules.renew(claim.schedule.ref, claim.lease_ref, 120)
    assert DateTime.compare(renewed.lease_expires_at, claim.schedule.lease_expires_at) == :gt

    assert Schedules.renew(claim.schedule.ref, "wrong-lease", 60) ==
             {:error, :schedule_lease_lost}

    assert Schedules.dispatch(claim.schedule.ref, claim.lease_ref, fn _ -> {:ok, %{}} end, 60) ==
             {:error, :schedule_policy_unavailable}

    reason = {:temporary_failure, String.duplicate("x", 8_000)}
    assert {:ok, deferred} = Schedules.defer(claim.schedule.ref, claim.lease_ref, 30, reason)
    assert deferred.failure_count == 1
    assert deferred.lease_ref == nil
    assert byte_size(deferred.last_error) <= 4_096
    assert Schedules.claim_due("schedule-worker:too-soon", 60) == {:ok, nil}
  end

  test "expired due schedules are terminalized without starving the next claim" do
    fixture = delivered_offer!("expired")
    assert {:ok, confirmed} = Schedules.confirm(confirmation(fixture, "expired"))
    now = Repo.now!()

    Repo.update_all(
      from(schedule in Schedule, where: schedule.id == ^confirmed.schedule.id),
      set: [
        expires_at: DateTime.add(now, -1, :second),
        next_occurrence_at: DateTime.add(now, -2, :second)
      ]
    )

    assert Schedules.claim_due("schedule-worker:expired", 60) == {:ok, nil}
    assert Repo.get!(Schedule, confirmed.schedule.id).status == :expired
  end

  test "a schedule that was missed stays missed and runs next time" do
    # A schedule used to carry a choice about missed runs, and the card had to
    # explain it: "Missed runs — Run the latest missed occurrence". Nobody wants
    # a morning check firing at four in the afternoon because the host was down;
    # a missed run is recorded as missed and the next one runs on time.
    fixture =
      delivered_offer!("missed",
        recurrence: %{
          "every_seconds" => 300,
          "kind" => "interval",
          "starts_at" => DateTime.to_iso8601(DateTime.add(@now, 300, :second))
        }
      )

    assert {:ok, confirmed} = Schedules.confirm(confirmation(fixture, "missed"))
    now = Repo.now!()
    make_due!(confirmed.schedule, DateTime.add(now, -3_601, :second))

    assert {:ok, claim} = Schedules.claim_due("schedule-worker:missed", 60)

    assert {:ok, dispatched} =
             Schedules.dispatch(claim.schedule.ref, claim.lease_ref, &policy/1, 60)

    assert dispatched.status == :missed
    assert dispatched.occurrence.status == :missed

    assert DateTime.compare(dispatched.schedule.next_occurrence_at, now) == :gt
  end

  test "a one-time schedule completes after its only exact occurrence" do
    fixture =
      delivered_offer!("once",
        recurrence: %{
          "at" => DateTime.to_iso8601(DateTime.add(@now, 3_600, :second)),
          "kind" => "once"
        }
      )

    assert {:ok, confirmed} =
             Schedules.confirm(
               confirmation(fixture, "once")
               |> Map.update!(:occurred_at, &DateTime.to_iso8601/1)
             )

    make_due!(confirmed.schedule, DateTime.add(Repo.now!(), -1, :second))
    assert {:ok, claim} = Schedules.claim_due("schedule-worker:once", 60)

    assert {:ok, dispatched} =
             Schedules.dispatch(claim.schedule.ref, claim.lease_ref, &policy/1, 0)

    assert dispatched.schedule.status == :completed
    assert dispatched.schedule.next_occurrence_at == nil
    assert Schedules.claim_due("schedule-worker:once-retry", 60) == {:ok, nil}
  end

  # On 2026-09-27 an idle install committed about 125 transactions a second;
  # the schedule worker read its table every second. It now sleeps until a
  # schedule is announced or its next occurrence falls due, so a schedule
  # confirmed while it sleeps has to wake it, and its occurrence to run on
  # time rather than at the end of a safety-net interval.
  test "a schedule confirmed while the worker is idle runs at its occurrence" do
    worker = start_supervised!({ScheduleWorker, sleeping_worker("schedule-worker:woken")})
    # Its first poll found nothing, and its next timer is a minute away.
    _state = :sys.get_state(worker)

    confirmed = confirm_once!("worker-woken", 1_500)

    refute ran?(confirmed.schedule)
    assert eventually(fn -> ran?(confirmed.schedule) end, 2_500)
  end

  test "a schedule whose occurrence falls due runs then, not at the safety-net interval" do
    confirmed = confirm_once!("worker-due", 1_500)
    start_supervised!({ScheduleWorker, sleeping_worker("schedule-worker:due")})

    refute eventually(fn -> ran?(confirmed.schedule) end, 500)
    assert eventually(fn -> ran?(confirmed.schedule) end, 2_000)
  end

  test "run now is audited once and never moves the recurring cadence" do
    start_supervised!(
      {Ryker.Slack.Names,
       workspace: "T123",
       workspace_url: "https://example-team.slack.com",
       fetch: fn _ -> {:error, :unavailable} end}
    )

    fixture = delivered_offer!("run-now")
    assert {:ok, confirmed} = Schedules.confirm(confirmation(fixture, "run-now"))
    original_next = confirmed.schedule.next_occurrence_at
    scope = %{conversation_prefix: "slack:T123:", transport: "slack"}

    assert Enum.any?(
             AppHomeProjection.snapshot("T123", "U123", MapSet.new(["C456"])).schedules,
             fn row ->
               row.ref == confirmed.schedule.ref and row.title == "Daily service health" and
                 row.status == :active and row.next_occurrence_at == original_next and
                 row.url ==
                   "https://example-team.slack.com/archives/C456/p1787832000000100"
             end
           )

    assert {:ok, first} =
             Schedules.run_now(
               confirmed.schedule.ref,
               confirmed.schedule.revision,
               "slack:user:U123",
               "interaction:run-now",
               scope,
               &policy/1
             )

    assert first.status == :recorded
    assert first.outcome["status"] == "dispatched"
    assert is_binary(first.outcome["episode_id"])
    assert is_binary(first.outcome["run_ref"])

    cadence = Repo.get!(Schedule, confirmed.schedule.id)
    assert cadence.status == :active
    assert cadence.revision == confirmed.schedule.revision + 1
    assert cadence.next_occurrence_at == original_next

    assert %ScheduleOccurrence{trigger: :manual} =
             Repo.get_by!(ScheduleOccurrence, ref: first.outcome["run_ref"])

    assert {:ok, duplicate} =
             Schedules.run_now(
               confirmed.schedule.ref,
               confirmed.schedule.revision,
               "slack:user:U123",
               "interaction:run-now",
               scope,
               &policy/1
             )

    assert duplicate.status == :duplicate
    assert duplicate.outcome == first.outcome
    assert Repo.aggregate(ScheduleOccurrence, :count, :id) == 1

    assert Schedules.run_now(
             confirmed.schedule.ref,
             cadence.revision,
             "slack:user:U123",
             "interaction:run-now-overlap",
             scope,
             &policy/1
           ) == {:error, :schedule_occurrence_active}

    assert Schedules.run_now(
             confirmed.schedule.ref,
             cadence.revision,
             "slack:user:U123",
             "interaction:run-now-crossed",
             %{conversation_prefix: "slack:T999:", transport: "slack"},
             &policy/1
           ) == {:error, :schedule_scope_mismatch}
  end

  test "an elapsed schedule cannot dispatch or survive a stale App Home control" do
    fixture = delivered_offer!("expired-home-run")
    assert {:ok, confirmed} = Schedules.confirm(confirmation(fixture, "expired-home-run"))
    expire!(confirmed.schedule)
    scope = %{conversation_prefix: "slack:T123:", transport: "slack"}
    episode_count = Repo.aggregate(Episode, :count, :id)
    occurrence_count = Repo.aggregate(ScheduleOccurrence, :count, :id)

    assert {:ok, run_receipt} =
             Schedules.run_now(
               confirmed.schedule.ref,
               confirmed.schedule.revision,
               "slack:user:U123",
               "interaction:expired-home-run",
               scope,
               fn _schedule -> flunk("an expired schedule must not resolve a dispatch policy") end
             )

    assert run_receipt.status == :recorded
    assert run_receipt.outcome["status"] == "expired"
    assert Repo.get!(Schedule, confirmed.schedule.id).status == :expired
    assert Repo.aggregate(Episode, :count, :id) == episode_count
    assert Repo.aggregate(ScheduleOccurrence, :count, :id) == occurrence_count

    deleted_fixture = delivered_offer!("expired-home-deleted")

    assert {:ok, deleted} =
             Schedules.confirm(confirmation(deleted_fixture, "expired-home-deleted"))

    expire!(deleted.schedule, :deleted)

    assert Schedules.run_now(
             deleted.schedule.ref,
             deleted.schedule.revision,
             "slack:user:U123",
             "interaction:expired-home-deleted",
             scope,
             fn _schedule -> flunk("deleted work must not resolve a dispatch policy") end
           ) == {:error, :schedule_terminal}

    assert Repo.get!(Schedule, deleted.schedule.id).status == :deleted

    for {suffix, starting_status, requested_status} <- [
          {"pause", :active, :paused},
          {"resume", :paused, :active}
        ] do
      fixture = delivered_offer!("expired-home-#{suffix}")

      assert {:ok, control} =
               Schedules.confirm(confirmation(fixture, "expired-home-#{suffix}"))

      expire!(control.schedule, starting_status)

      assert {:ok, receipt} =
               Schedules.set_home_status(
                 control.schedule.ref,
                 requested_status,
                 control.schedule.revision,
                 "slack:user:U123",
                 "interaction:expired-home-#{suffix}",
                 scope
               )

      assert receipt.status == :recorded
      assert receipt.outcome["status"] == "expired"
      assert Repo.get!(Schedule, control.schedule.id).status == :expired
    end
  end

  test "the local operator can run a schedule through the same audited occurrence path" do
    fixture = delivered_offer!("operator-run-now")
    assert {:ok, confirmed} = Schedules.confirm(confirmation(fixture, "operator-run-now"))
    original_next = confirmed.schedule.next_occurrence_at

    assert {:ok, receipt} =
             Schedules.run_now_for_operator(
               confirmed.schedule.ref,
               confirmed.schedule.revision,
               "control-plane:local",
               "control-plane:run-schedule:operator-run-now:1",
               &policy/1
             )

    assert receipt.status == :recorded

    assert %ScheduleOccurrence{trigger: :manual} =
             Repo.get_by!(ScheduleOccurrence, ref: receipt.outcome["run_ref"])

    stored = Repo.get!(Schedule, confirmed.schedule.id)
    assert stored.next_occurrence_at == original_next
    assert stored.revision == confirmed.schedule.revision + 1
  end

  test "App Home lifecycle retries cannot overwrite a newer schedule decision" do
    fixture = delivered_offer!("home-lifecycle")
    assert {:ok, confirmed} = Schedules.confirm(confirmation(fixture, "home-lifecycle"))
    schedule = confirmed.schedule
    scope = %{conversation_prefix: "slack:T123:", transport: "slack"}

    assert {:ok, paused_receipt} =
             Schedules.set_home_status(
               schedule.ref,
               :paused,
               schedule.revision,
               "slack:user:U123",
               "interaction:schedule:pause",
               scope
             )

    assert paused_receipt.status == :recorded
    assert paused_receipt.outcome["status"] == "paused"
    paused = Repo.get!(Schedule, schedule.id)

    assert {:ok, resumed_receipt} =
             Schedules.set_home_status(
               schedule.ref,
               :active,
               paused.revision,
               "slack:user:U123",
               "interaction:schedule:resume",
               scope
             )

    assert resumed_receipt.status == :recorded
    assert resumed_receipt.outcome["status"] == "active"

    assert {:ok, duplicate} =
             Schedules.set_home_status(
               schedule.ref,
               :paused,
               schedule.revision,
               "slack:user:U123",
               "interaction:schedule:pause",
               scope
             )

    assert duplicate.status == :duplicate
    assert Repo.get!(Schedule, schedule.id).status == :active
  end

  test "the next recurrence at or beyond expiry terminalizes the schedule" do
    fixture = delivered_offer!("next-expired")
    assert {:ok, confirmed} = Schedules.confirm(confirmation(fixture, "next-expired"))
    now = Repo.now!()
    due_at = DateTime.add(now, -1, :second)

    assert {:ok, next_at} =
             ScheduleRecurrence.next_after(
               confirmed.schedule.recurrence,
               confirmed.schedule.timezone,
               due_at
             )

    Repo.update_all(
      from(schedule in Schedule, where: schedule.id == ^confirmed.schedule.id),
      set: [
        expires_at: next_at,
        next_occurrence_at: due_at
      ]
    )

    assert {:ok, claim} = Schedules.claim_due("schedule-worker:next-expired", 60)

    assert {:ok, dispatched} =
             Schedules.dispatch(claim.schedule.ref, claim.lease_ref, &policy/1, 0)

    assert dispatched.schedule.status == :expired
    assert dispatched.schedule.next_occurrence_at == nil
  end

  test "public schedule controls reject malformed authority and missing resources" do
    assert {:error, _reason} = Schedules.confirm(%{})
    assert {:error, _reason} = Schedules.confirm(actor_ref: "duplicate", actor_ref: "duplicate")
    assert {:error, _reason} = Schedules.claim_due("", 0)
    assert {:error, _reason} = Schedules.dispatch("schedule", "lease", :not_a_resolver, 0)
    assert {:error, _reason} = Schedules.dispatch("schedule", "lease", &policy/1, -1)
    assert {:error, _reason} = Schedules.renew("schedule", "lease", 0)
    assert {:error, _reason} = Schedules.defer("schedule", "lease", 0, :failed)
    assert {:error, _reason} = Schedules.set_status("schedule", :unknown, 1)
    assert {:error, _reason} = Schedules.set_home_status("schedule", :active, 1, "a", "b", %{})
    assert {:error, _reason} = Schedules.run_now("", 1, "", "", %{}, :not_a_resolver)
    assert {:error, _reason} = Schedules.run_now_for_operator("", 1, "", "", :not_a_resolver)
    assert Schedules.set_status("missing-schedule", :active, 1) == {:error, :schedule_not_found}
  end

  defp delivered_offer!(suffix, options \\ []) do
    episode_id = Ecto.UUID.generate()

    command =
      EpisodeFixtures.admit_input(%{
        destination: %{
          conversation_ref: "slack:T123:C456",
          thread_ref: "1787832000.000100",
          transport: "slack"
        },
        episode_id: episode_id,
        episode_key: "schedule-offer-source:#{suffix}:#{episode_id}",
        native_input_id: "slack-message:schedule-offer:#{suffix}:#{episode_id}",
        occurred_at: @now,
        turn_ref: "turn:schedule-offer:#{suffix}:#{episode_id}"
      })

    assert {:ok, transition} = Episodes.apply(command)

    assert {:ok, _session} =
             WorkSessions.pin_episode(episode_id, "ryker-read", String.duplicate("a", 64),
               environment_ref: Keyword.get(options, :environment_ref)
             )

    assert {:ok, claim} = Custody.claim_next("worker:schedule-offer:#{suffix}", 60, :work)

    repository = Keyword.get(options, :repository)

    payload = %{
      "authority" => if(repository, do: "repository_write", else: "read_only"),
      "expires_at" => Keyword.get(options, :expires_at),
      "recurrence" =>
        Keyword.get(options, :recurrence, %{"kind" => "daily", "time" => "13:00:00"}),
      "repository" => repository,
      "task" => "Inspect current service health.",
      "timezone" => "Etc/UTC",
      "title" => "Daily service health"
    }

    assert {:ok, record} =
             Records.create(
               Records.token(claim.turn),
               "schedule-offer",
               "schedule_offer",
               payload
             )

    assert {:ok, submission} =
             Submission.new(
               %{"episode_id" => episode_id},
               "Offer the requested schedule.",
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
               "coop-session:schedule-offer:#{suffix}"
             )

    assert {:ok, turn} =
             Custody.bind_turn(
               episode_id,
               claim.turn.turn_ref,
               claim.lease_ref,
               session.generation,
               claim.turn.submit_generation,
               "coop-turn:schedule-offer:#{suffix}"
             )

    candidate = ~s({"delivery":"reply","message":"I can schedule that."})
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
               "message" => "I can schedule that.",
               "outcome" => %{
                 "artifact_refs" => [],
                 "record_refs" => [record.ref],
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
               "validation-receipt:schedule-offer:#{suffix}"
             )

    assert {:ok, delivery_claim} =
             Custody.claim_next("delivery:schedule-offer:#{suffix}", 60, :delivery)

    assert {:ok, receipt} =
             DeliveryReceipt.new(
               accepted.turn.delivery_ref,
               "slack",
               "slack:T123:C456",
               "1787832000.000100",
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

    %{episode: settled.episode, receipt: receipt, record: record}
  end

  # A one-time schedule whose only occurrence is `after_ms` from now.
  defp confirm_once!(suffix, after_ms) do
    now = DateTime.utc_now()
    at = now |> DateTime.add(after_ms, :millisecond) |> DateTime.to_iso8601()
    fixture = delivered_offer!(suffix, recurrence: %{"at" => at, "kind" => "once"})

    {:ok, confirmed} =
      fixture
      |> confirmation(suffix)
      |> Map.put(:occurred_at, DateTime.to_iso8601(now))
      |> Schedules.confirm()

    confirmed
  end

  defp ran?(schedule) do
    Repo.exists?(
      from(occurrence in ScheduleOccurrence, where: occurrence.schedule_id == ^schedule.id)
    )
  end

  defp sleeping_worker(worker_ref) do
    [
      dispatcher_options: [
        lease_seconds: 60,
        misfire_grace_seconds: 900,
        policy_resolver: &policy/1,
        retry_base_seconds: 5,
        retry_max_seconds: 60,
        worker_ref: worker_ref
      ],
      idle_interval_ms: 60_000,
      poll_interval_ms: 60_000
    ]
  end

  defp confirmation(fixture, suffix) do
    %{
      actor_ref: "slack:user:U123",
      confirmation_ref: "interaction:#{suffix}",
      occurred_at: @now,
      record_ref: fixture.record.ref,
      target: %{
        conversation_ref: fixture.receipt["conversation_ref"],
        message_ref: fixture.receipt["message_ref"],
        thread_ref: fixture.receipt["thread_ref"],
        transport: fixture.receipt["transport"]
      }
    }
  end

  defp make_due!(schedule, at) do
    Repo.update_all(
      from(stored in Schedule, where: stored.id == ^schedule.id),
      set: [
        lease_expires_at: nil,
        lease_owner: nil,
        lease_ref: nil,
        next_attempt_at: nil,
        next_occurrence_at: at
      ]
    )
  end

  defp expire!(schedule, status \\ :active) do
    Repo.update_all(
      from(stored in Schedule, where: stored.id == ^schedule.id),
      set: [expires_at: DateTime.add(Repo.now!(), -1, :second), status: status]
    )
  end

  defp policy(_schedule), do: {:ok, @policy}

  # The rows a query plan's nodes read from `table`, over every loop.
  defp rows_read(%{} = node, table) do
    own =
      if node["Relation Name"] == table,
        do: node["Actual Rows"] * node["Actual Loops"],
        else: 0

    own + (node |> Map.get("Plans", []) |> Enum.map(&rows_read(&1, table)) |> Enum.sum())
  end
end
