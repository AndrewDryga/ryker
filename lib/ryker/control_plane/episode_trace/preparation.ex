defmodule Ryker.ControlPlane.EpisodeTrace.Preparation do
  @moduledoc """
  "Getting ready": per input, the participation decision with its recorded
  settings and standing-rule inventory, followed by the queue position; per
  Work turn, how its message joined the request, the environment the work ran
  in and what it gave the work, and the session it actually ran on.
  """
  import Ryker.ControlPlane.EpisodeTrace.Step
  alias Ryker.Behaviors
  alias Ryker.ControlPlane.{Activity, EpisodeTrace, PageRead, Paths, RepositoryNames}
  alias Ryker.ConversationRef
  alias Ryker.CoopFleet
  alias Ryker.Episodes
  alias Ryker.Ingress
  alias Ryker.InspectionRedactor
  alias Ryker.Operator
  alias Ryker.Repo
  alias Ryker.Text
  alias Ryker.Wording
  alias Ryker.Work

  @doc """
  Getting ready, per input and in the approved order: one Participation card,
  then each contiguous Input queue run. The first run begins when the input was
  saved; a later retry stays at its retained later time instead of reopening it.
  Retained sequence is the tie-break for equal event timestamps.

  Participation shows the conversation's rules from the inventory recorded when
  that input processed, or says plainly that none was recorded.
  It never reads today's rules: a rule edited since would quietly rewrite the
  old explanation.
  """
  def steps(input_rows) do
    inventories = Behaviors.rule_inventories(Enum.map(input_rows, &"ingress-input:#{&1.id}"))
    transitions = custody_transitions(input_rows)
    now = DateTime.utc_now()

    Enum.flat_map(input_rows, fn input ->
      receipt = input.engagement_receipt
      inventory = Map.get(inventories, "ingress-input:#{input.id}")
      rules = rule_inventory(inventory)
      rules = Map.put(rules, :summary, rule_summary(rules))
      participation = participation(receipt)
      engagement = engagement(receipt, input, rules)

      participation_step =
        step("participation-#{input.id}", :ready, input.inserted_at, %{
          actor: "Ryker",
          owner: {:input, input.id},
          input_id: input.id,
          participation: participation,
          engagement: engagement,
          rules: rules,
          details: [],
          stage: "Participation",
          state: engagement.result,
          summary: engagement.reason,
          title: "Participation",
          tone: engagement.tone
        })

      # An answer on Ryker's own question card joins the work that asked it with nothing to
      # decide, so it has no participation to explain (Andrew, 2026-10-01).
      queue = queue_steps(input, Map.get(transitions, input.id, []), now)

      cond do
        answer?(input) ->
          queue

        input.decision_ref == "host:github_review_request:#{input.id}" ->
          [review_request_step(input) | queue]

        true ->
          [participation_step | queue]
      end
    end)
  end

  defp review_request_step(input) do
    payload = input.content["payload"]
    number = get_in(payload, ["pull_request", "number"])
    sender = get_in(payload, ["sender", "login"]) || "A GitHub user"

    method =
      if payload["action"] == "labeled",
        do: "applied ryker:review to",
        else: "requested a review of"

    step("review-request-#{input.id}", :ready, input.inserted_at, %{
      actor: "GitHub",
      owner: {:input, input.id},
      input_id: input.id,
      stage: "GitHub review",
      title: "Pull request review requested",
      summary: "#{sender} #{method} PR ##{number}. Ryker queued the review directly.",
      details: compact_details([{"Repository", get_in(payload, ["repository", "full_name"])}])
    })
  end

  defp answer?(%{content: %{"input_request_ref" => _, "interaction_kind" => "button"}}), do: true
  defp answer?(_input), do: false

  defp custody_transitions(input_rows) do
    ids = Enum.map(input_rows, & &1.id)

    ids
    |> Ingress.InputCustodyTransition.Query.by_input_ids()
    |> Ingress.InputCustodyTransition.Query.ordered_by_input_and_sequence()
    |> Repo.all()
    |> Enum.group_by(& &1.input_id)
  end

  defp queue_steps(input, transitions, now) do
    transitions = Enum.map(transitions, &normalize_save_time(&1, input.inserted_at))
    runs = queue_runs(transitions)
    tail_index = length(runs) - 1

    # The queue hands the input to routing and takes it back on every retry,
    # so each run is filed under routing, in time order with the attempts.
    runs
    |> Enum.with_index()
    |> Enum.map(fn {run, index} ->
      previous = if index > 0, do: Enum.at(runs, index - 1)
      queue = queue_run(input, run, index, index == tail_index, now, previous)
      id = if index == 0, do: "queue-#{input.id}", else: "queue-#{input.id}-#{hd(run).sequence}"
      queue_step(input, queue, id)
    end)
  end

  # `inserted_at` is the inbox's durable save time and the ledger's first event
  # records the same fact. Keeping those equal also makes historical fixtures
  # that reposition an input preserve the invariant instead of creating a
  # fictitious multi-day queue wait.
  defp normalize_save_time(%{kind: kind} = transition, inserted_at)
       when kind in [:saved, :waiting_predecessor],
       do: %{transition | occurred_at: inserted_at}

  defp normalize_save_time(transition, _inserted_at), do: transition

  defp queue_step(input, queue, id) do
    step(id, :routing, queue.started_at, %{
      actor: "Ryker",
      owner: {:input, input.id},
      input_id: input.id,
      queue: queue,
      details: [],
      stage: "Queue",
      state: nil,
      summary: nil,
      title: "Queue",
      tone: queue.tone
    })
  end

  defp queue_runs(transitions) do
    Enum.reduce(transitions, [], &append_queue_transition/2)
  end

  defp append_queue_transition(transition, []), do: [[transition]]

  defp append_queue_transition(transition, runs) do
    if queue_run_sealed?(List.last(runs)) do
      runs ++ [[transition]]
    else
      List.update_at(runs, -1, &(&1 ++ [transition]))
    end
  end

  # A run ends when routing takes the input or automatic retries stop. An
  # operator's retry is a later moment and opens a run of its own.
  defp queue_run_sealed?(run),
    do: List.last(run).kind in [:blocked, :claimed, :reclaimed, :superseded]

  defp queue_run(input, run, index, tail?, now, previous) do
    first = hd(run)
    last = List.last(run)
    current = tail? and input.status == :pending and last.kind not in [:claimed, :reclaimed]

    qualifier = queue_qualifier(first, index, previous)

    events =
      (Enum.map(run, &queue_event/1) ++ current_queue_event(input, last, current, now))
      |> recovery_link(last, tail? and input.status == :blocked, input)
      |> reattached(qualifier)

    ended_at = if current, do: nil, else: last.occurred_at

    %{
      kind:
        if(capacity_wait?(last) and current, do: :waiting, else: queue_kind(last.kind, current)),
      qualifier: qualifier,
      current: current,
      events: events,
      started_at: first.occurred_at,
      ended_at: ended_at,
      duration_ms: nonnegative_diff(ended_at, first.occurred_at),
      tone: if(capacity_wait?(last), do: nil, else: queue_tone(last.kind))
    }
  end

  # While the input is still stopped, its last step links to the existing
  # recovery; once rearmed there is no way back to offer.
  defp recovery_link(events, %{kind: :blocked}, true, input) do
    List.update_at(
      events,
      -1,
      &%{
        &1
        | href: Paths.failure("admission", "ingress-input:#{input.id}"),
          link_label: "View recovery"
      }
    )
  end

  defp recovery_link(events, _last, _blocked?, _input), do: events

  # A wait that ran out while the worker was still answering is not a failure:
  # the same call kept running and routing picked it back up.
  defp reattached(events, "Reattached to attempt " <> _attempt) do
    Enum.map(events, fn
      %{kind: :retry_scheduled} = event ->
        %{
          event
          | label: "Waiting paused",
            reason: "The worker had not answered yet; the call kept running there."
        }

      %{kind: kind} = event when kind in [:claimed, :reclaimed] ->
        %{event | label: "Resumed", reason: "A routing worker resumed waiting for the same call."}

      event ->
        event
    end)
  end

  defp reattached(events, _qualifier), do: events

  defp queue_qualifier(_first, 0, _previous), do: nil

  defp queue_qualifier(
         %{kind: :retry_scheduled, error_code: "coop_worker_capacity_unavailable"},
         _index,
         _previous
       ),
       do: "Waiting for worker capacity"

  defp queue_qualifier(
         %{kind: :retry_scheduled, attempt: attempt, error_code: error_code},
         _index,
         previous
       )
       when attempt > 0 do
    if List.last(previous).attempt == attempt and
         error_code in ["coop_timeout", "coop_transport_timeout"],
       do: "Reattached to attempt #{attempt}",
       else: "Retry #{attempt}"
  end

  defp queue_qualifier(%{kind: :rearmed}, _index, _previous), do: "Recovery"
  defp queue_qualifier(_first, _index, _previous), do: nil

  defp queue_kind(:blocked, _current), do: :needs_attention
  defp queue_kind(:superseded, _current), do: :superseded
  defp queue_kind(:retry_scheduled, true), do: :retry
  defp queue_kind(:waiting_predecessor, true), do: :waiting
  defp queue_kind(:transcribed, true), do: :waiting
  defp queue_kind(:saved, true), do: :waiting
  defp queue_kind(:rearmed, true), do: :waiting
  defp queue_kind(kind, _current), do: kind

  defp queue_tone(:blocked), do: :bad
  defp queue_tone(:retry_scheduled), do: :warn
  defp queue_tone(_kind), do: nil

  defp capacity_wait?(%{kind: :retry_scheduled, error_code: "coop_worker_capacity_unavailable"}),
    do: true

  defp capacity_wait?(_transition), do: false

  defp queue_event(%{kind: :saved} = transition) do
    queue_event(transition, "Saved", "The input entered the routing queue.")
  end

  defp queue_event(%{kind: :waiting_predecessor} = transition) do
    queue_event(
      transition,
      "Waiting for an earlier input",
      "This conversation already had an earlier message waiting to be routed.",
      href: transition.predecessor_input_id && Paths.request(transition.predecessor_input_id),
      link_label:
        transition.predecessor_input_id &&
          "\"#{queue_blocker_text(transition)}\" · View earlier input"
    )
  end

  defp queue_event(%{kind: :transcribed, detail: nil} = transition) do
    queue_event(transition, "Transcribed", "Routing reads what the voice message says.")
  end

  defp queue_event(%{kind: :transcribed} = transition) do
    queue_event(transition, "Transcribed", "Routing reads that it is #{transition.detail}.")
  end

  defp queue_event(%{kind: :transcript_timed_out} = transition) do
    queue_event(
      transition,
      "Transcript not ready",
      "Routing stopped waiting for the words and reads that it is " <>
        "#{transition.detail || "a voice message Ryker could not transcribe"}."
    )
  end

  defp queue_event(%{kind: kind, attempt: attempt} = transition)
       when kind in [:claimed, :reclaimed] do
    reason =
      if attempt > 1,
        do: "A routing worker claimed the input for attempt #{attempt}.",
        else: "A routing worker claimed the input."

    queue_event(transition, "Picked up", reason)
  end

  defp queue_event(
         %{kind: :retry_scheduled, error_code: "coop_worker_capacity_unavailable"} = transition
       ) do
    queue_event(
      transition,
      "Waiting for worker capacity",
      "The input stays queued. Checks again automatically at #{retry_time(transition.eligible_at)}."
    )
  end

  defp queue_event(%{kind: :retry_scheduled} = transition) do
    reason =
      "Eligible to retry at #{retry_time(transition.eligible_at)}." <>
        error_reason(transition.error_code)

    queue_event(transition, "Retry scheduled", reason)
  end

  defp queue_event(%{kind: :blocked} = transition) do
    queue_event(
      transition,
      "Automatic retries stopped",
      "Routing stopped after #{Wording.count(transition.attempt, "attempt")}." <>
        stop_reason(transition)
    )
  end

  defp queue_event(%{kind: :rearmed} = transition) do
    {label, reason} = rearm_words(transition.owner_ref)
    queue_event(transition, label, reason)
  end

  defp queue_event(%{kind: :superseded} = transition) do
    queue_event(
      transition,
      "Superseded",
      "A newer revision of this message was accepted before this revision was routed."
    )
  end

  defp queue_event(transition, label, reason, options \\ []) do
    %{
      kind: transition.kind,
      label: label,
      at: transition.occurred_at,
      reason: reason,
      diagnostic: queue_diagnostic(transition),
      href: Keyword.get(options, :href),
      link_label: Keyword.get(options, :link_label)
    }
  end

  defp queue_diagnostic(%{kind: kind, error_code: code, detail: detail})
       when kind in [:retry_scheduled, :blocked] and is_binary(code) and is_binary(detail),
       do: Operator.FailureDetail.project(detail)

  defp queue_diagnostic(_transition), do: nil

  defp rearm_words(owner_ref) do
    if owner_ref == Ingress.Inbox.worker_recovery_ref() do
      {"Read again", "The worker was working again, so Ryker read the message again by itself."}
    else
      {"Rearmed", "An operator returned the input to the routing queue."}
    end
  end

  defp current_queue_event(_input, _last, false, _now), do: []

  defp current_queue_event(%{awaiting_transcript_until: %DateTime{} = until}, _last, true, now) do
    reason =
      if live_after?(until, now) do
        "Waiting for the voice message's transcript, until #{retry_time(until)} at the latest."
      else
        "The transcript was not ready in time. Ready for the next routing worker."
      end

    [%{kind: :current, label: "Current", at: nil, reason: reason, href: nil, link_label: nil}]
  end

  defp current_queue_event(input, %{kind: :retry_scheduled}, true, now) do
    reason =
      if live_after?(input.next_attempt_at, now),
        do: "Waiting until the retained retry time.",
        else: "Ready for the next routing worker."

    [%{kind: :current, label: "Current", at: nil, reason: reason, href: nil, link_label: nil}]
  end

  defp current_queue_event(_input, _last, true, _now) do
    [
      %{
        kind: :current,
        label: "Current",
        at: nil,
        reason: "Waiting for a routing worker to pick it up.",
        href: nil,
        link_label: nil
      }
    ]
  end

  defp queue_blocker_text(%Ingress.InputCustodyTransition{detail: text})
       when is_binary(text) and text != "",
       do: text

  defp queue_blocker_text(%Ingress.InputCustodyTransition{}), do: "Earlier input"

  # A reader plans around the second a retry becomes eligible, not its microsecond.
  defp retry_time(%DateTime{} = at), do: "#{at.day} #{Calendar.strftime(at, "%b, %H:%M:%S UTC")}"
  defp retry_time(value), do: timestamp_precise(value)

  # Why retrying stopped, in the words the failure explains itself with when
  # the saved detail names a cause; otherwise the recorded code.
  defp stop_reason(transition) do
    case Work.FailureCause.explain(transition.detail) do
      %{cause: cause} -> " " <> cause
      nil -> error_reason(transition.error_code)
    end
  end

  defp error_reason(nil), do: ""
  defp error_reason(code), do: " Reason: #{error_label(code)}."

  # Effective proactive/shadow values at processing time. An explicit
  # submission never consulted channel settings, and history without a receipt
  # says "not recorded" rather than reading today's configuration.
  defp participation(nil),
    do: %{
      state: :not_recorded,
      settings: [],
      summary: nil
    }

  defp participation(%{"settings" => %{} = settings}) do
    rows =
      for key <- ["proactive", "shadow"], %{} = setting <- [settings[key]] do
        %{
          label: participation_label(key),
          value: if(setting["value"] == true, do: "On", else: "Off"),
          description: participation_help(key)
        }
      end

    %{
      state: :recorded,
      settings: rows,
      summary: nil
    }
  end

  defp participation(%{"path" => _path}) do
    %{
      state: :not_applicable,
      settings: [],
      summary: "Channel settings did not apply."
    }
  end

  defp participation(_receipt), do: participation(nil)

  defp participation_label("proactive"), do: "Proactive replies"
  defp participation_label("shadow"), do: "Shadow evaluation"
  defp participation_label(other), do: to_string(other)

  defp participation_help("proactive"),
    do: "May respond without a mention, even when no standing rule matches."

  defp participation_help("shadow"),
    do: "Evaluates messages without sending replies or taking actions."

  # The receipt is authoritative evidence, but its internal result names and
  # predicate trace are not operator copy. Compile its retained path, checks,
  # Slack audience and rule inventory into one human explanation.
  defp engagement(nil, _input, _rules),
    do: %{
      state: :not_recorded,
      result: "",
      tone: nil,
      reason:
        "The participation decision and channel settings were not recorded for this message."
    }

  defp engagement(%{"result" => result} = receipt, input, rules) do
    %{
      state: :recorded,
      result: result,
      tone: if(result == "process", do: :good),
      reason: engagement_reason(receipt, input, rules)
    }
  end

  defp engagement(_receipt, input, rules), do: engagement(nil, input, rules)

  defp engagement_reason(%{"path" => "conversation_lab"}, _input, _rules),
    do: "Ryker processed this message because it was sent directly through Chat."

  defp engagement_reason(%{"path" => "slack_shortcut"}, _input, _rules),
    do: "Ryker processed this message because it was submitted through a Slack shortcut."

  defp engagement_reason(receipt, input, rules) do
    cause = engagement_cause(receipt, input, rules)

    if receipt["execution_mode"] == "shadow" or receipt["result"] == "evaluate_only" do
      shadow_reason(cause)
    else
      live_reason(cause)
    end
  end

  defp engagement_cause(receipt, input, rules) do
    receipt["checks"]
    |> List.wrap()
    |> Enum.filter(&is_map/1)
    |> Enum.find_value(:recorded, &engagement_check_cause(&1, input, rules))
  end

  defp engagement_check_cause(
         %{"check" => "direct_or_mention", "outcome" => "yes"},
         input,
         _rules
       ),
       do: direct_or_mention_cause(input.slack_audience)

  defp engagement_check_cause(
         %{"check" => "existing_episode_thread", "outcome" => "yes"},
         _input,
         _rules
       ),
       do: :existing_episode

  defp engagement_check_cause(
         %{"check" => "thread_engagement", "outcome" => outcome},
         _input,
         _rules
       ) do
    case outcome do
      "prior_mention" -> :prior_mention
      "episode" -> :existing_episode
      "quick_reply" -> :quick_reply
      _other -> nil
    end
  end

  defp engagement_check_cause(
         %{"check" => "standing_rule", "outcome" => "matched"},
         _input,
         rules
       ),
       do: matched_rule_cause(rules)

  defp engagement_check_cause(
         %{"check" => "proactive_participation", "outcome" => "on"},
         _input,
         _rules
       ),
       do: :proactive

  defp engagement_check_cause(
         %{"check" => "shadow_evaluation", "outcome" => "on"},
         _input,
         _rules
       ),
       do: :shadow

  defp engagement_check_cause(_check, _input, _rules), do: nil

  defp direct_or_mention_cause(:direct), do: :direct
  defp direct_or_mention_cause(:mention), do: :mention
  defp direct_or_mention_cause(_audience), do: :direct_or_mention

  defp matched_rule_cause(%{entries: entries}) do
    case Enum.find(entries, &(&1.verdict == "matched")) do
      %{title: title} when is_binary(title) and title != "" -> {:rule, title}
      _missing -> :rule
    end
  end

  defp live_reason(:direct), do: "Ryker processed this direct message."
  defp live_reason(:mention), do: "Ryker processed this message because it was mentioned."

  defp live_reason(:direct_or_mention),
    do: "Ryker processed this message because it was sent directly to or mentioned Ryker."

  defp live_reason(:existing_episode),
    do: "Ryker processed this message because it continued earlier work."

  defp live_reason(:prior_mention),
    do: "Ryker followed this reply because someone mentioned it earlier in the thread."

  defp live_reason(:quick_reply),
    do: "Ryker followed this reply because it had already prepared an answer in the thread."

  defp live_reason({:rule, title}) do
    "Ryker processed this message because the standing rule \"#{Text.shorten(title, 160)}\" matched."
  end

  defp live_reason(:rule),
    do: "Ryker processed this message because a standing rule matched."

  defp live_reason(:proactive) do
    "Ryker processed this message even though it was not mentioned because proactive replies were on."
  end

  defp live_reason(_cause), do: "Ryker processed this message."

  defp shadow_reason(cause) do
    reason =
      case cause do
        {:rule, title} ->
          "the standing rule \"#{Text.shorten(title, 160)}\" matched"

        _other ->
          %{
            direct: "it was a direct message",
            mention: "Ryker was mentioned",
            direct_or_mention: "Ryker was addressed directly",
            existing_episode: "it continued earlier work",
            prior_mention: "someone had mentioned Ryker earlier in the thread",
            quick_reply: "Ryker had already prepared an answer in the thread",
            rule: "a standing rule matched",
            proactive: "proactive replies were on"
          }[cause]
      end

    qualifier = if reason, do: " and it qualified because #{reason}", else: ""
    "Ryker evaluated this message without replying because Shadow evaluation was on#{qualifier}."
  end

  defp rule_inventory(nil), do: %{state: :not_recorded, entries: []}

  defp rule_inventory(inventory) do
    entries =
      inventory.entries
      |> Enum.reject(fn entry ->
        entry["verdict"] == "out_of_scope" or
          (is_binary(entry["scope_ref"]) and entry["scope_ref"] != inventory.conversation_ref)
      end)
      |> Enum.map(fn entry ->
        %{
          ref: entry["ref"],
          title: entry["title"] || "Standing rule",
          status: entry["status"],
          revision: entry["revision"],
          scope_ref: entry["scope_ref"],
          verdict: entry["verdict"],
          reason: InspectionRedactor.artifact(entry["reason"] || "", max_bytes: 400).text,
          criteria: entry["criteria"],
          evidence: entry["evidence"]
        }
      end)
      |> Enum.sort_by(&{&1.verdict != "matched", &1.title})

    %{
      state: :recorded,
      recorded_at: inventory.recorded_at,
      rule_count: length(entries),
      matched_count: Enum.count(entries, &(&1.verdict == "matched")),
      entries: entries
    }
  end

  defp rule_summary(%{state: :not_recorded}),
    do: "Standing-rule history was not recorded for this message."

  defp rule_summary(%{rule_count: 0}),
    do: "No standing rules for this channel."

  defp rule_summary(%{rule_count: total, matched_count: matched}),
    do: "#{Wording.count(total, "rule")} · #{matched} matched"

  @doc """
  One Work setup card per Work turn, before its briefing: whether the message
  that started the run began the request or was added to it, the environment
  the work ran in and why, what that environment gave the work (each
  repository with whether the run could change it, and its Emisar account),
  and the session the run used. A pinned episode that no turn has claimed yet
  gets one card on its session row, which proves configuration was selected
  and nothing more.

  `origin` holds the episode, its inputs by every reference a run can carry
  for them, and its first input, whose source decided the environment.
  """
  def setup_steps(sessions, turns, origin) do
    work_sessions = Enum.filter(sessions, &(&1.execution_kind == :work))

    if turns == [] and work_sessions == [],
      do: [],
      else: setup_cards(work_sessions, turns, setup_context(origin, turns))
  end

  defp setup_cards(work_sessions, turns, context) do
    sessions_by_id = Map.new(work_sessions, &{&1.id, &1})
    placements = placements(work_sessions)
    now = DateTime.utc_now()

    turn_cards =
      turns
      |> Enum.with_index(1)
      |> Enum.map(fn {turn, ordinal} ->
        session = Map.get(sessions_by_id, turn.session_id)

        earlier =
          Enum.filter(turns, fn other ->
            other.session_id == turn.session_id and other.id != turn.id and
              DateTime.compare(other.inserted_at, turn.inserted_at) == :lt
          end)

        setup =
          work_setup(
            turn,
            ordinal,
            session,
            earlier,
            Map.get(placements, turn.session_id),
            now,
            context
          )

        step("setup-#{turn.id}", :ready, turn.inserted_at, %{
          actor: "Ryker",
          owner: {:turn, turn.id},
          setup: setup,
          details: [],
          stage: "Work setup",
          state: setup.label,
          summary: setup.summary,
          title: "Work setup",
          tone: setup.tone
        })
      end)

    session_cards =
      if turns == [] do
        Enum.map(work_sessions, fn session ->
          setup = selected_setup(session, context)

          step("setup-#{session.id}", :ready, session.inserted_at, %{
            actor: "Ryker",
            setup: setup,
            details: [],
            stage: "Work setup",
            state: setup.label,
            summary: setup.summary,
            title: "Work setup",
            tone: nil
          })
        end)
      else
        []
      end

    turn_cards ++ session_cards
  end

  defp placements([]), do: %{}

  defp placements(sessions) do
    ids = Enum.map(sessions, & &1.id)

    ids
    |> CoopFleet.Placement.Query.by_session_ids()
    |> CoopFleet.Placement.Query.ordered_by_session_and_generation_desc()
    |> Repo.all()
    |> Enum.uniq_by(& &1.session_id)
    |> Map.new(&{&1.session_id, &1})
  end

  # What a reader can use, in the order they ask it: did this message start
  # the request or join it, where did the work run and why, what did that
  # give it, and did the model start fresh or keep the earlier round. The
  # worker and its execution policy are the same on every card of a
  # one-worker install, so they are named only when setup failed and they
  # are part of the explanation.
  defp work_setup(turn, ordinal, session, earlier_turns, placement, now, context) do
    # Admission names each run after the input that started it.
    input = Map.get(context.inputs, turn.turn_ref)
    edited? = match?(%Ingress.Inbox.Entry{event_kind: :edit}, input)
    outcome = setup_outcome(turn, session, now)
    session_state = session_state(session, earlier_turns, edited?, outcome.kind)
    repositories = repositories(turn, session)

    Map.merge(outcome, %{
      ordinal: ordinal,
      rows:
        compact_details([
          {"Request", request_words(input, context.linked)},
          {"Environment", environment_words(session, context)},
          {repositories_label(repositories), repositories_words(repositories, context.names)},
          {"Emisar", emisar_words(session, context.names)},
          {"Session", session_state.detail},
          {"Processing attempts", processing_attempts(turn, outcome.kind)},
          {"Current step", outcome.current_step}
        ])
        |> repository_links(repositories, context.names, session),
      diagnostics: setup_diagnostics(outcome.kind, turn, session, placement)
    })
  end

  # Ready needs evidence that preparation completed, which is a bound remote
  # turn: Coop accepts a turn only into a prepared session. A live lease with
  # no bound session is preparation in progress at the one step the rows
  # record. Anything else is "selected", with its outcome unrecorded rather
  # than guessed from today's worker health.
  defp setup_outcome(turn, session, now) do
    {kind, label, summary, tone, current_step} = outcome_of(turn, session, now)

    %{
      kind: kind,
      label: label,
      summary: summary,
      tone: tone,
      current_step: current_step
    }
  end

  defp outcome_of(%Work.Turn{status: :blocked, coop_turn_id: nil} = turn, _session, _now),
    do: {:blocked, "Blocked", setup_failure(turn), :bad, nil}

  # A replacement describes its own saved reason, if it has one.
  defp outcome_of(
         %Work.Turn{status: :superseded, coop_turn_id: nil, remote_queued_at: nil},
         _session,
         _now
       ) do
    {:replaced, "Replaced", "A newer run took its place before a worker started this one.", nil,
     nil}
  end

  defp outcome_of(turn, session, now) do
    cond do
      is_binary(turn.coop_turn_id) or not is_nil(turn.remote_queued_at) ->
        {:ready, "Ready", nil, :good, nil}

      turn.status == :pending and is_binary(turn.lease_ref) and
          live_after?(turn.lease_expires_at, now) ->
        {:preparing, "Preparing", nil, nil, preparing_step(session, turn)}

      true ->
        {:selected, "Setup selected", "Preparation outcome not recorded.", nil, nil}
    end
  end

  defp setup_diagnostics(
         _kind,
         %{cancellation_intent: %{"action" => "transfer", "reason" => detail}},
         _,
         _
       )
       when is_binary(detail),
       do: compact_details([{"Recorded cause of retry", Operator.FailureDetail.project(detail)}])

  defp setup_diagnostics(
         _kind,
         %{
           cancellation_intent: %{"action" => "transfer", "transfer_ref" => ref, "reason" => nil}
         },
         _session,
         _placement
       )
       when is_binary(ref) do
    if String.starts_with?(ref, ["transfer:rerun:", "transfer:wait-state-changed:"]),
      do: compact_details([{"Cause of retry", "Not recorded"}]),
      else: []
  end

  defp setup_diagnostics(_kind, %Work.Turn{status: :blocked} = turn, session, placement) do
    compact_details([
      {"Worker", session && setup_worker(session, placement)},
      {"Execution policy", session && session.policy},
      {"Run ID", turn.turn_ref, identifier: true},
      {"Session ID", session && session.id, identifier: true},
      {"Remote session", session && session.coop_session_id, identifier: true},
      {"Worker run", turn.coop_turn_id, identifier: true},
      {"Recorded cause", Operator.FailureDetail.project(turn.last_error_detail)}
    ])
  end

  defp setup_diagnostics(_kind, _turn, _session, _placement), do: []

  # Custody increments this on a claim, including recovery of the same remote
  # turn. It is not evidence that the model was submitted again.
  defp processing_attempts(%Work.Turn{work_attempt_count: count}, kind)
       when is_integer(count) and count > 0 and (count > 1 or kind == :blocked),
       do: "#{Wording.count(count, "host attempt")} · not model calls"

  defp processing_attempts(_turn, _kind), do: nil

  defp selected_setup(session, context) do
    repositories = repositories(nil, session)

    %{
      kind: :selected,
      label: "Setup selected",
      summary: "Waiting for a worker to pick it up. Preparation has not started.",
      tone: nil,
      ordinal: nil,
      current_step: nil,
      rows:
        compact_details([
          {"Environment", environment_words(session, context)},
          {repositories_label(repositories), repositories_words(repositories, context.names)},
          {"Emisar", emisar_words(session, context.names)},
          {"Session", "Not created yet"}
        ]),
      diagnostics: []
    }
  end

  # New, reused or replaced is read from generations and earlier turns on the
  # same row. The rotation reason is not retained anywhere: a replacement for
  # a run an edited message started was made for the edit, which made the old
  # session's history stale; any other says the reason was not recorded rather
  # than borrowing today's session state.
  defp session_state(nil, _earlier_turns, _edited?, _kind),
    do: %{detail: "Not recorded"}

  # Missing local linkage proves neither creation nor absence: delayed creates
  # have succeeded after a run stopped (2026-10-11). It cannot claim the model
  # kept an earlier round either; no remote session is linked to this run.
  defp session_state(%Work.Session{coop_session_id: nil}, _earlier_turns, _edited?, kind)
       when kind in [:blocked, :replaced],
       do: %{detail: "Unknown · no worker session is linked to this run"}

  defp session_state(session, earlier_turns, edited?, _kind) do
    cond do
      earlier_turns != [] ->
        %{detail: "Continued · the model still has what it saw in the previous round"}

      (session.generation > 1 or session.create_generation > 1) and edited? ->
        %{detail: "New, replacing the earlier session because a message was edited"}

      session.generation > 1 or session.create_generation > 1 ->
        %{detail: "New, replacing an earlier session · the reason was not recorded"}

      true ->
        %{detail: "New · the model starts with only this briefing"}
    end
  end

  # The cause the saved error names, in the words the recovery brief uses for
  # it, else what its code means in one sentence. A missing per-worker
  # breakdown stays missing: "no eligible capacity" is not "every worker was
  # busy", and the rows cannot say which it was.
  defp setup_failure(%Work.Turn{last_error_detail: detail, last_error_code: code}) do
    case Work.FailureCause.explain(detail) do
      %{cause: cause} -> cause
      nil -> code_failure(code)
    end
  end

  defp code_failure("coop_worker_capacity_unavailable"),
    do: "No eligible worker with available capacity was found."

  defp code_failure(code) when code in ~w(coop_unavailable coop_transport_error),
    do: "The worker connection failed before the session was ready."

  defp code_failure(nil), do: "Preparation stopped; the recorded error has no code."
  defp code_failure(code), do: "Preparation stopped: " <> error_label(code) <> "."

  # The repository-backed task this session was pinned for, when there is one.
  # A pinned task is a binding, not proof of a Coop task timeline.

  defp setup_worker(_session, %CoopFleet.Placement{worker_id: worker}) when is_binary(worker),
    do: worker

  defp setup_worker(%Work.Session{coop_session_id: id}, nil) when is_binary(id), do: "Local Coop"
  defp setup_worker(_session, _placement), do: nil

  defp preparing_step(%Work.Session{coop_session_id: nil}, _turn), do: "Creating worker session"
  defp preparing_step(_session, %Work.Turn{submission: nil}), do: "Preparing the briefing"
  defp preparing_step(_session, _turn), do: "Submitting the frozen briefing"

  # What the cards share: the names people know environments, repositories
  # and Emisar accounts by, why the work ran in its environment, and the
  # earlier request routing linked a new one to, looked up only when a run's
  # message was linked. The refs are the recorded history; only their display
  # names are read from today's settings.
  defp setup_context(%{episode: episode, inputs: inputs, first_input: first_input}, turns) do
    linked? = Enum.any?(turns, &linked_input?(Map.get(inputs, &1.turn_ref)))

    %{
      inputs: inputs,
      linked: if(linked?, do: linked_request(episode)),
      names: setup_names(),
      reason: environment_reason(episode, first_input)
    }
  end

  defp linked_input?(%Ingress.Inbox.Entry{decision_document: %{"relation" => "history_only"}}),
    do: true

  defp linked_input?(_input), do: false

  defp setup_names do
    repositories = RepositoryNames.all()

    case PageRead.fetch_settings() do
      {:ok, snapshot} ->
        %{
          emisar: Map.new(snapshot.emisar_connections, &{&1.ref, &1.display_name}),
          environments: Map.new(snapshot.environments, &{&1.ref, &1.display_name}),
          repositories: repositories
        }

      {:error, _not_initialized} ->
        %{emisar: %{}, environments: %{}, repositories: repositories}
    end
  end

  defp linked_request(%Episodes.Episode{linked_episode_id: nil}), do: nil

  defp linked_request(%Episodes.Episode{linked_episode_id: id}) do
    key =
      id |> Episodes.Episode.Query.by_id() |> Episodes.Episode.Query.select_keys() |> Repo.fetch()

    case key do
      {:error, :not_found} -> nil
      {:ok, key} -> get_in(Activity.request_titles([key]), [key, :title])
    end
  end

  # Whether the message that started this run began the request or was added
  # to it, as routing decided for that message. A run no message started, a
  # retry or an automation's run, says nothing here.
  defp request_words(%Ingress.Inbox.Entry{decision_document: %{} = decision}, linked) do
    case {decision["action"], decision["relation"]} do
      {"continue_episode", _relation} ->
        "Continued · routing added this message to the work already under way"

      {_action, "same_work"} ->
        "Continued · routing added this message to the work already under way"

      {action, "history_only"} when action in ["start_episode", "reply"] ->
        "New · this message started it, with #{linked_words(linked)} linked as background"

      {action, _relation} when action in ["start_episode", "reply"] ->
        "New · this message started it"

      _other ->
        nil
    end
  end

  defp request_words(_input, _linked), do: nil

  defp linked_words(nil), do: "earlier work"
  defp linked_words(title), do: "\"#{Text.shorten(title, 160)}\""

  # Why the work ran in its environment, read from where the request came
  # from the way the runtime chose it: an incident room works in the
  # environment it was opened with, a Slack channel in its own, a direct
  # message (which has no setting of its own) in the default, a Chat
  # conversation in its own, a GitHub event in the environment that holds its
  # repository and a webhook in its source's. Where the request came from is
  # fixed history; which environment that pointed to is the session's own
  # record, never today's channel setting.
  defp environment_reason(episode, first_input) do
    if incident_room?(episode), do: :incident_room, else: input_reason(first_input)
  end

  defp input_reason(%Ingress.Inbox.Entry{
         source_kind: "slack",
         destination_conversation_ref: ref
       }),
       do: if(direct_message?(ref), do: :default, else: :channel)

  defp input_reason(%Ingress.Inbox.Entry{source_kind: "control_plane"}), do: :chat
  defp input_reason(%Ingress.Inbox.Entry{source_kind: "github"}), do: :github
  defp input_reason(%Ingress.Inbox.Entry{source_kind: "webhook"}), do: :webhook
  defp input_reason(_input), do: nil

  defp direct_message?(ref) when is_binary(ref) do
    match?({_workspace, "D" <> _channel}, slack_channel(ref))
  end

  defp direct_message?(_ref), do: false

  # The room's own investigation, or a request that began in the room's channel.
  defp incident_room?(%Episodes.Episode{id: id, destination_conversation_ref: ref}),
    do: Repo.exists?(EpisodeTrace.Query.incident_rooms(id, slack_channel(ref)))

  defp slack_channel("slack:" <> _rest = scope) do
    case ConversationRef.parse_slack(scope) do
      {:ok, workspace, channel} -> {workspace, channel}
      :error -> nil
    end
  end

  defp slack_channel(_ref), do: nil

  defp environment_words(nil, _context), do: nil

  defp environment_words(%Work.Session{environment_ref: nil}, _context),
    do: "None · the work ran outside any environment"

  defp environment_words(%Work.Session{environment_ref: ref}, context) do
    name = Map.get(context.names.environments, ref, ref)

    case reason_words(context.reason) do
      nil -> name
      words -> "#{name} · #{words}"
    end
  end

  defp reason_words(:channel), do: "this channel's environment"

  defp reason_words(:default),
    do: "the default environment, since a direct message has none of its own"

  defp reason_words(:incident_room), do: "the environment the incident room was opened with"
  defp reason_words(:chat), do: "this Chat conversation's environment"
  defp reason_words(:github), do: "the environment that holds this repository"
  defp reason_words(:webhook), do: "this webhook source's environment"
  defp reason_words(nil), do: nil

  # Each repository the work had and whether the run could change it, from
  # the workspace Coop reported when the briefing was frozen. Before that the
  # pinned set says which repositories there are, with every one beside the
  # working copy read-only. A session without a repository still gets Coop's
  # empty scratch workspace, named "primary"; that is not a repository.
  defp repositories(_turn, nil), do: nil
  defp repositories(_turn, %Work.Session{repository_ref: nil}), do: []

  defp repositories(%Work.Turn{operational_pruned_at: nil, submission: %{} = submission}, session) do
    case get_in(submission, ["context", "workspace"]) do
      %{"primary" => %{} = primary} = workspace ->
        companions =
          for %{"name" => name} = companion when is_binary(name) <-
                List.wrap(workspace["companions"]),
              do: %{ref: name, access: access(companion)}

        [%{ref: session.repository_ref, access: access(primary)} | companions]

      _absent ->
        pinned_repositories(session)
    end
  end

  defp repositories(_turn, session), do: pinned_repositories(session)

  defp pinned_repositories(%Work.Session{
         repository_context: %{
           "primary_repository" => primary,
           "read_only_repositories" => read_only
         }
       })
       when is_binary(primary) and is_list(read_only),
       do: [%{ref: primary, access: nil} | Enum.map(read_only, &%{ref: &1, access: :read})]

  defp pinned_repositories(%Work.Session{repository_ref: ref}), do: [%{ref: ref, access: nil}]

  defp access(%{"read_only" => true}), do: :read
  defp access(%{"read_only" => false}), do: :change
  defp access(_repository), do: nil

  defp repositories_label([_one]), do: "Repository"
  defp repositories_label(_repositories), do: "Repositories"

  defp repositories_words(nil, _names), do: nil
  defp repositories_words([], _names), do: "None"

  defp repositories_words(repositories, names) do
    Enum.map_join(repositories, ", ", fn %{ref: ref, access: access} ->
      name = Map.get(names.repositories, ref, ref)

      case access do
        :change -> "#{name} (can change it)"
        :read -> "#{name} (read only)"
        nil -> name
      end
    end)
  end

  defp repository_links(rows, repositories, names, session)
       when is_list(repositories) and repositories != [] do
    links =
      Enum.map(repositories, &repository_link(&1, names, session))

    Enum.map(rows, fn fact ->
      if fact.label in ["Repository", "Repositories"],
        do: Map.put(fact, :links, links),
        else: fact
    end)
  end

  defp repository_links(rows, _repositories, _names, _session), do: rows

  defp repository_link(%{ref: ref, access: access}, names, session) do
    source = frozen_source(session.worker_job_document, ref)
    remote = source && source["github_repository"]
    branch = source && source_branch(source["binding"])
    label = remote || Map.get(names.repositories, ref, ref)

    %{
      label: label <> if(branch, do: ":" <> branch, else: ""),
      href: repository_href(remote, branch),
      note: repository_access(access)
    }
  end

  # Navigation must retain the job's identity, not follow a later configuration
  # edit to a different repository. Missing frozen provenance stays unlinked.
  defp frozen_source(%{} = job, ref) do
    companions = for %{"source" => source} <- List.wrap(job["companions"]), do: source

    Enum.find([job["source"] | companions], fn
      %{"repository_ref" => ^ref, "github_repository" => slug} ->
        CoopFleet.JobSpec.github_repository?(slug)

      _ ->
        false
    end)
  end

  defp frozen_source(_job, _ref), do: nil

  defp repository_href(nil, _branch), do: nil
  defp repository_href(remote, nil), do: "https://github.com/" <> remote

  defp repository_href(remote, branch),
    do: "https://github.com/" <> remote <> "/tree/" <> URI.encode(branch, &URI.char_unreserved?/1)

  defp repository_access(:change), do: "can change it"
  defp repository_access(:read), do: "read only"
  defp repository_access(nil), do: nil

  defp source_branch(%{"selected_ref" => "refs/heads/" <> name}), do: name
  defp source_branch(_source), do: nil

  defp emisar_words(%Work.Session{emisar_connection_ref: ref}, names) when is_binary(ref),
    do: Map.get(names.emisar, ref, ref)

  defp emisar_words(_session, _names), do: nil
end
