defmodule Ryker.Evals.WorldInputs do
  @moduledoc """
  Turns a scenario's declared events into what one model-world run feeds the
  host: the ordered inputs, the ingress `Input` each becomes with its receipt
  time rebased onto the live clock, the channel memberships correlation needs,
  and the evaluation-only delivery adapters that settle visible output.
  """
  alias Ryker.Artifacts
  alias Ryker.CanonicalJSON
  alias Ryker.Delivery.Adapters
  alias Ryker.Evals.{GitHubDeliveryPublisher, LabDeliveryPublisher, SlackDeliveryPublisher}
  alias Ryker.Evals.WorldCase
  alias Ryker.Ingress.Input
  alias Ryker.Repo
  alias Ryker.RepositoryKnowledge
  alias Ryker.Settings
  alias Ryker.Slack.{ChannelConfiguration, ChannelMembership}

  @doc "Recreate the incident channel's captured participation setting in its disposable world."
  def seed_participation(%WorldCase{world: %{"proactive_channel" => ref}}, now) do
    with {:ok, workspace, channel} <- Ryker.ConversationRef.parse_slack(ref),
         {:ok, settings} <- Settings.initialize("control-plane:local"),
         {:ok, _} <-
           Settings.save_slack(
             %{
               enabled: true,
               workspace_ref: workspace,
               bot_ref: "A0123456789",
               bot_user_ref: "U0123456789",
               operators: ["UOPERATOR"]
             },
             settings.installation.revision,
             "control-plane:local"
           ) do
      Repo.insert!(%ChannelConfiguration{
        workspace_ref: workspace,
        channel_ref: channel,
        participation: :proactive,
        alert_policy: :reply,
        revision: 1,
        actor_ref: "control-plane:local",
        saved_at: now
      })

      :ok
    end
  end

  def seed_participation(_scenario, _now), do: :ok

  @doc "Seeds the repository document that was present in the captured Work submission."
  def seed_repository_knowledge(
        %WorldCase{world: %{"repository_knowledge" => %{} = knowledge}},
        now
      ) do
    Repo.insert!(%RepositoryKnowledge.Entry{
      repository_ref: knowledge["repository"],
      document: knowledge["content"],
      document_commit: knowledge["source_commit"],
      document_sha256: knowledge["sha256"],
      document_by: :model,
      document_at: now
    })

    :ok
  end

  def seed_repository_knowledge(_scenario, _now), do: :ok

  @doc """
  The scenario's inputs in execution order: its initial `input` events
  followed by its scheduled wait wakeups, each checked against the declared
  actors.
  """
  @spec input_events(WorldCase.t()) :: {:ok, [map()]} | {:error, term()}
  def input_events(%WorldCase{actors: actors} = scenario) do
    inputs = scenario_inputs(scenario)
    actor_refs = MapSet.new(actors, & &1["actor_ref"])

    cond do
      inputs == [] ->
        {:error, {:invalid_world_runner, :initial_input}}

      not Enum.all?(inputs, &input_actor?(&1, actor_refs)) ->
        {:error, {:invalid_world_runner, :input_actor}}

      true ->
        {:ok, inputs}
    end
  end

  @doc false
  @spec scenario_inputs(WorldCase.t()) :: [map()]
  def scenario_inputs(%WorldCase{} = scenario) do
    initial = Enum.filter(scenario.events, &(&1["kind"] == "input"))

    initial ++ scenario.world["scheduled_events"]
  end

  # Correlation only reaches conversations Ryker has actually joined, so a
  # scenario that reports one incident in two channels has to declare that
  # membership. It is evaluation-world setup, not permission: the channels are
  # exactly the ones the scenario's own inputs arrive in, and every one of them
  # is an ordinary non-private, non-shared channel.
  @spec join_scenario_channels([map()], DateTime.t()) :: :ok
  def join_scenario_channels(inputs, now) do
    inputs
    |> Enum.flat_map(&scenario_channel/1)
    |> Enum.uniq()
    |> Enum.each(fn {workspace_ref, channel_ref} ->
      Repo.insert!(
        %ChannelMembership{
          id: Ecto.UUID.generate(),
          workspace_ref: workspace_ref,
          channel_ref: channel_ref,
          private: false,
          external_shared: false,
          generation: 1,
          status: :joined,
          joined_at: now,
          inserted_at: now,
          updated_at: now
        },
        on_conflict: :nothing,
        conflict_target: [:workspace_ref, :channel_ref]
      )
    end)

    :ok
  end

  @doc """
  Builds the ingress input for one scenario event. Only receipt timing is
  rebased onto the live world clock; the original source chronology travels
  with the content as `world_replay_clock`.
  """
  @spec world_input(map(), pos_integer(), WorldCase.t(), String.t(), DateTime.t(), map()) ::
          {:ok, Input.t()} | {:error, term()}
  def world_input(event, index, scenario, identity, world_started_at, content) do
    actor = Enum.find(scenario.actors, &(&1["actor_ref"] == event["actor_ref"]))

    with %{"input_profile" => profile} <- actor,
         {:ok, source_occurred_at, 0} <- DateTime.from_iso8601(event["occurred_at"]),
         {:ok, clock_started_at, 0} <- DateTime.from_iso8601(scenario.clock["start"]),
         rebased_at <-
           DateTime.add(
             world_started_at,
             DateTime.diff(source_occurred_at, clock_started_at, :microsecond),
             :microsecond
           ),
         occurred_at <-
           max_datetime(rebased_at, DateTime.add(Repo.now!(), 1, :microsecond)),
         {:ok, destination} <- input_destination(event),
         {:ok, actor_kind} <- input_atom(profile["actor"]["kind"], :actor_kind),
         {:ok, event_kind} <- input_atom(profile["event_kind"], :event_kind),
         {:ok, occurred_at_source} <-
           input_atom(profile["occurred_at_source"], :occurred_at_source),
         {:ok, content} <- world_replay_content(content, event, occurred_at, occurred_at_source),
         {:ok, content} <- fixture_content(content, scenario, profile["source"]["kind"]) do
      Input.new(%{
        actor: %{kind: actor_kind, ref: profile["actor"]["ref"]},
        content: content,
        destination: destination,
        event_kind: event_kind,
        event_ref: "world-event:#{scenario.id}:#{identity}:#{index}",
        native_input_id: "world-input:#{scenario.id}:#{identity}:#{index}",
        occurred_at: occurred_at,
        occurred_at_source: :ingress,
        revision: 1,
        source: %{kind: profile["source"]["kind"], ref: profile["source"]["ref"]},
        source_capabilities: profile["source_capabilities"],
        source_item_ref: source_item_ref(profile, event, source_occurred_at, scenario.id, index)
      })
    else
      nil -> {:error, {:invalid_world_runner, :input_actor}}
      {:error, reason} -> {:error, reason}
      _invalid -> {:error, {:invalid_world_runner, :input_profile}}
    end
  end

  @doc "Record the captured thread updates between routing the owning input and preparing its Work briefing."
  def receive_before_work(events, index, scenario, identity, started_at) do
    events
    |> Enum.with_index(1)
    |> Enum.reduce_while(:ok, fn {event, offset}, :ok ->
      with {:ok, input} <-
             world_input(
               event,
               index,
               scenario,
               "#{identity}:received:#{offset}",
               started_at,
               event["payload"]
             ),
           {:ok, _} <- Ryker.Ingress.Inbox.record(input) do
        {:cont, :ok}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp fixture_content(content, scenario, source_kind) do
    with false <- Map.has_key?(content, "world_fixture_context"),
         {:ok, captures} <- WorldCase.fixture_context(scenario),
         true <-
           captures |> Enum.flat_map(& &1["files"]) |> Enum.map(& &1["bytes"]) |> Enum.sum() <=
             Artifacts.maximum_bytes(),
         {:ok, context} <- store_fixture_context(captures, scenario.id, source_kind) do
      if context == [],
        do: {:ok, content},
        else: {:ok, Map.put(content, "world_fixture_context", context)}
    else
      {:error, reason} -> {:error, reason}
      _invalid -> {:error, :invalid_world_fixture_context}
    end
  end

  defp store_fixture_context(captures, scenario_id, source_kind) do
    Enum.reduce_while(captures, {:ok, []}, fn capture, {:ok, context} ->
      case store_fixture_files(capture, scenario_id, source_kind) do
        {:ok, files} ->
          entry =
            capture
            |> Map.put("files", files)
            |> Map.put("kind", "captured_source_excerpts")
            |> Map.put(
              "context",
              "Captured source excerpts, not a checkout or current repository evidence."
            )

          {:cont, {:ok, context ++ [entry]}}

        error ->
          {:halt, error}
      end
    end)
  end

  defp store_fixture_files(capture, scenario_id, source_kind) do
    Enum.reduce_while(capture["files"], {:ok, []}, fn file, {:ok, files} ->
      identity =
        CanonicalJSON.digest([
          scenario_id,
          capture["repository"],
          capture["sha256"],
          file["path"]
        ])

      case Artifacts.put(%{
             data: file["data"],
             media_type: "text/plain",
             name: Path.basename(file["path"]),
             source_kind: source_kind,
             source_ref: "world-fixture:" <> identity
           }) do
        {:ok, artifact} ->
          descriptor = %{
            "artifact_ref" => artifact.ref,
            "bytes" => artifact.byte_size,
            "media_type" => artifact.media_type,
            "name" => artifact.name,
            "sha256" => artifact.sha256,
            "status" => "available"
          }

          {:cont, {:ok, files ++ [%{"path" => file["path"], "artifact" => descriptor}]}}

        error ->
          {:halt, error}
      end
    end)
  end

  @doc false
  @spec max_datetime(DateTime.t(), DateTime.t()) :: DateTime.t()
  def max_datetime(left, right) do
    if DateTime.compare(left, right) == :lt, do: right, else: left
  end

  @doc false
  @spec eval_adapters(pid()) :: {:ok, map()} | {:error, term()}
  def eval_adapters(agent) do
    Adapters.new(%{
      "control_plane" => %{
        binding: agent,
        message_publisher: LabDeliveryPublisher,
        reaction_publisher: LabDeliveryPublisher
      },
      "github" => %{
        binding: agent,
        message_publisher: GitHubDeliveryPublisher,
        reaction_publisher: GitHubDeliveryPublisher
      },
      "slack" => %{
        binding: agent,
        message_publisher: SlackDeliveryPublisher,
        reaction_publisher: SlackDeliveryPublisher
      }
    })
  end

  @doc false
  @spec delivery_state(WorldCase.t()) :: map()
  def delivery_state(scenario) do
    lose_next_response =
      scenario.host_replay["model_events"]
      |> Enum.flat_map(&Map.get(&1, "faults", []))
      |> Enum.count(&(&1 == "lose_delivery_response"))

    %{
      deliveries: %{},
      lose_next_response: lose_next_response,
      order: [],
      receipts: %{}
    }
  end

  defp scenario_channel(%{
         "kind" => "input",
         "destination" => %{"transport" => "slack", "conversation_ref" => reference}
       }) do
    case String.split(reference, ":", parts: 3) do
      ["slack", workspace_ref, "C" <> _ = channel_ref] -> [{workspace_ref, channel_ref}]
      _other -> []
    end
  end

  defp scenario_channel(_event), do: []

  defp input_actor?(%{"kind" => "wait_wakeup", "occurred_at" => occurred_at} = event, _refs),
    do: map_size(event) == 2 and is_binary(occurred_at)

  defp input_actor?(%{"kind" => "input", "actor_ref" => actor_ref}, refs),
    do: MapSet.member?(refs, actor_ref)

  defp input_actor?(_event, _refs), do: false

  defp world_replay_content(content, event, received_at, occurred_at_source) do
    if Map.has_key?(content, "world_replay_clock") do
      {:error, {:invalid_world_runner, :reserved_input_metadata}}
    else
      clock = %{
        "host_received_at" => DateTime.to_iso8601(received_at),
        "mode" => "simulated",
        "note" =>
          "Only receipt timing is rebased to exercise live host waits. Use the original source time for event chronology. Original source content and tool observations retain their historical dates: judge how fresh an observation is against the original source time of the request it answers, not against the receipt time. The replay proves nothing about health after that time.",
        "scenario_occurred_at" => event["occurred_at"],
        "scenario_occurred_at_source" => Atom.to_string(occurred_at_source),
        "source_occurred_at" => if(occurred_at_source == :source, do: event["occurred_at"])
      }

      {:ok, Map.put(content, "world_replay_clock", clock)}
    end
  end

  defp source_item_ref(
         _profile,
         %{"source_item_ref" => source_item_ref},
         _occurred_at,
         _id,
         _index
       ),
       do: source_item_ref

  defp source_item_ref(
         %{"source_capabilities" => capabilities},
         _event,
         _occurred_at,
         _id,
         _index
       )
       when map_size(capabilities) == 0,
       do: nil

  defp source_item_ref(
         %{"source" => %{"kind" => "slack"}},
         _event,
         occurred_at,
         _id,
         _index
       ),
       do: slack_timestamp(occurred_at)

  defp source_item_ref(%{"source" => %{"kind" => "github"}}, _event, _occurred_at, _id, _index),
    do: nil

  defp source_item_ref(
         %{"source" => %{"kind" => "control_plane"}},
         _event,
         _occurred_at,
         scenario_id,
         index
       ),
       do: "control-plane-item:#{scenario_id}:#{index}"

  defp source_item_ref(_profile, _event, _occurred_at, scenario_id, index),
    do: "world-source-item:#{scenario_id}:#{index}"

  defp slack_timestamp(occurred_at) do
    microseconds = DateTime.to_unix(occurred_at, :microsecond)
    seconds = div(microseconds, 1_000_000)
    fraction = microseconds |> rem(1_000_000) |> Integer.to_string() |> String.pad_leading(6, "0")
    "#{seconds}.#{fraction}"
  end

  # The profile vocabulary has one owner, `WorldCase`; the runner only names
  # which profile field it could not read.
  defp input_atom(value, field) do
    case WorldCase.profile_atom(value, field) do
      {:ok, atom} -> {:ok, atom}
      :error -> {:error, {:invalid_world_runner, field}}
    end
  end

  defp input_destination(%{
         "destination" => %{
           "conversation_ref" => conversation_ref,
           "thread_ref" => thread_ref,
           "transport" => transport
         }
       })
       when is_binary(conversation_ref) and (is_binary(thread_ref) or is_nil(thread_ref)) and
              transport in ~w(slack github control_plane) do
    {:ok, %{conversation_ref: conversation_ref, thread_ref: thread_ref, transport: transport}}
  end

  defp input_destination(%{"destination" => _invalid}),
    do: {:error, {:invalid_world_runner, :destination}}

  defp input_destination(_input), do: {:error, {:invalid_world_runner, :destination}}
end
