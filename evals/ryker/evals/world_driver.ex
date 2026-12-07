defmodule Ryker.Evals.WorldDriver do
  @moduledoc """
  Drives a scenario's inputs through the real host boundaries one at a time:
  admission, the Work claim and its remote turn, and delivery through the
  evaluation adapters. Scheduled wait wakeups resume the exact persisted event
  wait at its own due time instead of fabricating a new input.
  """
  alias Ryker.Admission
  alias Ryker.Admission.{Candidate, Context, Decision}
  alias Ryker.Delivery.Dispatcher
  alias Ryker.Episodes.Episode
  alias Ryker.Evals.{WorldCase, WorldInputs}
  alias Ryker.Ingress.{Inbox, Input}
  alias Ryker.Knowledge
  alias Ryker.Learning
  alias Ryker.Records
  alias Ryker.Records.Record
  alias Ryker.Repo
  alias Ryker.Waits.EventSubscription
  alias Ryker.Waits.EventWaits
  alias Ryker.Work.{Custody, Turn}
  alias Ryker.Work.Dispatcher, as: WorkDispatcher

  @doc """
  Executes every input in order and returns the executions alongside the
  wait-wakeup checkpoints skipped because the episode had already completed.
  """
  @spec execute_inputs([map()], WorldCase.t(), map(), map(), String.t(), DateTime.t()) ::
          {:ok, [map()], [map()]} | {:error, term()}
  def execute_inputs(inputs, scenario, settings, adapters, identity, world_started_at) do
    inputs
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, [], nil, []}, fn {input, index},
                                                {:ok, executions, episode_id, skipped} ->
      episode_id = if input["new_episode"] == true, do: nil, else: episode_id
      skip_reason = skipped_wait_checkpoint(input, executions)

      result =
        if skip_reason do
          {:skip,
           %{
             after_turn_id: hd(executions).turn.id,
             episode_id: episode_id,
             kind: input["kind"],
             reason: skip_reason,
             scenario_index: index,
             scenario_occurred_at: input["occurred_at"]
           }}
        else
          execute_input(
            input,
            index,
            scenario,
            settings,
            adapters,
            episode_id,
            identity,
            world_started_at
          )
        end

      case result do
        {:skip, checkpoint} ->
          {:cont, {:ok, executions, episode_id, [checkpoint | skipped]}}

        {:ok, execution} ->
          {:cont, {:ok, [execution | executions], execution.episode.id, skipped}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, executions, _episode_id, skipped} ->
        {:ok, Enum.reverse(executions), Enum.reverse(skipped)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp skipped_wait_checkpoint(%{"kind" => "wait_wakeup"}, [execution | _]) do
    # A checkpoint offers a bounded wakeup, not permission to invent a timer after
    # completion or after accepted follow-up has retained an untimed source watch.
    case {Repo.get(Turn, execution.turn.id), Repo.get(Episode, execution.episode.id)} do
      {%Turn{status: :settled},
       %Episode{state: :complete, owner_kind: nil, owner_ref: nil, queued_input_refs: []}} ->
        "episode_complete"

      {%Turn{status: :settled},
       %Episode{state: :waiting_for_event, owner_kind: :event, queued_input_refs: []} = episode} ->
        unscheduled_wait(episode)

      _unsettled ->
        nil
    end
  end

  defp skipped_wait_checkpoint(_input, _executions), do: nil

  defp unscheduled_wait(%Episode{owner_ref: "record:goal_state:" <> _} = episode) do
    # A blocked goal can be resumed by a person. A historical timer cannot resume it.
    case Repo.get_by(Record,
           episode_id: episode.id,
           ref: episode.owner_ref,
           kind: "goal_state",
           status: :open
         ) do
      %Record{payload: %{"state" => "blocked"}} -> "blocked_goal"
      _other -> nil
    end
  end

  defp unscheduled_wait(episode) do
    if untimed_source_wait?(episode), do: "untimed_source_wait"
  end

  defp untimed_source_wait?(episode) do
    with %Record{
           payload: %{
             "kind" => "source_event",
             "deadline_at" => nil,
             "event_matcher" => %{"type" => "source_event", "poll_after" => nil}
           }
         } = record <-
           Repo.get_by(Record,
             episode_id: episode.id,
             ref: episode.owner_ref,
             kind: "event_wait",
             status: :open
           ),
         %EventSubscription{status: :active, poll_after: nil, deadline_at: nil} <-
           Repo.get_by(EventSubscription, episode_id: episode.id, record_id: record.id) do
      true
    else
      _not_an_active_untimed_source_wait -> false
    end
  end

  # A replay hook may write recorded model tool results before Executor runs.
  # Initialize empty disclosure custody first, as native submit normally does;
  # the real submission still authorizes and records every source it discloses.
  defp execute_input(
         %{"actor_ref" => actor_ref, "occurred_at" => _occurred_at, "payload" => %{} = payload} =
           input,
         index,
         scenario,
         settings,
         adapters,
         expected_episode_id,
         identity,
         world_started_at
       )
       when is_binary(actor_ref) and map_size(payload) > 0 do
    received = Map.get(input, "received_before_work", [])
    observation = Map.get(input, "initial_observation", false)

    with {:ok, input} <-
           WorldInputs.world_input(input, index, scenario, identity, world_started_at, payload),
         true <- Input.actor_ref(input) == actor_ref or {:error, :input_actor},
         {:ok, admission} <-
           admit_world_input(input, index, scenario, settings, expected_episode_id, observation),
         :ok <-
           WorldInputs.receive_before_work(received, index, scenario, identity, world_started_at),
         {:ok, claim} <- Custody.claim_next("#{settings.worker_ref}:work:#{index}", 300, :work),
         true <- not is_nil(claim) or {:error, :work_not_claimable},
         true <- claim.episode.id == admission.episode.id or {:error, :crossed_world_claim},
         :ok <- initialize_disclosure(claim),
         :ok <- settings.before_execute.(claim, scenario),
         {:ok, execution} <- execute_work(claim, scenario, settings, index, 4),
         :ok <- accepted(execution),
         :ok <- deliver_message(execution, adapters, settings, index, 3) do
      {:ok, Map.put(execution, :world_routing, admission.routing)}
    else
      {:error, reason} -> {:error, reason}
      _invalid -> {:error, {:invalid_world_runner, :input_event}}
    end
  end

  defp execute_input(
         %{"kind" => "wait_wakeup"},
         index,
         scenario,
         settings,
         adapters,
         episode_id,
         _identity,
         _world_started_at
       )
       when is_binary(episode_id) do
    with {:ok, episode} <- current_waiting_episode(episode_id),
         %Record{} = record <-
           Repo.get_by(Record,
             episode_id: episode.id,
             kind: "event_wait",
             ref: episode.owner_ref,
             status: :open
           ),
         {:ok, subscription} <- wait_subscription(episode, record),
         :ok <- settings.before_wait_wakeup.(episode, record),
         {:ok, episode} <- resume_wait_wakeup(episode, record, subscription.poll_after),
         {:ok, claim} <- Custody.claim_next("#{settings.worker_ref}:work:#{index}", 300, :work),
         true <- not is_nil(claim) or {:error, :work_not_claimable},
         true <- claim.episode.id == episode.id or {:error, :crossed_world_claim},
         :ok <- initialize_disclosure(claim),
         :ok <- settings.before_execute.(claim, scenario),
         {:ok, execution} <- execute_work(claim, scenario, settings, index, 4),
         :ok <- accepted(execution),
         :ok <- deliver_message(execution, adapters, settings, index, 3) do
      {:ok,
       Map.put(execution, :world_routing, %{
         action: "continue_episode",
         mode: "forced_host_scenario",
         reason: "Resume the exact durable wait at its persisted wakeup time.",
         relation: "same_work"
       })}
    else
      nil -> {:error, {:world_eval_failed, :event_wait_not_found}}
      {:error, reason} -> {:error, reason}
      _invalid -> {:error, {:invalid_world_runner, :wait_wakeup}}
    end
  end

  # Still reachable: `WorldInputs.input_events/1` admits a wait wakeup in
  # first position, where no episode exists yet for the clause above.
  defp execute_input(
         _input,
         _index,
         _scenario,
         _settings,
         _adapters,
         _episode_id,
         _identity,
         _world_started_at
       ),
       do: {:error, {:invalid_world_runner, :input_event}}

  defp initialize_disclosure(
         %{
           session: %{
             coop_session_id: nil,
             source_exposure_count: nil,
             knowledge_exposure_count: nil
           }
         } = claim
       ),
       do: Knowledge.KnowledgeSnapshot.expose(claim, [])

  # An existing transcript may have become stale since its last turn. Let
  # Executor replace it from current context through the normal recovery path.
  defp initialize_disclosure(_claim), do: :ok

  defp admit_world_input(input, index, scenario, settings, expected_episode_id, observation) do
    addressing =
      if observation, do: [slack_audience: :ambient, slack_bot_user_ref: "UWORLD"], else: []

    with {:ok, %{entry: entry}} <- Inbox.record(input, addressing),
         now <- Repo.now!(),
         {:ok, %{entry: claimed, lease_ref: lease_ref}} <-
           claim_world_input(entry.id, index, settings, 32, entry.next_attempt_at || now),
         true <- claimed.id == entry.id or {:error, :crossed_world_input_claim},
         {:ok, context} <-
           Admission.context(Inbox.ref(claimed),
             candidate_limit: 20,
             continuation_window: 30 * 24 * 60 * 60,
             history_window: 30 * 24 * 60 * 60,
             lease_ref: lease_ref,
             now: WorldInputs.max_datetime(input.occurred_at, now)
           ),
         {:ok, decision, waiting_event, routing_mode} <-
           admission_decision(context, expected_episode_id, input, settings.router),
         decision <-
           if(observation and routing_mode == "forced_host_scenario",
             do: %{decision | unrequested_observation: true},
             else: decision
           ),
         {:ok, result} <-
           Admission.commit(
             context,
             decision,
             "world-admission:#{scenario.id}:#{index}",
             lease_ref: lease_ref,
             work_policy: %{
               digest: settings.policy_digest,
               name: settings.policy,
               repository_ref: settings.repository_ref
             }
           ),
         :ok <- ensure_world_wait_resumed(waiting_event, result.episode, input),
         :ok <- work_admission(result.episode, decision, routing_mode) do
      {:ok, %{episode: result.episode, routing: routing_evidence(decision, routing_mode)}}
    else
      {:error, reason} -> {:error, reason}
      _invalid -> {:error, {:invalid_world_runner, :admission}}
    end
  end

  # Saving an explicit correction also records its confirmed decision for
  # background learning. Production admission settles that receipt without a
  # model. Exercise the same boundary before claiming the next scenario input.
  defp claim_world_input(_entry_id, _index, _settings, 0, _at),
    do: {:error, :world_decision_receipt_limit}

  defp claim_world_input(entry_id, index, settings, remaining, at) do
    with {:ok, claim} <-
           Inbox.claim_next("#{settings.worker_ref}:admission:#{index}", at, 300),
         do: accept_world_claim(claim, entry_id, index, settings, remaining)
  end

  defp accept_world_claim(%{entry: %{id: id}} = claim, id, _index, _settings, _remaining),
    do: {:ok, claim}

  defp accept_world_claim(
         %{entry: entry, lease_ref: lease_ref},
         entry_id,
         index,
         settings,
         remaining
       ) do
    with {:ok, context} <-
           Admission.context(Inbox.ref(entry),
             candidate_limit: 20,
             continuation_window: 30 * 24 * 60 * 60,
             history_window: 30 * 24 * 60 * 60,
             lease_ref: lease_ref,
             now: Repo.now!()
           ),
         true <-
           Learning.Decisions.receipt?(context.input) or {:error, :crossed_world_input_claim},
         {:ok, _} <-
           Admission.Executor.run(Inbox.ref(entry),
             api: settings.api,
             client: settings.client,
             lease_ref: lease_ref,
             policy: settings.policy,
             policy_digest: settings.policy_digest,
             renew_lease: fn -> :ok end
           ) do
      claim_world_input(entry_id, index, settings, remaining - 1, Repo.now!())
    end
  end

  defp accept_world_claim(_claim, _entry_id, _index, _settings, _remaining),
    do: {:error, :world_input_not_claimable}

  defp work_admission(%Episode{}, _decision, _routing_mode), do: :ok

  defp work_admission(nil, decision, routing_mode) do
    {:error,
     {:world_eval_failed, {:admission_without_work, routing_evidence(decision, routing_mode)}}}
  end

  defp admission_decision(context, expected_episode_id, input, nil) do
    with {:ok, decision, waiting_event} <- world_decision(context, expected_episode_id, input),
         do: {:ok, decision, waiting_event, "forced_host_scenario"}
  end

  defp admission_decision(context, _expected_episode_id, input, router) do
    with {:ok, %Decision{} = decision} <- router.(context),
         {:ok, %{candidate: candidate, decision: decision}} <-
           Admission.validate(context, decision) do
      waiting_event =
        if decision.action == :continue_episode and candidate.episode.state == :waiting_for_event do
          %{
            matches?: Records.user_resumable_wait?(candidate.episode.owner_ref, input),
            ref: candidate.episode.owner_ref
          }
        end

      {:ok, decision, waiting_event, "model_admission"}
    else
      {:error, reason} -> {:error, reason}
      _invalid -> {:error, {:invalid_world_runner, :router_decision}}
    end
  end

  defp world_decision(%Context{}, nil, _input) do
    {:ok,
     %Decision{
       action: :start_episode,
       episode_ref: nil,
       relation: :unrelated,
       reason: "Start the scenario's explicitly separate work episode.",
       repository_source: nil,
       work_class: :standard
     }, nil}
  end

  defp world_decision(%Context{} = context, expected_episode_id, input)
       when is_binary(expected_episode_id) do
    case Enum.find(context.candidates, &(&1.episode.id == expected_episode_id)) do
      %Candidate{} = candidate ->
        waiting_event =
          if candidate.episode.state == :waiting_for_event do
            %{
              matches?: Records.user_resumable_wait?(candidate.episode.owner_ref, input),
              ref: candidate.episode.owner_ref
            }
          end

        {:ok,
         %Decision{
           action: :continue_episode,
           episode_ref: candidate.ref,
           relation: :same_work,
           reason: "Continue the scenario's existing work episode.",
           repository_source: nil,
           work_class: :standard
         }, waiting_event}

      nil ->
        {:error, {:world_eval_failed, {:episode_candidate_not_found, expected_episode_id}}}
    end
  end

  defp world_decision(_context, _expected_episode_id, _input),
    do: {:error, {:invalid_world_runner, :admission_context}}

  defp routing_evidence(%Decision{} = decision, mode) do
    %{
      action: Atom.to_string(decision.action),
      decision: Decision.document(decision),
      mode: mode,
      reason: decision.reason,
      relation: Atom.to_string(decision.relation)
    }
  end

  defp ensure_world_wait_resumed(nil, _episode, _input), do: :ok

  defp ensure_world_wait_resumed(%{matches?: false, ref: wait_ref}, %Episode{} = episode, input) do
    if episode.state == :waiting_for_event and episode.owner_ref == wait_ref do
      {:error,
       {:world_eval_failed,
        {:event_wait_not_matched, wait_ref, input.event_ref, input.source.kind}}}
    else
      {:error, {:world_eval_failed, {:event_wait_mismatch_lost, wait_ref}}}
    end
  end

  defp ensure_world_wait_resumed(%{matches?: true, ref: wait_ref}, %Episode{} = episode, _input) do
    if episode.state == :waiting_for_event and episode.owner_ref == wait_ref,
      do: {:error, {:world_eval_failed, {:event_wait_not_resumed, wait_ref}}},
      else: :ok
  end

  defp current_waiting_episode(episode_id) do
    case Repo.get(Episode, episode_id) do
      %Episode{state: :waiting_for_event, owner_kind: :event} = episode -> {:ok, episode}
      %Episode{} -> {:error, {:world_eval_failed, :event_wait_not_open}}
      nil -> {:error, {:world_eval_failed, :episode_not_found}}
    end
  end

  defp wait_subscription(%Episode{} = episode, %Record{} = record) do
    case Repo.get_by(EventSubscription, episode_id: episode.id, record_id: record.id) do
      %EventSubscription{status: :active, poll_after: %DateTime{}} = subscription ->
        {:ok, subscription}

      %EventSubscription{status: status} ->
        {:error,
         {:world_eval_failed, {:wait_subscription_not_active, record.ref, Atom.to_string(status)}}}

      nil ->
        {:error, {:world_eval_failed, {:wait_subscription_not_found, record.ref}}}
    end
  end

  defp resume_wait_wakeup(episode, record, occurred_at) do
    # Snapshot time precedes fault injection. Production rechecks current custody;
    # a changed due time must not silently advance the simulator past the fault.
    case EventWaits.resume_at(record.id, episode.id, occurred_at) do
      {:ok, %{episode: resumed, record: %Record{status: :answered}}} ->
        {:ok, resumed}

      {:ok, :idle} ->
        {:error,
         {:world_eval_failed, {:wait_wakeup_rejected, record.ref, :event_wait_already_resumed}}}

      {:error, reason} ->
        {:error, {:world_eval_failed, {:wait_wakeup_rejected, record.ref, reason}}}
    end
  end

  defp accepted(%{status: :accepted, turn: %{status: :delivery_pending}}), do: :ok
  defp accepted(%{status: :accepted, turn: %{status: :settled}}), do: :ok

  defp accepted(execution) do
    metadata = %{
      last_error_code: execution.turn.last_error_code,
      last_error_detail: execution.turn.last_error_detail,
      status: execution.status,
      turn_id: execution.turn.id,
      turn_status: execution.turn.status
    }

    {:error, {:world_eval_failed, {:work_not_accepted, metadata}}}
  end

  defp execute_work(claim, scenario, settings, index, left) do
    interrupt =
      settings.expectation_mode == :model_world and index == 1 and
        scenario.world["interrupt_first_work_after_submit"] == true

    execute_claim(claim, settings, index, left, interrupt)
  end

  defp execute_claim(claim, settings, index, left, interrupt) do
    options = [
      executor_options: [
        api: settings.api,
        client: settings.client,
        require_project_isolation: true,
        require_repository_read_only: true,
        platform_tools: settings.source_and_action_tools,
        state_tools_endpoint: settings.state_tools_endpoint,
        state_tools_secret: settings.state_tools_secret
      ],
      lease_seconds: 300,
      max_attempts: 4,
      retry_base_seconds: 1,
      retry_max_seconds: 1,
      worker_ref: "#{settings.worker_ref}:work:#{index}:#{5 - left}"
    ]

    result =
      if interrupt do
        Ryker.Evals.WorldWorkerLoss.run(
          claim,
          options,
          &execute_claim(&1, settings, index, left, false)
        )
      else
        WorkDispatcher.run_claim(claim, options)
      end

    case result do
      {:ok, {:executed, %{status: :transferred} = execution}} ->
        follow_transfer(execution, settings, index, left)

      {:ok, {:executed, execution}} ->
        {:ok, execution}

      {:ok, {:deferred, reason}} when left == 1 ->
        {:error, {:world_eval_failed, {:work_retry_exhausted, reason}}}

      {:ok, {:deferred, _reason}} ->
        make_turn_claimable(claim.turn.id)
        retry_owner(claim.episode.id, claim.turn.turn_ref, settings, index, left, interrupt)

      {:error, reason} ->
        {:error, reason}

      _unexpected ->
        {:error, {:world_eval_failed, :unexpected_work_result}}
    end
  end

  # Production polls again after settling the cancellation of a stale turn. The
  # transfer itself is never an answer; only its exact successor can deliver.
  defp follow_transfer(
         %{
           episode: %{id: id, owner_kind: :turn, owner_ref: ref},
           turn: %{cancellation_intent: %{"new_turn_ref" => ref}},
           status: :transferred
         } = execution,
         settings,
         index,
         left
       ) do
    cond do
      Custody.reruns(ref) == 0 -> {:ok, execution}
      left == 1 -> {:error, {:world_eval_failed, {:work_retry_exhausted, :owner_transferred}}}
      true -> retry_owner(id, ref, settings, index, left, false)
    end
  end

  defp follow_transfer(execution, _settings, _index, _left), do: {:ok, execution}

  defp retry_owner(episode_id, turn_ref, settings, index, left, interrupt) do
    worker = "#{settings.worker_ref}:work:#{index}:#{6 - left}"

    with {:ok, retried} <- reclaim_owner(episode_id, turn_ref, worker) do
      execute_claim(retried, settings, index, left - 1, interrupt)
    end
  end

  @doc "Reclaims this observation’s exact owner after a dispatcher yield."
  @spec reclaim_owner(Ecto.UUID.t(), String.t(), String.t()) ::
          {:ok, Custody.claim()} | {:error, term()}
  def reclaim_owner(episode_id, turn_ref, worker) do
    # The production queue skips busy rows and polls again. During a world
    # retry we already know the owner: a citation can hold its episode row
    # while the remote turn is still running. Wait for that write to finish
    # before invoking the normal claim inside the same transaction.
    Repo.transaction(fn ->
      Repo.lock_timeout!(1_000)
      episode = episode_id |> Episode.Query.by_id() |> Episode.Query.lock_for_update()

      with {:ok, %Episode{state: :working, owner_kind: :turn, owner_ref: ^turn_ref}} <-
             Repo.fetch(episode),
           {:ok, %{episode: %{id: ^episode_id}, turn: %{turn_ref: ^turn_ref}} = claim} <-
             Custody.claim_next(worker, 300, :work) do
        claim
      else
        {:error, :not_found} -> Repo.rollback(:work_retry_not_claimable)
        {:error, reason} -> Repo.rollback(reason)
        _changed_owner -> Repo.rollback(:work_retry_not_claimable)
      end
    end)
  end

  # A retried turn is claimable at its next attempt time; the world does not wait
  # for it. Work and delivery retries both read the turn's next_attempt_at.
  defp make_turn_claimable(turn_id) do
    Repo.query!(
      "UPDATE episode_work_turns SET next_attempt_at = clock_timestamp() - interval '1 second' WHERE id = $1",
      [Ecto.UUID.dump!(turn_id)]
    )

    :ok
  end

  defp deliver_message(%{turn: %{status: :settled}}, _adapters, _settings, _index, _left),
    do: :ok

  defp deliver_message(_execution, _adapters, _settings, _index, 0),
    do: {:error, {:world_eval_failed, :delivery_retry_exhausted}}

  defp deliver_message(execution, adapters, settings, index, left) do
    case Dispatcher.run_once(
           adapters: adapters,
           kind: :message,
           lease_seconds: 60,
           max_attempts: 3,
           retry_base_seconds: 1,
           retry_max_seconds: 1,
           worker_ref: "#{settings.worker_ref}:delivery:#{index}:#{4 - left}"
         ) do
      {:ok, {:delivered, :message, _delivery_ref}} ->
        :ok

      {:ok, {:deferred, :message, _delivery_ref, _reason}} ->
        make_turn_claimable(execution.turn.id)
        deliver_message(execution, adapters, settings, index, left - 1)

      {:error, reason} ->
        {:error, reason}

      other ->
        {:error, {:world_eval_failed, {:delivery_result, other}}}
    end
  end
end
