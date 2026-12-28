defmodule Ryker.Records do
  @moduledoc """
  Durable, episode-scoped state-tool records.

  A record is created for one Work turn, named by its state token (`token/1`),
  and only while that turn owns its episode and has not entered cancellation or
  delivery custody. The token is the turn's id with a prefix, not a secret, so
  it authorizes nothing by itself: it is built only from a binding the worker
  gateway already verified (`Ryker.StateTools.Binding`) or by the executor for
  the turn it holds, and it never leaves Ryker.

  A record created, answered, confirmed, superseded or dismissed is announced
  after the outermost commit (`subscribe_records/0`), on its request's topics
  too, whichever context changed it (`broadcast_record_updated/1`).
  """
  alias Ryker.CanonicalJSON
  alias Ryker.Crypto
  alias Ryker.Emisar
  alias Ryker.Episodes
  alias Ryker.Ingress
  alias Ryker.Learning
  alias Ryker.Maps
  alias Ryker.Records.DerivedContext
  alias Ryker.Records.InvestigationPayload
  alias Ryker.Records.Record
  alias Ryker.Records.RecordPayload
  alias Ryker.Repo
  alias Ryker.UTCDateTime
  alias Ryker.Waits
  alias Ryker.Work

  @operation_id ~r/\A[A-Za-z0-9_.:-]{1,80}\z/
  @maximum_records_per_turn 64
  @maximum_model_records 64
  @maximum_working_goals 3
  @terminal_goal_states ~w(completed excluded cancelled)
  @excluded_goal_states ~w(excluded cancelled)
  @goal_stages InvestigationPayload.goal_stages()
  @satisfied_prerequisite_states ~w(completed excluded)
  @shadow_record_kinds ~w(evidence coverage finding progress alert_assessment)
  @confirmation_offer_kinds ~w(task_offer publication_offer schedule_offer automation_change_offer memory_offer preference_offer guidance_offer standing_assignment_offer)
  @publication_offer "host:publication:ready"

  @doc """
  The name `create/5` takes for the records of `turn`; see the moduledoc for
  who may build it.
  """
  @spec token(Work.Turn.t()) :: String.t()
  def token(%Work.Turn{id: id}) when is_binary(id), do: "state:" <> id

  @doc """
  Creates one record of `kind` for the turn `state_token` names, once per
  `operation_id`: a retried call answers the record it already made.
  Returns `{:ok, record}`, or `{:error, reason}` for a payload its kind
  refuses or a turn that no longer owns its episode.
  """
  @spec create(String.t(), String.t(), String.t(), map()) ::
          {:ok, Record.t()} | {:error, term()}
  def create(state_token, operation_id, kind, payload, options \\ []) do
    create(state_token, operation_id, kind, payload, options, false)
  end

  @doc "Records the host's draft request for the settled turn that owns this verification wait."
  def create_blocked_task_offer_in_transaction(
        %Episodes.Episode{
          id: episode_id,
          state: :waiting_for_event,
          owner_kind: :event,
          owner_ref: "record:goal_state:" <> _ = ref
        } = episode,
        %Work.Turn{
          episode_id: episode_id,
          status: :settled,
          continuation: %{"kind" => "wait", "wait_kind" => "event", "wait_ref" => ref}
        } = turn,
        payload
      ) do
    kind = "publication_offer"
    offer_ref = record_ref(turn.id, @publication_offer, kind)

    with {:ok, prepared} <- RecordPayload.prepare(kind, payload, offer_ref) do
      create_or_reconcile(
        episode,
        turn,
        @publication_offer,
        kind,
        offer_ref,
        prepared,
        @maximum_working_goals,
        false
      )
    end
  end

  @doc """
  Internal — `create/5` for an `event_wait`, answering the episode's open
  source-event wait when one already matches instead of opening a second.
  `Ryker.StateTools.RecordWriter` calls it for `wait_for`.
  """
  @spec create_reusing_open_source_wait(String.t(), String.t(), map(), keyword() | map()) ::
          {:ok, Record.t()} | {:error, term()}
  def create_reusing_open_source_wait(state_token, operation_id, payload, options) do
    create(state_token, operation_id, "event_wait", payload, options, true)
  end

  defp create(state_token, operation_id, kind, payload, options, reuse_open_source_wait?) do
    with {:ok, turn_id} <- turn_id(state_token),
         :ok <- operation_id(operation_id),
         :ok <- known_kind(kind),
         {:ok, parallel_goal_limit} <- create_options(options),
         {:ok, episode_id} <- fetch_episode_id(turn_id) do
      Repo.transaction(fn ->
        create_locked(
          episode_id,
          turn_id,
          operation_id,
          kind,
          payload,
          parallel_goal_limit,
          reuse_open_source_wait?
        )
      end)
    end
  end

  defp create_locked(
         episode_id,
         turn_id,
         operation_id,
         kind,
         payload,
         parallel_goal_limit,
         reuse_open_source_wait?
       ) do
    with {:ok, episode} <- fetch_and_lock_episode(episode_id),
         {:ok, turn} <- fetch_and_lock_turn(turn_id, episode_id),
         :ok <- authorize(episode, turn, kind),
         ref <- record_ref(turn.id, operation_id, kind),
         {:ok, prepared} <- RecordPayload.prepare(kind, payload, ref),
         {:ok, record} <-
           create_or_reconcile(
             episode,
             turn,
             operation_id,
             kind,
             ref,
             prepared,
             parallel_goal_limit,
             reuse_open_source_wait?
           ),
         :ok <- validate_timer(record),
         :ok <- Emisar.Approvals.ensure_registered_in_transaction(record) do
      record
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp validate_timer(%Record{
         kind: "event_wait",
         inserted_at: inserted_at,
         payload: %{"event_matcher" => %{"type" => type} = trigger, "deadline_at" => deadline}
       })
       when type in ["after", "at"] do
    # Use the saved record, including on idempotent retries. Anchoring a delay
    # to acceptance or reconciliation would silently move its promised wakeup.
    with {:ok, due_at} <- Waits.EventWaitTiming.due_at(trigger, inserted_at),
         {:ok, deadline_at} <- UTCDateTime.parse(deadline),
         :lt <- DateTime.compare(due_at, deadline_at) do
      :ok
    else
      _invalid -> {:error, {:invalid_state_record, :timer_deadline}}
    end
  end

  defp validate_timer(_record), do: :ok

  @doc """
  The episode's records in use, by ref, in the form validation reads: each
  one's kind and continuation, and whether a wait is a timer or external.
  """
  @spec validation_records(Ecto.UUID.t()) :: map()
  def validation_records(episode_id) do
    delivered_questions =
      episode_id
      |> Record.Query.by_episode_id()
      |> Record.Query.select_delivered_question_refs()
      |> Repo.all()
      |> MapSet.new()

    episode_id
    |> Record.Query.by_episode_id()
    |> Record.Query.in_use()
    |> Record.Query.without_corrected_evidence()
    |> Record.Query.ordered_by_sequence()
    |> Repo.all()
    |> Map.new(fn record ->
      value = validation_record(record)

      value =
        case record.kind do
          "input_request" ->
            Map.put(value, "delivered", MapSet.member?(delivered_questions, record.ref))

          _other ->
            value
        end

      {record.ref, value}
    end)
  end

  defp validation_record(%Record{
         continuation: continuation,
         kind: "event_wait",
         payload: %{"event_matcher" => %{"type" => type}}
       })
       when type in ["after", "at"] do
    %{"continuation" => continuation, "kind" => "event_wait", "wait_mode" => "timer"}
  end

  defp validation_record(%Record{continuation: continuation, kind: "event_wait"}) do
    %{"continuation" => continuation, "kind" => "event_wait", "wait_mode" => "external"}
  end

  defp validation_record(%Record{continuation: continuation, kind: kind}) do
    %{"continuation" => continuation, "kind" => kind}
  end

  @doc "Read-only retained history for operator projections, not a model disclosure."
  @spec retained_records(Ecto.UUID.t()) :: [map()]
  def retained_records(episode_id) do
    episode_id
    |> Record.Query.by_episode_id()
    |> Record.Query.in_use()
    |> Record.Query.ordered_by_sequence_desc()
    |> Record.Query.limit_to(@maximum_model_records)
    |> Repo.all()
    |> Enum.reverse()
    |> Enum.map(&Record.document/1)
  end

  @doc """
  The episode's retained records a Work turn is shown, for the repository
  its session works in: each record's model document, newest first.
  """
  @spec model_records(Episodes.Episode.t(), Work.Session.t()) :: [map()]
  def model_records(%Episodes.Episode{} = destination_episode, %Work.Session{} = session) do
    model_documents(retained_records(destination_episode.id), destination_episode, session)
  end

  def model_records(_episode, _session), do: []

  # A state can disappear from the visible history when its evidence changes.
  # Keep its lifecycle, never its corrected prose or an older state in its place.
  # Read definitions beyond the history window, under the same source checks.
  @doc "Internal — the authorized history and current goals for an alert observation."
  @spec recheck_records(Episodes.Episode.t(), Work.Session.t()) :: {[map()], [map()]}
  def recheck_records(%Episodes.Episode{} = episode, %Work.Session{} = session) do
    history = Enum.reject(retained_records(episode.id), &(&1["kind"] in ~w(goal goal_state)))
    records = goal_records(episode.id)
    states = latest_goal_states(records)
    definitions = Enum.filter(records, &(&1.kind == "goal"))
    documents = Enum.map(definitions ++ Map.values(states), &Record.document/1)

    {selected, history} =
      (documents ++ history)
      |> model_documents(episode, session)
      |> Enum.split_with(&(&1["kind"] in ~w(goal goal_state)))

    visible = MapSet.new(selected, & &1["ref"])
    definitions = Enum.filter(definitions, &MapSet.member?(visible, &1.ref))
    current = goals_from_records(definitions, states)

    goals =
      Enum.zip_with(definitions, current, fn record, goal ->
        lifecycle = Map.take(goal, ~w(state successor_id))

        record.payload
        |> Map.merge(lifecycle)
        |> Map.put("goal_ref", record.ref)
        |> put_goal_detail(states[record.subject_ref], visible)
      end)

    {history, goals}
  end

  defp put_goal_detail(goal, %Record{} = state, visible) do
    if MapSet.member?(visible, state.ref) do
      goal
      |> Map.merge(Map.take(state.payload, ~w(detail evidence_refs)))
      |> Map.put("state_ref", state.ref)
    else
      goal
    end
  end

  defp put_goal_detail(goal, nil, _visible), do: goal

  defp model_documents(records, episode, session) do
    records
    |> Enum.map(&DerivedContext.record/1)
    |> DerivedContext.filter(episode, session.repository_ref, session)
    |> Enum.map(& &1["document"])
  end

  @doc """
  Whether this episode already holds an unanswered question.

  `waiting_for_input` accepts exactly one open input wait, so a second open
  question leaves the turn no valid final: referencing both fails the count,
  and dropping one abandons an open wait. Creation has to agree with that.
  """
  @spec question_open?(Ecto.UUID.t(), String.t() | nil) :: boolean()
  def question_open?(episode_id, operation_id \\ nil)

  def question_open?(episode_id, operation_id) when is_binary(episode_id) do
    query =
      episode_id
      |> Record.Query.by_episode_id()
      |> Record.Query.by_kind("input_request")
      |> Record.Query.open()

    # A retry of the same call is the same question, and `Records.create`
    # already returns the record it made the first time. Only a *different*
    # operation asking again is the one that strands the turn.
    query =
      if is_binary(operation_id),
        do: Record.Query.excluding_operation(query, operation_id),
        else: query

    Repo.exists?(query)
  end

  def question_open?(_episode_id, _operation_id), do: false

  @doc """
  The episode's required goals not yet finished, each with its id, requested
  outcome and state; `[]` for anything that is not an episode id.
  """
  @spec open_required_goals(Ecto.UUID.t()) :: [map()]
  def open_required_goals(episode_id) when is_binary(episode_id) do
    episode_id
    |> goal_records()
    |> current_required_goals()
  end

  def open_required_goals(_episode_id), do: []

  @doc "Current required blockers cited by an answer, from the card's source-checked records."
  def cited_blockers(records, refs) do
    current =
      for %{"blocked_ref" => ref} <- current_required_goals(records),
          ref in refs,
          into: MapSet.new(),
          do: ref

    Enum.filter(records, &MapSet.member?(current, &1.ref))
  end

  @doc "The required goals and whether they can be checked without repository write access."
  @spec validation_goals(Ecto.UUID.t()) :: map()
  def validation_goals(episode_id) do
    records = goal_records(episode_id)
    open = current_required_goals(records)

    read_only_checks =
      for %Record{
            kind: "goal",
            subject_ref: id,
            payload: %{"kind" => "check", "authority" => "read_only"}
          } <- records,
          into: MapSet.new(),
          do: id

    %{
      "open_required_goals" => open,
      "read_only_checks_open" =>
        open != [] and Enum.all?(open, &MapSet.member?(read_only_checks, &1["id"]))
    }
  end

  @doc """
  Every goal the episode recorded, each with its current state; `[]` for
  anything that is not an episode id.
  """
  @spec goals(Ecto.UUID.t()) :: [map()]
  def goals(episode_id) when is_binary(episode_id) do
    episode_id
    |> goal_records()
    |> goals_from_records()
  end

  def goals(_episode_id), do: []

  @doc "Whether the current blocker and all unfinished required goals are local checks."
  def only_local_verification_open?(%Episodes.Episode{id: id, owner_ref: owner_ref}, repository) do
    records = goal_records(id)
    goals = Map.new(goals_from_records(records), &{&1["id"], &1})
    open = current_required_goals(records)

    Enum.any?(open, &(&1["blocked_ref"] == owner_ref)) and
      Enum.all?(open, fn goal ->
        definition = goals[goal["id"]]

        definition["stage"] == "self_review" and
          (goal["blocked_by_dependency"] == true or
             (goal["state"] == "blocked" and definition["kind"] == "check" and
                local_check_authority?(definition, repository)))
      end)
  end

  # A check that also commits the reviewed edits needs write access. The
  # confirmed task still determines which repository can be published.
  defp local_check_authority?(%{"authority" => "read_only"}, _repository), do: true

  defp local_check_authority?(
         %{"authority" => "repository_write", "writable_repository" => repository},
         repository
       )
       when is_binary(repository), do: true

  defp local_check_authority?(_goal, _repository), do: false

  @doc """
  Internal — a task's plan from its goal records: the current goals of each
  stage with their leaves and counts. `Ryker.Slack.TaskCardProjection`
  builds the task card's stages from it.

  Counts only current logical leaves: a parent heading, a superseded attempt
  and another stage's goals are never counted in a stage's subtask total.
  """
  @spec plan_from_records([Record.t()]) :: map()
  def plan_from_records(records) do
    goals = goals_from_records(records)
    parents = MapSet.new(goals, & &1["parent_goal_id"]) |> MapSet.delete(nil)
    superseded = MapSet.new(goals, & &1["successor_of"]) |> MapSet.delete(nil)

    current =
      goals
      |> Enum.reject(&MapSet.member?(superseded, &1["id"]))
      |> Enum.map(&Map.put(&1, "leaf", not MapSet.member?(parents, &1["id"])))

    Map.new(@goal_stages, fn stage ->
      {stage, stage_bucket(Enum.filter(current, &(&1["stage"] == stage)))}
    end)
  end

  defp stage_bucket(goals) do
    leaves = Enum.filter(goals, & &1["leaf"])
    excluded = Enum.filter(leaves, &(&1["state"] in @excluded_goal_states))

    %{
      "changed_at" => goals |> Enum.map(& &1["changed_at"]) |> latest_datetime(),
      "completed" => Enum.count(leaves, &(&1["state"] == "completed")),
      "excluded" => length(excluded),
      "goals" => goals,
      "leaves" => leaves,
      "total" => length(leaves) - length(excluded)
    }
  end

  defp latest_datetime(values) do
    values
    |> Enum.reject(&is_nil/1)
    |> Enum.max(DateTime, fn -> nil end)
  end

  @doc """
  The episode's goals that write to a repository, each with its id, whether
  it is required, its state and the repository; `[]` for anything that is
  not an episode id.
  """
  @spec repository_write_goals(Ecto.UUID.t()) :: [map()]
  def repository_write_goals(episode_id) when is_binary(episode_id) do
    goal_records(episode_id)
    |> goals_from_records()
    |> Enum.filter(&(&1["authority"] == "repository_write"))
    |> Enum.map(&Map.take(&1, ~w(id required state writable_repository)))
  end

  def repository_write_goals(_episode_id), do: []

  @doc """
  The records `refs` name, in the order given: `{:ok, records}`, or
  `{:error, :state_record_not_found}` when any is missing or a ref repeats.
  """
  @spec fetch_many([String.t()]) :: {:ok, [Record.t()]} | {:error, term()}
  def fetch_many(refs) when is_list(refs), do: fetch_records(refs, nil)
  def fetch_many(_refs), do: {:error, :state_record_not_found}

  @doc """
  `fetch_many/1` for one episode's records only: a ref of another episode's
  record reads as missing.
  """
  @spec fetch_for_episode(Ecto.UUID.t(), [String.t()]) ::
          {:ok, [Record.t()]} | {:error, term()}
  def fetch_for_episode(episode_id, refs) when is_binary(episode_id) and is_list(refs),
    do: fetch_records(refs, episode_id)

  def fetch_for_episode(_episode_id, _refs), do: {:error, :state_record_not_found}

  @doc """
  Resolves the wait `wait_ref` names when an input of `event_kind` resumes
  its episode. A reply answers it. An edit starts the work again, so the
  question it made obsolete is replaced rather than answered: the card said
  "answered" after an edit, though nobody had answered it (QA re-test,
  2026-09-26).
  """
  @spec resolve_wait_in_transaction(String.t(), atom()) :: :ok | {:error, term()}
  def resolve_wait_in_transaction(wait_ref, event_kind) when is_binary(wait_ref) do
    if Repo.in_transaction?() do
      status = if event_kind == :edit, do: :superseded, else: :answered

      {_count, resolved} =
        wait_ref
        |> Record.Query.by_ref()
        |> Record.Query.by_kinds(["input_request", "event_wait"])
        |> Record.Query.open()
        |> Record.Query.transition(status)
        |> Repo.update_all([])

      Enum.each(resolved, &broadcast_record_updated/1)
      Waits.EventSubscriptions.resolve_wait_in_transaction(wait_ref, :input)
    else
      {:error, :state_record_transaction_required}
    end
  end

  def resolve_wait_in_transaction(_wait_ref, _event_kind), do: {:error, :state_record_not_found}

  @doc """
  Whether this episode waits on an open timer, or on a watch that times out,
  whose deadline has not passed. A question holds its task's wait until it is
  answered, and such a wait fires only while it holds it, so the two cannot be
  open together (`Ryker.StateTools.FixedTools`).
  """
  @spec pending_timed_wait?(Ecto.UUID.t()) :: boolean()
  def pending_timed_wait?(episode_id) when is_binary(episode_id) do
    episode_id
    |> Record.Query.by_episode_id()
    |> Record.Query.open()
    |> Record.Query.pending_by_clock(Repo.now!())
    |> Repo.exists?()
  end

  def pending_timed_wait?(_episode_id), do: false

  @doc """
  Internal — answers the event waits of `episode_id` whose deadline passed by
  `now` and comes before `until`, the deadline of the wait an accepted result
  hands its task (every such wait when it has none): `:ok`, or a reason. A
  timer fires only while its task waits on it, so one whose time came while
  the task was stopped never fired, stayed open, and held up every later
  answer: a retried task stopped again on 2026-10-08. The turn saw it past its
  time and left it out (`Ryker.Work.Validator`), so it is answered as a fired
  timer is. A wait the result names never qualifies: it was pending when the
  result was checked, and the wait the result hands its task falls due first.
  `Ryker.Work.Custody.Turns` calls it.
  """
  @spec answer_elapsed_waits_in_transaction(Ecto.UUID.t(), DateTime.t(), String.t() | nil) ::
          :ok | {:error, term()}
  def answer_elapsed_waits_in_transaction(episode_id, %DateTime{} = now, until)
      when is_binary(episode_id) do
    with {:ok, until} <- wait_deadline(until) do
      if Repo.in_transaction?() do
        episode_id
        |> Record.Query.by_episode_id()
        |> Record.Query.by_kind("event_wait")
        |> Record.Query.open()
        |> Record.Query.lock_for_update()
        |> Repo.all()
        |> Enum.filter(&elapsed_before?(&1, now, until))
        |> answer_waits(:deadline)
      else
        {:error, :state_record_transaction_required}
      end
    end
  end

  defp wait_deadline(nil), do: {:ok, nil}

  defp wait_deadline(deadline_at) do
    case UTCDateTime.parse(deadline_at) do
      {:ok, deadline} -> {:ok, deadline}
      _unreadable -> {:error, {:invalid_state_record, :deadline_at}}
    end
  end

  defp elapsed_before?(%Record{continuation: %{"deadline_at" => deadline_at}}, now, until)
       when is_binary(deadline_at) do
    case UTCDateTime.parse(deadline_at) do
      {:ok, deadline} ->
        DateTime.compare(deadline, now) != :gt and
          (is_nil(until) or DateTime.compare(deadline, until) == :lt)

      _unreadable ->
        false
    end
  end

  defp elapsed_before?(_record, _now, _until), do: false

  @doc """
  Internal — answers the open source watches of `episode` that `input` meets
  and that were set before it occurred, other than the wait the episode waits
  on, which admission resumes instead: `{:ok, refs}` of the watches answered,
  or a reason. A watch riding beside another wait heard its event only as a
  queued input and stayed open, and an open wait keeps its task from
  finishing: the next turn had to name it again and wait for a notification
  that had already come. Admission calls it as `input` joins the episode.
  """
  @spec answer_met_watches_in_transaction(Episodes.Episode.t(), Ingress.Input.t()) ::
          {:ok, [String.t()]} | {:error, term()}
  def answer_met_watches_in_transaction(%Episodes.Episode{} = episode, %Ingress.Input{} = input) do
    if Repo.in_transaction?() do
      met =
        episode.id
        |> Record.Query.by_episode_id()
        |> Record.Query.by_kind("event_wait")
        |> Record.Query.open()
        |> Record.Query.lock_for_update()
        |> Repo.all()
        |> Enum.filter(&met_watch?(&1, episode.owner_ref, input))

      with :ok <- answer_waits(met, :input), do: {:ok, Enum.map(met, & &1.ref)}
    else
      {:error, :state_record_transaction_required}
    end
  end

  @doc """
  Whether `wait_ref` is an Emisar approval of `episode_id` still open. Only
  Emisar answers it; a person's message wakes the task waiting on it and leaves
  it open (`Ryker.Admission`).
  """
  @spec open_approval_wait?(Ecto.UUID.t(), String.t()) :: boolean()
  def open_approval_wait?(episode_id, wait_ref)
      when is_binary(episode_id) and is_binary(wait_ref) do
    episode_id
    |> Record.Query.by_episode_id()
    |> Record.Query.open()
    |> Record.Query.by_ref(wait_ref)
    |> Record.Query.by_kind("emisar_approval")
    |> Repo.exists?()
  end

  def open_approval_wait?(_episode_id, _wait_ref), do: false

  @doc "Whether `wait_ref` is an open event wait of `episode_id`: a watch or a timer."
  @spec open_event_wait?(Ecto.UUID.t(), String.t()) :: boolean()
  def open_event_wait?(episode_id, wait_ref) when is_binary(episode_id) and is_binary(wait_ref),
    do: episode_id |> Record.Query.open_wait(wait_ref) |> Repo.exists?()

  def open_event_wait?(_episode_id, _wait_ref), do: false

  @doc "Whether the event matches the source subscription that owns this task’s wait."
  def matching_source_wait?(episode, input) do
    case Repo.fetch(Record.Query.open_wait(episode.id, episode.owner_ref)) do
      {:ok, %Record{payload: %{"event_matcher" => %{"type" => "source_event"}} = payload}} ->
        event_wait_matches?(payload, input)

      _other ->
        false
    end
  end

  @doc "Whether an input meets a side watch while an event wait owns the task."
  @spec matching_side_watch?(Episodes.Episode.t(), Ingress.Input.t()) :: boolean()
  def matching_side_watch?(%Episodes.Episode{} = episode, %Ingress.Input{} = input) do
    if open_event_wait?(episode.id, episode.owner_ref) do
      episode.id
      |> Record.Query.by_episode_id()
      |> Record.Query.by_kind("event_wait")
      |> Record.Query.open()
      |> Repo.all()
      |> Enum.any?(&met_watch?(&1, episode.owner_ref, input))
    else
      false
    end
  end

  def matching_side_watch?(_episode, _input), do: false

  defp met_watch?(
         %Record{payload: %{"event_matcher" => %{"type" => "source_event"}}} = record,
         owner_ref,
         input
       ) do
    record.ref != owner_ref and event_wait_matches?(record.payload, input) and
      DateTime.compare(input.occurred_at, record.inserted_at) == :gt
  end

  defp met_watch?(_record, _owner_ref, _input), do: false

  defp answer_waits(records, resolution_kind) do
    Enum.reduce_while(records, :ok, fn record, :ok ->
      with {:ok, answered} <- Repo.update(Record.Changeset.answer_wait(record, Repo.now!())),
           :ok <-
             Waits.EventSubscriptions.resolve_wait_in_transaction(record.ref, resolution_kind) do
        broadcast_record_updated(answered)
        {:cont, :ok}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  @doc """
  Closes the questions an episode still holds open once its work has ended.

  A question belongs to the work that asked it: an answer resolves it through
  `resolve_wait_in_transaction/2`, and work that ends without one, such as
  work closed as no longer needed, takes its unanswered question with it.
  """
  @spec dismiss_open_questions_in_transaction(Ecto.UUID.t()) :: :ok | {:error, term()}
  def dismiss_open_questions_in_transaction(episode_id) when is_binary(episode_id) do
    if Repo.in_transaction?() do
      {_count, dismissed} =
        episode_id
        |> Record.Query.by_episode_id()
        |> Record.Query.by_kind("input_request")
        |> Record.Query.open()
        |> Record.Query.transition(:dismissed)
        |> Repo.update_all([])

      Enum.each(dismissed, &broadcast_record_updated/1)
    else
      {:error, :state_record_transaction_required}
    end
  end

  @doc """
  Internal — whether `input` may resume the wait `wait_ref`. A person may
  answer a question or end an event wait; another source only ends an event
  wait whose matcher it meets; only Emisar answers an Emisar approval, though a
  person's message wakes its task (`open_approval_wait?/2`).
  Admission calls it before it lets a message resume an episode.
  """
  @spec user_resumable_wait?(String.t(), Ingress.Input.t()) :: boolean()
  def user_resumable_wait?(wait_ref, %Ingress.Input{} = input) when is_binary(wait_ref) do
    # A question owns its wait until admission resumes the episode, even after a
    # native choice already marked the record answered. Only a person may consume it.
    holder =
      wait_ref
      |> Record.Query.by_ref()
      |> Record.Query.open_or_question()
      |> Repo.fetch()

    case holder do
      {:ok, %{kind: "emisar_approval"}} -> false
      {:ok, %{kind: "event_wait"}} when input.actor.kind == :user -> true
      {:ok, %{kind: "event_wait", payload: payload}} -> event_wait_matches?(payload, input)
      {:ok, %{kind: "goal_state", payload: %{"state" => "blocked"}}} -> input.actor.kind == :user
      {:ok, %{kind: "input_request"}} -> input.actor.kind == :user
      {:error, :not_found} -> true
      {:ok, _other_record} -> false
    end
  end

  def user_resumable_wait?(_wait_ref, _input), do: false

  defp event_wait_matches?(%{"event_matcher" => %{"type" => "source_event"} = trigger}, input) do
    source_matches?(trigger["source_kind"], input.source.kind) and
      Waits.SourceEventMatcher.matches?(trigger["match"], input.content)
  end

  defp event_wait_matches?(_timer_or_deadline_wait, _input), do: true

  defp source_matches?(nil, _actual), do: true
  defp source_matches?(expected, actual), do: expected == actual

  defp fetch_records(refs, episode_id) do
    unique = Enum.uniq(refs)

    records =
      if unique == [] do
        []
      else
        query = Record.Query.by_refs(unique)
        query = if episode_id, do: Record.Query.by_episode_id(query, episode_id), else: query

        Repo.all(query)
      end

    by_ref = Map.new(records, &{&1.ref, &1})

    if map_size(by_ref) == length(unique),
      do: {:ok, Enum.map(unique, &Map.fetch!(by_ref, &1))},
      else: {:error, :state_record_not_found}
  end

  defp fetch_episode_id(turn_id) do
    query = turn_id |> Work.Turn.Query.by_id() |> Work.Turn.Query.select_episode_ids()
    with {:error, :not_found} <- Repo.fetch(query), do: {:error, :state_record_unauthorized}
  end

  defp fetch_and_lock_episode(episode_id) do
    locked =
      episode_id
      |> Episodes.Episode.Query.by_id()
      |> Episodes.Episode.Query.lock_for_update()

    with {:error, :not_found} <- Repo.fetch(locked), do: {:error, :state_record_unauthorized}
  end

  defp fetch_and_lock_turn(turn_id, episode_id) do
    locked =
      turn_id
      |> Work.Turn.Query.by_id()
      |> Work.Turn.Query.by_episode_id(episode_id)
      |> Work.Turn.Query.lock_for_update()

    with {:error, :not_found} <- Repo.fetch(locked), do: {:error, :state_record_unauthorized}
  end

  defp authorize(
         %Episodes.Episode{
           destination_transport: transport,
           execution_mode: execution_mode,
           owner_kind: :turn,
           owner_ref: owner_ref,
           state: :working
         },
         %Work.Turn{
           cancellation_intent: nil,
           status: :pending,
           turn_ref: owner_ref
         },
         kind
       ) do
    cond do
      execution_mode != :live and kind not in @shadow_record_kinds ->
        {:error, :state_record_shadow_forbidden}

      kind in @confirmation_offer_kinds and transport not in ["slack", "control_plane", "github"] ->
        {:error, :state_record_confirmation_unsupported}

      kind == "slack_post_offer" and transport not in ["slack", "control_plane"] ->
        {:error, :state_record_confirmation_unsupported}

      true ->
        :ok
    end
  end

  defp authorize(_episode, _turn, _kind), do: {:error, :state_record_unauthorized}

  defp create_or_reconcile(
         episode,
         turn,
         operation_id,
         kind,
         ref,
         prepared,
         parallel_goal_limit,
         reuse_open_source_wait?
       ) do
    fingerprint =
      CanonicalJSON.digest(%{
        "continuation" => prepared.continuation,
        "payload" => prepared.payload
      })

    existing =
      turn.id
      |> Record.Query.by_turn_id()
      |> Record.Query.by_operation_id(operation_id)
      |> Repo.fetch()

    case existing do
      {:error, :not_found} ->
        with {:error, :not_found} <-
               fetch_reusable_open_source_wait(
                 episode.id,
                 kind,
                 prepared.payload,
                 reuse_open_source_wait?
               ) do
          insert_new_record(
            episode,
            turn,
            operation_id,
            kind,
            ref,
            prepared,
            fingerprint,
            parallel_goal_limit
          )
        end

      {:ok, %Record{kind: ^kind, payload_fingerprint: ^fingerprint} = record} ->
        {:ok, record}

      {:ok, %Record{}} ->
        {:error, :state_record_operation_conflict}
    end
  end

  defp insert_new_record(
         episode,
         turn,
         operation_id,
         kind,
         ref,
         prepared,
         fingerprint,
         parallel_goal_limit
       ) do
    with :ok <- guidance_result_authorized(turn, kind, prepared.payload),
         :ok <- validate_temporal(kind, prepared.continuation),
         :ok <- validate_relationships(episode.id, kind, prepared.payload, parallel_goal_limit),
         :ok <- Ryker.Records.DiagnosticEvidence.authorize_record(turn, kind, prepared.payload),
         :ok <- record_capacity(turn, operation_id, kind, prepared.payload),
         :ok <- supersede_prior_record(episode.id, kind, prepared.payload) do
      %{
        continuation: prepared.continuation,
        episode_id: episode.id,
        id: Repo.generate_id(),
        kind: kind,
        operation_id: operation_id,
        payload: prepared.payload,
        payload_fingerprint: fingerprint,
        ref: ref,
        status: :open,
        subject_ref: prepared.subject_ref,
        turn_id: turn.id
      }
      |> Record.Changeset.insert(Repo.now!())
      |> Ryker.Records.DiagnosticEvidence.classify(kind, episode.id, turn.id, prepared.payload)
      |> Repo.insert()
      |> persistence_result()
      |> schedule_finding_group()
    end
  end

  defp schedule_finding_group({:ok, %Record{finding_filed_by: actor} = record})
       when is_binary(actor) do
    Repo.insert!(%Ryker.Records.FindingReview{
      finding_id: record.id,
      action: "timeline",
      actor_ref: actor
    })

    {:ok, record}
  end

  defp schedule_finding_group({:ok, %Record{kind: "finding", finding_timeline_at: nil} = finding}) do
    Repo.after_commit(fn -> Ryker.Records.Findings.group_exact_repeat(finding) end)
    {:ok, finding}
  end

  defp schedule_finding_group(result), do: result

  defp guidance_result_authorized(turn, "guidance_result", payload),
    do: Work.GuidanceRequirements.authorize(turn, payload)

  defp guidance_result_authorized(_turn, _kind, _payload), do: :ok

  @doc "The newest result for each requirement, omitted if its evidence is no longer current."
  def guidance_results(episode_id, turn_id) do
    Record.Query.by_episode_id(episode_id)
    |> Record.Query.by_turn_id(turn_id)
    |> Record.Query.by_kind("guidance_result")
    |> Record.Query.in_use()
    |> Record.Query.ordered_by_sequence()
    |> Repo.all()
    |> Enum.reverse()
    |> Enum.uniq_by(& &1.payload["requirement_ref"])
    |> Enum.filter(&(validate_relationships(episode_id, "guidance_result", &1.payload, 3) == :ok))
  end

  defp fetch_reusable_open_source_wait(
         episode_id,
         "event_wait",
         %{
           "deadline_at" => nil,
           "event_matcher" => %{"type" => "source_event"}
         } = payload,
         true
       ) do
    episode_id
    |> Record.Query.by_episode_id()
    |> Record.Query.by_kind("event_wait")
    |> Record.Query.open()
    |> Record.Query.without_wait_error()
    |> Record.Query.by_payload(payload)
    |> Record.Query.ordered_by_sequence()
    |> Record.Query.limit_to(1)
    |> Repo.fetch()
  end

  defp fetch_reusable_open_source_wait(_episode_id, _kind, _payload, _reuse?),
    do: {:error, :not_found}

  defp record_ref(turn_id, operation_id, kind) do
    digest =
      Crypto.sha256_hex(turn_id <> <<0>> <> operation_id <> <<0>> <> kind)
      |> binary_part(0, 32)

    "record:#{kind}:#{digest}"
  end

  # Evidence can fill a turn before its goals close. One terminal transition
  # per existing goal must still be writable, or completion's open-goal check
  # becomes impossible to satisfy. Repeated terminal updates keep the budget.
  defp record_capacity(
         %Work.Turn{} = turn,
         operation_id,
         "goal_state",
         %{"goal_id" => goal_id, "state" => state}
       )
       when state in @terminal_goal_states do
    case Enum.find(goals(turn.episode_id), &(&1["id"] == goal_id)) do
      %{"state" => current} when current not in @terminal_goal_states -> :ok
      _closed -> record_capacity(turn.id, operation_id)
    end
  end

  defp record_capacity(%Work.Turn{id: turn_id}, operation_id, _kind, _payload),
    do: record_capacity(turn_id, operation_id)

  # The host's publication offer still fits when Work used its record budget.
  defp record_capacity(_turn_id, @publication_offer), do: :ok

  defp record_capacity(turn_id, _operation_id) do
    count =
      turn_id
      |> Record.Query.by_turn_id()
      |> Record.Query.excluding_operation(@publication_offer)
      |> Repo.aggregate(:count)

    if count < @maximum_records_per_turn,
      do: :ok,
      else: {:error, {:invalid_state_record, :record_limit}}
  end

  defp validate_temporal("event_wait", %{"deadline_at" => nil}), do: :ok

  defp validate_temporal(
         "event_wait",
         %{"deadline_at" => deadline_at, "kind" => "wait", "wait_kind" => "event"}
       ) do
    with {:ok, deadline} <- UTCDateTime.parse(deadline_at),
         :gt <- DateTime.compare(deadline, Repo.now!()) do
      :ok
    else
      _elapsed_or_invalid -> {:error, :deadline_elapsed}
    end
  end

  defp validate_temporal(_kind, _continuation), do: :ok

  # A new offer for the same instruction and repository replaces the open one,
  # whichever turn made it: a refinement in the turn that made the offer left
  # both open (2026-10-04 review). An identical retry never reaches here.
  defp supersede_prior_record(
         episode_id,
         "task_offer",
         %{"instruction_ref" => instruction_ref, "repository" => repository}
       )
       when is_binary(instruction_ref) and byte_size(instruction_ref) > 0 and
              is_binary(repository) and byte_size(repository) > 0 do
    ids =
      episode_id
      |> Record.Query.by_episode_id()
      |> Record.Query.by_kind("task_offer")
      |> Record.Query.open()
      |> Record.Query.select_ids_and_payloads()
      |> Repo.all()
      |> Enum.flat_map(fn
        {id, %{"instruction_ref" => ^instruction_ref, "repository" => ^repository}} -> [id]
        _other -> []
      end)

    if ids != [] do
      {_count, superseded} =
        ids
        |> Record.Query.by_ids()
        |> Record.Query.transition(:superseded)
        |> Repo.update_all([])

      Enum.each(superseded, &broadcast_record_updated/1)
    end

    :ok
  end

  defp supersede_prior_record(_episode_id, _kind, _payload), do: :ok

  defp validate_relationships(episode_id, "evidence", payload, _parallel_goal_limit),
    do: evidence_refs_exist(episode_id, Map.get(payload, "supersedes", []), :supersedes)

  defp validate_relationships(episode_id, "finding", payload, _parallel_goal_limit) do
    refs =
      Map.get(payload, "cause_evidence", []) ++
        (payload
         |> Map.get("alternatives", [])
         |> Enum.flat_map(fn alternative ->
           case alternative["discriminated_by"] do
             nil -> []
             ref -> [ref]
           end
         end))

    evidence_refs_exist(episode_id, refs, :cause_evidence)
  end

  defp validate_relationships(episode_id, "goal", payload, _parallel_goal_limit) do
    goal_id = payload["id"]
    parent_goal_id = payload["parent_goal_id"]
    prerequisites = Map.get(payload, "prerequisite_goal_ids", [])

    cond do
      goal_id in prerequisites ->
        {:error, {:invalid_state_record, :prerequisite_goal_ids}}

      goal_id == parent_goal_id ->
        {:error, {:invalid_state_record, :parent_goal_id}}

      goal_exists?(episode_id, goal_id) ->
        {:error, :state_record_subject_conflict}

      true ->
        goals = goals(episode_id)

        with :ok <- optional_goal_exists(episode_id, parent_goal_id, :parent_goal_id),
             :ok <- goals_exist(episode_id, prerequisites, :prerequisite_goal_ids),
             :ok <- parent_stage(payload, goals) do
          successor_attempt(payload, goals)
        end
    end
  end

  defp validate_relationships(episode_id, "goal_state", payload, parallel_goal_limit) do
    goal_id = payload["goal_id"]
    requested_state = payload["state"]
    goals = goals(episode_id)

    evidence_refs = Map.get(payload, "evidence_refs", [])

    with %{} = goal <- Enum.find(goals, &(&1["id"] == goal_id)),
         :ok <- goal_transition(goal["state"], requested_state),
         :ok <- prerequisites_satisfied(goal, goals, requested_state),
         :ok <- children_terminal(goal_id, goals, requested_state),
         :ok <- evidence_refs_exist(episode_id, evidence_refs, :evidence_refs) do
      working_capacity(goal_id, goals, requested_state, parallel_goal_limit)
    else
      nil -> {:error, {:invalid_state_record, :goal_id}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp validate_relationships(
         episode_id,
         "alert_assessment",
         payload,
         _parallel_goal_limit
       ) do
    cause_refs = Map.get(payload, "evidence_refs", [])
    scope = payload["scope"] || %{}
    scope_refs = Map.get(scope, "evidence_refs", [])
    refs = Enum.uniq(cause_refs ++ scope_refs)

    with {:ok, evidence} <- evidence_records(episode_id, refs, :evidence_refs),
         :ok <- cause_claims(cause_refs, payload, evidence) do
      checked_targets(scope, evidence)
    end
  end

  defp validate_relationships(episode_id, "guidance_result", payload, _parallel_goal_limit) do
    with {:ok, evidence} <- evidence_records(episode_id, payload["evidence_refs"], :evidence_refs),
         true <- Enum.all?(evidence, &(&1.payload["relation"] != "contradicts")),
         false <-
           Repo.exists?(Record.Query.superseding_evidence(episode_id, payload["evidence_refs"])) do
      :ok
    else
      invalid when is_boolean(invalid) -> {:error, {:invalid_state_record, :evidence_refs}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp validate_relationships(_episode_id, _kind, _payload, _parallel_goal_limit), do: :ok

  defp evidence_refs_exist(episode_id, refs, field) do
    case evidence_records(episode_id, Enum.uniq(refs), field) do
      {:ok, _records} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp evidence_records(_episode_id, [], _field), do: {:ok, []}

  defp evidence_records(episode_id, refs, field) do
    records =
      episode_id
      |> Record.Query.by_episode_id()
      |> Record.Query.by_kind("evidence")
      |> Record.Query.in_use()
      |> Record.Query.by_refs(refs)
      |> Repo.all()

    if length(records) == length(refs),
      do: {:ok, records},
      else: {:error, {:invalid_state_record, field}}
  end

  defp cause_claims([], _payload, _evidence), do: :ok

  defp cause_claims(refs, payload, evidence) do
    claims = Map.get(payload, "cause_claim_ids", [])
    by_ref = Map.new(evidence, &{&1.ref, &1})

    if Enum.all?(refs, &(get_in(by_ref, [&1, Access.key(:payload), "claim_id"]) in claims)),
      do: :ok,
      else: {:error, {:invalid_state_record, :cause_claim_ids}}
  end

  defp checked_targets(%{"checked_targets" => checked, "evidence_refs" => refs}, evidence) do
    selected = MapSet.new(refs)

    observed =
      evidence
      |> Enum.filter(&MapSet.member?(selected, &1.ref))
      |> Enum.map(& &1.payload["target"])
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    if Enum.all?(checked, &MapSet.member?(observed, &1)),
      do: :ok,
      else: {:error, {:invalid_state_record, :checked_targets}}
  end

  defp checked_targets(_scope, _evidence), do: :ok

  defp goal_exists?(episode_id, goal_id) do
    episode_id
    |> Record.Query.by_episode_id()
    |> Record.Query.by_kind("goal")
    |> Record.Query.by_subject_ref(goal_id)
    |> Record.Query.in_use()
    |> Repo.exists?()
  end

  defp optional_goal_exists(_episode_id, nil, _field), do: :ok

  defp optional_goal_exists(episode_id, goal_id, field) do
    if goal_exists?(episode_id, goal_id),
      do: :ok,
      else: {:error, {:invalid_state_record, field}}
  end

  defp goals_exist(_episode_id, [], _field), do: :ok

  defp goals_exist(episode_id, goal_ids, field) do
    count =
      episode_id
      |> Record.Query.by_episode_id()
      |> Record.Query.by_kind("goal")
      |> Record.Query.by_subject_refs(goal_ids)
      |> Record.Query.in_use()
      |> Repo.aggregate(:count)

    if count == length(goal_ids), do: :ok, else: {:error, {:invalid_state_record, field}}
  end

  # A subtask belongs to the stage its parent heading belongs to. Splitting a
  # tree across stages would count the same work twice on the task card.
  defp parent_stage(%{"parent_goal_id" => parent_id, "stage" => stage}, goals)
       when is_binary(parent_id) do
    case Enum.find(goals, &(&1["id"] == parent_id)) do
      %{"stage" => parent_stage} when parent_stage in [nil, stage] -> :ok
      _mismatch -> {:error, {:invalid_state_record, :stage}}
    end
  end

  defp parent_stage(_payload, _goals), do: :ok

  # A repeated check after changed work is a new attempt linked to the old one.
  # The terminal predecessor keeps its own result and is never reopened.
  defp successor_attempt(%{"successor_of" => predecessor_id, "stage" => stage}, goals)
       when is_binary(predecessor_id) do
    superseded? = Enum.any?(goals, &(&1["successor_of"] == predecessor_id))

    case Enum.find(goals, &(&1["id"] == predecessor_id)) do
      nil ->
        {:error, {:invalid_state_record, :successor_of}}

      _predecessor when superseded? ->
        {:error, {:invalid_state_record, :successor_of}}

      %{"state" => state} when state not in @terminal_goal_states ->
        {:error, {:invalid_state_record, :successor_of}}

      %{"stage" => predecessor_stage} when predecessor_stage != stage ->
        {:error, {:invalid_state_record, :stage}}

      _predecessor ->
        :ok
    end
  end

  defp successor_attempt(_payload, _goals), do: :ok

  defp goal_transition(current, requested) when current == requested, do: :ok

  defp goal_transition(current, _requested) when current in @terminal_goal_states,
    do: {:error, {:invalid_state_record, :goal_state}}

  defp goal_transition(current, requested)
       when current in ~w(ready working waiting blocked) and
              requested in ~w(ready working waiting completed blocked excluded cancelled),
       do: :ok

  defp goal_transition(_current, _requested),
    do: {:error, {:invalid_state_record, :goal_state}}

  defp prerequisites_satisfied(_goal, _goals, state)
       when state not in ["working", "completed"],
       do: :ok

  defp prerequisites_satisfied(goal, goals, _state) do
    states = Map.new(goals, &{&1["id"], &1["state"]})

    if Enum.all?(
         Map.get(goal, "prerequisite_goal_ids", []),
         &(Map.get(states, &1) in @satisfied_prerequisite_states)
       ),
       do: :ok,
       else: {:error, {:invalid_state_record, :prerequisite_goal_ids}}
  end

  defp children_terminal(_goal_id, _goals, state) when state != "completed", do: :ok

  defp children_terminal(goal_id, goals, "completed") do
    open_child? =
      Enum.any?(goals, fn goal ->
        goal["parent_goal_id"] == goal_id and goal["required"] and
          goal["state"] not in @terminal_goal_states
      end)

    if open_child?,
      do: {:error, {:invalid_state_record, :child_goal_ids}},
      else: :ok
  end

  defp working_capacity(_goal_id, _goals, state, _parallel_goal_limit)
       when state != "working",
       do: :ok

  defp working_capacity(goal_id, goals, "working", parallel_goal_limit) do
    already_working? = Enum.any?(goals, &(&1["id"] == goal_id and &1["state"] == "working"))
    parents = MapSet.new(goals, & &1["parent_goal_id"]) |> MapSet.delete(nil)

    # A parent heading is visual containment over its children, not another
    # independently running goal; it must not consume worker concurrency.
    working =
      Enum.count(
        goals,
        &(&1["state"] == "working" and not MapSet.member?(parents, &1["id"]))
      )

    if already_working? or MapSet.member?(parents, goal_id) or working < parallel_goal_limit,
      do: :ok,
      else: {:error, {:invalid_state_record, :parallel_goal_limit}}
  end

  defp current_required_goals(records) do
    states = latest_goal_states(records)

    goals =
      records
      |> goals_from_records(states)
      |> Enum.reject(&(&1["state"] in @terminal_goal_states))

    open_ids = MapSet.new(goals, & &1["id"])
    blocked = for %{"id" => id, "state" => "blocked"} <- goals, into: MapSet.new(), do: id
    unavailable = blocked_dependents(goals, open_ids, blocked)

    goals
    |> Enum.flat_map(fn goal ->
      if goal["required"] do
        summary = Map.take(goal, ~w(id requested_outcome state))

        cond do
          goal["state"] == "blocked" ->
            [Map.put(summary, "blocked_ref", Map.fetch!(states, goal["id"]).ref)]

          MapSet.member?(unavailable, goal["id"]) ->
            [Map.put(summary, "blocked_by_dependency", true)]

          true ->
            [summary]
        end
      else
        []
      end
    end)
  end

  # A required parent cannot finish with a blocked child, and a dependent cannot
  # start before its prerequisite finishes. Follow both relationships transitively.
  defp blocked_dependents(goals, open_ids, blocked) do
    expanded =
      Enum.reduce(goals, blocked, fn goal, acc ->
        cond do
          goal["required"] and MapSet.member?(open_ids, goal["parent_goal_id"]) and
              MapSet.member?(blocked, goal["id"]) ->
            MapSet.put(acc, goal["parent_goal_id"])

          Enum.any?(goal["prerequisite_goal_ids"] || [], &MapSet.member?(blocked, &1)) ->
            MapSet.put(acc, goal["id"])

          true ->
            acc
        end
      end)

    if MapSet.equal?(expanded, blocked),
      do: expanded,
      else: blocked_dependents(goals, open_ids, expanded)
  end

  defp latest_goal_states(records) do
    records
    |> Enum.filter(&(&1.kind == "goal_state"))
    |> Map.new(&{&1.subject_ref, &1})
  end

  defp goals_from_records(records), do: goals_from_records(records, latest_goal_states(records))

  defp goals_from_records(records, states) do
    successors =
      records
      |> Enum.filter(&(&1.kind == "goal"))
      |> Enum.flat_map(fn %Record{subject_ref: id, payload: goal} ->
        case goal["successor_of"] do
          nil -> []
          predecessor -> [{predecessor, id}]
        end
      end)
      |> Map.new()

    records
    |> Enum.filter(&(&1.kind == "goal"))
    |> Enum.map(fn %Record{subject_ref: id, payload: goal} = record ->
      state = Map.get(states, id)

      goal
      |> Map.merge(%{
        "changed_at" => (state || record).inserted_at,
        "detail" => state && state.payload["detail"],
        "evidence_refs" => (state && state.payload["evidence_refs"]) || [],
        "id" => id,
        # Records written before typed membership existed carry no stage. They
        # stay explicitly unassigned instead of being backfilled into a guess.
        "stage" => goal["stage"],
        "state" => (state && state.payload["state"]) || "ready",
        "successor_id" => Map.get(successors, id),
        "successor_of" => goal["successor_of"]
      })
    end)
  end

  @doc "The goal and goal-state records an episode still uses, in the order they were written."
  @spec goal_records(Ecto.UUID.t()) :: [Record.t()]
  def goal_records(episode_id) do
    episode_id
    |> Record.Query.by_episode_id()
    |> Record.Query.by_kinds(["goal", "goal_state"])
    |> Record.Query.in_use()
    |> Record.Query.ordered_by_sequence()
    |> Repo.all()
  end

  defp turn_id("state:" <> id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, :state_record_unauthorized}
    end
  end

  defp turn_id(_token), do: {:error, :state_record_unauthorized}

  defp operation_id(value) do
    if is_binary(value) and Regex.match?(@operation_id, value),
      do: :ok,
      else: {:error, {:invalid_state_record, :operation_id}}
  end

  defp known_kind(kind) do
    if kind in RecordPayload.kinds(),
      do: :ok,
      else: {:error, {:invalid_state_record, :kind}}
  end

  defp create_options(options) when is_list(options) do
    if Keyword.keyword?(options) and
         Enum.uniq(Keyword.keys(options)) == Keyword.keys(options) and
         Keyword.keys(options) -- [:parallel_goal_limit] == [] do
      create_options(Map.new(options))
    else
      {:error, {:invalid_state_record, :options}}
    end
  end

  defp create_options(%{} = options) do
    limit = Map.get(options, :parallel_goal_limit, @maximum_working_goals)

    if Maps.only_keys?(options, [:parallel_goal_limit]) and is_integer(limit) and limit in 1..3,
      do: {:ok, limit},
      else: {:error, {:invalid_state_record, :parallel_goal_limit}}
  end

  defp create_options(_options), do: {:error, {:invalid_state_record, :options}}

  defp persistence_result({:ok, record}) do
    broadcast_record_updated(record)
    {:ok, record}
  end

  defp persistence_result({:error, %Ecto.Changeset{} = changeset}),
    do: {:error, {:state_record_persistence_failed, changeset.errors}}

  @doc """
  The offer or question `ref` of one of `kinds` with the episode and Work
  turn that made it, all three locked until the caller's transaction ends,
  for its confirmation or answer. Seven cards kept a copy of this.
  """
  @spec fetch_and_lock_offer(String.t(), [String.t()]) ::
          {:ok, Record.t(), Episodes.Episode.t(), Work.Turn.t()} | {:error, :not_found}
  def fetch_and_lock_offer(ref, kinds) do
    with {:ok, {record, episode, turn}} <- Repo.fetch(Record.Query.offer_with_origin(ref, kinds)),
         do: {:ok, record, episode, turn}
  end

  @doc """
  Marks the offer `record` confirmed by a person's answer (its `occurred_at`,
  `actor_ref` and `confirmation_ref`) and announces it once the caller's
  transaction commits. Five offers kept a copy of this.
  """
  @spec confirm_offer(Record.t(), map()) :: {:ok, Record.t()} | {:error, Ecto.Changeset.t()}
  def confirm_offer(%Record{} = record, answer) do
    changeset =
      Record.Changeset.confirm_resource(record, %{
        confirmed_at: answer.occurred_at,
        confirmed_by_actor_ref: answer.actor_ref,
        confirmation_ref: answer.confirmation_ref,
        status: :confirmed
      })

    with {:ok, confirmed} <- Repo.update(changeset) do
      broadcast_record_updated(confirmed)
      :ok = Learning.Decisions.offer_confirmed(confirmed, answer.occurred_at)
      {:ok, confirmed}
    end
  end

  # -- PubSub ------------------------------------------------------------------

  @doc """
  Subscribes the caller to record changes: `{:record_updated, record_id}` once
  something a request recorded (a finding, a question, an offer, a wait) is
  created, answered, confirmed, superseded or dismissed, and that change has
  committed.
  """
  def subscribe_records, do: Ryker.PubSub.subscribe(records_topic())

  @doc "Stops the announcements `subscribe_records/0` started."
  def unsubscribe_records, do: Ryker.PubSub.unsubscribe(records_topic())

  @doc """
  Internal — announces, after the outermost commit, that `record` changed.
  Every context that writes a record calls this, so the record's request
  hears it on its own topics too.
  """
  @spec broadcast_record_updated(Record.t()) :: :ok
  def broadcast_record_updated(%Record{id: id, episode_id: episode_id}) do
    Ryker.Episodes.broadcast_episode_updated(episode_id)
    Repo.after_commit(fn -> Ryker.PubSub.broadcast(records_topic(), {:record_updated, id}) end)
  end

  defp records_topic, do: "records"
end
