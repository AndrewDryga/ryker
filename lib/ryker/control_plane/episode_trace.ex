defmodule Ryker.ControlPlane.EpisodeTrace do
  @moduledoc """
  Builds the bounded operator story for one durable episode.

  Each chapter of the story is produced by its own module under this one and
  read here in order; this module gathers the rows they share, merges their
  steps chronologically, groups them into chapters and derives the page's
  metrics, actions and stopped state. The trace deliberately presents
  identities, lifecycle, measurements and host decisions rather than copying
  raw ingress, prompts, candidates or provider diagnostics into the control
  plane.
  """
  import Ryker.ControlPlane.EpisodeTrace.Step
  alias Ryker.ControlPlane.{EpisodeCausality, EpisodeResponseMetrics, Paths, RepositoryNames}
  alias Ryker.ControlPlane.EpisodeTrace
  alias Ryker.ControlPlane.EpisodeTrace.{CaseFile, Input, Maintenance, Outcome, Preparation}
  alias Ryker.ControlPlane.EpisodeTrace.ToolActivity
  alias Ryker.ControlPlane.{PageRead, SavedRecords, Units}
  alias Ryker.ConversationRef
  alias Ryker.Delivery
  alias Ryker.Episodes
  alias Ryker.Ingress
  alias Ryker.Operator
  alias Ryker.Records
  alias Ryker.Repo
  alias Ryker.Slack
  alias Ryker.StateTools
  alias Ryker.Wording
  alias Ryker.Work

  @turn_limit 200
  @chapters [
    {:input, "What came in", "The input, continuation, or trigger that opened this work."},
    {:ready, "Getting ready", "How Ryker routed, scoped, and prepared the work."},
    {:routing, "Routing", "The routing model's briefing, activity, and decision."},
    {:work, "The work", "What ran, what it recorded, and whether the provider stayed active."},
    {:answer, "The answer", "Candidate validation, the accepted result, and any refusal."},
    {:outcome, "What came of it", "Delivery, durable side effects, waits, and follow-up work."},
    {:learning, "Learning",
     "Background learning from these messages, once the work they started has stopped. It sends no reply."},
    {:maintenance, "Cleanup",
     "What happened afterwards to the worker Ryker used and its working copy."}
  ]

  @spec project(Episodes.Episode.t(), [Episodes.Event.t()], [Records.Record.t()], keyword()) ::
          map()
  def project(episode, events, records, options \\ [])

  def project(%Episodes.Episode{} = episode, events, records, options)
      when is_list(events) and is_list(records) do
    input_rows = Input.rows(episode.id)
    inputs = Input.inputs_by_ref(input_rows)
    admitted = Input.admitted(events, inputs)
    entry_refs = Input.input_refs(events, inputs)
    sessions = sessions(episode.id)
    turns = turns(episode.id)
    disclosed = Keyword.get(options, :disclosed) || MapSet.new()

    activity_page =
      Work.Activity.page_for_episode(episode.id, Keyword.get(options, :activity_pages, 1))

    # A task's pull request feedback, a schedule's run or a wait's timer is an
    # input no inbox row holds; it is counted among the messages all the same.
    causality =
      EpisodeCausality.index(
        input_rows ++ Input.admitted_inputs(admitted),
        turns,
        activity_page.events,
        input_refs: Map.merge(entry_refs, Input.admitted_refs(admitted))
      )

    response_metrics =
      EpisodeResponseMetrics.project(episode, input_rows, turns, entry_refs,
        now: Keyword.get(options, :now, DateTime.utc_now())
      )

    activity_events =
      ToolActivity.with_state_tool_calls(
        activity_page.events,
        state_tool_calls(episode.id, activity_page.events),
        causality
      )

    activity =
      activity_events
      |> ToolActivity.steps(causality, disclosed)
      |> SavedRecords.fold(activity_events, turns, records)

    current_turn = List.last(turns)
    stopped = stopped(episode, current_turn)
    # Only collapse an entirely unstarted task, never earlier work in a resumed episode.
    startup =
      if current_blocked_turn?(episode, current_turn) and length(turns) == 1 and
           Work.Recovery.not_started?(current_turn) and
           Enum.all?(sessions, &is_nil(&1.coop_session_id)),
         do: CaseFile.task_start(episode, current_turn)

    totals = totals(episode.id, events, records, sessions, turns)
    rating = rating_state(episode, events)
    received_at = Input.first_received_at(episode)
    platform_actions = Outcome.platform_actions(episode.id)
    publications = Outcome.publications(episode.id)
    source = Input.source_link(episode, events, inputs)
    projected = EpisodeTrace.Work.project_records(records)

    steps =
      []
      |> Kernel.++(Input.kernel_steps(events, inputs, admitted))
      |> Kernel.++(Input.association_steps(episode))
      |> Kernel.++(Preparation.steps(input_rows))
      |> Kernel.++(
        Preparation.setup_steps(sessions, turns, %{
          episode: episode,
          first_input: List.first(input_rows),
          inputs: inputs
        })
      )
      |> Kernel.++(EpisodeTrace.Work.turn_steps(turns, sessions, events))
      |> Kernel.++(activity)
      |> Kernel.++(EpisodeTrace.Work.slack_status_steps(episode.id))
      |> Kernel.++(projected.steps)
      |> Kernel.++(EpisodeTrace.Work.coop_steps(sessions))
      |> Kernel.++(Outcome.platform_action_steps(platform_actions))
      |> Kernel.++(Outcome.incident_steps(episode.id))
      |> Kernel.++(Outcome.publication_steps(publications))
      |> Kernel.++(Outcome.lifecycle_steps(episode.id))
      |> Kernel.++(Outcome.schedule_steps(episode.id))
      |> Kernel.++(Maintenance.steps(sessions))
      |> chronological()
      |> EpisodeTrace.Work.observations()
      |> name_repositories()

    %{
      activity:
        activity_page
        |> Map.drop([:events])
        |> Map.put(
          :more,
          next_activity_page(activity_page, Keyword.get(options, :activity_pages, 1))
        ),
      actions: operator_actions(episode, current_turn),
      case_file:
        episode
        |> CaseFile.build(turns, sessions, disclosed)
        |> CaseFile.with_admitted(Enum.map(admitted, & &1.message)),
      startup: startup,
      causality: causality,
      chapters: chapters(steps, received_at, causality),
      follow_through: Outcome.follow_through(platform_actions, publications, source),
      history: history(episode, totals, activity_page),
      metrics: metrics(episode, received_at, activity_page, totals, steps),
      next_action: next_action(episode, current_turn),
      received_at: received_at,
      response_metrics: response_metrics,
      rating: rating,
      source: source,
      state: page_state(episode, stopped),
      stats: stats(steps, activity_page, totals),
      steps: steps,
      work_plan: projected.work_plan,
      stopped: stopped
    }
  end

  # The header's state says what NEXT ACTION says: work that stopped is not
  # working, whatever the episode's own state still records.
  # Steps record a repository by its ref; each reads as owner/repo, the name
  # people know it by, even after it was removed (Andrew, 2026-09-28).
  defp name_repositories(steps) do
    if Enum.any?(steps, &repository_detail?/1) do
      names = RepositoryNames.all()

      Enum.map(steps, fn
        %{details: details} = step when is_list(details) ->
          %{step | details: Enum.map(details, &name_repository(&1, names))}

        step ->
          step
      end)
    else
      steps
    end
  end

  defp repository_detail?(%{details: details}) when is_list(details),
    do: Enum.any?(details, &(&1.label == "Repository"))

  defp repository_detail?(_step), do: false

  defp name_repository(%{label: "Repository", value: ref} = detail, names),
    do: %{detail | value: RepositoryNames.name(names, ref)}

  defp name_repository(detail, _names), do: detail

  defp page_state(%Episodes.Episode{state: :working}, %{}), do: "blocked"

  defp page_state(%Episodes.Episode{state: :waiting_for_event} = episode, _stopped) do
    if Episodes.Episode.verification_blocked?(episode), do: "blocked", else: "waiting_for_event"
  end

  defp page_state(%Episodes.Episode{state: state}, _stopped), do: to_string(state)

  # Only offer another page when one exists and the bound has not been reached.
  defp next_activity_page(%{truncated: true}, pages) when pages < 10, do: pages + 1
  defp next_activity_page(_page, _pages), do: nil

  @doc """
  The preparation cards for one message that has no request of its own:
  Participation and its queue runs, read from the same rows the Timeline
  reads, so a message that never became work explains itself the same way as
  one that did.
  """
  @spec input_preparation(Ingress.Inbox.Entry.t()) :: [map()]
  def input_preparation(%Ingress.Inbox.Entry{} = input), do: Preparation.steps([input])

  # Only a call Ryker received inside the narration on this page can join it.
  defp state_tool_calls(_episode_id, []), do: []

  defp state_tool_calls(episode_id, [oldest | _newer]) do
    StateTools.CallLog.list_for_episode(
      episode_id,
      DateTime.add(oldest.occurred_at, -1, :minute)
    )
  end

  defp sessions(episode_id) do
    episode_id
    |> Work.Session.Query.by_episode_id()
    |> Work.Session.Query.ordered_by_recent()
    |> Work.Session.Query.limit_to(50)
    |> Repo.all()
    |> Enum.reverse()
  end

  defp turns(episode_id) do
    {__MODULE__, :turns, episode_id}
    |> PageRead.memo(fn -> read_turns(episode_id, @turn_limit) end)
    |> Enum.reverse()
  end

  @doc "Reads the model cards' most recent turns, sharing the trace's frozen rows within this page."
  def recent_turns(episode_id, limit) do
    case PageRead.fetch({__MODULE__, :turns, episode_id}) do
      {:ok, turns} when limit <= @turn_limit or length(turns) < @turn_limit ->
        Enum.take(turns, limit)

      _missing_or_incomplete ->
        read_turns(episode_id, limit)
    end
  end

  defp read_turns(episode_id, limit) do
    episode_id
    |> Work.Turn.Query.by_episode_id()
    |> Work.Turn.Query.ordered_by_recent()
    |> Work.Turn.Query.limit_to(limit)
    |> Repo.all()
  end

  defp totals(episode_id, events, records, sessions, turns) do
    turn_totals =
      episode_id
      |> Work.Turn.Query.by_episode_id()
      |> Work.Turn.Query.select_usage_totals()
      |> Repo.one!()

    Map.merge(turn_totals, %{
      current_turn: List.last(turns),
      events: episode_id |> Episodes.Event.Query.by_episode_id() |> Repo.aggregate(:count),
      events_shown: length(events),
      records: episode_id |> Records.Record.Query.by_episode_id() |> Repo.aggregate(:count),
      records_shown: length(records),
      sessions: episode_id |> Work.Session.Query.by_episode_id() |> Repo.aggregate(:count),
      sessions_shown: length(sessions),
      turns_shown: length(turns)
    })
  end

  # What the timeline could not show: rows past its window, and history that
  # retention removed, which is not the same as history that was never written.
  defp history(episode, totals, activity_page) do
    windows = [
      history_window("request changes", totals.events_shown, totals.events),
      history_window("records", totals.records_shown, totals.records),
      history_window("worker sessions", totals.sessions_shown, totals.sessions),
      history_window("runs", totals.turns_shown, totals.turns),
      history_window("worker updates", activity_page.shown, activity_page.total)
    ]

    %{
      pruned_at: episode.history_pruned_at,
      truncated: Enum.any?(windows, & &1.truncated),
      windows: windows
    }
  end

  defp history_window(label, shown, total),
    do: %{label: label, shown: shown, total: total, truncated: total > shown}

  defp latest_time(steps, fallback) do
    Enum.reduce(steps, fallback, fn
      %{at: %DateTime{} = at}, %DateTime{} = latest ->
        if DateTime.compare(at, latest) == :gt, do: at, else: latest

      _step, latest ->
        latest
    end)
  end

  defp metrics(episode, received_at, activity_page, totals, steps) do
    [
      metric(
        "State",
        human(episode.state),
        next_action(episode, totals.current_turn),
        state_tone(episode.state)
      ),
      metric(
        "Elapsed",
        elapsed(received_at, latest_time(steps, episode.updated_at)),
        "first input to latest change"
      ),
      metric("Runs", totals.turns, Wording.count(totals.work_claims, "start attempt")),
      metric(
        "Repairs",
        totals.repairs,
        "candidate corrections",
        if(totals.repairs > 0, do: :warn, else: nil)
      ),
      metric(
        "Tokens",
        if(totals.measured == 0, do: "unmeasured", else: Wording.number(totals.tokens)),
        "#{totals.measured}/#{totals.turns} measured"
      ),
      metric(
        "Cost",
        if(totals.costed == 0,
          do: "unmeasured",
          else: Units.money(totals.cost)
        ),
        "#{totals.costed}/#{totals.turns} costed"
      ),
      metric(
        "Tool calls",
        activity_page.tool_calls,
        "durably narrated by Coop"
      ),
      metric("Records", totals.records, "durable state records")
    ]
  end

  defp stats(steps, activity_page, totals) do
    [
      %{label: "steps shown", value: length(steps)},
      %{label: "runs", value: totals.turns},
      %{label: "records", value: totals.records},
      %{label: "activity", value: activity_page.total}
    ]
  end

  defp stopped(
         %Episodes.Episode{state: :waiting_for_input, owner_ref: "routing-question:" <> _} =
           episode,
         _turn
       ) do
    response =
      episode.id
      |> Delivery.RoutingResponse.Query.by_input_id()
      |> Delivery.RoutingResponse.Query.ordered_by_position()
      |> Repo.all()
      |> List.first()

    clarification_stop(response)
  end

  defp stopped(%Episodes.Episode{state: :waiting_for_input}, _turn) do
    %{
      action: "Answer the question in the conversation",
      attempted: [],
      headline: "Waiting for a person",
      href: nil,
      reason: "Ryker asked a question and continues when someone answers it."
    }
  end

  defp stopped(%Episodes.Episode{state: :waiting_for_event} = episode, _turn) do
    if Episodes.Episode.verification_blocked?(episode) do
      %{
        action: nil,
        attempted: [],
        headline: "Verification blocked",
        href: nil,
        reason: "Ryker saved the working copy and the required check that could not run."
      }
    else
      event_wait_stop()
    end
  end

  defp stopped(%Episodes.Episode{state: :cancelled}, _turn) do
    %{
      action: "No action is required",
      attempted: [],
      headline: "Request stopped",
      href: nil,
      reason: "This request was stopped and will not continue. Its history stays on this page."
    }
  end

  defp stopped(_episode, %Work.Turn{status: :blocked, delivery_ref: ref}) when is_binary(ref) do
    %{
      action:
        "Check why delivery failed and look at the conversation before sending the saved reply again.",
      attempted: [],
      headline: "The reply could not be delivered",
      href: Paths.failure("delivery", ref),
      reason: "The answer is already saved, so sending it again doesn't run the model."
    }
  end

  defp stopped(episode, %Work.Turn{status: :blocked} = turn) do
    recovery = Work.Recovery.brief(turn)

    attempts =
      [
        started(turn.work_attempt_count || 0),
        turn.candidate_attempt &&
          Wording.count(turn.candidate_attempt, "answer checked", "answers checked"),
        turn.coop_turn_id && "The worker began the task",
        turn.validation_intent && "Ryker checked an answer"
      ]
      |> Enum.reject(&is_nil/1)

    %{
      action: recovery.next_step,
      attempted: attempts,
      headline: recovery.headline,
      model_output: recovery.model_output,
      delivery: recovery.delivery,
      not_started: recovery.not_started,
      href: recovery.setup_href || Paths.failure("work", episode.id),
      link_label: if(recovery.setup_href, do: "View required setup", else: "Open recovery"),
      reason: recovery.cause
    }
  end

  defp stopped(_episode, _turn), do: nil

  defp clarification_stop(%Delivery.RoutingResponse{status: :delivered} = question) do
    %{
      action: nil,
      attempted: [],
      headline: "Waiting for an answer",
      href: question_link(question),
      link_label: "Open conversation",
      reason: "The original requester can reply in the same thread to start this task."
    }
  end

  defp clarification_stop(%Delivery.RoutingResponse{status: :blocked, delivery_ref: ref}) do
    %{
      action: "Check question delivery",
      attempted: [],
      headline: "Question delivery needs attention",
      href: Paths.failure("delivery", ref),
      reason: "Ryker could not confirm whether the question reached the conversation."
    }
  end

  defp clarification_stop(_response) do
    %{
      action: "Nothing to do now",
      attempted: [],
      headline: "Sending a question",
      href: nil,
      reason: "Ryker is posting the question in the original conversation."
    }
  end

  defp question_link(%{transport: "slack"} = question) do
    case ConversationRef.parse_slack(question.conversation_ref) do
      {:ok, workspace, channel} ->
        Slack.archive_url(
          workspace,
          channel,
          question.external_receipt["message_ref"],
          question.thread_ref
        )

      :error ->
        nil
    end
  end

  defp question_link(%{transport: "control_plane", conversation_ref: "control-plane:lab:" <> id}),
    do: Paths.conversation(id)

  defp question_link(_question), do: nil

  defp started(0), do: nil
  defp started(1), do: "Started once"
  defp started(count), do: "Started #{count} times"

  @doc """
  Groups chronological entries by the conversation position each one actually
  belongs to.

  A step that carries a durable owner takes its position from that owner: a
  Turn sits at the position of the latest input it selected, wherever its
  receipts happen to land in time. Only a step with no recorded owner falls
  back to the reader's current position, and an input message still opens a
  new one. This is what keeps a Turn 1 tool result that arrives after Message 2
  filed under Turn 1 instead of being blamed on a message that did not exist
  when the work started.
  """
  def chapters(steps, started_at, causality \\ EpisodeCausality.index([], [], [])) do
    {entries, _state} =
      Enum.map_reduce(steps, {0, MapSet.new()}, &conversation_part(&1, &2, causality))

    entries
    |> Enum.chunk_by(fn {step, part, _boundary, _owner} -> {step.band, part} end)
    |> Enum.map(fn chapter_entries ->
      [{_step, conversation_turn, _boundary, _owner} | _] = chapter_entries
      chapter_steps = Enum.map(chapter_entries, &elem(&1, 0))
      starts_conversation = Enum.any?(chapter_entries, &elem(&1, 2))
      owners = chapter_entries |> Enum.map(&elem(&1, 3)) |> Enum.uniq()

      {band, title, blurb} =
        Enum.find(@chapters, fn {band, _title, _blurb} ->
          band == List.first(chapter_steps).band
        end)

      %{
        band: band,
        title:
          if(starts_conversation and conversation_turn > 1, do: "Follow-up received", else: title),
        conversation_turn: conversation_turn,
        starts_conversation: starts_conversation,
        blurb: blurb,
        owners: owners,
        turn: chapter_turn(owners, causality),
        span: chapter_span(chapter_steps, started_at),
        steps: chapter_steps
      }
    end)
  end

  # The single Work turn a chapter belongs to, or nil when it has none or several.
  defp chapter_turn(owners, causality) do
    case Enum.filter(owners, &match?({:turn, _id}, &1)) do
      [owner] -> EpisodeCausality.describe(causality, owner)
      _none_or_several -> nil
    end
  end

  defp conversation_part(step, {frontier, seen}, causality) do
    owner = Map.get(step, :owner) || :episode
    boundary = message_boundary?(step, seen)
    owner_position = EpisodeCausality.position(causality, owner)

    part =
      cond do
        boundary && owner_position -> owner_position
        boundary -> frontier + 1
        owner_position -> owner_position
        true -> frontier
      end

    seen = if boundary, do: MapSet.put(seen, step.id), else: seen

    # A late receipt keeps its older owner's position, but it must never move
    # the chronological frontier backwards. The next unowned message boundary
    # advances from the furthest message already observed.
    {{step, part, boundary, owner}, {max(frontier, part), seen}}
  end

  defp message_boundary?(%{kind: :message, band: :input, boundary: false}, _seen), do: false

  defp message_boundary?(%{kind: :message, band: :input, id: id}, seen),
    do: not MapSet.member?(seen, id)

  defp message_boundary?(_step, _seen), do: false

  defp chapter_span(steps, started_at) do
    values = steps |> Enum.map(&relative(&1.at, started_at)) |> Enum.reject(&is_nil/1)

    case values do
      [] -> nil
      [one] -> one
      many -> List.first(many) <> " → " <> List.last(many)
    end
  end

  defp chronological(steps) do
    steps
    |> Enum.with_index()
    |> Enum.sort_by(fn {item, index} -> {time_key(item.at), index} end)
    |> Enum.map(&elem(&1, 0))
  end

  defp metric(label, value, detail, tone \\ nil),
    do: %{detail: to_string(detail), label: label, tone: tone, value: to_string(value)}

  # A finished request asks how it went until someone rates the ending it has
  # now: a request that continued after a rating ends again, and that ending
  # is rated on its own. What people said, ratings included, is the Feedback
  # chapter's to show.
  defp rating_state(%Episodes.Episode{} = episode, events) do
    rated =
      Repo.exists?(Operator.EpisodeReview.Query.by_version(episode.id, episode.semantic_version))

    back = %{"back" => Paths.request(episode.id)}

    %{
      awaiting:
        episode.state in [:complete, :cancelled] and not rated and
          not closed_here?(episode, events),
      good: Paths.query(Paths.action("episode", episode.id, "rate-good"), back),
      needs_work: Paths.query(Paths.action("episode", episode.id, "rate-needs-work"), back)
    }
  end

  # An ending the person chose here, by closing the request from its timeline
  # or its chat task card, is not waiting for them to rate it; the timeline
  # asked them to the moment after. A stopped task's close settles later, so
  # it is read from the cancel itself rather than recorded when closing.
  defp closed_here?(%Episodes.Episode{state: :cancelled}, events) do
    Enum.any?(events, fn event ->
      event.kind == :episode_cancelled and
        String.starts_with?(to_string(event.payload["cancel_ref"]), [
          "control-plane:",
          "control-plane-action:"
        ])
    end)
  end

  defp closed_here?(_episode, _events), do: false

  defp operator_actions(episode, current_turn) do
    recovery =
      if current_blocked_turn?(episode, current_turn) and is_nil(current_turn.delivery_ref),
        do: Work.Recovery.brief(current_turn)

    []
    |> maybe_action(
      recovery != nil and recovery.action == :retry,
      if(recovery, do: recovery.action_label, else: "Retry work"),
      Paths.query(Paths.action("work", episode.id, "retry"), %{
        "back" => Paths.request(episode.id)
      }),
      :primary
    )
    |> maybe_action(
      resolvable?(episode, current_turn),
      "Close as no longer needed",
      Paths.action("episode", episode.id, "resolve"),
      :danger
    )
  end

  defp current_blocked_turn?(
         %Episodes.Episode{state: :working, owner_kind: :turn, owner_ref: ref},
         %Work.Turn{status: :blocked, turn_ref: ref}
       ),
       do: true

  defp current_blocked_turn?(_episode, _turn), do: false

  defp maybe_action(actions, true, label, href, tone),
    do: actions ++ [%{href: href, label: label, tone: tone}]

  defp maybe_action(actions, false, _label, _href, _tone), do: actions

  @doc "A waiting request or the currently blocked Work owner can be closed."
  @spec resolvable?(Episodes.Episode.t(), Work.Turn.t() | nil) :: boolean()
  def resolvable?(%Episodes.Episode{state: state, owner_kind: kind}, _turn)
      when state in [:waiting_for_input, :waiting_for_event] and kind in [:input, :event],
      do: true

  def resolvable?(episode, turn), do: current_blocked_turn?(episode, turn)

  defp event_wait_stop do
    %{
      action: nil,
      attempted: [],
      headline: "Waiting for an event",
      href: nil,
      reason:
        "Ryker paused this request and picks it up again when the event it waits for happens or its deadline passes."
    }
  end

  defp next_action(%Episodes.Episode{state: :waiting_for_input}, _turn), do: "operator input"

  defp next_action(%Episodes.Episode{state: :waiting_for_event} = episode, _turn) do
    if Episodes.Episode.verification_blocked?(episode),
      do: "verification blocked",
      else: "external event"
  end

  defp next_action(_episode, %Work.Turn{status: :blocked}), do: "operator recovery"
  defp next_action(%Episodes.Episode{owner_kind: :delivery}, _turn), do: "deliver result"
  defp next_action(%Episodes.Episode{state: :complete}, _turn), do: "complete"
  defp next_action(%Episodes.Episode{state: :cancelled}, _turn), do: "cancelled"
  defp next_action(_episode, nil), do: "start work"
  defp next_action(_episode, _turn), do: "continue work"
end
