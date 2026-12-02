defmodule Ryker.Slack.Runtime do
  @moduledoc """
  Builds one trusted Slack Socket Mode gateway.

  Tokens and policy bindings are prepared by host configuration. Slack payloads
  can supply content and opaque platform IDs, but cannot select environments,
  repositories, Coop policy digests, operators, or delivery authority.

  A conversation's work runs in the environment its channel selects, or
  outside any environment (`fallback_work_profile`) when the channel selects
  none. Only a conversation with no setting of its own, such as a direct
  message, runs in `default_environment`. An incident room keeps the
  environment of the conversation it was opened from.
  """
  alias Ryker.Artifacts
  alias Ryker.Behaviors
  alias Ryker.Config
  alias Ryker.ConsoleAccess
  alias Ryker.ConversationRef
  alias Ryker.Crypto
  alias Ryker.Delivery
  alias Ryker.Episodes
  alias Ryker.ErrorDetail
  alias Ryker.GitHub
  alias Ryker.Ingress
  alias Ryker.Maps
  alias Ryker.Memories
  alias Ryker.Options
  alias Ryker.Publication
  alias Ryker.Records
  alias Ryker.Schedules
  alias Ryker.Settings
  alias Ryker.Slack.{ActionTokens, AppHome, AppHomeActions, AppHomeControls, AppHomeEditor}
  alias Ryker.Slack.{AppHomeProjection, AttachmentIngestor, ChannelConfiguration}
  alias Ryker.Slack.{ChannelConfigurations, ChannelSettings, ChannelSetup, Client, CommandHandler}
  alias Ryker.Slack.{Engagement, FileClient, Gateway, ID, IncidentRooms, IncidentRoomWorker}
  alias Ryker.Slack.{InteractionAudits, InteractionFeedbackWorker, InteractionHandler}
  alias Ryker.Slack.{InteractionRepaint, MembershipReconciler, Mentions, MintSocketTransport}
  alias Ryker.Slack.{Operators, Publisher, TaskCardWorker, ThreadStatusProjection}
  alias Ryker.Slack.Supervisor, as: SlackSupervisor
  alias Ryker.Slack.{ThreadStatusWorker, WorkControls}
  alias Ryker.Transcription
  require Logger

  @fields [
    :app_http,
    :bot_client,
    :channel_prefix,
    :default_environment,
    :environments,
    :fallback_work_profile,
    :handshake_timeout_ms,
    :identity,
    :incident_policy,
    :incident_private,
    :incident_room_interval_ms,
    :incident_room_reconcile_ms,
    :maximum_open_incidents,
    :membership_reconcile_ms,
    :operators,
    :receive_timeout_ms,
    :reconnect_ms,
    :schedule_policies,
    :task_card_interval_ms,
    :task_card_reconcile_ms,
    :default_participation,
    :thread_status_interval_ms,
    :workspace_admins_manage,
    # Read by the control plane's name cache for profile links, not by Slack.
    :workspace_url
  ]
  @required_fields [
    :app_http,
    :bot_client,
    :default_environment,
    :environments,
    :identity,
    :incident_policy,
    :operators
  ]

  # Redraws asked for from outside Slack, and notes to the person who pressed a
  # button, run under this supervisor; a redraw gives up after this long, well
  # within the time a person waits on a page.
  @tasks Ryker.Slack.Tasks
  @welcome_timeout_ms 15_000

  @spec child_spec(keyword() | map()) :: Supervisor.child_spec()
  def child_spec(configuration) do
    options = supervisor_options!(configuration)

    %{
      id: __MODULE__,
      start: {SlackSupervisor, :start_link, [options]},
      type: :supervisor
    }
  end

  @doc false
  @spec options!(keyword() | map()) :: map()
  def options!(configuration), do: supervisor_options!(configuration).gateway

  @doc """
  Redraws a channel's welcome from its saved settings, the way a save made in
  Slack does, for a change saved elsewhere, such as the channel's page in
  Ryker, on a task this runtime supervises, so the change never waits on
  Slack (until 2026-09-26 the page waited for Slack's answer before it said
  the change was saved). Returns `:ok` once the task is started; the outcome
  reaches `reply_to` as `ChannelSetup.redraw_welcome_async/6` describes. Only
  a running Slack runtime can post there, so with Slack switched off this
  says so instead.
  """
  @spec redraw_welcome(String.t(), String.t(), pid()) :: :ok | {:error, :slack_not_running}
  def redraw_welcome(workspace_ref, channel_ref, reply_to) do
    with %{} = configuration <- Config.get_env(:slack),
         tasks when is_pid(tasks) <- Process.whereis(@tasks) do
      setup = options!(configuration).handler_settings.setup_options

      ChannelSetup.redraw_welcome_async(
        workspace_ref,
        channel_ref,
        setup,
        reply_to,
        tasks,
        @welcome_timeout_ms
      )
    else
      _not_running -> {:error, :slack_not_running}
    end
  end

  @doc """
  Takes Ryker out of a channel for the channel's page in Ryker
  (`ChannelSetup.leave/3`). Only a running Slack runtime holds the bot's
  token, so with Slack switched off this says so instead.
  """
  @spec leave_channel(String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def leave_channel(workspace_ref, channel_ref) do
    with %{} = configuration <- Config.get_env(:slack),
         tasks when is_pid(tasks) <- Process.whereis(@tasks) do
      setup = options!(configuration).handler_settings.setup_options
      ChannelSetup.leave(workspace_ref, channel_ref, setup)
    else
      _not_running -> {:error, :slack_not_running}
    end
  end

  @doc false
  @spec tasks() :: atom()
  def tasks, do: @tasks

  # Posts `text` to the person who pressed a button, privately, on a task so
  # the gateway never waits on Slack. Slack shows nothing from the
  # acknowledgement of a button press, so every note on a refused press went
  # nowhere (2026-10-04 review). Best effort: a failed note is logged.
  @spec tell_presser(Client.t(), Ryker.Slack.Interaction.t(), String.t()) :: :ok
  defp tell_presser(client, interaction, text) do
    case Process.whereis(@tasks) do
      tasks when is_pid(tasks) ->
        {:ok, _task} =
          Task.Supervisor.start_child(tasks, fn -> post_note(client, interaction, text) end)

        :ok

      nil ->
        :ok
    end
  end

  defp post_note(client, interaction, text) do
    case Client.post_ephemeral(
           client,
           interaction.channel_ref,
           interaction.actor_ref,
           interaction.thread_ref,
           text
         ) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Slack note to the person who pressed a button failed: #{ErrorDetail.detail(reason)}"
        )
    end
  end

  @doc """
  Builds the trusted Delivery registry entry for the same Slack runtime.

  The host-owned incident-room state check is part of the binding, so a
  configured Delivery pool cannot accidentally post into an archived,
  deleted, or unavailable managed room.
  """
  @spec delivery_adapter!(keyword() | map()) :: map()
  def delivery_adapter!(configuration) do
    configuration = normalize_configuration!(configuration)
    gateway = supervisor_options!(configuration).gateway
    settings = gateway.handler_settings
    workspace_ref = settings.identity.workspace_ref

    %{
      binding: %{
        destination_allowed: &IncidentRooms.delivery_allowed/2,
        mention_authority: &Mentions.authority_for_delivery/1,
        workspaces: %{
          workspace_ref => %{
            api: Client,
            client: settings.client,
            bot_user_ref: settings.identity.bot_user_ref,
            workspace_url: configuration[:workspace_url]
          }
        }
      },
      message_publisher: Publisher,
      reaction_publisher: Publisher
    }
  end

  defp supervisor_options!(configuration) do
    configuration = normalize_configuration!(configuration)
    app_http = Map.fetch!(configuration, :app_http)
    bot_client = Map.fetch!(configuration, :bot_client)
    default_environment = Map.fetch!(configuration, :default_environment)
    fallback_work_profile = optional_work_profile(Map.get(configuration, :fallback_work_profile))
    identity = Map.fetch!(configuration, :identity)
    validate_identity!(identity)
    incident_policy = Map.fetch!(configuration, :incident_policy)
    environments = Map.fetch!(configuration, :environments)
    operators = operators(configuration)

    default_participation =
      participation!(Map.get(configuration, :default_participation, :mentions))

    channel_prefix = configuration |> Map.get(:channel_prefix, "inc") |> channel_prefix!()

    # An incident room invites the people chosen to manage Ryker, who are
    # authorized to act on it, plus whoever the channel named in its own setup
    # thread. There is no third list to keep in a configuration file. Workspace
    # admins may act on it too, but are not all invited to every room.
    incident_invite_users = Operators.chosen(operators)

    incident_private =
      configuration |> Map.get(:incident_private, true) |> boolean!(:incident_private)

    maximum_open_incidents =
      configuration
      |> Map.get(:maximum_open_incidents, 25)
      |> bounded_integer!(:maximum_open_incidents, 1..1_000)

    unless match?(%Delivery.JSONClient{}, app_http),
      do: raise(ArgumentError, "Slack app_http must be a prepared JSONClient")

    unless match?(%Client{}, bot_client),
      do: raise(ArgumentError, "Slack bot_client must be a prepared Slack Client")

    incident_policy = policy!(incident_policy, :incident_policy)
    environments = environments!(environments)
    default_environment = default_environment!(default_environment)
    file_client = file_client!(bot_client)
    schedule_policy_resolver = schedule_policy_resolver(configuration)

    work_record_options = %{slack_api: Client, slack_client: bot_client}

    home_options = %{
      api: Client,
      client: bot_client,
      collection: &AppHomeProjection.collection/4,
      console_link: &console_link(bot_client, &1, &2),
      directory: Client,
      operators: operators,
      projection: &AppHomeProjection.snapshot/3,
      shared_conversations: &Client.shared_conversations/3
    }

    home_interaction_options = %{
      authorize_resource: &AppHomeActions.authorize_resource(&1, Client, bot_client),
      client: bot_client,
      directory: Client,
      discard_workspace: &AppHomeActions.discard_workspace/5,
      forget_memory: fn ref, fingerprint, actor_ref, workspace_ref ->
        Memories.forget_home(
          ref,
          fingerprint,
          "slack:user:#{actor_ref}",
          ConversationRef.slack_workspace(workspace_ref)
        )
      end,
      open_memory_review_editor: fn ref, trigger_ref, actor_ref, workspace_ref ->
        AppHomeEditor.open_memory_review(
          Client,
          bot_client,
          ref,
          trigger_ref,
          "slack:user:#{actor_ref}",
          workspace_ref
        )
      end,
      operators: operators,
      recover_publication: &AppHomeActions.recover_publication/6,
      refresh_home: &AppHome.handle(&1, home_options),
      resolve_memory_review: fn ref, action, actor_ref, workspace_ref, replacement ->
        Memories.resolve_home_review(
          ref,
          action,
          "slack:user:#{actor_ref}",
          workspace_ref,
          replacement
        )
      end,
      run_schedule: fn ref, revision, actor_ref, workspace_ref, action_ref ->
        Schedules.run_now(
          ref,
          revision,
          "slack:user:#{actor_ref}",
          action_ref,
          %{conversation_prefix: ConversationRef.slack_prefix(workspace_ref), transport: "slack"},
          schedule_policy_resolver
        )
      end,
      set_behavior_status: fn ref, status, revision, actor_ref, workspace_ref, action_ref ->
        Behaviors.set_home_status(
          ref,
          status,
          revision,
          "slack:user:#{actor_ref}",
          ConversationRef.slack_workspace(workspace_ref),
          action_ref
        )
      end,
      set_schedule_status: fn ref, status, revision, actor_ref, workspace_ref, action_ref ->
        Schedules.set_home_status(
          ref,
          status,
          revision,
          "slack:user:#{actor_ref}",
          action_ref,
          %{
            conversation_prefix: ConversationRef.slack_prefix(workspace_ref),
            transport: "slack"
          }
        )
      end,
      show_collection: &AppHome.publish_collection(&1, &2, &3, home_options)
    }

    room_settings = %{
      bot_user_ref: identity.bot_user_ref,
      channel_prefix: channel_prefix,
      invite_user_refs: incident_invite_users,
      maximum_open_rooms: maximum_open_incidents,
      policy: incident_policy,
      private: incident_private
    }

    request_incident_room = fn attributes ->
      attributes |> Map.merge(room_settings) |> IncidentRooms.request()
    end

    automatic_request =
      &IncidentRooms.request_automatic(identity.workspace_ref, room_settings, &1)

    catalog = %{
      default_environment: default_environment,
      environments: environment_choices(environments)
    }

    setup_options = %{
      api: Client,
      bot_user_ref: identity.bot_user_ref,
      catalog: catalog,
      client: bot_client,
      configurations: ChannelConfigurations,
      directory: Client,
      operators: operators,
      settings_overrides: settings_overrides(default_participation)
    }

    handler_settings = %{
      action_tokens: &ActionTokens.remember/2,
      attachment_ingestor: AttachmentIngestor,
      attachment_options: %{
        client: file_client,
        downloader: FileClient,
        store: Artifacts
      },
      client: bot_client,
      command_handler: CommandHandler,
      command_options: %{
        bot_user_ref: identity.bot_user_ref,
        change_setting: &ChannelSettings.change(&1, default_participation),
        client: bot_client,
        directory: Client,
        effective_settings: effective_settings(default_participation),
        list_assignments: &Behaviors.assignments_for_channel/2,
        manage_assignment: &manage_assignment/3,
        operators: operators,
        settings_view: settings_view(catalog, default_participation),
        sign_in_link: &console_link(bot_client, &1, &2)
      },
      thread_reason: &Engagement.thread_reason/2,
      conversation_actor_allowed: &incident_actor_allowed/1,
      directory: Client,
      effective_settings: effective_settings(default_participation),
      home_handler: AppHome,
      home_interaction_handler: AppHomeControls,
      home_interaction_options: home_interaction_options,
      home_options: home_options,
      identity: identity,
      incident_lifecycle: &IncidentRooms.observe_lifecycle/1,
      inbox: Ingress.Inbox,
      interaction_audit: &InteractionAudits.record/2,
      reaction_feedback: &Episodes.Reactions.record/1,
      interaction_feedback: &tell_presser(bot_client, &1, &2),
      interaction_handler: InteractionHandler,
      interaction_options: %{
        answer_input_request: &Records.InputRequests.answer/1,
        work_profile: work_profile(default_environment, environments, fallback_work_profile),
        approve_publication: &Publication.Custody.approve/1,
        approve_task_publication: &WorkControls.approve_publication/1,
        recover_task_publication: &WorkControls.recover_publication/2,
        client: bot_client,
        close_work: &WorkControls.close/1,
        configure_channel: &ChannelSetup.handle_interaction(&1, setup_options),
        confirm_automation: &Behaviors.Automations.confirm/1,
        confirm_behavior: &Behaviors.confirm/1,
        confirm_memory: &Memories.confirm/1,
        confirm_schedule: &Schedules.confirm/1,
        confirm_slack_post: &Records.SlackPostOffers.confirm/1,
        confirm_task_offer: &Records.TaskOffers.confirm/1,
        delete_behavior: fn ref, revision, actor_ref, conversation_ref, action_ref ->
          Behaviors.set_conversation_status(
            ref,
            :deleted,
            revision,
            "slack:user:#{actor_ref}",
            Episodes.Scope.workspace_ref("slack", conversation_ref),
            conversation_ref,
            action_ref
          )
        end,
        resume_behavior: fn ref, revision, actor_ref, conversation_ref, action_ref ->
          Behaviors.set_conversation_status(
            ref,
            :active,
            revision,
            "slack:user:#{actor_ref}",
            Episodes.Scope.workspace_ref("slack", conversation_ref),
            conversation_ref,
            action_ref
          )
        end,
        delete_schedule: fn ref, revision, actor_ref, workspace_ref, action_ref ->
          Schedules.set_home_status(
            ref,
            :deleted,
            revision,
            "slack:user:#{actor_ref}",
            action_ref,
            %{
              conversation_prefix: ConversationRef.slack_prefix(workspace_ref),
              transport: "slack"
            }
          )
        end,
        directory: Client,
        forget_memory: fn ref, fingerprint, actor_ref, conversation_ref ->
          Memories.forget_in_conversation(
            ref,
            fingerprint,
            "slack:user:#{actor_ref}",
            Episodes.Scope.workspace_ref("slack", conversation_ref),
            conversation_ref
          )
        end,
        incident_policy: incident_policy,
        investigate_incident: &IncidentRooms.investigate/1,
        operators: operators,
        records: Records,
        request_incident_room: request_incident_room,
        request_publication_review: &Publication.Custody.request_review/1,
        conversation_environment: &conversation_environment(default_environment, &1, &2),
        environments: environments,
        show_work_record: &WorkControls.show_record(&1, work_record_options),
        resume_work: &WorkControls.resume/1,
        stop_work: &WorkControls.stop/1
      },
      standing_matcher: &Behaviors.standing_match?/1,
      setup_allowed: setup_allowed(),
      setup_handler: ChannelSetup,
      setup_options: setup_options,
      work_profile: work_profile(default_environment, environments, fallback_work_profile)
    }

    gateway =
      %{
        handler_settings: handler_settings,
        name: Gateway,
        receive_timeout_ms: Map.get(configuration, :receive_timeout_ms, 45_000),
        reconnect_ms: Map.get(configuration, :reconnect_ms, 1_000),
        transport: MintSocketTransport,
        transport_options: %{
          handshake_timeout_ms: Map.get(configuration, :handshake_timeout_ms, 10_000),
          http: app_http,
          requester: Delivery.JSONClient
        }
      }
      |> Gateway.options!()

    reconciler =
      MembershipReconciler.options!(%{
        api: Client,
        client: bot_client,
        configurations: ChannelConfigurations,
        interval_ms: Map.get(configuration, :membership_reconcile_ms, 5 * 60 * 1_000),
        managed_channel?: &IncidentRooms.managed_channel?/2,
        name: MembershipReconciler,
        setup_handler: ChannelSetup,
        setup_options: setup_options,
        workspace_ref: identity.workspace_ref
      })

    incident_room_check_seconds =
      reconcile_seconds!(configuration, :incident_room_reconcile_ms, 5 * 60 * 1_000)

    incident_worker =
      IncidentRoomWorker.options!(%{
        api: Client,
        automatic_request: automatic_request,
        bot_user_ref: identity.bot_user_ref,
        client: bot_client,
        directory: Client,
        health_check_seconds: incident_room_check_seconds,
        interval_ms: Map.get(configuration, :incident_room_interval_ms, 1_000),
        lease_seconds: 300,
        max_attempts: 8,
        name: IncidentRoomWorker,
        reserve_channel: &ChannelConfigurations.reserve_managed_channel/2,
        retry_base_seconds: 1,
        worker_ref: "slack-incident-room:#{identity.workspace_ref}"
      })

    task_card_check_seconds = reconcile_seconds!(configuration, :task_card_reconcile_ms, 2_000)

    task_card_worker =
      TaskCardWorker.options!(%{
        api: Client,
        check_interval_seconds: task_card_check_seconds,
        client: bot_client,
        interval_ms: Map.get(configuration, :task_card_interval_ms, 1_000),
        lease_seconds: 300,
        name: TaskCardWorker,
        retry_base_seconds: 1,
        worker_ref: "slack-task-card:#{identity.workspace_ref}"
      })

    interaction_feedback_worker =
      InteractionFeedbackWorker.options!(%{
        api: Client,
        client: bot_client,
        interval_ms: 1_000,
        lease_seconds: 300,
        max_attempts: 8,
        name: InteractionFeedbackWorker,
        repaint: fn audit, options ->
          options = Map.put(options, :bot_user_ref, identity.bot_user_ref)
          InteractionRepaint.repaint(audit, options)
        end,
        retry_base_seconds: 1,
        worker_ref: "slack-interaction-feedback:#{identity.workspace_ref}"
      })

    thread_status_worker =
      ThreadStatusWorker.options!(%{
        api: Client,
        client: bot_client,
        interval_ms: Map.get(configuration, :thread_status_interval_ms, 1_000),
        minimum_interval_ms: 3_000,
        name: ThreadStatusWorker,
        refresh_interval_ms: 90_000,
        retry_base_ms: 1_000,
        snapshot: &ThreadStatusProjection.snapshot(&1, default_participation),
        worker_ref: "slack-thread-status:#{identity.workspace_ref}",
        workspace_ref: identity.workspace_ref
      })

    %{
      action_tokens: %{name: ActionTokens},
      gateway: gateway,
      incident_worker: incident_worker,
      interaction_feedback_worker: interaction_feedback_worker,
      reconciler: reconciler,
      task_card_worker: task_card_worker,
      thread_status_worker: thread_status_worker,
      # The gateway records a voice message with its transcript pending and
      # acknowledges it; this worker transcribes it afterwards.
      transcription_worker: [
        name: Transcription.Worker,
        transcriber: Transcription.transcriber()
      ],
      workspace_admins: [
        workspace: identity.workspace_ref,
        lookup: &Client.workspace_admin(bot_client, &1, identity.workspace_ref)
      ]
    }
  end

  @doc """
  Who can manage Ryker under this Slack configuration: the people it chose and,
  when `workspace_admins_manage` is true, the workspace's admins and owners.
  Every Slack surface and the answers to Ryker's questions decide it here.
  """
  @spec operators(map()) :: Operators.t()
  def operators(configuration) do
    chosen = configuration |> Map.fetch!(:operators) |> references!(:operators)

    workspace_admins =
      configuration
      |> Map.get(:workspace_admins_manage, false)
      |> boolean!(:workspace_admins_manage)

    Operators.new(chosen, workspace_admins, configuration.identity.workspace_ref)
  end

  defp effective_settings(default_participation) do
    fn workspace_ref, conversation_ref ->
      case channel_room(workspace_ref, ConversationRef.slack_channel(conversation_ref)) do
        {:ok, %{channel_state: :active, status: :ready}} ->
          %{
            proactive: %{source: :incident_room, value: true},
            shadow: %{source: :incident_room, value: false}
          }

        {:ok, _inactive_room} ->
          %{
            proactive: %{source: :incident_room, value: false},
            shadow: %{source: :incident_room, value: false}
          }

        {:error, :not_found} ->
          ChannelSettings.effective(workspace_ref, conversation_ref, default_participation)
      end
    end
  end

  defp schedule_policy_resolver(configuration) do
    case Map.get(configuration, :schedule_policies) do
      %{} = policies ->
        policies
        |> Schedules.ScheduleRuntime.options!()
        |> Map.fetch!(:dispatcher_options)
        |> Keyword.fetch!(:policy_resolver)

      nil ->
        fn _schedule -> {:error, :schedule_policy_unavailable} end
    end
  end

  defp work_profile(default_environment, environments, fallback) do
    fn workspace_ref, conversation_ref ->
      channel_ref = ConversationRef.slack_channel(conversation_ref)

      case channel_room(workspace_ref, channel_ref) do
        {:ok, room} ->
          work_profile =
            Map.merge(
              %{
                policy: room.policy,
                policy_digest: room.policy_digest,
                repository_ref: room.repository_ref
              },
              room_placement(room, environments)
            )

          {:ok, work_profile}

        {:error, :not_found} ->
          workspace_ref
          |> channel_environment(channel_ref, default_environment)
          |> environment_work_profile(environments, fallback)
      end
    end
  end

  # A room works in the environment of the conversation it was opened from and
  # mounts what that conversation mounted, as frozen when the room was
  # requested: the room's repository first, the default, then the others.
  # Only the room's working repository runs under its policy; the others
  # stay read-only companions. A room in an environment without repositories
  # has nothing frozen to mount, so its goal limit is the environment's while
  # it can run work; otherwise the room's new
  # conversations run outside any environment.
  defp room_placement(%{environment_ref: nil}, _environments), do: %{}

  defp room_placement(
         %{
           environment_ref: environment_ref,
           policy: policy,
           policy_digest: policy_digest,
           repository_context: %{
             "parallel_goal_limit" => parallel_goal_limit,
             "primary_repository" => primary,
             "read_only_repositories" => read_only
           }
         },
         _environments
       ) do
    room_policy = %{policy: policy, policy_digest: policy_digest}
    classes = %{conversational: room_policy, deep: room_policy, standard: room_policy}
    repositories = [primary | read_only]

    %{
      environment_ref: environment_ref,
      parallel_goal_limit: parallel_goal_limit,
      policies: %{primary => classes},
      repositories: repositories
    }
  end

  defp room_placement(%{environment_ref: environment_ref}, environments) do
    case Map.get(environments, environment_ref) do
      %{work_profile: %Ingress.WorkProfile{parallel_goal_limit: limit}} ->
        %{environment_ref: environment_ref, parallel_goal_limit: limit}

      nil ->
        %{}
    end
  end

  # An environment that cannot run work right now leaves the channel's work
  # outside any environment until it can, the same as choosing none.
  defp environment_work_profile(environment_ref, environments, fallback) do
    case environment_ref && Map.get(environments, environment_ref) do
      %{work_profile: profile} -> {:ok, profile}
      nil when not is_nil(fallback) -> {:ok, fallback}
      nil -> {:error, :work_profile_unavailable}
    end
  end

  # The environment a conversation's work runs in: an incident room's own, a
  # configured channel's choice (nil is No environment, never the default), or
  # the default for a conversation with no setting of its own.
  defp conversation_environment(default_environment, workspace_ref, channel_ref) do
    case IncidentRooms.fetch_channel_room(workspace_ref, channel_ref) do
      {:ok, room} -> room.environment_ref
      {:error, :not_found} -> channel_environment(workspace_ref, channel_ref, default_environment)
    end
  end

  defp channel_environment(_workspace_ref, nil, default_environment), do: default_environment

  defp channel_environment(workspace_ref, channel_ref, default_environment) do
    case ChannelConfigurations.fetch_configuration(workspace_ref, channel_ref) do
      {:ok, %ChannelConfiguration{environment_ref: environment_ref}} -> environment_ref
      {:error, :not_found} -> default_environment
    end
  end

  # Anyone in a ready room talks to its investigation, as anyone may talk to
  # Ryker (2026-09-26); it heard only operators before 2026-10-05. An app's
  # posts there are not the investigation's, and a room no longer active hears
  # no one.
  defp incident_actor_allowed(input) do
    channel_ref = ConversationRef.slack_channel(input.destination.conversation_ref)

    case channel_room(input.source.ref, channel_ref) do
      {:error, :not_found} -> {:ok, true}
      {:ok, %{channel_state: :active, status: :ready}} -> {:ok, input.actor.kind == :user}
      {:ok, _inactive_room} -> {:ok, false}
    end
  end

  # The incident room a conversation's channel is, if it is one; a ref that
  # names no channel is none.
  defp channel_room(_workspace_ref, nil), do: {:error, :not_found}

  defp channel_room(workspace_ref, channel_ref),
    do: IncidentRooms.fetch_channel_room(workspace_ref, channel_ref)

  # The setup surfaces need the same override view as the gateway, keyed by
  # channel rather than conversation reference.
  defp settings_overrides(default_participation) do
    effective = effective_settings(default_participation)

    fn workspace_ref, channel_ref ->
      effective.(workspace_ref, ConversationRef.slack(workspace_ref, channel_ref))
    end
  end

  defp settings_view(catalog, default_participation) do
    overrides = settings_overrides(default_participation)

    fn workspace_ref, channel_ref ->
      ChannelConfigurations.effective_settings(
        workspace_ref,
        channel_ref,
        catalog,
        overrides.(workspace_ref, channel_ref)
      )
    end
  end

  defp setup_allowed do
    fn workspace_ref, conversation_ref ->
      channel_ref = ConversationRef.slack_channel(conversation_ref)
      {:ok, is_nil(channel_ref) or not IncidentRooms.managed_channel?(workspace_ref, channel_ref)}
    end
  end

  # A link that signs a Slack operator in to the console, under the name Slack shows for them
  # (`Ryker.ConsoleAccess`). Only operators reach it: `/ryker` and Home ask `Operators` first.
  defp console_link(client, workspace_ref, user_ref) do
    name =
      case Client.directory_name(client, workspace_ref, user_ref) do
        {:ok, name} when is_binary(name) -> name
        _unknown -> user_ref
      end

    ConsoleAccess.slack_link(workspace_ref, user_ref, name)
  end

  defp manage_assignment(ref, status, scope) do
    Behaviors.manage_assignment(ref, status, scope.workspace_ref, scope.conversation_ref)
  end

  defp normalize_configuration!(configuration) do
    Options.normalize!(configuration, @fields, @required_fields,
      list: "Slack runtime configuration must use unique fields",
      map: "Slack runtime configuration has missing or unknown fields",
      other: "Slack runtime configuration must be a map or keyword list"
    )
  end

  defp validate_identity!(%{} = identity) do
    expected = [:bot_ref, :bot_user_ref, :workspace_ref]

    unless Maps.exact_keys?(identity, expected) and
             Enum.all?(expected, &ID.valid?(Map.fetch!(identity, &1))) do
      raise ArgumentError, "Slack identity must contain exact bounded Slack IDs"
    end
  end

  defp validate_identity!(_identity) do
    raise ArgumentError, "Slack identity must be a map"
  end

  defp references!(values, field) when is_list(values) do
    if Enum.uniq(values) == values and Enum.all?(values, &ID.valid?/1),
      do: MapSet.new(values),
      else: raise(ArgumentError, "Slack #{field} must contain unique Slack IDs")
  end

  defp references!(_values, field) do
    raise ArgumentError, "Slack #{field} must be a list"
  end

  defp participation!(value) when value in [:mentions, :proactive, :shadow], do: value

  defp participation!(_value),
    do: raise(ArgumentError, "Slack default_participation must be mentions, proactive, or shadow")

  defp channel_prefix!(value) do
    if is_binary(value) and Regex.match?(~r/\A[a-z0-9_-]{1,20}\z/, value),
      do: value,
      else: raise(ArgumentError, "Slack channel_prefix is invalid")
  end

  defp boolean!(value, _field) when is_boolean(value), do: value
  defp boolean!(_value, field), do: raise(ArgumentError, "Slack #{field} must be boolean")

  defp bounded_integer!(value, field, range) when is_integer(value) do
    if value in range,
      do: value,
      else: raise(ArgumentError, "Slack #{field} is out of range")
  end

  defp bounded_integer!(_value, field, _range),
    do: raise(ArgumentError, "Slack #{field} is out of range")

  # A reconcile period is configured in milliseconds and kept in whole seconds,
  # rounded up.
  defp reconcile_seconds!(configuration, field, default) do
    milliseconds =
      configuration
      |> Map.get(field, default)
      |> bounded_integer!(field, 1_000..86_400_000)

    div(milliseconds + 999, 1_000)
  end

  # Every environment that can run work, keyed by ref, exactly as the host
  # assembled it: its display name, the policy a confirmed task runs under for
  # each repository it may change (none when it has no repository to change),
  # the GitHub names of the repositories it holds that the host knows, and the
  # Work profile its conversations run on.
  defp environments!(environments) when is_map(environments) do
    Map.new(environments, fn
      {ref,
       %{
         contributor_policies: policies,
         display_name: display_name,
         github_repositories: github_repositories,
         work_profile: work_profile
       } = environment}
      when map_size(environment) == 4 and is_binary(ref) and is_map(policies) and
             is_map(github_repositories) ->
        unless Regex.match?(Settings.Environment.ref_pattern(), ref) and
                 display_name?(display_name),
               do: raise(ArgumentError, "Slack environments must name each environment")

        profile = environment_profile!(work_profile, ref)

        {ref,
         %{
           contributor_policies:
             contributor_policies!(policies, Ingress.WorkProfile.repository_refs(profile)),
           display_name: display_name,
           github_repositories: github_repositories!(github_repositories, profile.repositories),
           work_profile: profile
         }}

      _invalid ->
        raise ArgumentError, "Slack environments must map refs to assembled environments"
    end)
  end

  defp environments!(_environments) do
    raise ArgumentError, "Slack environments must be a map"
  end

  defp display_name?(value) do
    is_binary(value) and String.valid?(value) and String.trim(value) != "" and
      String.length(value) <= 80
  end

  defp environment_profile!(work_profile, ref) do
    case Ingress.WorkProfile.prepare(work_profile) do
      {:ok, %Ingress.WorkProfile{environment_ref: ^ref} = profile} ->
        profile

      _invalid ->
        raise ArgumentError, "Slack environments must carry their own valid Work profile"
    end
  end

  # A task changes exactly the repository its policy places it in, and only a
  # repository the environment may change.
  defp contributor_policies!(policies, held) do
    Map.new(policies, fn
      {repository, %{repository_ref: repository} = policy} when is_binary(repository) ->
        if repository in held,
          do: {repository, policy!(policy, :contributor_policies)},
          else: raise(ArgumentError, "Slack environments must hold each task repository")

      _invalid ->
        raise ArgumentError, "Slack environments must place each task in its own repository"
    end)
  end

  defp github_repositories!(names, held) do
    Map.new(names, fn {repository, name} ->
      unless repository in held and is_binary(name) and
               GitHub.repository_name?(name) do
        raise(
          ArgumentError,
          "Slack environments must name their own GitHub repositories as owner/name"
        )
      end

      {repository, name}
    end)
  end

  # What a channel may select, and what work there may use: its repositories,
  # the default first, each linked to its GitHub page when the host knows it,
  # and whether it has Emisar.
  defp environment_choices(environments) do
    Enum.map(environments, fn {ref, environment} ->
      profile = environment.work_profile

      repositories =
        Enum.map(profile.repositories, fn repository ->
          name = Map.get(environment.github_repositories, repository)
          %{ref: repository, url: name && GitHub.repository_url(name)}
        end)

      %{
        emisar: not is_nil(profile.emisar_connection_ref),
        name: environment.display_name,
        ref: ref,
        repositories: repositories
      }
    end)
  end

  # The default may not be able to run work yet (its policies unverified); a
  # channel joined meanwhile is still set to it and works in it once it can.
  defp default_environment!(environment_ref) do
    cond do
      is_nil(environment_ref) ->
        nil

      is_binary(environment_ref) and
          Regex.match?(Settings.Environment.ref_pattern(), environment_ref) ->
        environment_ref

      true ->
        raise ArgumentError, "Slack default_environment must be an environment ref"
    end
  end

  defp optional_work_profile(nil), do: nil

  defp optional_work_profile(profile) do
    case Ingress.WorkProfile.prepare(profile) do
      {:ok, %Ingress.WorkProfile{} = prepared} -> prepared
      _invalid -> raise ArgumentError, "Slack fallback_work_profile must be a valid Work profile"
    end
  end

  defp file_client!(%Client{http: %Delivery.JSONClient{} = http, requester: requester}) do
    with {:ok, binary_http} <-
           Delivery.BinaryClient.new(%{
             finch: http.finch,
             receive_timeout: http.receive_timeout,
             token_provider: http.token_provider
           }),
         {:ok, file_client} <-
           FileClient.new(%{
             binary_http: binary_http,
             binary_requester: Delivery.BinaryClient,
             json_http: http,
             json_requester: requester
           }) do
      file_client
    else
      {:error, reason} -> raise ArgumentError, "invalid Slack file client: #{inspect(reason)}"
    end
  end

  defp file_client!(_client), do: raise(ArgumentError, "Slack bot_client must use JSONClient")

  defp policy!(%{digest: digest, name: name} = source, field) do
    if is_binary(name) and String.valid?(name) and String.trim(name) != "" and
         byte_size(name) <= 256 and Crypto.sha256_hex?(digest) do
      %{digest: digest, name: name}
      |> maybe_put_policy_placement(source)
    else
      raise ArgumentError, "Slack #{field} must contain a policy name and SHA-256 digest"
    end
  end

  defp policy!(_policy, field) do
    raise ArgumentError, "Slack #{field} must be a map"
  end

  # A task policy keeps where it runs: the environment, the repository it
  # changes and the repositories mounted beside it.
  defp maybe_put_policy_placement(policy, %{repository_ref: repository_ref} = source) do
    policy
    |> Map.put(:repository_ref, repository_ref)
    |> Maps.put_present(:environment_ref, Map.get(source, :environment_ref))
    |> Maps.put_present(:repository_context, Map.get(source, :repository_context))
  end

  defp maybe_put_policy_placement(policy, _source), do: policy
end
