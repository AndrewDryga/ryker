defmodule Ryker.Slack.SessionStopsTest do
  use Ryker.DataCase, async: false
  alias Ryker.ControlPlane.EpisodeTrace
  alias Ryker.Delivery
  alias Ryker.Episodes
  alias Ryker.Fixtures.Episodes, as: EpisodeFixtures
  alias Ryker.Fixtures.WorkSessions
  alias Ryker.Ingress.Inbox
  alias Ryker.Repo
  alias Ryker.Slack.{Gateway, Input, Names, Operators, SessionStopNotice, SessionStopNotices}
  alias Ryker.Slack.{ThreadStatuses, ThreadStatusReceipt, ThreadStatusReceipts}
  alias Ryker.Work.{Cancellation, Custody, Turn}

  @workspace "T123"
  @thread "1788268000.000100"

  # Slack's documented event has no streaming message when it stops a run
  # before the bot has started streaming a reply.
  test "the native button stops the displayed work and keeps the operator as its actor" do
    start_supervised!(
      {Names,
       workspace: @workspace,
       known: [{"U123", "Work requester"}],
       interval: 60_000,
       fetch: fn
         "U456" -> {:ok, "Review operator"}
         _ref -> {:error, :unavailable}
       end}
    )

    destination = destination()
    claim = claim_work!(destination)
    shown_at = DateTime.add(claim.turn.inserted_at, 1, :microsecond)

    record_status!(
      destination,
      "episode",
      claim.episode.id,
      "working",
      shown_at,
      claim.turn.turn_ref
    )

    click_at = DateTime.add(shown_at, 1, :microsecond)
    envelope = stop_event(destination, click_at, "U456")

    denied = put_in(envelope, ["payload", "event", "user"], "U123")
    assert Gateway.handle_envelope(denied, settings()) == {:ack, {:native_stop, :denied}}
    assert Repo.get!(Turn, claim.turn.id).status == :pending

    other_thread = put_in(envelope, ["payload", "event", "thread_ts"], "1788268001.000100")
    assert Gateway.handle_envelope(other_thread, settings()) == {:ack, {:native_stop, :stale}}
    assert Repo.get!(Turn, claim.turn.id).status == :pending

    assert Gateway.handle_envelope(envelope, settings()) == {:ack, {:native_stop, :stopping}}
    assert Gateway.handle_envelope(envelope, settings()) == {:ack, {:native_stop, :stale}}

    saved = Repo.get!(Turn, claim.turn.id)
    assert saved.status == :cancel_pending
    assert saved.cancellation_intent["stop"]["actor_ref"] == "slack:user:U456"
    assert saved.cancellation_intent["stop"]["occurred_at"] == DateTime.to_iso8601(click_at)
    assert saved.cancellation_intent["stop"]["source"] == "slack_session"

    assert {:ok, stopper} = Custody.claim_next("native-slack-stop-settlement", 60, :work)

    assert {:ok, proof} =
             Cancellation.absent_receipt(
               "ryker:work:create:#{claim.session.id}:g#{claim.session.create_generation}",
               nil,
               nil,
               nil,
               nil
             )

    assert {:ok, _settled} =
             Custody.settle_cancellation(
               claim.episode.id,
               claim.episode.key,
               claim.turn.turn_ref,
               stopper.lease_ref,
               proof
             )

    stopped = Repo.get!(Turn, claim.turn.id)
    assert stopped.status == :blocked

    assert %Delivery.PlatformAction{
             tool: :slack_stop_notice,
             document: %{"message" => "Stopped this run."}
           } =
             Repo.get_by!(Delivery.PlatformAction, turn_id: stopped.id)

    assert {:ok, _resumed} =
             Custody.retry_blocked(claim.episode.key, Custody.recovery_fingerprint(stopped))

    previous = Repo.get!(Turn, stopped.id)
    assert previous.status == :superseded
    assert previous.operator_stop == stopped.cancellation_intent["stop"]

    [step] =
      [previous]
      |> EpisodeTrace.Work.turn_steps([claim.session], [])
      |> Enum.filter(&(&1.title == "Stop requested"))

    assert step.actor == "@Review operator"
    assert step.actor == stopped.cancellation_intent["stop"]["display_name"]
  end

  for phase <- ~w(queued working) do
    test "a delayed native Stop leaves the replacement of a #{phase} turn alone" do
      destination = destination()
      claim = claim_work!(destination)
      click_at = DateTime.add(claim.turn.inserted_at, -1, :second)

      record_status!(
        destination,
        "episode",
        claim.episode.id,
        unquote(phase),
        DateTime.add(click_at, -1),
        "turn:a-displayed-owner"
      )

      envelope = stop_event(destination, click_at, "U456")

      assert Gateway.handle_envelope(envelope, settings()) == {:ack, {:native_stop, :stale}}
      assert Repo.get!(Turn, claim.turn.id).status == :pending
    end
  end

  test "a click while Slack acknowledges the first working status retries and stops that run" do
    destination = destination()
    claim = claim_work!(destination)

    assert {:ok, _statuses} =
             ThreadStatuses.reconcile(
               @workspace,
               [
                 %{
                   channel_ref: destination.channel,
                   thread_ref: @thread,
                   origin_kind: "episode",
                   origin_id: claim.episode.id,
                   origin_turn_ref: claim.turn.turn_ref,
                   phase: :working,
                   status: "is working…"
                 }
               ],
               3_000,
               90_000
             )

    assert {:ok, status} = ThreadStatuses.claim_next("native-stop-status", @workspace, 30)
    sent_at = DateTime.utc_now()
    click_at = DateTime.utc_now()
    envelope = stop_event(destination, click_at, "U456")
    assert Gateway.handle_envelope(envelope, settings()) == {:retry, :slack_stop_status_in_flight}
    assert Repo.get!(Turn, claim.turn.id).status == :pending

    assert {:ok, _receipt} = ThreadStatusReceipts.record(status, :ok, sent_at)
    assert {:ok, _status} = ThreadStatuses.confirm(status.id, status.lease_ref, status.generation)
    assert Gateway.handle_envelope(envelope, settings()) == {:ack, {:native_stop, :stopping}}
    assert Repo.get!(Turn, claim.turn.id).status == :cancel_pending
  end

  test "the native button stops the displayed Work owner before a worker claims the run" do
    destination = destination()
    episode = admit_work!(destination)
    shown_at = DateTime.utc_now()
    record_status!(destination, "episode", episode.id, "working", shown_at, episode.owner_ref)
    envelope = stop_event(destination, DateTime.add(shown_at, 1, :microsecond), "U456")

    assert Gateway.handle_envelope(envelope, settings()) == {:ack, {:native_stop, :stopped}}

    assert %Turn{status: :blocked, operator_stop: %{"actor_ref" => "slack:user:U456"}} =
             Repo.get_by!(Turn, episode_id: episode.id)
  end

  # Slack's native Stop has no owner ID. Applying a delayed click to the
  # thread's hourglass could silently discard a different queued request.
  test "native Stop ignores queue markers and retires the displayed admission" do
    destination = destination()

    assert {:ok, input} =
             Input.new(%{
               actor: %{kind: :user, ref: "U123"},
               channel_ref: destination.channel,
               content: %{"text" => "Check the release."},
               event_kind: :message,
               event_ref: "Ev-#{Ecto.UUID.generate()}",
               message_ref: @thread,
               occurred_at: DateTime.utc_now(),
               revision: 1,
               thread_ref: @thread,
               workspace_ref: @workspace
             })

    assert {:ok, %{entry: entry}} = Inbox.record(input)
    queued_at = DateTime.utc_now()

    for {phase, offset} <- [{"queued", 0}, {"admission_retry", 2}] do
      shown_at = DateTime.add(queued_at, offset, :microsecond)
      record_status!(destination, "input", entry.id, phase, shown_at)
      envelope = stop_event(destination, DateTime.add(shown_at, 1, :microsecond), "U456")
      assert Gateway.handle_envelope(envelope, settings()) == {:ack, {:native_stop, :stale}}
      assert Repo.get!(Inbox.Entry, entry.id).status == :pending
    end

    shown_at = DateTime.add(queued_at, 4, :microsecond)
    record_status!(destination, "input", entry.id, "admitting", shown_at)
    envelope = stop_event(destination, DateTime.add(shown_at, 1, :microsecond), "U456")

    assert Gateway.handle_envelope(envelope, settings()) == {:ack, {:native_stop, :stopped}}
    assert Gateway.handle_envelope(envelope, settings()) == {:ack, {:native_stop, :stopped}}

    saved = Repo.get!(Inbox.Entry, entry.id)
    assert saved.status == :decided
    assert saved.decision_action == :ignore
    assert saved.lease_ref == nil

    assert [notice] = Repo.all(SessionStopNotice)
    assert notice.actor["actor_ref"] == "slack:user:U456"

    outcome =
      SessionStopNotices.deliver_due(@workspace, fn note ->
        assert note.conversation_ref == destination.conversation
        assert note.thread_ref == @thread
        assert note.ref == notice.ref
        assert note.frozen_at == notice.inserted_at
        assert note.message == "Stopped the queued request."
        {:ok, {:posted, %{"channel" => destination.channel}}}
      end)

    assert outcome == :written

    assert SessionStopNotices.deliver_due(@workspace, fn _note -> flunk("duplicate note") end) ==
             :idle
  end

  defp destination do
    channel = "C" <> (Ecto.UUID.generate() |> String.replace("-", "") |> String.upcase())
    %{channel: channel, conversation: "slack:#{@workspace}:#{channel}"}
  end

  defp claim_work!(destination) do
    _episode = admit_work!(destination)
    assert {:ok, claim} = Custody.claim_next("native-slack-stop", 60, :work)
    claim
  end

  defp admit_work!(destination) do
    id = Ecto.UUID.generate()

    assert {:ok, _transition} =
             Episodes.apply(
               EpisodeFixtures.admit_input(%{
                 actor_ref: "slack:user:U123",
                 episode_id: id,
                 episode_key: "native-slack-stop:#{id}",
                 destination: %{
                   conversation_ref: destination.conversation,
                   thread_ref: @thread,
                   transport: "slack"
                 }
               })
             )

    assert {:ok, _session} =
             WorkSessions.pin_episode(id, "conversation-read-only", String.duplicate("b", 64))

    Repo.get!(Episodes.Episode, id)
  end

  defp record_status!(destination, kind, id, phase, shown_at, owner \\ nil) do
    Repo.insert!(%ThreadStatusReceipt{
      workspace_ref: @workspace,
      channel_ref: destination.channel,
      thread_ref: @thread,
      generation: 1,
      lease_ref: Ecto.UUID.generate(),
      origin_kind: kind,
      origin_id: id,
      origin_turn_ref: owner,
      phase: phase,
      text: if(phase in ~w(queued admission_retry), do: "⏳ queued", else: "is working"),
      acknowledged_at: shown_at
    })
  end

  defp stop_event(destination, at, actor) do
    ts =
      "#{DateTime.to_unix(at)}.#{at.microsecond |> elem(0) |> Integer.to_string() |> String.pad_leading(6, "0")}"

    %{
      "type" => "events_api",
      "payload" => %{
        "type" => "event_callback",
        "team_id" => @workspace,
        "event_id" => "Ev-#{Ecto.UUID.generate()}",
        "event" => %{
          "type" => "agent_session_stopped",
          "channel" => destination.channel,
          "thread_ts" => @thread,
          "event_ts" => ts,
          "user" => actor,
          "streaming_message_ts" => []
        }
      }
    }
  end

  defp settings do
    %{
      identity: %{workspace_ref: @workspace},
      interaction_options: %{operators: Operators.new(["U456"], false, @workspace)}
    }
  end
end
