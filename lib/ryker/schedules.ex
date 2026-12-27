defmodule Ryker.Schedules do
  @moduledoc """
  Operator-confirmed, restart-safe recurring work.

  A schedule stores an inert typed goal and a resolved destination. Each due
  occurrence creates one fresh linked episode under the policy resolved at
  dispatch time; controls, Coop sessions, and writable forks are never reused.

  A schedule confirmed, paused, resumed, run, missed, expired or deleted is
  announced after the outermost commit (`subscribe_schedules/0`,
  `subscribe_schedule/1`), on the topics of the request that offered it too.
  """
  alias Ryker.Crypto
  alias Ryker.Episodes
  alias Ryker.ErrorDetail
  alias Ryker.Ingress
  alias Ryker.Learning
  alias Ryker.Lease
  alias Ryker.Maps
  alias Ryker.Operator
  alias Ryker.Records
  alias Ryker.Reference
  alias Ryker.Repo
  alias Ryker.Schedules.Schedule
  alias Ryker.Schedules.ScheduleOccurrence
  alias Ryker.Schedules.ScheduleRecurrence
  alias Ryker.Settings
  alias Ryker.UTCDateTime
  alias Ryker.Work

  @confirmation_fields [:actor_ref, :confirmation_ref, :occurred_at, :record_ref, :target]
  @target_fields [:conversation_ref, :message_ref, :thread_ref, :transport]

  @doc """
  Turns a confirmed schedule offer into its schedule, answering in the place
  the offer was delivered: `{:ok, %{schedule: schedule, status: :confirmed}}`,
  `status: :duplicate` for an offer already confirmed, or `{:error, reason}`
  (`:schedule_offer_stale` for an offer no longer open).
  """
  @spec confirm(keyword() | map()) :: {:ok, map()} | {:error, term()}
  def confirm(attributes) do
    with {:ok, attributes} <- confirmation_attributes(attributes),
         :ok <- reference(attributes.actor_ref, :actor_ref),
         :ok <- reference(attributes.confirmation_ref, :confirmation_ref),
         :ok <- reference(attributes.record_ref, :record_ref),
         {:ok, occurred_at} <- utc_datetime(attributes.occurred_at, :occurred_at),
         {:ok, target} <- target(attributes.target) do
      Repo.transaction(fn ->
        confirm_locked(%{attributes | occurred_at: occurred_at, target: target})
      end)
    end
  end

  @doc """
  The earliest moment after `since` at which an active schedule becomes
  claimable by the clock alone: its next occurrence, the end of its retry's
  backoff or the end of an unrenewed lease, whichever it waits on last. Nil
  when no schedule waits on the clock.
  """
  @spec next_due_at(DateTime.t()) :: DateTime.t() | nil
  def next_due_at(%DateTime{} = since) do
    since |> Schedule.Query.select_next_due_after() |> Repo.one()
  end

  @doc """
  Leases the next due schedule to `worker_ref` for `lease_seconds`, expiring
  those past their end on the way: `{:ok, %{lease_ref: ref, schedule: schedule}}`,
  or `{:ok, nil}` when none is due.
  """
  @spec claim_due(String.t(), pos_integer()) :: {:ok, map() | nil} | {:error, term()}
  def claim_due(worker_ref, lease_seconds) do
    with :ok <- reference(worker_ref, :worker_ref),
         :ok <- positive(lease_seconds, :lease_seconds) do
      Repo.transaction(fn -> claim_due_locked(worker_ref, lease_seconds, 0) end)
    end
  end

  @doc """
  Runs the due occurrence of a leased schedule under the policy
  `policy_resolver` gives now: `{:ok, %{status: :dispatched}}` with its new
  episode, `:overlap` while the previous occurrence still runs, or `:missed`
  past `misfire_grace_seconds`; `{:error, reason}` for a lease lost.
  """
  @spec dispatch(
          String.t(),
          String.t(),
          (Schedule.t() -> {:ok, map()} | {:error, term()}),
          non_neg_integer()
        ) ::
          {:ok, map()} | {:error, term()}
  def dispatch(schedule_ref, lease_ref, policy_resolver, misfire_grace_seconds)
      when is_function(policy_resolver, 1) do
    with :ok <- reference(schedule_ref, :schedule_ref),
         :ok <- reference(lease_ref, :lease_ref),
         :ok <- non_negative(misfire_grace_seconds, :misfire_grace_seconds) do
      Repo.transaction(fn ->
        dispatch_locked(schedule_ref, lease_ref, policy_resolver, misfire_grace_seconds)
      end)
    end
  end

  def dispatch(_schedule_ref, _lease_ref, _resolver, _grace),
    do: {:error, {:invalid_schedule_dispatch, :policy_resolver}}

  @doc """
  Extends the lease `lease_ref` holds on a schedule by `lease_seconds`:
  `{:ok, schedule}`, or `{:error, reason}` once the lease is lost.
  """
  @spec renew(String.t(), String.t(), pos_integer()) :: {:ok, Schedule.t()} | {:error, term()}
  def renew(schedule_ref, lease_ref, lease_seconds) do
    with :ok <- reference(schedule_ref, :schedule_ref),
         :ok <- reference(lease_ref, :lease_ref),
         :ok <- positive(lease_seconds, :lease_seconds) do
      Repo.transaction(fn -> renew_locked(schedule_ref, lease_ref, lease_seconds) end)
    end
  end

  @doc """
  Releases a leased schedule to try again in `delay_seconds`, keeping why:
  `{:ok, schedule}`, or `{:error, reason}` once the lease is lost.
  """
  @spec defer(String.t(), String.t(), pos_integer(), term()) ::
          {:ok, Schedule.t()} | {:error, term()}
  def defer(schedule_ref, lease_ref, delay_seconds, reason) do
    with :ok <- reference(schedule_ref, :schedule_ref),
         :ok <- reference(lease_ref, :lease_ref),
         :ok <- positive(delay_seconds, :delay_seconds) do
      Repo.transaction(fn -> defer_locked(schedule_ref, lease_ref, delay_seconds, reason) end)
    end
  end

  @doc """
  Pauses, resumes or deletes the schedule at `expected_revision`: `{:ok, schedule}`,
  including a no-op at that current revision, or
  `{:error, :schedule_not_found | :schedule_terminal | :schedule_revision_stale}`.
  A stale revision changes nothing. Invalid refs return
  `{:error, {:invalid_schedule_confirmation, :schedule_ref}}`; invalid statuses or
  nonpositive/noninteger revisions return `{:error, {:invalid_schedule, field}}`.
  """
  @spec set_status(String.t(), :paused | :active | :deleted, pos_integer()) ::
          {:ok, Schedule.t()} | {:error, term()}
  def set_status(schedule_ref, status, expected_revision)
      when status in [:paused, :active, :deleted] and is_integer(expected_revision) and
             expected_revision > 0 do
    with :ok <- reference(schedule_ref, :schedule_ref) do
      Repo.transaction(fn -> set_status_locked(schedule_ref, status, expected_revision) end)
    end
  end

  def set_status(_schedule_ref, status, _expected_revision)
      when status in [:paused, :active, :deleted],
      do: {:error, {:invalid_schedule, :revision}}

  def set_status(_schedule_ref, _status, _expected_revision),
    do: {:error, {:invalid_schedule, :status}}

  @doc "Changes one App Home schedule through revision-fenced operator action custody."
  @spec set_home_status(
          String.t(),
          :paused | :active | :deleted,
          pos_integer(),
          String.t(),
          String.t(),
          map()
        ) :: {:ok, map()} | {:error, term()}
  def set_home_status(
        schedule_ref,
        status,
        expected_revision,
        actor_ref,
        action_ref,
        scope
      )
      when status in [:paused, :active, :deleted] and is_integer(expected_revision) and
             expected_revision > 0 do
    with :ok <- reference(schedule_ref, :schedule_ref),
         :ok <- reference(actor_ref, :actor_ref),
         :ok <- reference(action_ref, :action_ref),
         {:ok, scope} <- status_scope(scope) do
      Operator.Actions.run(
        %{
          action: :update,
          action_ref: action_ref,
          actor_ref: actor_ref,
          kind: "schedule",
          request: %{
            "expected_revision" => expected_revision,
            "scope" => scope_document(scope),
            "status" => Atom.to_string(status)
          },
          resource_ref: schedule_ref
        },
        fn -> set_home_status_locked(schedule_ref, status, expected_revision, scope) end
      )
    end
  end

  def set_home_status(
        _schedule_ref,
        _status,
        _expected_revision,
        _actor_ref,
        _action_ref,
        _scope
      ),
      do: {:error, {:invalid_schedule, :status}}

  @doc """
  Starts one occurrence at `expected_revision` without moving the saved cadence:
  `{:ok, receipt}` (recorded or duplicate), or `{:error, reason}`. A changed
  definition returns `:schedule_revision_stale` before dispatch; scope, missing,
  terminal and overlapping schedules return `:schedule_scope_mismatch`,
  `:schedule_not_found`, `:schedule_terminal` or `:schedule_occurrence_active`.
  An elapsed current definition is marked expired without dispatching. Invalid
  revisions return `{:invalid_schedule, :revision}`; invalid references return
  `{:invalid_schedule_confirmation, field}`. Invalid scope or resolver values
  return `{:invalid_schedule, :scope | :run_now}`. Policy and audit refusals propagate.
  """
  @spec run_now(String.t(), pos_integer(), String.t(), String.t(), map(), (Schedule.t() ->
                                                                             {:ok, map()}
                                                                             | {:error, term()})) ::
          {:ok, map()} | {:error, term()}
  def run_now(schedule_ref, expected_revision, actor_ref, action_ref, scope, policy_resolver)
      when is_integer(expected_revision) and expected_revision > 0 and
             is_function(policy_resolver, 1) do
    with :ok <- reference(schedule_ref, :schedule_ref),
         :ok <- reference(actor_ref, :actor_ref),
         :ok <- reference(action_ref, :action_ref),
         {:ok, scope} <- status_scope(scope) do
      Operator.Actions.run(
        %{
          action: :replay,
          action_ref: action_ref,
          actor_ref: actor_ref,
          kind: "schedule",
          request: %{
            "expected_revision" => expected_revision,
            "operation" => "run_now",
            "scope" => scope_document(scope)
          },
          resource_ref: schedule_ref
        },
        fn -> run_now_locked(schedule_ref, expected_revision, scope, policy_resolver) end
      )
    end
  end

  def run_now(_schedule_ref, _expected_revision, _actor_ref, _action_ref, _scope, policy_resolver)
      when is_function(policy_resolver, 1),
      do: {:error, {:invalid_schedule, :revision}}

  def run_now(
        _schedule_ref,
        _expected_revision,
        _actor_ref,
        _action_ref,
        _scope,
        _policy_resolver
      ),
      do: {:error, {:invalid_schedule, :run_now}}

  @doc """
  Internal — `run_now/6` and its result/error contract for the local console's
  operator, who acts on any schedule. `Ryker.ControlPlane.Actions` calls it.
  """
  @spec run_now_for_operator(String.t(), pos_integer(), String.t(), String.t(), (Schedule.t() ->
                                                                                   {:ok, map()}
                                                                                   | {:error,
                                                                                      term()})) ::
          {:ok, map()} | {:error, term()}
  def run_now_for_operator(
        schedule_ref,
        expected_revision,
        actor_ref,
        action_ref,
        policy_resolver
      )
      when is_integer(expected_revision) and expected_revision > 0 and
             is_function(policy_resolver, 1) do
    with :ok <- reference(schedule_ref, :schedule_ref),
         :ok <- reference(actor_ref, :actor_ref),
         :ok <- reference(action_ref, :action_ref) do
      Operator.Actions.run(
        %{
          action: :replay,
          action_ref: action_ref,
          actor_ref: actor_ref,
          kind: "schedule",
          request: %{
            "expected_revision" => expected_revision,
            "operation" => "run_now",
            "scope" => %{"kind" => "local_operator"}
          },
          resource_ref: schedule_ref
        },
        fn -> run_now_locked(schedule_ref, expected_revision, nil, policy_resolver) end
      )
    end
  end

  def run_now_for_operator(
        _schedule_ref,
        _expected_revision,
        _actor_ref,
        _action_ref,
        policy_resolver
      )
      when is_function(policy_resolver, 1),
      do: {:error, {:invalid_schedule, :revision}}

  def run_now_for_operator(
        _schedule_ref,
        _expected_revision,
        _actor_ref,
        _action_ref,
        _policy_resolver
      ),
      do: {:error, {:invalid_schedule, :run_now}}

  defp confirm_locked(attributes) do
    with {:ok, record, source_episode, source_turn} <- fetch_and_lock_offer(attributes.record_ref),
         :ok <- check_delivery(source_episode, source_turn, attributes.target) do
      case Repo.fetch(Schedule.Query.by_offer_record_id(record.id)) do
        {:ok, %Schedule{} = schedule} ->
          %{schedule: schedule, status: :duplicate}

        {:error, :not_found} when record.status == :open ->
          create_schedule(record, source_episode, source_turn, attributes)

        {:error, :not_found} ->
          Repo.rollback(:schedule_offer_stale)
      end
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp create_schedule(record, source_episode, source_turn, attributes) do
    payload = record.payload
    source = source_session(source_turn)

    with :ok <- schedule_repository(payload["repository"], source),
         {:ok, recurrence} <-
           ScheduleRecurrence.normalize(
             payload["recurrence"],
             payload["timezone"],
             attributes.occurred_at
           ),
         {:ok, next_occurrence_at} <-
           ScheduleRecurrence.next_after(recurrence, payload["timezone"], attributes.occurred_at),
         :ok <- next_occurrence(next_occurrence_at, payload["expires_at"], attributes.occurred_at),
         {:ok, schedule} <-
           insert_schedule(
             record,
             source_episode,
             source.environment_ref,
             attributes,
             recurrence,
             next_occurrence_at
           ),
         {:ok, _confirmed} <- Records.confirm_offer(record, attributes) do
      %{schedule: schedule, status: :confirmed}
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  # The work that offered the schedule ran in its conversation's environment;
  # the schedule keeps running there.
  defp source_session(%Work.Turn{session_id: session_id}) do
    session_id
    |> Work.Session.Query.by_id()
    |> Work.Session.Query.select_placement()
    |> Repo.one()
  end

  # A schedule runs with write access to the repository it names, so it may
  # name only one the offering work could change, as settings are when it is
  # confirmed. The offer's repository was taken unchecked (2026-10-04 review).
  defp schedule_repository(nil, _source), do: :ok

  defp schedule_repository(repository, source) do
    with {:ok, snapshot} <- Settings.fetch(),
         true <-
           repository in Settings.writable_repositories(
             snapshot,
             source.environment_ref,
             source.repository_ref
           ) do
      :ok
    else
      _not_writable -> {:error, :schedule_repository_not_writable}
    end
  end

  defp insert_schedule(
         record,
         source_episode,
         environment_ref,
         attributes,
         recurrence,
         next_occurrence_at
       ) do
    payload = record.payload

    with {:ok, expires_at} <- optional_datetime(payload["expires_at"]) do
      id = Repo.generate_id()

      %{
        authority: payload["authority"],
        confirmation_ref: attributes.confirmation_ref,
        confirmed_at: attributes.occurred_at,
        confirmed_by_actor_ref: attributes.actor_ref,
        destination_conversation_ref: source_episode.destination_conversation_ref,
        destination_thread_ref: source_episode.destination_thread_ref,
        destination_transport: source_episode.destination_transport,
        environment_ref: environment_ref,
        expires_at: expires_at,
        id: id,
        next_occurrence_at: next_occurrence_at,
        offer_record_id: record.id,
        recurrence: recurrence,
        ref: "schedule:#{id}",
        repository: payload["repository"],
        source_episode_id: source_episode.id,
        status: :active,
        task: payload["task"],
        timezone: payload["timezone"],
        title: payload["title"]
      }
      |> Schedule.Changeset.insert()
      |> Repo.insert()
      |> case do
        {:ok, schedule} ->
          broadcast_schedule_updated(schedule)
          {:ok, schedule}

        {:error, changeset} ->
          {:error, {:schedule_persistence_failed, changeset.errors}}
      end
    end
  end

  defp claim_due_locked(worker_ref, lease_seconds, skipped) when skipped < 100 do
    now = Repo.now!()

    schedule =
      now
      |> Schedule.Query.due_at()
      |> Schedule.Query.ordered_by_next_occurrence_at()
      |> Schedule.Query.limit_to(1)
      |> Schedule.Query.lock_next_free()
      |> Repo.fetch()

    case schedule do
      {:error, :not_found} ->
        nil

      {:ok, %Schedule{} = schedule} ->
        if expired?(schedule, now) do
          update_schedule!(schedule, terminal_attributes(:expired))
          claim_due_locked(worker_ref, lease_seconds, skipped + 1)
        else
          lease_ref = "schedule-lease:#{Ecto.UUID.generate()}"

          claimed =
            update_schedule!(schedule, %{
              last_error: nil,
              lease_expires_at: DateTime.add(now, lease_seconds, :second),
              lease_owner: worker_ref,
              lease_ref: lease_ref,
              next_attempt_at: nil
            })

          %{lease_ref: lease_ref, schedule: claimed}
        end
    end
  end

  defp claim_due_locked(_worker_ref, _lease_seconds, _skipped), do: nil

  defp renew_locked(schedule_ref, lease_ref, lease_seconds) do
    case live_schedule_lease(schedule_ref, lease_ref) do
      {:ok, schedule, now} ->
        update_schedule!(schedule, %{
          lease_expires_at: DateTime.add(now, lease_seconds, :second)
        })

      {:error, reason} ->
        Repo.rollback(reason)
    end
  end

  defp defer_locked(schedule_ref, lease_ref, delay_seconds, reason) do
    case live_schedule_lease(schedule_ref, lease_ref) do
      {:ok, schedule, now} ->
        update_schedule!(schedule, %{
          failure_count: schedule.failure_count + 1,
          last_error: ErrorDetail.detail(reason),
          lease_expires_at: nil,
          lease_owner: nil,
          lease_ref: nil,
          next_attempt_at: DateTime.add(now, delay_seconds, :second)
        })

      {:error, defer_reason} ->
        Repo.rollback(defer_reason)
    end
  end

  defp dispatch_locked(schedule_ref, lease_ref, policy_resolver, misfire_grace_seconds) do
    case live_schedule_lease(schedule_ref, lease_ref) do
      {:ok, schedule, now} ->
        dispatch_live_schedule(schedule, now, policy_resolver, misfire_grace_seconds)

      {:error, reason} ->
        Repo.rollback(reason)
    end
  end

  defp dispatch_live_schedule(schedule, now, policy_resolver, misfire_grace_seconds) do
    cond do
      expired?(schedule, now) ->
        %{schedule: update_schedule!(schedule, terminal_attributes(:expired)), status: :expired}

      active_occurrence?(schedule.id) ->
        released = release_schedule(schedule, DateTime.add(now, 60, :second))
        %{schedule: released, status: :overlap}

      DateTime.diff(now, schedule.next_occurrence_at, :second) > misfire_grace_seconds ->
        miss_occurrence(schedule, now)

      true ->
        dispatch_occurrence(schedule, policy_resolver)
    end
  end

  defp dispatch_occurrence(schedule, policy_resolver) do
    # A run whose moment has passed is recorded as missed and the next one runs
    # on time, so an occurrence is always for the moment it was due. Catching up
    # meant a morning check could fire in the afternoon because the host had
    # been down, and the card had to carry an option explaining it.
    scheduled_for = schedule.next_occurrence_at

    with {:ok, policy} <- policy_resolver.(schedule),
         :ok <- policy(policy),
         {:ok, result} <- create_occurrence(schedule, scheduled_for, policy),
         {:ok, next_at} <-
           ScheduleRecurrence.next_after(schedule.recurrence, schedule.timezone, scheduled_for) do
      schedule = advance_schedule(schedule, next_at)
      Map.merge(result, %{schedule: schedule, status: :dispatched})
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp miss_occurrence(schedule, now) do
    scheduled_for = schedule.next_occurrence_at
    occurrence = insert_missed!(schedule, scheduled_for, "outside_misfire_grace")

    case ScheduleRecurrence.next_after(schedule.recurrence, schedule.timezone, now) do
      {:ok, next_at} ->
        schedule = advance_schedule(schedule, next_at)
        %{occurrence: occurrence, schedule: schedule, status: :missed}

      {:error, reason} ->
        Repo.rollback(reason)
    end
  end

  defp create_occurrence(schedule, scheduled_for, policy, trigger \\ :scheduled) do
    occurrence_id = Repo.generate_id()
    episode_id = Repo.generate_id()
    event_ref = "schedule-occurrence:#{occurrence_id}"
    turn_ref = "turn:schedule:#{occurrence_id}"

    with {:ok, placement} <- occurrence_placement(schedule),
         {:ok, input} <- schedule_input(schedule, scheduled_for, event_ref),
         command <- schedule_command(schedule, episode_id, turn_ref, input),
         {:ok, [transition]} <- Episodes.apply_batch_in_transaction([command]),
         {:ok, _session} <-
           Work.Custody.pin_episode_in_transaction(
             transition.episode.id,
             policy.name,
             policy.digest,
             placement
           ),
         {:ok, occurrence} <-
           insert_occurrence(%{
             child_episode_id: transition.episode.id,
             event_ref: event_ref,
             id: occurrence_id,
             ref: "schedule-run:#{occurrence_id}",
             schedule_id: schedule.id,
             scheduled_for: scheduled_for,
             status: :dispatched,
             trigger: trigger
           }) do
      {:ok, %{episode: transition.episode, occurrence: occurrence}}
    end
  end

  # Reading on a schedule still needs the environment's inventory. Repository
  # placement supplies context; the schedule policy keeps every source read-only.
  defp occurrence_placement(%{authority: authority, environment_ref: ref})
       when authority in [:read_only, :governed_operation] and is_binary(ref) do
    with {:ok, snapshot} <- Settings.fetch(),
         %Settings.Environment{} = environment <- Settings.environment(snapshot, ref) do
      case Settings.Environment.repository_refs(environment) do
        [] ->
          {:ok, [environment_ref: ref]}

        [primary | companions] ->
          context =
            Work.RepositoryContext.document(%{
              context_ref: ref,
              parallel_goal_limit: environment.parallel_goal_limit,
              primary_repository: primary,
              read_only_repositories: companions
            })

          {:ok, [environment_ref: ref, repository_ref: primary, repository_context: context]}
      end
    else
      _unavailable -> {:error, :schedule_environment_unavailable}
    end
  end

  defp occurrence_placement(schedule),
    do: {:ok, [environment_ref: schedule.environment_ref, repository_ref: schedule.repository]}

  defp schedule_input(schedule, scheduled_for, event_ref) do
    Ingress.Input.new(%{
      actor: %{kind: :system, ref: "schedule"},
      content: %{
        "kind" => "scheduled_task",
        "schedule" => %{
          "authority" => Atom.to_string(schedule.authority),
          "repository" => schedule.repository,
          "scheduled_for" => DateTime.to_iso8601(scheduled_for),
          "schedule_ref" => schedule.ref,
          "task" => schedule.task,
          "title" => schedule.title
        }
      },
      destination: %{
        conversation_ref: schedule.destination_conversation_ref,
        thread_ref: schedule.destination_thread_ref,
        transport: schedule.destination_transport
      },
      event_kind: :event,
      event_ref: event_ref,
      native_input_id: event_ref,
      occurred_at: scheduled_for,
      occurred_at_source: :source,
      revision: 1,
      source: %{kind: "schedule", ref: schedule.ref},
      source_capabilities: %{},
      source_item_ref: nil
    })
  end

  defp schedule_command(schedule, episode_id, turn_ref, input) do
    %Episodes.Command.AdmitInput{
      actor_ref: Ingress.Input.actor_ref(input),
      destination: input.destination,
      episode_id: episode_id,
      episode_key: "schedule:#{schedule.id}:#{Ecto.UUID.generate()}",
      linked_episode_id: schedule.source_episode_id,
      native_input_id: input.native_input_id,
      occurred_at: input.occurred_at,
      payload: Ingress.Input.document(input),
      revision: input.revision,
      turn_ref: turn_ref
    }
  end

  defp insert_occurrence(attributes) do
    attributes
    |> ScheduleOccurrence.Changeset.insert()
    |> Repo.insert()
    |> case do
      {:ok, occurrence} ->
        broadcast_schedule_updated(occurrence.schedule_id)
        {:ok, occurrence}

      {:error, changeset} ->
        {:error, {:schedule_occurrence_persistence_failed, changeset.errors}}
    end
  end

  defp insert_missed!(schedule, scheduled_for, reason) do
    id = Repo.generate_id()

    {:ok, occurrence} =
      insert_occurrence(%{
        id: id,
        missed_reason: reason,
        ref: "schedule-run:#{id}",
        schedule_id: schedule.id,
        scheduled_for: scheduled_for,
        status: :missed
      })

    occurrence
  end

  defp advance_schedule(schedule, nil),
    do: update_schedule!(schedule, terminal_attributes(:completed))

  defp advance_schedule(schedule, next_occurrence_at) do
    status =
      if is_struct(schedule.expires_at, DateTime) and
           DateTime.compare(next_occurrence_at, schedule.expires_at) != :lt,
         do: :expired,
         else: :active

    attributes =
      if status == :active,
        do: release_attributes(next_occurrence_at),
        else: terminal_attributes(status)

    update_schedule!(schedule, attributes)
  end

  defp release_schedule(schedule, next_attempt_at) do
    update_schedule!(schedule, %{
      lease_expires_at: nil,
      lease_owner: nil,
      lease_ref: nil,
      next_attempt_at: next_attempt_at
    })
  end

  defp release_attributes(next_occurrence_at) do
    %{
      failure_count: 0,
      last_error: nil,
      lease_expires_at: nil,
      lease_owner: nil,
      lease_ref: nil,
      next_attempt_at: nil,
      next_occurrence_at: next_occurrence_at,
      status: :active
    }
  end

  defp terminal_attributes(status) do
    %{
      lease_expires_at: nil,
      lease_owner: nil,
      lease_ref: nil,
      next_attempt_at: nil,
      next_occurrence_at: nil,
      status: status
    }
  end

  defp active_occurrence?(schedule_id) do
    schedule_id |> ScheduleOccurrence.Query.running() |> Repo.exists?()
  end

  defp fetch_and_lock_offer(record_ref) do
    case Records.fetch_and_lock_offer(record_ref, ["schedule_offer"]) do
      {:error, :not_found} -> {:error, :schedule_offer_not_found}
      found -> found
    end
  end

  defp check_delivery(episode, turn, target) do
    case Records.CardDelivery.check(episode, turn, target) do
      :ok -> :ok
      {:error, :mismatch} -> {:error, :schedule_offer_delivery_mismatch}
      {:error, :not_delivered} -> {:error, :schedule_offer_not_delivered}
    end
  end

  defp live_schedule_lease(schedule_ref, lease_ref) do
    case fetch_and_lock_schedule(schedule_ref) do
      {:error, :not_found} ->
        {:error, :schedule_not_found}

      {:ok, %Schedule{status: :active} = schedule} ->
        now = Repo.now!()

        if Lease.held?(schedule, lease_ref, now),
          do: {:ok, schedule, now},
          else: {:error, :schedule_lease_lost}

      {:ok, %Schedule{}} ->
        {:error, :schedule_lease_lost}
    end
  end

  defp fetch_and_lock_schedule(schedule_ref) do
    schedule_ref |> Schedule.Query.by_ref() |> Schedule.Query.lock_for_update() |> Repo.fetch()
  end

  defp set_status_locked(schedule_ref, status, expected_revision) do
    case fetch_and_lock_schedule(schedule_ref) do
      {:error, :not_found} ->
        Repo.rollback(:schedule_not_found)

      {:ok, %Schedule{revision: actual}} when actual != expected_revision ->
        Repo.rollback(:schedule_revision_stale)

      {:ok, %Schedule{} = schedule} ->
        update_schedule_status(schedule, status)
    end
  end

  defp run_now_locked(schedule_ref, expected_revision, scope, policy_resolver) do
    case fetch_and_lock_schedule(schedule_ref) do
      {:error, :not_found} ->
        {:error, :schedule_not_found}

      {:ok, %Schedule{} = schedule} ->
        run_now_schedule(schedule, expected_revision, Repo.now!(), scope, policy_resolver)
    end
  end

  defp set_home_status_locked(schedule_ref, status, expected_revision, scope) do
    case fetch_and_lock_schedule(schedule_ref) do
      {:error, :not_found} ->
        {:error, :schedule_not_found}

      {:ok, %Schedule{} = schedule} ->
        now = Repo.now!()

        cond do
          not schedule_in_scope?(schedule, scope) ->
            {:error, :schedule_scope_mismatch}

          schedule.status in [:expired, :deleted] ->
            {:error, :schedule_terminal}

          schedule.revision != expected_revision ->
            {:error, :schedule_revision_stale}

          expired?(schedule, now) ->
            expired_schedule_result(schedule)

          true ->
            updated = update_schedule_status(schedule, status)

            {:ok,
             %{
               previous: %{
                 "revision" => schedule.revision,
                 "status" => Atom.to_string(schedule.status)
               },
               outcome: %{
                 "revision" => updated.revision,
                 "status" => Atom.to_string(updated.status)
               }
             }}
        end
    end
  end

  defp run_now_schedule(
         %Schedule{} = schedule,
         expected_revision,
         %DateTime{} = now,
         scope,
         policy_resolver
       ) do
    cond do
      not schedule_in_scope?(schedule, scope) ->
        {:error, :schedule_scope_mismatch}

      schedule.revision != expected_revision ->
        {:error, :schedule_revision_stale}

      schedule.status in [:expired, :deleted] ->
        {:error, :schedule_terminal}

      expired?(schedule, now) ->
        expired_schedule_result(schedule)

      schedule.status not in [:active, :paused, :completed] ->
        {:error, :schedule_terminal}

      active_occurrence?(schedule.id) ->
        {:error, :schedule_occurrence_active}

      true ->
        create_manual_occurrence(schedule, now, policy_resolver)
    end
  end

  defp run_now_schedule(_schedule, _expected_revision, _now, _scope, _policy_resolver),
    do: {:error, {:invalid_schedule, :run_now}}

  defp create_manual_occurrence(schedule, now, policy_resolver) do
    with {:ok, policy} <- policy_resolver.(schedule),
         :ok <- policy(policy),
         {:ok, result} <- create_occurrence(schedule, now, policy, :manual) do
      updated = update_schedule!(schedule, %{revision: schedule.revision + 1})

      {:ok,
       %{
         previous: %{
           "next_occurrence_at" => UTCDateTime.iso8601(schedule.next_occurrence_at),
           "revision" => schedule.revision,
           "status" => Atom.to_string(schedule.status)
         },
         outcome: %{
           "episode_id" => result.episode.id,
           "revision" => updated.revision,
           "run_ref" => result.occurrence.ref,
           "scheduled_for" => DateTime.to_iso8601(result.occurrence.scheduled_for),
           "status" => "dispatched"
         }
       }}
    end
  end

  defp expired_schedule_result(schedule) do
    expired = update_schedule!(schedule, terminal_attributes(:expired))

    {:ok,
     %{
       previous: %{
         "next_occurrence_at" => UTCDateTime.iso8601(schedule.next_occurrence_at),
         "revision" => schedule.revision,
         "status" => Atom.to_string(schedule.status)
       },
       outcome: %{
         "revision" => expired.revision,
         "status" => "expired"
       }
     }}
  end

  defp schedule_in_scope?(_schedule, nil), do: true

  defp schedule_in_scope?(schedule, scope) do
    schedule.destination_transport == scope.transport and
      String.starts_with?(schedule.destination_conversation_ref, scope.conversation_prefix)
  end

  defp scope_document(scope) do
    %{
      "conversation_prefix" => scope.conversation_prefix,
      "transport" => scope.transport
    }
  end

  defp update_schedule_status(%Schedule{status: status} = schedule, status), do: schedule

  defp update_schedule_status(%Schedule{status: current}, _status)
       when current in [:completed, :expired, :deleted],
       do: Repo.rollback(:schedule_terminal)

  defp update_schedule_status(%Schedule{} = schedule, status) do
    updated =
      update_schedule!(schedule, %{
        lease_expires_at: nil,
        lease_owner: nil,
        lease_ref: nil,
        next_attempt_at: nil,
        revision: schedule.revision + 1,
        status: status
      })

    :ok = Learning.Decisions.automation_changed(updated, status)
    updated
  end

  defp status_scope(%{conversation_prefix: prefix, transport: transport} = scope) do
    if Maps.exact_keys?(scope, [:conversation_prefix, :transport]) and
         Reference.valid?(prefix) and Reference.valid?(transport) do
      {:ok, scope}
    else
      {:error, {:invalid_schedule, :scope}}
    end
  end

  defp status_scope(_scope), do: {:error, {:invalid_schedule, :scope}}

  defp next_occurrence(nil, _expires_at, _now), do: {:error, :schedule_not_future}

  defp next_occurrence(next, expires_at, now) do
    with true <- DateTime.compare(next, now) == :gt,
         {:ok, expiry} <- optional_datetime(expires_at),
         true <- is_nil(expiry) or DateTime.compare(next, expiry) == :lt do
      :ok
    else
      false -> {:error, :schedule_not_future}
      {:error, reason} -> {:error, reason}
    end
  end

  defp policy(%{digest: digest, name: name}) do
    if Reference.valid?(name) and Crypto.sha256_hex?(digest),
      do: :ok,
      else: {:error, :schedule_policy_unavailable}
  end

  defp policy(_policy), do: {:error, :schedule_policy_unavailable}

  # A renewal only moves the lease's expiry, which no page shows.
  defp update_schedule!(schedule, %{lease_expires_at: _expiry} = attributes)
       when map_size(attributes) == 1 do
    schedule
    |> Schedule.Changeset.update(attributes)
    |> Repo.update!()
  end

  defp update_schedule!(schedule, attributes) do
    schedule
    |> Schedule.Changeset.update(attributes)
    |> Repo.update!()
    |> tap(&broadcast_schedule_updated/1)
  end

  defp confirmation_attributes(attributes) when is_list(attributes) do
    if Keyword.keyword?(attributes) and
         Enum.uniq(Keyword.keys(attributes)) == Keyword.keys(attributes),
       do: attributes |> Map.new() |> confirmation_attributes(),
       else: {:error, {:invalid_schedule_confirmation, :fields}}
  end

  defp confirmation_attributes(%{} = attributes) do
    if Maps.exact_keys?(attributes, @confirmation_fields),
      do: {:ok, attributes},
      else: {:error, {:invalid_schedule_confirmation, :fields}}
  end

  defp confirmation_attributes(_attributes),
    do: {:error, {:invalid_schedule_confirmation, :fields}}

  defp target(%{} = target) do
    if Maps.exact_keys?(target, @target_fields) do
      with :ok <- reference(target.transport, :transport),
           :ok <- reference(target.conversation_ref, :conversation_ref),
           :ok <- optional_reference(target.thread_ref, :thread_ref),
           :ok <- reference(target.message_ref, :message_ref) do
        {:ok, target}
      end
    else
      {:error, {:invalid_schedule_confirmation, :target}}
    end
  end

  defp target(_target), do: {:error, {:invalid_schedule_confirmation, :target}}

  defp optional_datetime(nil), do: {:ok, nil}
  defp optional_datetime(value), do: utc_datetime(value, :expires_at)

  defp utc_datetime(%DateTime{} = value, _field) do
    case UTCDateTime.exact(value) do
      {:ok, exact} -> {:ok, exact}
      :error -> {:error, {:invalid_schedule_confirmation, :datetime}}
    end
  end

  defp utc_datetime(value, field) do
    case UTCDateTime.parse(value) do
      {:ok, datetime} -> {:ok, datetime}
      :error -> {:error, {:invalid_schedule_confirmation, field}}
    end
  end

  defp optional_reference(nil, _field), do: :ok
  defp optional_reference(value, field), do: reference(value, field)

  defp reference(value, field) do
    if Reference.valid?(value), do: :ok, else: {:error, {:invalid_schedule_confirmation, field}}
  end

  defp positive(value, _field) when is_integer(value) and value > 0, do: :ok
  defp positive(_value, field), do: {:error, {:invalid_schedule, field}}

  defp non_negative(value, _field) when is_integer(value) and value >= 0, do: :ok
  defp non_negative(_value, field), do: {:error, {:invalid_schedule, field}}

  defp expired?(%Schedule{expires_at: nil}, _now), do: false

  defp expired?(%Schedule{expires_at: %DateTime{} = expires_at}, now),
    do: DateTime.compare(expires_at, now) != :gt

  # -- PubSub ------------------------------------------------------------------

  @doc """
  Subscribes the caller to every schedule's changes: `{:schedule_updated,
  schedule_id}` once a schedule is confirmed, paused, resumed, deleted, run,
  missed, retried or ends, and that change has committed.
  """
  def subscribe_schedules, do: Ryker.PubSub.subscribe(schedules_topic())

  @doc "Stops the announcements `subscribe_schedules/0` started."
  def unsubscribe_schedules, do: Ryker.PubSub.unsubscribe(schedules_topic())

  @doc """
  Subscribes the caller to one schedule's changes (`{:schedule_updated,
  schedule_id}`), by the schedule's ref, for the page that shows it.
  """
  def subscribe_schedule(schedule_ref), do: Ryker.PubSub.subscribe(schedule_topic(schedule_ref))

  @doc "Stops the announcements `subscribe_schedule/1` started."
  def unsubscribe_schedule(schedule_ref),
    do: Ryker.PubSub.unsubscribe(schedule_topic(schedule_ref))

  defp schedules_topic, do: "schedules"
  defp schedule_topic(schedule_ref), do: "schedule:#{schedule_ref}"

  @doc """
  Internal — announces, after the outermost commit, that `schedule` changed.
  Automation changes, which edit a schedule outside this module, call it too.
  """
  @spec broadcast_schedule_updated(Schedule.t() | Ecto.UUID.t()) :: :ok
  def broadcast_schedule_updated(%Schedule{id: id, ref: ref} = schedule) do
    Episodes.broadcast_episode_updated(schedule.source_episode_id)
    Repo.after_commit(fn -> broadcast_committed_schedule(id, ref) end)
  end

  def broadcast_schedule_updated(schedule_id) when is_binary(schedule_id) do
    Repo.after_commit(fn ->
      case Repo.fetch(Schedule.Query.by_id(schedule_id)) do
        {:ok, %Schedule{ref: ref}} -> broadcast_committed_schedule(schedule_id, ref)
        {:error, :not_found} -> :ok
      end
    end)
  end

  defp broadcast_committed_schedule(id, ref) do
    Ryker.PubSub.broadcast(schedule_topic(ref), {:schedule_updated, id})
    Ryker.PubSub.broadcast(schedules_topic(), {:schedule_updated, id})
  end

  # -- For the console ---------------------------------------------------------

  @doc "A time zone's name as the console shows it."
  @spec zone_name(term()) :: String.t()
  defdelegate zone_name(name), to: Ryker.Schedules.ScheduleCadence

  @doc "When a schedule runs, in words, in its time zone."
  @spec describe_cadence(map(), String.t(), keyword()) :: String.t()
  defdelegate describe_cadence(recurrence, timezone, options),
    to: Ryker.Schedules.ScheduleCadence,
    as: :describe
end
