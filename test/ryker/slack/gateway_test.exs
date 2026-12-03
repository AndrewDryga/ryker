defmodule Ryker.Slack.GatewayTest do
  use Ryker.DataCase, async: true
  alias Ryker.Admission.ConversationContext
  alias Ryker.Artifacts
  alias Ryker.Fixtures.SlackVoice
  alias Ryker.Ingress.Inbox
  alias Ryker.Slack.{Engagement, Gateway}
  alias Ryker.TestTranscriber
  alias Ryker.Transcription.Worker, as: TranscriptionWorker

  defmodule Directory do
    @behaviour Ryker.Slack.MemberDirectory

    @impl true
    def user_allowed(%{allowed: allowed}, user_ref, _workspace_ref),
      do: {:ok, MapSet.member?(allowed, user_ref)}
  end

  defmodule CountingDirectory do
    @behaviour Ryker.Slack.MemberDirectory

    @impl true
    def user_allowed(%{observer: observer}, user_ref, _workspace_ref) do
      send(observer, {:checked_member, user_ref})
      {:ok, true}
    end
  end

  defmodule ThreadReader do
    def read_messages({observer, messages}, channel, thread, query) do
      send(observer, {:read_thread, channel, thread, query})
      {:ok, %{"messages" => messages}}
    end
  end

  defmodule InteractionHandler do
    def handle(interaction, %{observer: observer, result: result}) do
      send(observer, {:handled_interaction, interaction})
      result
    end
  end

  defmodule CommandHandler do
    def handle(command, %{observer: observer, result: result}) do
      send(observer, {:handled_command, command})
      result
    end
  end

  defmodule SetupHandler do
    def handle_membership(transition, %{observer: observer}) do
      send(observer, {:handled_membership, transition})
      {:ok, %{status: :joined}}
    end

    def handle_message(normalized, %{observer: observer, result: result}) do
      send(observer, {:checked_setup_message, normalized})
      result
    end
  end

  defmodule HomeHandler do
    def handle(event, %{observer: observer, result: result}) do
      send(observer, {:handled_home, event})
      result
    end
  end

  defmodule HomeInteractionHandler do
    def handle(interaction, %{observer: observer, result: result}) do
      send(observer, {:handled_home_interaction, interaction})
      result
    end
  end

  defmodule ConflictInbox do
    def record(_input, _options), do: {:error, {:input_conflict, %{field: :fingerprint}}}
  end

  defmodule UnavailableInbox do
    def record(_input, _options), do: {:error, :database_unavailable}
  end

  defmodule AttachmentIngestor do
    def ingest(normalized, %{observer: observer} = options) do
      send(observer, {:attachments_ingested, normalized.input.content["files"]})
      {:ok, %{normalized | audience: Map.get(options, :audience, normalized.audience)}}
    end
  end

  # Every event and reaction asked Slack who sent it before anything else, so
  # a busy channel ran into users.info's rate limit, which delayed and then
  # dropped the events behind it (2026-10-04 review). A person is looked up
  # once in five minutes.
  test "the person behind a run of events is looked up once" do
    settings =
      settings()
      |> Map.put(:client, %{observer: self()})
      |> Map.put(:directory, CountingDirectory)

    for id <- ["Ev-run-1", "Ev-run-2", "Ev-run-3"] do
      assert {:ack, _outcome} =
               Gateway.handle_envelope(message_envelope(id, "app_mention"), settings)
    end

    assert_received {:checked_member, "U123"}
    refute_received {:checked_member, "U123"}
  end

  test "a Slack event is durably recorded before its envelope becomes acknowledgeable" do
    settings =
      settings()
      |> Map.put(:action_tokens, fn event_ref, token ->
        send(self(), {:action_token_remembered, event_ref, token})
        :ok
      end)

    envelope =
      message_envelope("Ev-1", "app_mention")
      |> put_in(["payload", "event", "action_token"], "xact-user-turn-secret")

    assert {:ack, {:recorded, input_ref}} =
             Gateway.handle_envelope(envelope, settings)

    assert_received {:action_token_remembered, "Ev-1", "xact-user-turn-secret"}

    assert {:ok, entry} = Inbox.fetch(input_ref)
    assert entry.source_kind == "slack"
    assert entry.actor_ref == "U123"
    assert entry.status == :pending
    assert Map.get(entry, :slack_audience) == :mention
    assert Map.get(entry, :slack_bot_user_ref) == "UBOT"

    assert {:ack, {:duplicate, ^input_ref}} =
             Gateway.handle_envelope(envelope, settings)
  end

  # Slack sends a message that mentions Ryker twice, as app_mention and as a
  # channel message, under different event ids. In a channel where Ryker joins
  # relevant conversations both were admitted, so "Hi @Ryker" in #test got
  # "Hi! How can I help?" twice, and Activity listed the message twice
  # (2026-09-26).
  test "a message that mentions Ryker is one input, whichever of its two events comes first" do
    settings = Map.put(settings(), :effective_settings, &participation(&1, &2, :proactive))

    for {{first, second}, index} <-
          Enum.with_index([{"app_mention", "message"}, {"message", "app_mention"}]) do
      ts = "178783200#{index}.000300"

      assert {:ack, {:recorded, input_ref}} =
               Gateway.handle_envelope(
                 at(message_envelope("Ev-first-#{index}", first), ts, "Hi <@UBOT>"),
                 settings
               )

      assert {:ack, {:duplicate, ^input_ref}} =
               Gateway.handle_envelope(
                 at(message_envelope("Ev-second-#{index}", second), ts, "Hi <@UBOT>"),
                 settings
               )

      # Read as a mention whichever copy came first, so the input says why
      # Ryker took it up.
      assert {:ok, entry} = Inbox.fetch(input_ref)
      assert entry.slack_audience == :mention
    end
  end

  test "the advertised investigate shortcut is durable before Slack is acknowledged" do
    envelope = shortcut_envelope()

    assert {:ack, {:recorded, input_ref}} =
             Gateway.handle_envelope(envelope, settings())

    assert {:ok, entry} = Inbox.fetch(input_ref)
    assert entry.source_kind == "slack"
    assert entry.event_ref == "shortcut:env-shortcut"
    assert entry.actor_ref == "U123"
    assert entry.event_kind == :event
    assert entry.source_item_ref == "1787832001.000200"
    assert entry.destination_thread_ref == "1787832000.000100"
    assert entry.content["slack_event_kind"] == "shortcut"
    assert entry.content["text"] == "investigate this failure"
    assert entry.content["files"] == []
    assert entry.status == :pending
    assert Map.get(entry, :slack_audience) == :direct
    assert Map.get(entry, :slack_bot_user_ref) == "UBOT"

    assert {:ack, {:duplicate, ^input_ref}} =
             Gateway.handle_envelope(envelope, settings())

    unavailable = Map.put(settings(), :inbox, UnavailableInbox)

    assert Gateway.handle_envelope(shortcut_envelope("env-shortcut-retry"), unavailable) ==
             {:retry, :database_unavailable}

    unsupported =
      put_in(
        envelope,
        ["payload", "callback_id"],
        "foreign_message_shortcut"
      )

    assert Gateway.handle_envelope(unsupported, settings()) ==
             {:ack, {:ignored, :unsupported_interaction}}
  end

  test "an authorized App Home open is published before acknowledgement" do
    configured =
      settings()
      |> Map.put(:home_handler, HomeHandler)
      |> Map.put(:home_options, %{
        observer: self(),
        result: {:ok, %{access: :operator, outcome: :published}}
      })

    assert Gateway.handle_envelope(home_envelope(), configured) ==
             {:ack, {:app_home, :published}}

    assert_received {:handled_home, event}
    assert event.actor_ref == "U123"
    assert event.workspace_ref == "T74CADB5B58F9"
  end

  test "a transient App Home publication failure leaves the envelope retryable" do
    configured =
      settings()
      |> Map.put(:home_handler, HomeHandler)
      |> Map.put(:home_options, %{observer: self(), result: {:error, :slack_unavailable}})

    assert Gateway.handle_envelope(home_envelope(), configured) ==
             {:retry, :slack_unavailable}
  end

  test "an App Home lifecycle control is handled before message controls" do
    configured =
      settings()
      |> Map.put(:home_interaction_handler, HomeInteractionHandler)
      |> Map.put(:home_interaction_options, %{
        observer: self(),
        result: {:ok, %{outcome: :paused}}
      })

    assert Gateway.handle_envelope(home_interaction_envelope(), configured) ==
             {:ack, {:app_home_control, :paused}}

    assert_received {:handled_home_interaction, interaction}
    assert interaction.action == :pause_schedule
    assert interaction.resource_ref == "schedule-control:schedule:abc:4"
  end

  test "an App Home modal submission uses the same authorized control boundary" do
    configured =
      settings()
      |> Map.put(:home_interaction_handler, HomeInteractionHandler)
      |> Map.put(:home_interaction_options, %{
        observer: self(),
        result: {:ok, %{outcome: :edit}}
      })

    assert Gateway.handle_envelope(home_submission_envelope(), configured) ==
             {:ack, {:app_home_control, :edit}}

    assert_received {:handled_home_interaction, submission}
    assert submission.action == :edit_memory_review
    assert submission.resource_ref == "memory-review:abc"
    assert submission.replacement["value"] == "Use verified production evidence."
  end

  test "an invalid App Home modal value is acknowledged with a field error" do
    envelope =
      home_submission_envelope()
      |> Map.put("accepts_response_payload", true)
      |> put_in(
        ["payload", "view", "state", "values", "memory_value", "value", "value"],
        "   "
      )

    assert Gateway.handle_envelope(envelope, settings()) ==
             {:ack, {:app_home_control, :invalid},
              %{
                "errors" => %{
                  "memory_value" => "Enter non-empty guidance of at most 4000 characters."
                },
                "response_action" => "errors"
              }}
  end

  test "bot membership opens durable setup before Slack acknowledgement" do
    configured =
      settings()
      |> Map.put(:setup_handler, SetupHandler)
      |> Map.put(:setup_options, %{observer: self(), result: :not_setup})

    envelope =
      message_envelope("Ev-join", "message")
      |> put_in(["payload", "event"], %{
        "channel" => "C456",
        "event_ts" => "1787832001.000200",
        "inviter" => "U123",
        "type" => "member_joined_channel",
        "user" => "UBOT"
      })

    assert Gateway.handle_envelope(envelope, configured) == {:ack, {:membership, :joined}}
    assert_received {:handled_membership, transition}
    assert transition.kind == :joined
    assert transition.actor_ref == "U123"
  end

  test "managed incident-room lifecycle bypasses channel setup before acknowledgement" do
    configured =
      settings()
      |> Map.put(:setup_handler, SetupHandler)
      |> Map.put(:setup_options, %{observer: self(), result: :not_setup})
      |> Map.put(:incident_lifecycle, fn transition ->
        send(self(), {:handled_incident_lifecycle, transition})
        {:ok, %{room: %{ref: "incident-room:1"}, status: :applied}}
      end)

    envelope =
      message_envelope("Ev-incident-join", "message")
      |> put_in(["payload", "event"], %{
        "channel" => "CINCIDENT",
        "event_ts" => "1787832001.000200",
        "inviter" => "U123",
        "type" => "member_joined_channel",
        "user" => "UBOT"
      })

    assert Gateway.handle_envelope(envelope, configured) == {:ack, {:incident_room, :applied}}
    assert_received {:handled_incident_lifecycle, transition}
    assert transition.channel_ref == "CINCIDENT"
    refute_received {:handled_membership, _transition}
  end

  test "unmanaged archive events are acknowledged without creating channel setup" do
    configured =
      settings()
      |> Map.put(:setup_handler, SetupHandler)
      |> Map.put(:setup_options, %{observer: self(), result: :not_setup})
      |> Map.put(:incident_lifecycle, fn _transition ->
        {:ok, %{room: nil, status: :not_incident_room}}
      end)

    envelope =
      message_envelope("Ev-unmanaged-archive", "message")
      |> put_in(["payload", "event"], %{
        "channel" => "C456",
        "event_ts" => "1787832001.000200",
        "type" => "channel_archive",
        "user" => "U123"
      })

    assert Gateway.handle_envelope(envelope, configured) ==
             {:ack, {:ignored, :unmanaged_channel_lifecycle}}

    refute_received {:handled_membership, _transition}
  end

  test "an active setup answer is consumed before ordinary engagement" do
    configured =
      settings()
      |> Map.put(:setup_handler, SetupHandler)
      |> Map.put(
        :setup_options,
        %{observer: self(), result: {:ok, %{outcome: :advanced}}}
      )

    assert Gateway.handle_envelope(message_envelope("Ev-setup", "message"), configured) ==
             {:ack, {:configuration, :advanced}}

    assert_received {:checked_setup_message, _normalized}
    assert Repo.aggregate(Ryker.Ingress.Inbox.Entry, :count) == 0
  end

  test "a managed artifact channel bypasses generic setup and enters normal admission" do
    configured =
      settings()
      |> Map.put(:setup_handler, SetupHandler)
      |> Map.put(
        :setup_options,
        %{observer: self(), result: {:ok, %{outcome: :must_not_run}}}
      )
      |> Map.put(:setup_allowed, fn "T74CADB5B58F9", "slack:T74CADB5B58F9:C456" ->
        {:ok, false}
      end)
      |> Map.put(:effective_settings, fn "T74CADB5B58F9", "slack:T74CADB5B58F9:C456" ->
        %{
          proactive: %{source: :incident_room, value: true},
          shadow: %{source: :incident_room, value: false}
        }
      end)

    assert {:ack, {:recorded, input_ref}} =
             Gateway.handle_envelope(message_envelope("Ev-managed-room", "message"), configured)

    assert {:ok, _entry} = Inbox.fetch(input_ref)
    refute_received {:checked_setup_message, _normalized}
  end

  test "membership and engagement are host checks before ambient content enters admission" do
    denied = put_in(settings(), [:client, :allowed], MapSet.new())

    assert Gateway.handle_envelope(message_envelope("Ev-denied", "app_mention"), denied) ==
             {:ack, {:ignored, :actor_not_authorized}}

    assert Gateway.handle_envelope(message_envelope("Ev-unwatched", "message"), settings()) ==
             {:ack, {:ignored, :not_engaged}}

    watched = %{settings() | effective_settings: &participation(&1, &2, :proactive)}

    assert {:ack, {:recorded, _input_ref}} =
             Gateway.handle_envelope(message_envelope("Ev-watched", "message"), watched)

    configured =
      Map.put(settings(), :effective_settings, fn "T74CADB5B58F9", "slack:T74CADB5B58F9:C456" ->
        %{
          proactive: %{source: :channel, value: true},
          shadow: %{source: :deployment, value: false}
        }
      end)

    assert {:ack, {:recorded, _input_ref}} =
             Gateway.handle_envelope(message_envelope("Ev-configured", "message"), configured)

    unavailable =
      Map.put(settings(), :effective_settings, fn _workspace_ref, _conversation_ref ->
        {:error, :database_unavailable}
      end)

    assert Gateway.handle_envelope(message_envelope("Ev-setting-retry", "message"), unavailable) ==
             {:retry, :database_unavailable}
  end

  # A second person could answer before routing finished the mention. With no
  # episode or quick reply yet, the gateway dropped their message on the floor.
  test "a mention in a thread admits another member's untagged reply before Ryker answers" do
    settings = %{settings() | client: %{allowed: MapSet.new(["U123", "U456"])}}

    thread = "1787832000.000100"

    mention =
      message_envelope("Ev-thread-mention", "app_mention")
      |> at("1787832001.000200", "<@UBOT> investigate")
      |> put_in(["payload", "event", "thread_ts"], thread)

    reply =
      message_envelope("Ev-thread-answer", "message")
      |> at("1787832002.000300", "here is the requested value")
      |> put_in(["payload", "event", "thread_ts"], thread)
      |> put_in(["payload", "event", "user"], "U456")

    assert {:ack, {:recorded, _mention_ref}} = Gateway.handle_envelope(mention, settings)
    assert {:ack, {:recorded, ref}} = Gateway.handle_envelope(reply, settings)
    assert {:ok, entry} = Inbox.fetch(ref)
    assert entry.slack_audience == :ambient
    assert entry.destination_thread_ref == thread
    assert entry.execution_mode == :live
    assert entry.engagement_receipt["settings"]["proactive"]["value"] == false
    assert entry.engagement_receipt["reason"] =~ "mentioned earlier in this thread"
    assert Gateway.handle_envelope(reply, settings) == {:ack, {:duplicate, ref}}

    earlier = at(reply, "1787832000.000500", "Did you check the worker pool too?")
    assert Gateway.handle_envelope(earlier, settings) == {:ack, {:ignored, :not_engaged}}

    guest = put_in(reply, ["payload", "event", "user"], "UGUEST")
    assert Gateway.handle_envelope(guest, settings) == {:ack, {:ignored, :actor_not_authorized}}
  end

  # On Dec 3 the user tried again without another mention. The earlier guest
  # request was in Slack but not in routing's history, and the reply asked
  # for a repository instead.
  test "an untagged follow-up reads another participant's earlier request in its exact thread" do
    settings = settings()
    thread = "1796232978.646859"
    request_at = "1796233390.000100"
    follow_up_at = "1796326061.000100"

    request =
      message_envelope("Ev-guest-request", "app_mention")
      |> at(request_at, "<@UBOT> make a dark joke about github")
      |> put_in(["payload", "event", "thread_ts"], thread)
      |> put_in(["payload", "event", "user"], "UGUEST")

    mention =
      message_envelope("Ev-adopt-request", "app_mention")
      |> at("1796317093.379699", "<@UBOT> he told you to write a joke, do your job")
      |> put_in(["payload", "event", "thread_ts"], thread)

    follow_up =
      message_envelope("Ev-recheck-thread", "message")
      |> at(follow_up_at, "Check again")
      |> put_in(["payload", "event", "thread_ts"], thread)

    assert Gateway.handle_envelope(request, settings) == {:ack, {:ignored, :actor_not_authorized}}
    assert {:ack, {:recorded, _ref}} = Gateway.handle_envelope(mention, settings)
    assert {:ack, {:recorded, ref}} = Gateway.handle_envelope(follow_up, settings)
    assert {:ok, %{slack_audience: :ambient} = entry} = Inbox.fetch(ref)

    original = request["payload"]["event"]

    elsewhere = %{
      original
      | "thread_ts" => "1796232978.646860",
        "ts" => "1796233390.000200",
        "text" => "Other thread"
    }

    messages = [original, elsewhere]
    reader = {:slack_request, settings.identity.workspace_ref, ThreadReader, {self(), messages}}

    assert %{bundle: bundle, manifest: manifest} =
             ConversationContext.capture(entry, reader: reader)

    assert Enum.map(bundle["messages"], & &1["content"]["text"]) == [
             "<@UBOT> make a dark joke about github",
             "<@UBOT> he told you to write a joke, do your job"
           ]

    assert hd(bundle["messages"])["actor_ref"] == "slack:user:UGUEST"
    assert manifest["source_read"] == "provider_paged"

    assert_received {:read_thread, "C456", ^thread,
                     %{"latest" => ^follow_up_at, "inclusive" => false}}
  end

  test "a top-level mention engages its own replies in a mentions-only channel" do
    settings = settings()
    root = "1787832000.000100"
    mention = message_envelope("Ev-root-mention", "message") |> at(root, "<@UBOT> investigate")

    reply =
      message_envelope("Ev-root-answer", "message")
      |> at("1788004800.000300", "Did you check the worker pool too?")

    assert {:ack, {:recorded, _mention_ref}} = Gateway.handle_envelope(mention, settings)
    assert Gateway.handle_envelope(reply, settings) == {:ack, {:ignored, :not_engaged}}

    for {channel, parent} <- [{"C456", "1787831999.000100"}, {"COTHER", root}] do
      elsewhere =
        reply
        |> put_in(["payload", "event", "channel"], channel)
        |> put_in(["payload", "event", "thread_ts"], parent)

      assert Gateway.handle_envelope(elsewhere, settings) == {:ack, {:ignored, :not_engaged}}
    end

    in_thread = put_in(reply, ["payload", "event", "thread_ts"], root)
    other_bot = put_in(settings.identity.bot_user_ref, "UOTHERBOT")
    assert Gateway.handle_envelope(in_thread, other_bot) == {:ack, {:ignored, :not_engaged}}

    other_team = put_in(in_thread, ["payload", "team_id"], "TOTHER")
    other_install = put_in(settings.identity.workspace_ref, "TOTHER")
    assert Gateway.handle_envelope(other_team, other_install) == {:ack, {:ignored, :not_engaged}}
    assert {:ack, {:recorded, _ref}} = Gateway.handle_envelope(in_thread, settings)
  end

  test "a live member mention invites follow-ups and the channel can still observe quietly" do
    live = settings()
    shadow = %{live | effective_settings: &participation(&1, &2, :shadow)}
    thread = "1787832000.000100"
    mention = message_envelope("Ev-observed-mention", "app_mention") |> at(thread, "<@UBOT>")

    followup =
      message_envelope("Ev-observed-answer", "message")
      |> at("1787832005.000500", "Did you check the worker pool too?")
      |> put_in(["payload", "event", "thread_ts"], thread)

    assert {:ack, {:recorded, _ref}} = Gateway.handle_envelope(mention, shadow)
    assert Gateway.handle_envelope(followup, live) == {:ack, {:ignored, :not_engaged}}

    bot_mention =
      message_envelope("Ev-bot-mention", "message")
      |> at("1787832001.000200", "<@UBOT>")
      |> put_in(["payload", "event", "thread_ts"], thread)
      |> put_in(["payload", "event", "bot_id"], "B123")

    assert {:ack, {:recorded, _ref}} = Gateway.handle_envelope(bot_mention, live)
    assert Gateway.handle_envelope(followup, live) == {:ack, {:ignored, :not_engaged}}

    live_mention =
      message_envelope("Ev-live-member-mention", "app_mention")
      |> at("1787832002.000300", "<@UBOT>")
      |> put_in(["payload", "event", "thread_ts"], thread)

    assert {:ack, {:recorded, _ref}} = Gateway.handle_envelope(live_mention, live)
    assert {:ack, {:recorded, ref}} = Gateway.handle_envelope(followup, shadow)
    assert {:ok, entry} = Inbox.fetch(ref)
    assert entry.execution_mode == :shadow
    assert entry.engagement_receipt["reason"] =~ "mentioned earlier in this thread"
  end

  # The Dec 1 group DM only retained addressed messages. A later ping arrived
  # without the immediately preceding message that gave it meaning.
  test "human group DM messages are proactively admitted with awareness of local opt-outs" do
    envelope =
      message_envelope("Ev-group-dm-ambient", "message")
      |> put_in(["payload", "event", "channel_type"], "mpim")

    opted_out =
      Map.put(settings(), :effective_settings, fn _workspace, _conversation ->
        %{
          proactive: %{source: :channel, value: false},
          shadow: %{source: :channel, value: false}
        }
      end)

    assert Gateway.handle_envelope(envelope, opted_out) == {:ack, {:ignored, :not_engaged}}

    assert {:ack, {:recorded, ref}} = Gateway.handle_envelope(envelope, settings())
    assert {:ok, entry} = Inbox.fetch(ref)
    assert entry.slack_audience == :ambient
    assert entry.execution_mode == :live

    assert entry.engagement_receipt["settings"]["proactive"] ==
             %{"source" => "group_dm", "value" => true}
  end

  test "source content cannot forge the retained audience or host-configured bot identity" do
    # This is a host-normalization fixture, not a claimed historical provider envelope.
    for {channel, type, expected} <- [
          {"C456", "message", :ambient},
          {"D456", "message", :direct},
          {"C456", "app_mention", :mention}
        ] do
      envelope =
        message_envelope("Ev-addressing-#{expected}", type)
        |> put_in(["payload", "event", "channel"], channel)
        |> put_in(["payload", "event", "text"], "<@UOTHER> can you check this?")
        |> put_in(["payload", "event", "slack_audience"], "mention")
        |> put_in(["payload", "event", "slack_bot_user_ref"], "UOTHER")
        |> put_in(["payload", "event", "blocks"], [
          %{"audience" => "mention", "ryker_user_ref" => "UOTHER"}
        ])

      watched = %{settings() | effective_settings: &participation(&1, &2, :proactive)}
      assert {:ack, {:recorded, ref}} = Gateway.handle_envelope(envelope, watched)
      assert {:ok, entry} = Inbox.fetch(ref)
      assert Map.get(entry, :slack_audience) == expected
      assert Map.get(entry, :slack_bot_user_ref) == "UBOT"
      assert entry.content["text"] == "<@UOTHER> can you check this?"
      assert hd(entry.content["blocks"])["ryker_user_ref"] == "UOTHER"
    end
  end

  test "shadow engages ambient and addressed traffic but freezes it as observe-only" do
    shadowed =
      Map.put(settings(), :effective_settings, fn "T74CADB5B58F9", "slack:T74CADB5B58F9:C456" ->
        %{
          proactive: %{source: :workspace, value: false},
          shadow: %{source: :channel, value: true}
        }
      end)

    assert {:ack, {:recorded, ambient_ref}} =
             Gateway.handle_envelope(message_envelope("Ev-shadow-ambient", "message"), shadowed)

    assert {:ok, ambient} = Inbox.fetch(ambient_ref)
    assert ambient.execution_mode == :shadow

    assert {:ack, {:recorded, mention_ref}} =
             Gateway.handle_envelope(
               message_envelope("Ev-shadow-mention", "app_mention"),
               shadowed
             )

    assert {:ok, mention} = Inbox.fetch(mention_ref)
    assert mention.execution_mode == :shadow

    live =
      Map.put(settings(), :effective_settings, fn "T74CADB5B58F9", "slack:T74CADB5B58F9:C456" ->
        %{
          proactive: %{source: :channel, value: true},
          shadow: %{source: :deployment, value: false}
        }
      end)

    assert {:ack, {:recorded, live_ref}} =
             Gateway.handle_envelope(message_envelope("Ev-live", "message"), live)

    assert {:ok, live_entry} = Inbox.fetch(live_ref)
    assert live_entry.execution_mode == :live
  end

  test "trusted channel placement is frozen beside the Slack input before acknowledgement" do
    placed =
      settings()
      |> Map.put(:work_profile, fn "T74CADB5B58F9", "slack:T74CADB5B58F9:C456" ->
        {:ok,
         %{
           policy: "incident-read-only",
           policy_digest: String.duplicate("c", 64),
           repository_ref: "owner/infrastructure"
         }}
      end)

    assert {:ack, {:recorded, input_ref}} =
             Gateway.handle_envelope(message_envelope("Ev-placement", "app_mention"), placed)

    assert {:ok, entry} = Inbox.fetch(input_ref)
    assert entry.work_policy == "incident-read-only"
    assert entry.work_policy_digest == String.duplicate("c", 64)
    assert entry.repository_ref == "owner/infrastructure"
  end

  test "authorization and engagement run before authenticated file download" do
    envelope =
      message_envelope("Ev-file", "app_mention")
      |> put_in(["payload", "event", "files"], [%{"id" => "F123"}])

    denied =
      settings()
      |> put_in([:client, :allowed], MapSet.new())
      |> Map.put(:attachment_ingestor, AttachmentIngestor)
      |> Map.put(:attachment_options, %{observer: self()})

    assert Gateway.handle_envelope(envelope, denied) ==
             {:ack, {:ignored, :actor_not_authorized}}

    refute_received {:attachments_ingested, _files}

    allowed =
      settings()
      |> Map.put(:attachment_ingestor, AttachmentIngestor)
      |> Map.put(:attachment_options, %{observer: self(), audience: :ambient})

    assert {:ack, {:recorded, ref}} = Gateway.handle_envelope(envelope, allowed)
    assert_received {:attachments_ingested, [%{"id" => "F123"}]}
    assert {:ok, entry} = Inbox.fetch(ref)
    assert Map.get(entry, :slack_audience) == :mention
    assert Map.get(entry, :slack_bot_user_ref) == "UBOT"
  end

  # Andrew, 2026-09-27: a voice message was transcribed inside the gateway
  # before its envelope was acknowledged, and the gateway takes one envelope at
  # a time. A clip longer than about 25 s took more than Slack's 3 s, so Slack
  # delivered it again, and every other event waited behind the transcription
  # for up to a minute. The recording is kept and the message recorded first;
  # its words come later, and routing waits for them.
  test "a long voice message is acknowledged once its recording is kept, before any transcription" do
    file = %{SlackVoice.file() | "duration_ms" => 95_000}
    audio = TestTranscriber.recording("Roll back the payments deploy")

    assert {:ack, {:recorded, ref}} =
             Gateway.handle_envelope(
               SlackVoice.envelope("Ev-voice-long", file: file),
               voice_settings({:ok, file, audio})
             )

    refute_received {:transcribed, _data}

    assert {:ok, entry} = Inbox.fetch(ref)

    assert [%{"status" => "available", "transcript_pending" => true} = descriptor] =
             entry.content["files"]

    refute Map.has_key?(descriptor, "transcript")
    assert {:ok, [recording]} = Artifacts.fetch_many([descriptor["artifact_ref"]])
    assert recording.data == audio

    # Routing waits for the words for three minutes at most: a message holds
    # two recordings of a minute and a half each. When it waited two, five
    # minutes of speech took whisper large-v3 67 s on the Mac, and a second
    # recording like it would have reached routing as one Ryker could not
    # transcribe.
    assert DateTime.diff(entry.awaiting_transcript_until, entry.inserted_at, :second) == 180
  end

  # Slack delivers an envelope again when its acknowledgement is late. The
  # words are filled in after the message is recorded, so the delivery before
  # them and the one after are the same message, and it is transcribed once.
  test "a redelivered voice message is the same message before and after its words, transcribed once" do
    file = SlackVoice.file()
    audio = TestTranscriber.recording("Please audit the checkout service")
    envelope = SlackVoice.envelope("Ev-voice-again")
    settings = voice_settings({:ok, file, audio})

    assert {:ack, {:recorded, ref}} = Gateway.handle_envelope(envelope, settings)
    assert {:ack, {:duplicate, ^ref}} = Gateway.handle_envelope(envelope, settings)

    assert TranscriptionWorker.transcribe_next(transcriber: TestTranscriber) ==
             {:ok, :transcribed}

    assert_received {:transcribed, ^audio}

    assert {:ack, {:duplicate, ^ref}} = Gateway.handle_envelope(envelope, settings)
    assert TranscriptionWorker.transcribe_next(transcriber: TestTranscriber) == :idle
    refute_received {:transcribed, _data}

    assert {:ok, entry} = Inbox.fetch(ref)
    assert [%{"transcript" => "Please audit the checkout service"}] = entry.content["files"]
  end

  # One Ryker will not transcribe is refused before download, as before, and
  # routing reads why at once instead of waiting for words that never come.
  test "a voice message too long to transcribe is refused plainly and routing takes it at once" do
    file = %{SlackVoice.file() | "duration_ms" => 300_001}

    assert {:ack, {:recorded, ref}} =
             Gateway.handle_envelope(
               SlackVoice.envelope("Ev-voice-too-long", file: file),
               voice_settings({:error, :must_not_download})
             )

    refute_received {:download, _id, _maximum}
    assert {:ok, entry} = Inbox.fetch(ref)

    assert [
             %{
               "transcript_unavailable" =>
                 "a voice message longer than 5 minutes, the most Ryker transcribes"
             }
           ] = entry.content["files"]

    assert entry.awaiting_transcript_until == nil
    id = entry.id
    assert {:ok, %{entry: %{id: ^id}}} = Inbox.claim_next("routing:test", entry.inserted_at, 60)
  end

  test "a host control is handled before acknowledgement and transient failure is retried" do
    settings =
      settings()
      |> Map.put(:interaction_handler, InteractionHandler)
      |> Map.put(:interaction_options, %{observer: self(), result: {:ok, %{outcome: :confirmed}}})

    assert Gateway.handle_envelope(interaction_envelope(), settings) ==
             {:ack, {:interaction, :confirmed}}

    assert_receive {:handled_interaction, interaction}
    assert interaction.action_value == "record:task_offer:abc123"

    retry = put_in(settings, [:interaction_options, :result], {:error, :database_unavailable})

    assert Gateway.handle_envelope(interaction_envelope("env-2"), retry) ==
             {:retry, :database_unavailable}
  end

  # A button press's acknowledgement shows nothing in Slack: block_actions accept no response
  # payload, so the explanation sent in it never reached the person who pressed (2026-10-04
  # review). It is posted to them instead.
  test "denied and stale controls are audited and receive a private explanation" do
    audit = fn interaction, outcome ->
      send(self(), {:audited_interaction, interaction.event_ref, outcome})
      {:ok, %{status: :recorded}}
    end

    denied =
      settings()
      |> Map.put(:interaction_handler, InteractionHandler)
      |> Map.put(:interaction_options, %{observer: self(), result: {:ok, %{outcome: :denied}}})
      |> Map.put(:interaction_audit, audit)

    assert Gateway.handle_envelope(interaction_envelope("env-denied"), denied) ==
             {:ack, {:interaction, :denied}}

    assert_received {:told_presser, _actor,
                     "You don't have permission to use that Ryker control."}

    assert_received {:audited_interaction, "interaction:env-denied", :denied}

    invalid = put_in(denied, [:interaction_options, :result], {:ok, %{outcome: :invalid}})

    assert Gateway.handle_envelope(interaction_envelope("env-stale"), invalid) ==
             {:ack, {:interaction, :invalid}}

    assert_received {:told_presser, _actor,
                     "That control is no longer current. Open the current item in Ryker or ask Ryker to show it again."}

    assert_received {:audited_interaction, "interaction:env-stale", :invalid}
  end

  # A recognized Forget used to disappear in normalization before the host
  # could refuse it. Confirming an old message then showed no explanation.
  test "a recognized Forget without a content version receives a private refusal" do
    settings =
      settings()
      |> Map.put(:interaction_handler, InteractionHandler)
      |> Map.put(:interaction_options, %{observer: self(), result: {:ok, %{outcome: :invalid}}})
      |> Map.put(:interaction_audit, fn _interaction, _outcome -> {:ok, %{status: :recorded}} end)

    envelope =
      interaction_envelope("env-unbound-forget")
      |> put_in(["payload", "actions", Access.at(0), "action_id"], "ryker_forget_memory")
      |> put_in(["payload", "actions", Access.at(0), "value"], "memory:one")

    assert Gateway.handle_envelope(envelope, settings) == {:ack, {:interaction, :invalid}}
    assert_received {:handled_interaction, %{action_id: "ryker_forget_memory"}}

    assert_received {:told_presser, "U123",
                     "That control is no longer current. Open the current item in Ryker or ask Ryker to show it again."}
  end

  # With every incident room slot in use, Create incident room answered "That
  # control is no longer current": the person could not tell the button was
  # fine and the rooms were full. It is still audited as a refused control.
  test "a full set of incident rooms says so to the person who pressed" do
    audit = fn interaction, outcome ->
      send(self(), {:audited_interaction, interaction.event_ref, outcome})
      {:ok, %{status: :recorded}}
    end

    full =
      settings()
      |> Map.put(:interaction_handler, InteractionHandler)
      |> Map.put(:interaction_options, %{
        observer: self(),
        result: {:ok, %{outcome: :room_capacity}}
      })
      |> Map.put(:interaction_audit, audit)

    assert Gateway.handle_envelope(interaction_envelope("env-rooms-full"), full) ==
             {:ack, {:interaction, :room_capacity}}

    assert_received {:told_presser, _actor, text}
    assert text =~ "as many incident rooms open as it keeps"
    # It said to archive a room, but an archived room keeps its place, since
    # it can come back; only Close frees one (2026-10-04 review).
    assert text =~ "Close one whose incident is over"
    refute text =~ "Archive"
    assert_received {:audited_interaction, "interaction:env-rooms-full", :invalid}
  end

  # A task whose repository this channel's environment does not let Ryker change can never
  # start here. The refusal went back to Slack as a retry: no answer, no audit row, no log.
  test "a task that cannot start in this channel says why to the person who pressed" do
    audit = fn interaction, outcome ->
      send(self(), {:audited_interaction, interaction.event_ref, outcome})
      {:ok, %{status: :recorded}}
    end

    elsewhere =
      settings()
      |> Map.put(:interaction_handler, InteractionHandler)
      |> Map.put(:interaction_options, %{
        observer: self(),
        result: {:ok, %{outcome: :task_not_here}}
      })
      |> Map.put(:interaction_audit, audit)

    assert Gateway.handle_envelope(interaction_envelope("env-task-elsewhere"), elsewhere) ==
             {:ack, {:interaction, :task_not_here}}

    assert_received {:told_presser, _actor,
                     "Ryker can't start this task in this channel. " <>
                       "Its environment doesn't let Ryker change that repository."}

    assert_received {:audited_interaction, "interaction:env-task-elsewhere", :invalid}
  end

  test "submit without selection gives private guidance without accepting or repainting a question" do
    options =
      settings()
      |> Map.put(:interaction_handler, InteractionHandler)
      |> Map.put(:interaction_options, %{
        observer: self(),
        result: {:ok, %{outcome: :selection_required}}
      })

    assert Gateway.handle_envelope(interaction_envelope("env-no-selection"), options) ==
             {:ack, {:interaction, :selection_required}}

    assert_received {:told_presser, _actor, "Choose an option first, then select Submit answer."}
  end

  test "successful confirmations persist card feedback before acknowledgement, including redelivery" do
    # The Sep 9 automation was active in PostgreSQL while Slack still said
    # Enable automation: the success branch acknowledged without repaint custody.
    for action <-
          ~w(ryker_confirm_behavior ryker_confirm_memory ryker_confirm_schedule ryker_confirm_automation),
        outcome <- [:confirmed, :duplicate] do
      settings =
        settings()
        |> Map.put(:interaction_handler, InteractionHandler)
        |> Map.put(:interaction_options, %{observer: self(), result: {:ok, %{outcome: outcome}}})
        |> Map.put(:interaction_audit, fn interaction, recorded ->
          send(self(), {:confirmation_recorded, interaction.action_id, recorded})
          {:ok, %{status: :recorded}}
        end)

      envelope =
        update_in(interaction_envelope(), ["payload", "actions"], fn [button] ->
          [%{button | "action_id" => action}]
        end)

      # The repainted message is the confirmation's answer; no note is posted.
      assert {:ack, {:interaction, ^outcome}} = Gateway.handle_envelope(envelope, settings)
      refute_received {:told_presser, _actor, _text}
      assert_received {:confirmation_recorded, ^action, :confirmed}

      unavailable =
        Map.put(settings, :interaction_audit, fn _, _ -> {:error, :database_unavailable} end)

      assert Gateway.handle_envelope(envelope, unavailable) == {:retry, :database_unavailable}
    end
  end

  # Confirming a Slack post or an incident offer was acknowledged without a repaint, so the
  # message kept its live buttons after the post went out or the room was asked for
  # (2026-10-04 review). An engineering task's offer becomes its task card instead.
  test "a confirmed post or incident offer repaints its message without the buttons" do
    for {action, outcome} <- [
          {"ryker_confirm_slack_post", :confirmed},
          {"ryker_confirm_slack_post", :duplicate},
          {"ryker_open_incident", :requested},
          {"ryker_open_incident", :duplicate},
          {"ryker_investigate_incident", :confirmed}
        ] do
      settings =
        settings()
        |> Map.put(:interaction_handler, InteractionHandler)
        |> Map.put(:interaction_options, %{observer: self(), result: {:ok, %{outcome: outcome}}})
        |> Map.put(:interaction_audit, fn interaction, recorded ->
          send(self(), {:confirmation_recorded, interaction.action_id, recorded})
          {:ok, %{status: :recorded}}
        end)

      envelope =
        update_in(interaction_envelope(), ["payload", "actions"], fn [button] ->
          [%{button | "action_id" => action}]
        end)

      assert {:ack, {:interaction, ^outcome}} = Gateway.handle_envelope(envelope, settings)

      assert_received {:confirmation_recorded, ^action, :confirmed}
    end
  end

  test "an unavailable interaction audit leaves the envelope retryable" do
    settings =
      settings()
      |> Map.put(:interaction_handler, InteractionHandler)
      |> Map.put(:interaction_options, %{observer: self(), result: {:ok, %{outcome: :invalid}}})
      |> Map.put(:interaction_audit, fn _interaction, _outcome ->
        {:error, :database_unavailable}
      end)

    assert Gateway.handle_envelope(interaction_envelope("env-audit-retry"), settings) ==
             {:retry, :database_unavailable}
  end

  test "a slash command is handled before a private Socket Mode acknowledgement payload" do
    payload = %{"response_type" => "ephemeral", "text" => "Ryker is passive."}

    settings =
      settings()
      |> Map.put(:command_handler, CommandHandler)
      |> Map.put(:command_options, %{observer: self(), result: {:ok, payload}})

    envelope = command_envelope()

    assert Gateway.handle_envelope(envelope, settings) ==
             {:ack, {:command, :handled}, payload}

    assert_receive {:handled_command, command}
    assert command.text == "status"

    assert Gateway.acknowledgement(envelope, {:ack, {:command, :handled}, payload}) == %{
             "envelope_id" => "env-command",
             "payload" => payload
           }
  end

  test "unsupported and malformed authenticated envelopes are acknowledged without queueing" do
    unsupported = %{
      "envelope_id" => "unsupported",
      "payload" => %{
        "event" => %{"type" => "reaction_added"},
        "event_id" => "Ev-unsupported",
        "team_id" => "T74CADB5B58F9",
        "type" => "event_callback"
      },
      "type" => "events_api"
    }

    assert Gateway.handle_envelope(unsupported, settings()) ==
             {:ack, {:ignored, :invalid_reaction_event}}

    invalid =
      put_in(message_envelope("Ev-invalid", "app_mention"), ["payload", "event", "user"], nil)

    assert Gateway.handle_envelope(invalid, settings()) ==
             {:ack, {:ignored, :invalid_event}}

    assert Gateway.handle_envelope(%{"envelope_id" => "unknown"}, settings()) ==
             {:ack, {:ignored, :unsupported_envelope}}

    assert Gateway.handle_envelope(%{"type" => "hello"}, settings()) == :ignore
    assert Gateway.handle_envelope(%{}, settings()) == :ignore

    unsupported_interaction =
      interaction_envelope()
      |> put_in(["payload", "actions", Access.at(0), "action_id"], "foreign_action")

    assert Gateway.handle_envelope(unsupported_interaction, settings()) ==
             {:ack, {:ignored, :unsupported_interaction}}
  end

  test "a slash command the app does not own is acknowledged without reaching the handler" do
    settings =
      settings()
      |> Map.put(:command_handler, CommandHandler)
      |> Map.put(:command_options, %{observer: self(), result: {:ok, %{}}})

    envelope = put_in(command_envelope(), ["payload", "command"], "/foreign")

    assert Gateway.handle_envelope(envelope, settings) ==
             {:ack, {:ignored, :unsupported_command}}

    refute_received {:handled_command, _command}
  end

  test "a shortcut under a callback id the app does not own is acknowledged as unsupported" do
    envelope =
      put_in(shortcut_envelope("env-foreign-shortcut"), ["payload", "callback_id"], "foreign")

    assert Gateway.handle_envelope(envelope, settings()) ==
             {:ack, {:ignored, :unsupported_interaction}}

    refute_received {:handled_interaction, _interaction}
  end

  test "authorized reactions on Ryker replies become passive episode feedback" do
    settings =
      Map.put(settings(), :reaction_feedback, fn reaction ->
        send(self(), {:reaction_feedback, reaction})
        {:ok, %{status: :applied}}
      end)

    assert Gateway.handle_envelope(reaction_envelope(), settings) ==
             {:ack, {:reaction, :applied}}

    assert_receive {:reaction_feedback,
                    %{
                      action: :add,
                      actor_ref: "U123",
                      emoji_name: "eyes",
                      event_ref: "Ev-reaction",
                      target: %{
                        conversation_ref: "slack:T74CADB5B58F9:C456",
                        message_ref: "1787832000.000100",
                        transport: "slack"
                      }
                    }}
  end

  test "reaction custody is retried only for transient failures" do
    unavailable =
      Map.put(settings(), :reaction_feedback, fn _reaction ->
        {:error, :database_unavailable}
      end)

    assert Gateway.handle_envelope(reaction_envelope(), unavailable) ==
             {:retry, :database_unavailable}

    missing =
      Map.put(settings(), :reaction_feedback, fn _reaction ->
        {:error, :conversation_reaction_target_not_found}
      end)

    assert Gateway.handle_envelope(reaction_envelope(), missing) ==
             {:ack, {:ignored, :reaction_target_not_found}}

    denied = put_in(reaction_envelope(), ["payload", "event", "user"], "U-DENIED")

    assert Gateway.handle_envelope(denied, unavailable) ==
             {:ack, {:ignored, :actor_not_authorized}}
  end

  test "event conflicts are terminal but unavailable durable custody remains retryable" do
    conflict = %{settings() | inbox: ConflictInbox}

    assert Gateway.handle_envelope(message_envelope("Ev-conflict", "app_mention"), conflict) ==
             {:ack, {:ignored, :event_conflict}}

    unavailable = %{settings() | inbox: UnavailableInbox}

    assert Gateway.handle_envelope(message_envelope("Ev-retry", "app_mention"), unavailable) ==
             {:retry, :database_unavailable}
  end

  test "trusted app events use watch or exact continuation without user membership authority" do
    app_event =
      message_envelope("Ev-app", "message")
      |> update_in(["payload", "event"], fn event ->
        event
        |> Map.delete("user")
        |> Map.put("app_id", "A123")
        |> Map.put("subtype", "bot_message")
      end)

    watched = %{settings() | effective_settings: &participation(&1, &2, :proactive)}
    assert {:ack, {:recorded, _ref}} = Gateway.handle_envelope(app_event, watched)

    continuation = %{settings() | thread_reason: fn _event, _bot -> :episode end}

    bot_event =
      message_envelope("Ev-bot", "message")
      |> update_in(["payload", "event"], fn event ->
        event
        |> Map.delete("user")
        |> Map.put("bot_id", "B123")
        |> Map.put("subtype", "bot_message")
      end)

    assert {:ack, {:recorded, _ref}} = Gateway.handle_envelope(bot_event, continuation)
  end

  # Apps and bots passed with no check at all, so another organization's app
  # in a Slack Connect channel could engage Ryker and open incident rooms
  # (2026-10-04 review). Slack names the author's workspace on such messages.
  test "an app from another organization in a shared channel is not one of ours" do
    watched = %{settings() | effective_settings: &participation(&1, &2, :proactive)}

    bot_event = fn ref, fields ->
      message_envelope(ref, "message")
      |> update_in(["payload", "event"], fn event ->
        event
        |> Map.delete("user")
        |> Map.put("bot_id", "B999")
        |> Map.put("subtype", "bot_message")
        |> Map.merge(fields)
      end)
    end

    for fields <- [
          %{"team" => "TOTHER"},
          %{"user_team" => "TOTHER"},
          %{"source_team" => "TOTHER"},
          %{"bot_profile" => %{"team_id" => "TOTHER"}}
        ] do
      assert Gateway.handle_envelope(bot_event.("Ev-foreign", fields), watched) ==
               {:ack, {:ignored, :actor_not_authorized}},
             inspect(fields)
    end

    own = %{"bot_profile" => %{"team_id" => "T74CADB5B58F9"}, "team" => "T74CADB5B58F9"}
    assert {:ack, {:recorded, _ref}} = Gateway.handle_envelope(bot_event.("Ev-own", own), watched)
  end

  test "an exact confirmed standing assignment can admit only its ambient match" do
    matching =
      Map.put(settings(), :standing_matcher, &(&1.content["text"] == "investigate"))

    assert {:ack, {:recorded, _ref}} =
             Gateway.handle_envelope(message_envelope("Ev-assigned", "message"), matching)

    nonmatching = Map.put(settings(), :standing_matcher, fn _input -> false end)

    assert Gateway.handle_envelope(message_envelope("Ev-unassigned", "message"), nonmatching) ==
             {:ack, {:ignored, :not_engaged}}
  end

  test "the engagement receipt records the gate's own short-circuit, not a recomputation" do
    # A mention admits the message before any other predicate runs. Recording
    # those predicates as "no" would invent checks the gate never made, and a
    # reader comparing the card with a rule that clearly matches would conclude
    # the matcher was broken.
    matcher_calls = :counters.new(1, [])

    mention =
      settings()
      |> Map.put(:standing_matcher, fn _input ->
        :counters.add(matcher_calls, 1, 1)
        true
      end)
      |> Map.put(:effective_settings, fn _workspace, _conversation ->
        %{
          proactive: %{source: :channel, value: false},
          shadow: %{source: :deployment, value: false}
        }
      end)

    assert {:ack, {:recorded, ref}} =
             Gateway.handle_envelope(message_envelope("Ev-mention", "app_mention"), mention)

    assert :counters.get(matcher_calls, 1) == 0
    {:ok, entry} = Inbox.fetch(ref)

    assert %{
             "path" => "slack_event",
             "result" => "process",
             "execution_mode" => "live",
             "checks" => [%{"check" => "direct_or_mention", "outcome" => "yes"}],
             "settings" => %{
               "proactive" => %{"value" => false, "source" => "channel"},
               "shadow" => %{"value" => false, "source" => "deployment"}
             }
           } = entry.engagement_receipt

    # An ambient rule match records the predicates it walked past and stops there.
    rule = Map.put(mention, :standing_matcher, fn _input -> true end)

    assert {:ack, {:recorded, ref}} =
             Gateway.handle_envelope(message_envelope("Ev-rule", "message"), rule)

    {:ok, entry} = Inbox.fetch(ref)

    assert Enum.map(entry.engagement_receipt["checks"], &{&1["check"], &1["outcome"]}) == [
             {"direct_or_mention", "no"},
             {"thread_engagement", "none"},
             {"standing_rule", "matched"}
           ]

    # Shadow admits an ambient message as evaluate-only, and says why.
    shadow =
      settings()
      |> Map.put(:effective_settings, fn _workspace, _conversation ->
        %{
          proactive: %{source: :workspace, value: false},
          shadow: %{source: :channel, value: true}
        }
      end)

    assert {:ack, {:recorded, ref}} =
             Gateway.handle_envelope(message_envelope("Ev-shadow", "message"), shadow)

    {:ok, entry} = Inbox.fetch(ref)
    assert entry.execution_mode == :shadow
    assert entry.engagement_receipt["result"] == "evaluate_only"
    assert entry.engagement_receipt["reason"] =~ "Shadow mode"

    assert %{"shadow" => %{"value" => true, "source" => "channel"}} =
             entry.engagement_receipt["settings"]
  end

  defp settings do
    %{
      client: %{allowed: MapSet.new(["U123"])},
      directory: Directory,
      identity: %{bot_ref: "B-BOT", bot_user_ref: "UBOT", workspace_ref: "T74CADB5B58F9"},
      inbox: Inbox,
      thread_reason: &Engagement.thread_reason/2,
      # The note a refused press posts to the person who pressed, told to this test.
      interaction_feedback: fn interaction, text ->
        send(self(), {:told_presser, interaction.actor_ref, text})
        :ok
      end,
      interaction_handler: Ryker.Slack.InteractionHandler,
      interaction_options: %{},
      effective_settings: &participation(&1, &2, :mentions)
    }
  end

  # The gateway as the Slack runtime builds it for files, downloading `result`.
  defp voice_settings(result) do
    settings()
    |> Map.put(:attachment_ingestor, Ryker.Slack.AttachmentIngestor)
    |> Map.put(:attachment_options, SlackVoice.attachment_options(result))
  end

  # One installation default resolved for every channel, matching the
  # consolidated resolver's shape.
  defp participation(_workspace_ref, _conversation_ref, default) do
    %{
      proactive: %{source: :installation, value: default == :proactive},
      shadow: %{source: :installation, value: default == :shadow}
    }
  end

  # Each event is its own message, as in Slack: its own ts, and a mention
  # only when it is an app_mention. One message delivered as two events is
  # built explicitly with `at/2`.
  defp message_envelope(event_ref, type) do
    ts = "1787832001." <> String.pad_leading("#{:erlang.phash2(event_ref, 999_999) + 1}", 6, "0")

    event = %{
      "channel" => "C456",
      "event_ts" => ts,
      "text" => if(type == "app_mention", do: "<@UBOT> investigate", else: "investigate"),
      "ts" => ts,
      "type" => type,
      "user" => "U123"
    }

    %{
      "envelope_id" => "env-#{event_ref}",
      "payload" => %{
        "event" => event,
        "event_id" => event_ref,
        "event_time" => 1_787_832_001,
        "team_id" => "T74CADB5B58F9",
        "type" => "event_callback"
      },
      "type" => "events_api"
    }
  end

  # One Slack message: the same ts and text, whichever event carries it.
  defp at(envelope, ts, text) do
    envelope
    |> put_in(["payload", "event", "ts"], ts)
    |> put_in(["payload", "event", "event_ts"], ts)
    |> put_in(["payload", "event", "text"], text)
  end

  defp reaction_envelope do
    %{
      "envelope_id" => "env-reaction",
      "payload" => %{
        "event" => %{
          "event_ts" => "1787832001.000200",
          "item" => %{
            "channel" => "C456",
            "ts" => "1787832000.000100",
            "type" => "message"
          },
          "item_user" => "UBOT",
          "reaction" => "eyes",
          "type" => "reaction_added",
          "user" => "U123"
        },
        "event_id" => "Ev-reaction",
        "team_id" => "T74CADB5B58F9",
        "type" => "event_callback"
      },
      "type" => "events_api"
    }
  end

  defp interaction_envelope(envelope_ref \\ "env-1") do
    %{
      "envelope_id" => envelope_ref,
      "payload" => %{
        "actions" => [
          %{
            "action_id" => "ryker_start_engineering_task",
            "type" => "button",
            "value" => "record:task_offer:abc123"
          }
        ],
        "container" => %{
          "channel_id" => "C456",
          "is_ephemeral" => false,
          "message_ts" => "1787832001.000200",
          "thread_ts" => "1787832000.000100",
          "type" => "message"
        },
        "team" => %{"id" => "T74CADB5B58F9"},
        "type" => "block_actions",
        "user" => %{"id" => "U123"}
      },
      "type" => "interactive"
    }
  end

  defp shortcut_envelope(envelope_ref \\ "env-shortcut") do
    %{
      "envelope_id" => envelope_ref,
      "payload" => %{
        "callback_id" => "ryker_investigate_message",
        "channel" => %{"id" => "C456"},
        "message" => %{
          "files" => [],
          "text" => "investigate this failure",
          "thread_ts" => "1787832000.000100",
          "ts" => "1787832001.000200",
          "user" => "U999"
        },
        "team" => %{"id" => "T74CADB5B58F9"},
        "type" => "message_action",
        "user" => %{"id" => "U123"}
      },
      "type" => "interactive"
    }
  end

  defp home_envelope do
    %{
      "envelope_id" => "env-home-1",
      "payload" => %{
        "event" => %{
          "event_ts" => "1787832001.000200",
          "tab" => "home",
          "type" => "app_home_opened",
          "user" => "U123"
        },
        "event_id" => "Ev-home-1",
        "team_id" => "T74CADB5B58F9",
        "type" => "event_callback"
      },
      "type" => "events_api"
    }
  end

  defp home_interaction_envelope do
    %{
      "envelope_id" => "env-home-control",
      "payload" => %{
        "actions" => [
          %{
            "action_id" => "ryker_home_pause_schedule",
            "type" => "button",
            "value" => "schedule-control:schedule:abc:4"
          }
        ],
        "container" => %{"type" => "view", "view_id" => "V123"},
        "team" => %{"id" => "T74CADB5B58F9"},
        "type" => "block_actions",
        "user" => %{"id" => "U123"},
        "view" => %{"id" => "V123", "type" => "home"}
      },
      "type" => "interactive"
    }
  end

  defp home_submission_envelope do
    %{
      "envelope_id" => "env-home-edit",
      "payload" => %{
        "team" => %{"id" => "T74CADB5B58F9"},
        "type" => "view_submission",
        "user" => %{"id" => "U123"},
        "view" => %{
          "callback_id" => "ryker_home_edit_memory_review",
          "private_metadata" => Jason.encode!(%{"review_ref" => "memory-review:abc"}),
          "state" => %{
            "values" => %{
              "memory_subject" => %{
                "subject" => %{"type" => "plain_text_input", "value" => "production-proof"}
              },
              "memory_value" => %{
                "value" => %{
                  "type" => "plain_text_input",
                  "value" => "Use verified production evidence."
                }
              }
            }
          },
          "type" => "modal"
        }
      },
      "type" => "interactive"
    }
  end

  defp command_envelope do
    %{
      "accepts_response_payload" => true,
      "envelope_id" => "env-command",
      "payload" => %{
        "channel_id" => "C456",
        "command" => "/ryker",
        "response_url" => "https://hooks.slack.com/commands/secret",
        "team_id" => "T74CADB5B58F9",
        "text" => "status",
        "trigger_id" => "trigger-1",
        "user_id" => "U123"
      },
      "type" => "slash_commands"
    }
  end
end
