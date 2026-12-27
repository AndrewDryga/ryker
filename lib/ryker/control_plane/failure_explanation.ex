defmodule Ryker.ControlPlane.FailureExplanation do
  @moduledoc """
  What one failure means, in the words every surface uses for it.

  The Failures list, a failure's own page and the confirmation page of its
  recovery action all describe the same stopped operation. They read this
  module, so a button, the sentence under it and the page that confirms it
  cannot disagree about what the action does or whether it will work.

  Every explanation answers, in order: what stopped, who it affects, what
  Ryker already tried and why it stopped trying on its own, what each option
  does, and whether a retry should work right now. The last answer comes from
  facts the projection read cheaply (is the worker that holds a session
  reporting with the saved job's required capabilities, is Ryker back in the
  channel, was Slack reconnected since), and says what it depends on when
  those facts cannot settle it.

  Outlooks:

    * `:ready`: what stopped it has cleared; a retry should work.
    * `:unknown`: a person has to judge; the text says what a retry depends on.
    * `:fix_first`: a retry fails until something a person can change changes;
      the row offers that change, not the retry.
    * `:stuck`: a retry fails and nothing on this page can change that; the
      page says so plainly instead of offering a button.
    * `:automatic`: Ryker is still retrying on its own.

  Raw error bodies never appear here: they may carry provider bodies, source
  text or credentials. An error Ryker has no words for is shown by its saved
  code, and the allowlisted protocol facts (what Slack said, the worker's HTTP
  status) are listed under What happened (`details/1`).
  """
  alias Ryker.ControlPlane.FailureProjection
  alias Ryker.ControlPlane.LearningActivity
  alias Ryker.ControlPlane.Paths
  alias Ryker.ControlPlane.ShortTime
  alias Ryker.Slack
  alias Ryker.UTCDateTime
  alias Ryker.Wording

  @type outlook :: :ready | :unknown | :fix_first | :stuck | :automatic

  @slack_settings "/integrations/slack"
  @github_settings "/integrations/github"
  @emisar_settings "/integrations/emisar"
  @workers "/working-copies"
  @worker_requests %{
    "api_request" => "Call the worker",
    "cancel_turn" => "Cancel the model turn",
    "checkpoint_workspace" => "Save the working copy",
    "close_session" => "Close the working session",
    "create_session" => "Create a working session",
    "discard_session" => "Clean up the working session",
    "ensure_workspace" => "Set up the working copy",
    "fence_operation" => "Check whether a request ran",
    "get_checkpoint_bundle" => "Read the saved working copy",
    "get_changes" => "Read working-copy changes",
    "get_changes_page" => "Read working-copy changes",
    "get_output_artifact" => "Read the model's saved output",
    "get_review" => "Read the saved review",
    "get_review_gate_output" => "Read review check output",
    "get_session" => "Read the working session",
    "get_session_evidence" => "Read working-session evidence",
    "get_turn" => "Read the model turn",
    "plan_discard" => "Plan working-copy cleanup",
    "prepare_session" => "Prepare the working session",
    "reconcile_operation" => "Check the worker operation",
    "run_review" => "Review the working copy",
    "submit_turn" => "Start a model turn",
    "validate_candidate" => "Validate the model's answer"
  }

  @doc "The explanation of one failure row, read at `now`."
  @spec explain(map(), DateTime.t()) :: map()
  def explain(row, now \\ DateTime.utc_now()) do
    story = story(row, now)
    retry = retry_option(row, story)
    fix = story[:fix]
    level = story.outlook

    %{
      title: story.title,
      lede: story.lede,
      impact: story.impact,
      outlook: level,
      state: state(level, story),
      summary: story.summary,
      happened: Enum.reject(story.happened, &is_nil/1),
      cause: cause_lines(story[:cause]),
      affects: story.affects,
      tried: story.tried,
      options_lede: options_lede(level),
      options:
        [
          retry,
          fix && fix_option(fix, level),
          story[:alternative],
          leave_option(row, story, level)
        ]
        |> Enum.reject(&is_nil/1)
        |> Enum.sort_by(&if(&1[:recommended], do: 0, else: 1)),
      next: next(level, retry, fix, story)
    }
  end

  @doc """
  The confirmation page's question and sentence for `action` on this row, in
  the same words the row and the failure's page use for it: what the step
  does, then whether it should work now.
  """
  @spec confirmation(map(), String.t()) :: {:ok, String.t(), String.t()} | :error
  def confirmation(%{action: action} = row, action_name)
      when action in [:rearm, :retry] and is_binary(action_name) do
    if Atom.to_string(action) == action_name do
      story = story(row, DateTime.utc_now())
      {:ok, story.retry.question, story.retry.effect <> " " <> story.outlook_note}
    else
      :error
    end
  end

  def confirmation(_row, _action), do: :error

  @doc "The failure's own page."
  @spec path(map()) :: String.t()
  def path(row), do: Paths.failure(row.kind, address(row))

  @doc "Where the recovery action's confirmation lives, when the failure has one."
  @spec action_path(map()) :: String.t() | nil
  def action_path(%{action: action} = row) when action in [:rearm, :retry],
    do: Paths.action(row.kind, address(row), Atom.to_string(action))

  def action_path(_row), do: nil

  # A request's failure is addressed by the request's id, like its page.
  defp address(%{kind: kind, episode_id: id}) when kind in ~w(work stopping) and is_binary(id),
    do: id

  defp address(row), do: row.ref

  @doc "The request the failure belongs to: a link when it has one, words when it has none."
  @spec request(map()) :: %{text: String.t(), href: String.t()} | %{text: String.t()} | nil
  def request(%{execution_kind: :learning}), do: %{text: "Background learning"}

  def request(%{execution_kind: :improvement}),
    do: %{text: "Self-analysis", href: "/feedback/fix"}

  def request(%{episode_id: id} = row) when is_binary(id),
    do: %{text: Map.get(row, :request_title) || "Open the request", href: Paths.request(id)}

  def request(%{kind: "admission", ref: ref}),
    do: %{text: "The message", href: Paths.request(ref)}

  def request(_row), do: nil

  @doc "Where it happened, in words: a channel name, a direct conversation, GitHub."
  @spec place(map()) :: String.t() | nil
  def place(row) do
    case Map.get(row, :destination) do
      "slack:" <> _ = destination ->
        destination |> String.split(" / ", parts: 2) |> hd() |> Slack.Names.destination()

      "control_plane:" <> _ ->
        "Direct conversation"

      "control-plane:" <> _ ->
        "Direct conversation"

      "github:" <> _ ->
        "GitHub"

      "webhook:" <> _ ->
        "Webhook"

      _other ->
        nil
    end
  end

  @doc ~s("1 attempt", "3 attempts", or nothing when Ryker never tried.)
  @spec attempts(map()) :: String.t() | nil
  def attempts(row) do
    case Map.get(row, :attempt_count, 0) do
      count when is_integer(count) and count > 0 -> Wording.count(count, "attempt")
      _none -> nil
    end
  end

  @doc ~s(How long ago, short: "10 h", "3 d", "under a minute".)
  @spec age(DateTime.t() | NaiveDateTime.t(), DateTime.t()) :: String.t()
  def age(at, now) do
    seconds = max(DateTime.diff(now, UTCDateTime.to_utc(at), :second), 0)

    cond do
      seconds < 60 -> "under a minute"
      seconds < 3_600 -> "#{div(seconds, 60)} min"
      seconds < 86_400 -> "#{div(seconds, 3_600)} h"
      true -> "#{div(seconds, 86_400)} d"
    end
  end

  @doc """
  What the failure's own sources said and who was involved, for its page's
  What happened: Slack's answer, the worker's, the step it stopped at, how the
  worker stands now and who pressed the button. Its codes, references and
  digests are on no page (Andrew, 2026-10-03: ""Technical details" can be
  dropped?").
  """
  @spec details(map()) :: [map()]
  def details(row) do
    [
      fact("Slack said", row[:provider_error]),
      fact("Worker response", http_status(row[:diagnosis])),
      fact("Worker said", row[:worker_condition]),
      fact("Latest failed worker request", @worker_requests[row[:last_failed_worker_request]]),
      fact("Stopped at", stopped_step(row)),
      fact("Worker now", worker_now(Map.get(row, :worker))),
      person("Pressed by", row[:pressed_by])
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp person(_label, nil), do: nil
  defp person(label, person), do: %{label: label, value: person, presentation: :person}

  defp fact(_label, nil), do: nil
  defp fact(label, value), do: %{label: label, value: value}

  defp http_status(%{http_status: status, code: code}) when is_binary(code),
    do: "HTTP #{status} (#{words(code)})"

  defp http_status(%{http_status: status}), do: "HTTP #{status}"
  defp http_status(_diagnosis), do: nil

  # An error Ryker has no words for, as it was saved: a closed code, never a
  # provider's body, and the one thing to look up or report (Andrew,
  # 2026-10-03: "doesn't tell what was the issue, show an error").
  defp saved_error(code) when is_binary(code) do
    if Regex.match?(~r/\A[a-z0-9_.:-]{1,128}\z/, code),
      do: " The saved error is \"#{code}\".",
      else: ""
  end

  defp saved_error(_code), do: ""

  defp stopped_step(%{setup_step: step}) when not is_nil(step),
    do: Wording.capitalize(setup_step(step))

  defp stopped_step(_row), do: nil

  @doc "The cleanup steps and how far this cleanup got, for What happened."
  @spec cleanup_steps(map()) :: [map()]
  def cleanup_steps(%{kind: "retention", cleanup_phase: phase} = row) when not is_nil(phase) do
    [
      step("Close the worker session", :close_pending, phase, not is_nil(row[:closed_at])),
      step(
        "Check which files are safe to remove",
        :plan_pending,
        phase,
        phase == :discard_pending or not is_nil(row[:discarded_at])
      ),
      step("Remove the files", :discard_pending, phase, not is_nil(row[:discarded_at]))
    ]
  end

  def cleanup_steps(_row), do: []

  defp step(label, _stage, _phase, true), do: %{label: label, state: "done", status: "Done"}

  defp step(label, phase, phase, false),
    do: %{label: label, state: "stopped", status: "Stopped here"}

  defp step(label, _stage, _phase, false),
    do: %{label: label, state: "pending", status: "Not reached"}

  defp kind_name("admission"), do: "Reading a message"
  defp kind_name("delivery"), do: "Delivery"
  defp kind_name("emisar"), do: "Approval watch"
  defp kind_name("learning"), do: "Learning"
  defp kind_name("publication"), do: "Pull request"
  defp kind_name("retention"), do: "Cleanup"
  defp kind_name("slack_incident"), do: "Incident room setup"
  defp kind_name("slack_interaction"), do: "Slack message update"
  defp kind_name("slack_task_card"), do: "Task card update"
  defp kind_name("slack_thread_status"), do: "Thread status"
  defp kind_name("stopping"), do: "Stopping a task"
  defp kind_name("work"), do: "Task"
  defp kind_name(kind), do: Wording.label(kind)

  # ---------------------------------------------------------------------------
  # Options

  defp retry_option(%{action: action} = row, %{retry: retry} = story)
       when action in [:rearm, :retry] do
    %{
      label: retry.label,
      path: action_path(row),
      effect: retry.effect,
      outlook: retry_state(story.outlook),
      note: story.outlook_note,
      recommended: story.outlook in [:ready, :unknown]
    }
  end

  defp retry_option(_row, _story), do: nil

  defp fix_option(fix, level) do
    %{
      label: fix.label,
      href: fix[:href],
      link: fix[:link],
      effect: fix.effect,
      recommended: level in [:fix_first, :stuck] or fix[:person] == true
    }
  end

  # Leaving it is the recommendation only when nothing else can help, and it is
  # a step of its own (`leave_path/1`). One already left has nothing to leave.
  defp leave_option(%{left_at: %DateTime{}}, _story, _level), do: nil

  defp leave_option(%{kind: "work", episode_id: id} = row, _story, _level) when is_binary(id) do
    %{
      label: "Close as no longer needed",
      path: leave_path(row),
      effect:
        "Ryker ends this request and keeps its history. The request cannot be reopened. Any finished answer still awaiting delivery stays unsent.",
      recommended: false
    }
  end

  defp leave_option(row, story, level),
    do: %{
      label: "Leave it",
      path: leave_path(row),
      effect: story.if_left,
      recommended: level == :automatic or (level == :stuck and is_nil(story[:fix]))
    }

  # Where leaving a failure as it is lives. A failure that ends where it lives
  # ends there: a learning batch is dropped, an incident room closed, a stopped
  # request closed. Any other is left on Failures itself, which stops listing it
  # until it changes again (Andrew, 2026-10-03: "how do I hide the alert if I
  # want to leave it and not be annoyed by having a failure pending forever?").
  @spec leave_path(map()) :: String.t() | nil
  defp leave_path(%{kind: "learning", ref: batch_id}) when is_binary(batch_id),
    do: Paths.action("learning", batch_id, "drop")

  defp leave_path(%{kind: "slack_incident", ref: ref}) when is_binary(ref),
    do: Paths.action("slack_incident", ref, "close")

  defp leave_path(%{kind: "work", episode_id: id}) when is_binary(id),
    do: Paths.action("episode", id, "resolve")

  defp leave_path(%{kind: "stopping", episode_id: id}) when is_binary(id),
    do: Paths.action("stopping", id, "leave")

  # A request's failure is addressed by its request's id; without one there is
  # nowhere to leave it.
  defp leave_path(%{kind: kind}) when kind in ~w(work stopping), do: nil

  defp leave_path(%{kind: kind, ref: ref} = row) when is_binary(kind) and is_binary(ref),
    do: Paths.action(kind, address(row), "leave")

  defp leave_path(_row), do: nil

  @doc "The question Leave it asks for a failure Failures itself leaves, and what it says."
  @spec leave_confirmation(map()) :: {:ok, String.t(), String.t()}
  def leave_confirmation(row) do
    story = story(row, DateTime.utc_now())

    {:ok, "Leave this as it is?",
     story.if_left <> " It stops appearing on Failures until it changes again."}
  end

  # Why it stopped: the cause in a sentence, then what the saved detail adds.
  defp cause_lines(nil), do: []

  defp cause_lines(cause),
    do: [cause[:short], cause[:long]] |> Enum.reject(&is_nil/1) |> Enum.uniq()

  defp options_lede(:ready), do: "What stopped it has cleared, so a retry should work."
  defp options_lede(:unknown), do: "Whether a retry works depends on the cause above."
  defp options_lede(:fix_first), do: "A retry fails until the problem above is fixed."
  defp options_lede(:stuck), do: "A retry would stop the same way."
  defp options_lede(:automatic), do: "Ryker is still trying on its own."

  # The row's line under its facts: what the button does, or what has to
  # change before any button would help. A person's step on another page
  # (granting learning a start where its attempts can be read) is the button.
  defp next(_level, nil, %{person: true} = fix, _story), do: fix.label

  defp next(level, retry, _fix, _story) when level in [:ready, :unknown] and not is_nil(retry),
    do: retry.label

  defp next(level, _retry, %{} = fix, _story) when level in [:fix_first, :stuck], do: fix.label
  defp next(:automatic, _retry, _fix, _story), do: "Ryker is retrying"
  defp next(_level, _retry, _fix, _story), do: nil

  defp state(:ready, _story), do: {:warn, "Retry should work"}
  defp state(:unknown, _story), do: {:warn, "Needs you"}
  defp state(:fix_first, _story), do: {:warn, "Fix needed first"}
  defp state(:stuck, %{impact: :housekeeping}), do: {:off, "Retry won't help"}
  defp state(:stuck, _story), do: {:bad, "Retry won't help"}
  defp state(:automatic, _story), do: {:busy, "Retrying on its own"}

  defp retry_state(:ready), do: {:on, "Should work"}
  defp retry_state(:unknown), do: {:warn, "Might work"}
  defp retry_state(:fix_first), do: {:warn, "Fails until fixed"}
  defp retry_state(:stuck), do: {:bad, "Will fail"}
  defp retry_state(:automatic), do: {:busy, "Ryker is retrying"}

  # ---------------------------------------------------------------------------
  # Stories: one per kind of failure.

  defp story(%{kind: "retention"} = row, now), do: retention(row, now)
  defp story(%{kind: "stopping"} = row, now), do: stopping(row, now)
  defp story(%{kind: "work"} = row, now), do: work(row, now)
  defp story(%{kind: "admission"} = row, now), do: admission(row, now)
  defp story(%{kind: "delivery", incident_room: %{}} = row, now), do: room_reply(row, now)
  defp story(%{kind: "delivery"} = row, now), do: delivery(row, now)
  defp story(%{kind: "slack_interaction"} = row, now), do: interaction(row, now)
  defp story(%{kind: "slack_incident"} = row, now), do: incident(row, now)
  defp story(%{kind: "slack_task_card"} = row, now), do: task_card(row, now)
  defp story(%{kind: "slack_thread_status"} = row, now), do: thread_status(row, now)
  defp story(%{kind: "emisar"} = row, now), do: emisar(row, now)
  defp story(%{kind: "publication"} = row, now), do: publication(row, now)
  defp story(%{kind: "learning"} = row, now), do: learning(row, now)

  defp story(%{kind: "waiting"}, _now) do
    %{
      title: "A received reply has not resumed its task",
      impact: :people,
      lede: "Ryker received the reply or event it was waiting for, but has not continued.",
      summary: "A received reply or event has not resumed its task.",
      happened: ["The input is saved. The task still holds the wait that input can release."],
      affects: ["The person who asked is still waiting for the task to continue."],
      tried: ["Ryker checks these waits automatically and resumes them from the saved input."],
      if_left:
        "Ryker will retry the continuation; the original messages and working copy are retained.",
      outlook: :automatic,
      outlook_note: "If this persists, inspect Ryker's logs for this task's wait-resume error."
    }
  end

  defp story(row, now), do: generic(row, now)

  # A cause is {why in one sentence, the longer why, outlook, what the outlook
  # depends on} plus an optional fix.
  defp cause(short, long, outlook, note, fix \\ nil),
    do: %{short: short, long: long, outlook: outlook, note: note, fix: fix}

  # --- Cleanup ---------------------------------------------------------------

  # A session's cleanup has three steps, each on the worker that holds the
  # session: close it, ask what is safe to remove, remove it. That worker takes
  # them whatever policy version it runs now. The dispatcher retries an
  # unreachable, busy or slow worker forever (with backoff up to five minutes,
  # and at once when the worker reports again), waits the same way for a
  # worker that is away or handing the session over, ends the cleanup with a
  # receipt when the worker was removed from Ryker or no longer knows the
  # session, retries a step the worker keeps changing under it eight times,
  # and stops at the first refusal a retry cannot change. Nothing re-arms a
  # blocked cleanup but a person (Operator.Retention.rearm/3).
  defp retention(row, now) do
    thing = retained_thing(row)
    cause = retention_cause(row)

    %{
      title: retention_title(row),
      impact: :housekeeping,
      lede: retention_owner(row),
      summary: "#{retention_owner(row)} #{cause.short}",
      happened: [retention_happened(row, thing)],
      affects: [
        retention_affects(row),
        "Until cleanup finishes, the worker may keep this session's files on its disk."
      ],
      tried: [tried(row, now), cause[:tried] || cleanup_stop_reason()],
      if_left:
        "Nothing gets worse. Ryker will not try this cleanup again by itself, and the session's files stay on the worker until it is cleaned up.",
      nothing:
        "A retry would stop the same way. Leaving it costs only the session's files on the worker.",
      cause: cause,
      outlook: cause.outlook,
      outlook_note: cause.note,
      fix: cause.fix,
      retry: %{
        label: "Retry cleanup",
        question: "Try cleaning up this #{thing} again?",
        effect:
          "Ryker runs the cleanup step that stopped (#{phase_step(row[:cleanup_phase])}) once more, for this #{thing} only."
      }
    }
  end

  defp retention_title(%{cleanup_phase: :close_pending}), do: "Closing a worker session stopped"

  defp retention_title(%{execution_kind: :learning}),
    do: "Cleanup after background learning stopped"

  defp retention_title(%{execution_kind: :improvement}),
    do: "Cleanup after a self-analysis stopped"

  defp retention_title(%{source: repository})
       when is_binary(repository) and repository != "no repository",
       do: "Working copy cleanup stopped for #{repository}"

  defp retention_title(_row), do: "Removing a worker session's files stopped"

  defp retained_thing(%{execution_kind: :learning}), do: "learning session"
  defp retained_thing(%{execution_kind: :improvement}), do: "self-analysis session"

  defp retained_thing(%{source: repository})
       when is_binary(repository) and repository != "no repository",
       do: "working copy"

  defp retained_thing(_row), do: "worker session"

  defp retention_owner(%{execution_kind: :learning}),
    do: "Nobody is waiting on it: background learning runs on its own."

  defp retention_owner(%{execution_kind: :improvement}),
    do: "Nobody is waiting on it: self-analysis runs on its own."

  # A routing session started ahead of time and retired unused served no
  # message, so there is no message or request to name.
  defp retention_owner(%{ready_state: :retired}),
    do: "Nobody is waiting on it: Ryker started it ahead of time and no message used it."

  defp retention_owner(%{execution_kind: :admission}),
    do: "Nobody is waiting on it: the message was already read."

  defp retention_owner(%{request_state: :complete}),
    do: "The request is complete."

  defp retention_owner(%{request_state: :cancelled}),
    do: "Nobody is waiting on it: the request was stopped."

  defp retention_owner(_row), do: "The request is not held up by this."

  defp retention_affects(%{ready_state: :retired}),
    do: "Nobody is waiting on it. No message used this session, so this is only Ryker tidying up."

  defp retention_affects(%{execution_kind: :learning}) do
    "Nobody is waiting on it. Background learning has no requester, and this cleanup came after its work."
  end

  defp retention_affects(%{execution_kind: :improvement}) do
    "Nobody is waiting on it. Self-analysis has no requester, and this cleanup came after its work."
  end

  defp retention_affects(%{request_state: :complete}),
    do: "Nobody is waiting on it. The request is complete, so this is only Ryker tidying up."

  defp retention_affects(%{request_state: :cancelled}),
    do: "Nobody is waiting on it. The request was stopped, so this is only Ryker tidying up."

  defp retention_affects(_row) do
    "The request is not waiting on this cleanup. It only tidies up a session the request no longer uses."
  end

  defp retention_happened(row, thing) do
    after_what =
      case row do
        %{ready_state: :retired} -> "When Ryker stopped keeping it ready"
        %{execution_kind: :learning} -> "After background learning finished with it"
        %{execution_kind: :improvement} -> "After self-analysis finished with it"
        %{request_state: :complete} -> "After the request finished"
        %{request_state: :cancelled} -> "After the request was stopped"
        _row -> "When the request no longer needed it"
      end

    "#{after_what}, Ryker began cleaning up the #{thing}: close the worker session, check which of its files are safe to remove, then remove them. It stopped at the step to #{phase_step(row[:cleanup_phase])}."
  end

  defp phase_step(:close_pending), do: "close the worker session"
  defp phase_step(:plan_pending), do: "check which files are safe to remove"
  defp phase_step(:discard_pending), do: "remove the files"
  defp phase_step(_phase), do: "clean up"

  defp cleanup_stop_reason do
    "Ryker keeps retrying cleanup while a worker is offline, busy or slow to answer. It stops at once when the worker refuses for a reason a retry can't change, and it only removes files it can prove belong to this session."
  end

  defp retention_cause(%{summary: code} = row)
       when code in ["retention_generation_spent", "coop_mutation_response_unresolved"] do
    Map.put(
      cause(
        "The worker kept changing the session while Ryker tried to clean it up.",
        "Each time Ryker asked the worker to finish the step, the session had changed or its answer could not be confirmed.",
        :unknown,
        "It starts the step again from the session's current state. It should work if the worker has settled; if it stops again, the worker needs checking."
      ),
      :tried,
      "Ryker tried #{attempt_words(row)}, the most it tries on its own for this, and then stopped so it would not keep acting on a session it could not pin down."
    )
  end

  defp retention_cause(%{summary: "retention_turn_running"} = row) do
    Map.put(
      cause(
        "A turn kept running on this worker session, so Ryker couldn't close it.",
        "Nothing in Ryker needs the turn any more. Each time, Ryker asked the worker to stop it before closing the session, and the next time it looked the turn was still running.",
        :unknown,
        "It closes the session once the turn has stopped. If it stops again, the worker needs checking."
      ),
      :tried,
      "Ryker tried #{attempt_words(row)}, the most it tries on its own for this, and then stopped."
    )
  end

  defp retention_cause(%{summary: "coop_cleanup_operation_failed"} = row) do
    step =
      case row[:cleanup_phase] do
        :close_pending -> "The worker could not finish closing the session."
        :plan_pending -> "The worker could not finish checking which files were safe to remove."
        :discard_pending -> "The worker could not finish removing the session’s files."
        _phase -> "The worker reported that cleanup failed."
      end

    detail =
      case row[:diagnosis] do
        %{code: code} -> "Coop reported #{words(code)}."
        _unknown -> "The worker recorded the step as failed." <> saved_error(row.summary)
      end

    cause(step, detail, :unknown, "A retry may stop at the same step.")
  end

  defp retention_cause(%{diagnosis: %{code: "session_not_found"}}) do
    cause(
      "The worker no longer knows this session.",
      "The worker answered that it has no session with this identity, so there is nothing Ryker can ask it to close or remove.",
      :ready,
      "It should work: Ryker now records a session its worker no longer knows as already gone instead of stopping on it. Any files left behind are the worker's to remove."
    )
  end

  defp retention_cause(%{diagnosis: %{code: code}}) when is_binary(code) do
    cause(
      "The worker refused this cleanup step (#{words(code)}).",
      "The worker refused the step with \"#{words(code)}\". Ryker left the session as it is.",
      :unknown,
      "It works only if what the worker objected to has changed since. If it stops again, check the session on the worker."
    )
  end

  defp retention_cause(%{summary: "coop_protocol_error"}) do
    cause(
      "The worker's answer didn't match this session, so Ryker stopped before it could remove the wrong files.",
      "The worker answered about a session whose identity or state did not match what Ryker recorded for this one.",
      :unknown,
      "It works only if the session has since settled on the worker. If it stops again, check the session on the worker."
    )
  end

  defp retention_cause(row) do
    cause(
      "Cleanup stopped before Ryker could confirm it finished.",
      "The saved error does not name a cause Ryker recognises." <> saved_error(row[:summary]),
      :unknown,
      "Whether it works depends on the cause, which the saved error does not name."
    )
  end

  # --- Stopping a task -------------------------------------------------------

  # A stop settles only on its worker's answer that the run stopped, or on
  # that worker's removal from Ryker, so it retries on its own without end (one
  # second doubling to a minute). One still unconfirmed after
  # Work.Cancellation.stalled_after_attempts/0 attempts is listed here. It has
  # no retry of its own; what a person can change is the worker.
  defp stopping(row, now) do
    cause = stopping_cause(row, now)

    %{
      title: stopping_title(row),
      impact: :people,
      lede: "#{stopping_affected(row)} #{outlook_short(cause.outlook)}",
      summary: "#{stopping_affected(row)} #{cause.short}",
      happened: [stopping_happened(row)],
      affects: [stopping_affects(row)],
      tried: [
        tried(row, now),
        "Ryker keeps trying on its own, once a minute. It never counts a run as stopped without its worker's answer, unless that worker was removed from Ryker."
      ],
      if_left:
        "Ryker keeps trying. The stop finishes by itself as soon as the worker answers, or once the worker is removed from Ryker.",
      cause: cause,
      outlook: cause.outlook,
      outlook_note: cause.note,
      fix: cause.fix
    }
  end

  defp stopping_title(%{stop_intent: "transfer"}),
    do: "A new message is waiting for the last run to stop"

  defp stopping_title(%{stop_intent: "cancel"}),
    do: "Closing a request is waiting for its run to stop"

  defp stopping_title(_row), do: "Stopping a task is waiting for its worker"

  defp stopping_affected(%{stop_intent: "transfer"}),
    do: "The newest message waits until the last run stops."

  defp stopping_affected(%{stop_intent: "cancel"}),
    do: "The request stays open until its run stops."

  defp stopping_affected(_row), do: "The task cannot run again until its run stops."

  defp stopping_happened(row) do
    asked =
      case row[:stop_intent] do
        "transfer" ->
          "A new message arrived while a run was still working on this request, so Ryker asked that run's worker to stop it first."

        "cancel" ->
          "The request was closed while a run was still working on it, so Ryker asked that run's worker to stop it."

        _block ->
          "Ryker was asked to stop the run working on this request."
      end

    asked <>
      " A run counts as stopped only when its worker says so, and that answer has not come."
  end

  defp stopping_affects(%{stop_intent: "transfer"}) do
    "The person who wrote the newest message has no answer yet: Ryker takes it up only after the last run stops."
  end

  defp stopping_affects(%{stop_intent: "cancel"}),
    do: "The request stays open, and its run may still be using the worker."

  defp stopping_affects(_row) do
    "The person who asked has no answer, and the task cannot be run again until its run stops."
  end

  defp stopping_cause(%{worker: %{enrolled: false} = worker}, _now) do
    cause(
      "Its worker #{worker.id} was removed from Ryker, so nothing that run does can reach Ryker any more.",
      "A removed worker's certificates and placements are revoked for good, and the run's access to Ryker went with them.",
      :automatic,
      "Ryker records the stop on its next attempt, within a minute."
    )
  end

  defp stopping_cause(%{worker: %{id: id} = worker} = row, now) do
    if holder_reporting?(worker, now) do
      cause(
        row[:cause] || "Its worker #{id} is reporting but has not confirmed the run stopped.",
        "Each attempt ended with \"#{words(row.summary)}\".",
        :automatic,
        "Ryker keeps asking worker #{id}; the stop finishes as soon as it answers."
      )
    else
      cause(
        "Its worker #{id} is not reporting, and only that worker can confirm the run stopped.",
        "Worker #{id} holds this run and has not reported#{seen(worker)}.",
        :fix_first,
        "It finishes once worker #{id} reports again, or once it is removed from Ryker.",
        %{
          label: "Bring worker #{id} back",
          href: @workers,
          link: "See workers",
          effect:
            "Start worker #{id} again; once it reports, Ryker stops the run and carries on by itself. If worker #{id} is gone for good, remove it from Ryker and the stop finishes by itself."
        }
      )
    end
  end

  defp stopping_cause(_row, _now) do
    cause(
      "Its worker has not confirmed the run stopped.",
      "Ryker has no record of which worker holds this run.",
      :automatic,
      "Ryker keeps trying on its own."
    )
  end

  # A draining worker still takes the stops for the runs it holds.
  defp holder_reporting?(%{reporting: true}, _now), do: true

  defp holder_reporting?(%{draining: true, last_seen_at: at}, now) when not is_nil(at),
    do: DateTime.diff(now, UTCDateTime.to_utc(at), :second) <= 60

  defp holder_reporting?(_worker, _now), do: false

  # Placement decides whether a worker takes a session back, under a lock; the
  # projection read the same facts so the page can say it first.
  defp replacement_cause(nil, _verb) do
    cause(
      "The worker that held this session can no longer take it back.",
      "Only the worker that holds a session can work on it, and Ryker has no record of which worker that was.",
      :stuck,
      "It will stop the same way: no worker holds this session."
    )
  end

  defp replacement_cause(%{enrolled: false} = worker, verb) do
    cause(
      "The worker that held this session was removed from Ryker.",
      "Only the worker that holds a session can #{verb}. Worker #{worker.id} held this one and is no longer enrolled.",
      :stuck,
      "It will stop the same way: worker #{worker.id} is gone."
    )
  end

  defp replacement_cause(%{job_valid: false}, _verb) do
    cause(
      "This session has no valid saved job, so execution cannot resume.",
      "Ryker cannot reconstruct execution instructions from current settings. The existing session can still be inspected or cleaned up.",
      :stuck,
      "Execution requires a new session with a saved job."
    )
  end

  defp replacement_cause(%{setup_current: false} = worker, _verb) do
    cause(
      "Its worker's setup changed since the session started, so it cannot take the session back.",
      "The session is still on worker #{worker.id}, but its workspace, sandbox or required capabilities no longer match the saved placement.",
      :stuck,
      "It will stop the same way unless worker #{worker.id} gets its earlier setup back."
    )
  end

  defp replacement_cause(%{draining: true} = worker, verb) do
    cause(
      "Its worker #{worker.id} is being drained and takes no work back.",
      "Only the worker that holds a session can #{verb}. Worker #{worker.id} holds this one and is draining: it finishes what it runs and accepts nothing new.",
      :fix_first,
      "It fails while worker #{worker.id} is draining.",
      %{
        label: "Let worker #{worker.id} take work again",
        href: @workers,
        link: "See workers",
        effect: "End the drain on worker #{worker.id}, then try again."
      }
    )
  end

  defp replacement_cause(%{reporting: false} = worker, verb) do
    cause(
      "Its worker #{worker.id} is not reporting, and only that worker can take the session back.",
      "Only the worker that holds a session can #{verb}. Worker #{worker.id} holds this one and has not reported#{seen(worker)}.",
      :fix_first,
      "It fails until worker #{worker.id} reports again. Then it should work.",
      %{
        label: "Bring worker #{worker.id} back",
        href: @workers,
        link: "See workers",
        effect: "Start worker #{worker.id} again and check that it reports, then try again."
      }
    )
  end

  defp replacement_cause(worker, verb) do
    cause(
      "Its worker could not take the session back then, but it can now.",
      "Only the worker that holds a session can #{verb}. When Ryker tried, worker #{worker.id} could not take it back; it is reporting now and matches the saved placement.",
      :ready,
      "It should work: worker #{worker.id} is reporting and matches the saved placement."
    )
  end

  # --- Tasks -----------------------------------------------------------------

  # A task retries a worker that is unreachable, slow or failing with a server
  # error up to eight times (1 s doubling to 60 s, about two minutes), and stops
  # at once for anything a retry cannot change. Saving a finished result never
  # retries on its own. A reply in the thread restarts a stopped task, and
  # nothing expires: the request stays open until someone acts.
  defp work(row, now) do
    brief = Map.get(row, :work_recovery) || %{}
    cause = work_cause(row, brief)
    {impact, affected, consequence} = work_impact(row, brief)

    retry = %{
      label: brief[:action_label] || "Run the task again",
      question: work_question(brief),
      effect: brief[:retry_effect] || "Ryker runs the task again."
    }

    %{
      title: work_title(row, brief),
      impact: impact,
      lede: "#{affected} #{outlook_short(cause.outlook)}",
      summary: "#{affected} #{cause.short}",
      happened: [work_happened(row, brief)],
      affects:
        Enum.reject(
          [consequence, if(brief[:not_started], do: brief[:workspace])],
          &is_nil/1
        ),
      tried: [tried(row, now), work_tried(row, brief)],
      if_left: work_left(row, brief),
      cause: cause,
      outlook: cause.outlook,
      outlook_note: cause.note,
      fix: cause.fix,
      retry: retry
    }
  end

  defp work_title(_row, %{not_started: true}), do: "Code changes could not start"
  defp work_title(_row, %{kind: :completion}), do: "Saving a finished task stopped"

  defp work_title(_row, %{action: nil, model_output: output}) when is_binary(output),
    do: "Saving a finished task's changes stopped"

  defp work_title(_row, %{action: nil, setup_href: href}) when is_binary(href),
    do: "Task could not make repository changes"

  defp work_title(%{stop_code: "operator_stop"}, _brief), do: "Task stopped by a person"

  # Slack deletes a channel for good: a task paused for a deleted room never
  # resumes, and Ryker closes its request the way Close request does.
  defp work_title(
         %{stop_code: "destination_paused" <> _, paused_room: %{channel_state: :deleted}},
         _brief
       ),
       do: "Task closing: its incident room was deleted"

  defp work_title(%{stop_code: "destination_paused" <> _}, _brief),
    do: "Task paused while its room is closed"

  defp work_title(_row, _brief), do: "Task stopped before it finished"

  defp work_question(%{not_started: true}), do: "Start this task?"
  defp work_question(%{kind: :completion}), do: "Finish saving this task's result?"

  defp work_question(%{resume: resume}) when is_map(resume),
    do: "Continue this task on another worker?"

  defp work_question(_brief), do: "Run this task again?"

  defp work_impact(%{automated: true}, _brief) do
    {:automated, "An automated notice started this task.",
     "This task came from an automated notice. Check whether a later update resolved the alert or job."}
  end

  defp work_impact(_row, %{kind: :completion}) do
    {:people, "The work is done, but the answer has not been sent.",
     "The answer stays saved and unsent until Ryker finishes saving the result."}
  end

  defp work_impact(_row, _brief) do
    {:people, "The request is still open.",
     "Ryker stopped before finishing this request. Earlier updates may already have reached the conversation."}
  end

  defp work_happened(%{stop_code: "operator_stop"}, _brief),
    do: "Someone pressed Stop on this task while it was running."

  defp work_happened(_row, %{kind: :completion}) do
    "The worker finished the task and wrote its answer. Ryker then began saving the result, and that stopped."
  end

  defp work_happened(_row, %{not_started: true}),
    do: "Ryker could not start the approved code changes, so no files changed and no checks ran."

  # The recovery brief's own headline names the failure more exactly than a
  # generic sentence, except for its own generic one.
  defp work_happened(_row, %{headline: headline})
       when is_binary(headline) and headline != "The task stopped before it could finish",
       do: headline <> "."

  defp work_happened(_row, _brief), do: "The task stopped before the worker finished it."

  defp work_tried(_row, %{kind: :completion}) do
    "Ryker tries saving a finished answer again by itself while the worker is down or slow, up to eight times, without running the model again. It stopped because a retry could not help or the tries ran out."
  end

  defp work_tried(%{stop_code: "work_retry_exhausted" <> _}, _brief) do
    "Ryker reached its automatic attempt limit. A reply in the thread also starts the task again."
  end

  # A reply runs the same old setup, so neither line may promise it restarts
  # the task (audit F07, 2026-10-12).
  defp work_tried(%{stop_code: "invalid_coop_worker_job"}, _brief) do
    "Ryker stopped at once without retrying: every run of this task uses the same old setup."
  end

  defp work_tried(%{stop_code: "operator_stop"}, _brief) do
    "Ryker does not restart a task someone stopped. A reply in the thread, or the button below, starts it again."
  end

  defp work_tried(
         %{stop_code: "destination_paused" <> _, paused_room: %{channel_state: :deleted}},
         _brief
       ) do
    "Ryker closes the request on its own, the way Close request does, and says so in the alert thread the room was opened from."
  end

  defp work_tried(%{stop_code: "destination_paused" <> _}, _brief),
    do: "Ryker resumes it on its own when the incident room is active again."

  defp work_tried(%{attempt_count: count}, _brief) when count > 1 do
    "Ryker stopped trying automatically. A reply in the thread also starts the task again."
  end

  defp work_tried(_row, _brief) do
    "Ryker retries a worker that is unreachable or slow up to eight times. It stopped at once here because a retry could not change the cause. A reply in the thread also starts the task again."
  end

  defp work_left(_row, %{kind: :completion}) do
    "The finished answer stays saved but unsent, the worker keeps the session open, and the request stays open. Ryker will not retry on its own."
  end

  defp work_left(
         %{stop_code: "destination_paused" <> _, paused_room: %{channel_state: :deleted}},
         _brief
       ),
       do: "Ryker closes the request on its own and tells the alert thread. Its history stays."

  defp work_left(%{stop_code: "invalid_coop_worker_job"}, _brief) do
    "The request stays open and the person gets no answer. A reply in the thread uses the same old setup and stops again, so start a new task for it and close this one."
  end

  defp work_left(%{stop_code: "destination_paused" <> _}, _brief),
    do: "Ryker resumes the task when the incident room is active again."

  defp work_left(_row, _brief) do
    "The request stays open and the person gets no answer. Ryker will not retry on its own, but a new reply in the thread starts the task again. The worker keeps the stopped run's files until the request ends."
  end

  defp work_cause(%{stop_code: "invalid_coop_worker_job"}, _brief) do
    cause(
      "This task was started by an older Ryker, and today's workers cannot run its setup.",
      "Start a new task for it.",
      :stuck,
      "A retry would run the same old setup again."
    )
  end

  defp work_cause(_row, %{not_started: true, action: nil} = brief) do
    cause(
      "The code-editing setup cannot save a recoverable copy of the work.",
      brief[:cause],
      :fix_first,
      "It fails until the code-editing setup can save work.",
      setup_fix(brief)
    )
  end

  defp work_cause(_row, %{not_started: true} = brief) do
    cause(
      "The code-editing setup could not save a recoverable copy of the work then.",
      brief[:cause],
      :unknown,
      "The connection can save work now, so it should work if a compatible coding worker is available."
    )
  end

  defp work_cause(_row, %{action: nil, setup_href: href} = brief) when is_binary(href) do
    cause(
      "The worker connection cannot save the working copy.",
      brief[:cause],
      :fix_first,
      "It fails until the code-editing setup can save work.",
      setup_fix(brief)
    )
  end

  defp work_cause(_row, %{action: nil} = brief) do
    cause(
      "The finished changes exist only in a closed working copy, so a retry cannot pick them up.",
      Enum.join(Enum.reject([brief[:cause], brief[:next_step]], &is_nil/1), " "),
      :stuck,
      "A retry would start over from the repository and lose the finished changes. Preserve the working copy first."
    )
  end

  defp work_cause(_row, %{kind: :completion, workspace_repair_required: true} = brief) do
    cause(
      brief.cause,
      brief.next_step,
      :fix_first,
      "The save will fail until the credential is removed from the retained working copy."
    )
  end

  defp work_cause(row, %{kind: :completion} = brief) do
    case row[:summary] do
      "coop_session_replacement_required" ->
        replacement_cause(Map.get(row, :worker), "save the result")

      code
      when code in ["coop_unavailable", "coop_transport_error", "coop_worker_command_timeout"] ->
        session_worker_cause(row, brief[:cause] || "The worker connection failed while saving.")

      _other ->
        cause(
          brief[:cause] || "Saving the finished result stopped.",
          brief[:next_step],
          :unknown,
          "A retry can succeed once the saving problem is fixed."
        )
    end
  end

  defp work_cause(%{stop_code: "operator_stop"}, _brief) do
    cause(
      "Someone pressed Stop on it.",
      nil,
      :ready,
      "It should work: nothing is broken, the task was stopped on purpose."
    )
  end

  defp work_cause(
         %{stop_code: "destination_paused" <> _, paused_room: %{channel_state: :deleted}},
         _brief
       ) do
    cause(
      "Its incident room was deleted in Slack, so the task can never resume there.",
      "The task posts into an incident room, and Slack deletes a channel for good.",
      :automatic,
      "Ryker closes the request on its own; nothing here needs doing."
    )
  end

  defp work_cause(%{stop_code: "destination_paused" <> _}, _brief) do
    cause(
      "Its incident room is archived or Ryker left it, so the task waits.",
      "The task posts into an incident room that is not active right now.",
      :automatic,
      "It resumes on its own when the room is active again."
    )
  end

  # A worker that could not be reached, answered too slowly or failed with a
  # server error is a question of whether a worker reports now; a refusal the
  # worker named is not, whatever the fleet looks like.
  defp work_cause(%{stop_code: "work_retry_exhausted:" <> inner} = row, brief)
       when inner in [
              "coop_unavailable",
              "coop_transport_error",
              "coop_worker_command_timeout",
              "coop_error"
            ] do
    {short, long} =
      case inner do
        "coop_worker_command_timeout" ->
          {"The worker did not take or finish its commands in time.",
           "Each time Ryker gave the worker the task's next step, the worker did not pick it up or finish it in time."}

        # A server error the worker named, such as a default branch it could not check, is
        # said in its own words.
        "coop_error" when brief.explained == true ->
          {brief.cause, brief.next_step}

        "coop_error" ->
          {"The worker kept failing with a server error.",
           "Each time Ryker asked the worker for the task's next step, the worker answered with a server error."}

        _unreachable ->
          {"The worker could not be reached.",
           "Each time Ryker asked the worker for the task's next step, it could not reach the worker or confirm what it did."}
      end

    fleet_cause(row, short, long)
  end

  defp work_cause(%{stop_code: "coop_worker_capacity_unavailable"} = row, _brief) do
    fleet_cause(
      row,
      "No worker was free to take it, so it never started on one.",
      "No reporting worker had this job's required capabilities and free capacity when Ryker tried."
    )
  end

  defp work_cause(row, brief) do
    explained = brief[:explained] && brief[:cause]

    cause(
      explained || stop_words(row[:stop_code]),
      if(explained, do: brief[:next_step], else: brief[:cause]),
      :unknown,
      work_depends(row, brief)
    )
  end

  defp work_depends(_row, %{explained: true, depends: depends}) when is_binary(depends),
    do: depends

  defp work_depends(%{stop_code: "work_turn_terminal"}, %{explained: true}),
    do: "It works if the condition the worker named has been corrected."

  defp work_depends(_row, %{explained: true}),
    do: "It works if the condition named above has been corrected."

  defp work_depends(_row, _brief),
    do: "Whether it works depends on the cause, which the saved error does not name."

  defp stop_words("work_turn_terminal"),
    do: "The worker ended the task early: it failed, was cancelled or ran out of budget."

  defp stop_words("coop_protocol_error"),
    do: "The worker's answer did not match what Ryker recorded for this task."

  defp stop_words("coop_worker_storage_refused"),
    do: "The worker refused new work because its disk is full."

  defp stop_words("coop_session_replacement_pending"),
    do: "The worker was handing the task's session over when it ran."

  defp stop_words("coop_workspace_checkpoint_required"),
    do: "No saved copy of the working files was available to continue from."

  defp stop_words(_code), do: "The task stopped before Ryker could confirm why."

  defp setup_fix(brief),
    do: %{
      label: "Fix the code-editing setup",
      href: brief[:setup_href] || "/settings/advanced#code-editing",
      link: "Open code-editing setup",
      effect: brief[:next_step] || "Connect a worker that can save working copies, then retry."
    }

  # Whether any worker is reporting decides a retry for a task that stopped
  # because no worker answered.
  defp fleet_cause(row, short, long) do
    case row[:fleet] do
      %{reporting: count} when is_integer(count) and count > 0 ->
        cause(
          short,
          long,
          :ready,
          "It should work: #{Wording.count(count, "worker is", "workers are")} reporting now."
        )

      %{reporting: 0} ->
        cause(short, long, :fix_first, "It fails until a worker reports again.", %{
          label: "Bring a worker back",
          href: @workers,
          link: "See workers",
          effect:
            "No worker is reporting right now. Start one and check that it reports, then try again."
        })

      _unknown ->
        cause(short, long, :unknown, "It works once a worker is reporting and free.")
    end
  end

  defp session_worker_cause(row, short) do
    case row[:worker] do
      %{reporting: true} = worker ->
        cause(
          short,
          nil,
          :ready,
          "It should work: worker #{worker.id}, which holds the finished work, is reporting."
        )

      %{id: id} ->
        cause(short, nil, :fix_first, "It fails until worker #{id} reports again.", %{
          label: "Bring worker #{id} back",
          href: @workers,
          link: "See workers",
          effect:
            "Worker #{id} holds the finished work. Start it again and check that it reports, then try again."
        })

      nil ->
        cause(
          short,
          nil,
          :unknown,
          "It works once the worker that holds the finished work reports."
        )
    end
  end

  # --- Reading a message -----------------------------------------------------

  # Reading a message runs a short routing turn on a worker. Ryker retries
  # failures that might pass up to eight times (1 s doubling to 60 s), holding
  # later messages in the channel behind it meanwhile, then blocks so they can
  # go ahead. A run the worker stopped is one of them: each retry reads the
  # message again with a fresh run. A failed model run, or an answer that
  # cannot be confirmed, blocks at once. Nothing expires.

  defp admission(row, now) do
    cause = admission_cause(row)

    %{
      title: "Reading a message stopped",
      impact: :people,
      lede: "The person who wrote it has no answer. #{outlook_short(cause.outlook)}",
      summary: "The person who wrote it has no answer. #{cause.short}",
      happened: [
        "A new message arrived#{place_words(row)}. Ryker began deciding how to respond to it, whether to reply, react or start a task, and stopped before it decided."
      ],
      affects: [
        "The person who wrote the message got no reply and no reaction. In Slack, Ryker's \"thinking\" status went away.",
        "Later messages in the same channel are not held up by it."
      ],
      tried: [tried(row, now), cause[:tried] || admission_tried(row)],
      if_left:
        "The message stays unanswered. Nothing expires and Ryker will not retry it by itself. The worker may keep the short session it used for it.",
      cause: cause,
      outlook: cause.outlook,
      outlook_note: cause.note,
      fix: cause.fix,
      retry: admission_retry(row, now)
    }
  end

  defp admission_retry(row, now),
    do: %{
      label: "Read the message again",
      question: "Read this message again?",
      effect:
        "Ryker decides again how to respond to the same message: it picks up the same run if the worker still has it, or decides afresh from the conversation as it is now. Any reply goes to the original thread, however late#{late(row, now)}. While it runs, newer messages in the channel wait behind it."
    }

  defp admission_tried(%{summary: "coop_turn_stopped"}) do
    "Ryker started a fresh run for each retry. The worker kept stopping, so Ryker let newer messages go ahead."
  end

  defp admission_tried(%{summary: code})
       when code in [
              "coop_unavailable",
              "coop_transport_error",
              "coop_worker_command_timeout",
              "coop_worker_capacity_unavailable",
              "context_stale",
              "admission_rejected"
            ] do
    "Ryker stopped trying automatically so newer messages could go ahead."
  end

  defp admission_tried(_row) do
    "Ryker stopped at once: a retry could not change the cause, and waiting would have held up newer messages in the channel."
  end

  # Every run reading it was stopped on the worker through the whole retry
  # budget. Why is on the worker; a retry starts one more fresh run.
  defp admission_cause(%{summary: "coop_turn_stopped"}) do
    cause(
      "The worker kept stopping the runs reading it.",
      "Each run reading this message was cancelled, interrupted or ran out of budget on the worker before it decided how to respond.",
      :unknown,
      "It works if the worker lets a run finish now. If it stops the same way, something on the worker is cancelling or restarting its runs, or their budget is too small."
    )
  end

  defp admission_cause(%{summary: code})
       when code in ["coop_operation_uncertain", "coop_error", "operation_uncertain"] do
    cause(
      "The worker could not confirm whether its run had finished.",
      "Ryker asked the worker for the result of the run reading this message, and the worker could not say for certain what happened.",
      :unknown,
      "It works once the worker has settled that run. If it stops the same way, ask the person to post again."
    )
  end

  defp admission_cause(%{summary: code})
       when code in ["coop_protocol_error", "admission_execution_failed"] do
    cause(
      "The worker's answer did not match the run Ryker recorded.",
      "The decision the worker returned did not match the run Ryker started for this message, so Ryker did not act on it.",
      :unknown,
      "It works if the worker's state has settled. If it stops the same way, ask the person to post again."
    )
  end

  defp admission_cause(%{summary: code} = row)
       when code in [
              "coop_unavailable",
              "coop_transport_error",
              "coop_worker_command_timeout",
              "coop_worker_capacity_unavailable"
            ] do
    fleet_cause(
      row,
      "No worker could take it.",
      "Reading a message runs on a worker, and none could take it when Ryker tried."
    )
  end

  defp admission_cause(%{diagnosis: %{code: "occurrence_claimed"}}) do
    cause(
      "Ryker found another task for the same item.",
      "Ryker stopped to avoid starting the same work twice.",
      :unknown,
      "Check whether the other task already handled this request before trying again."
    )
  end

  defp admission_cause(%{summary: code}) when code in ["context_stale", "admission_rejected"] do
    cause(
      "The conversation changed while Ryker was deciding.",
      "New activity in the conversation made the decision out of date before Ryker could act on it.",
      :ready,
      "It should work: a retry decides again from the conversation as it is now."
    )
  end

  defp admission_cause(%{
         cause: "The model provider limited the worker's account: " <> words = cause
       }) do
    cause(
      cause,
      "The model provider refused the run that reads the message, because its model account is limited. The provider said: \"#{words}\"",
      :fix_first,
      "It fails until the model account can run again. The provider's words above say when.",
      %{
        label: "Choose a model account that can run",
        href: "/settings/models",
        link: "See models",
        effect:
          "Add credits to the model account, or configure another account in Models, then read the message again."
      }
    )
  end

  defp admission_cause(%{cause: cause}) when is_binary(cause) do
    cause(
      cause,
      "The model run that reads the message failed, and the worker had already tried its fallbacks.",
      :unknown,
      if(String.contains?(cause, "sign-in")) do
        "Replace account access in Models, then try reading the message again."
      else
        "It works if the condition named above has been corrected."
      end
    )
  end

  defp admission_cause(row) do
    cause(
      "It stopped before Ryker could confirm why.",
      "The saved error does not name a cause Ryker recognises." <> saved_error(row[:summary]),
      :unknown,
      "Whether it works depends on the cause, which the saved error does not name."
    )
  end

  # --- Delivery --------------------------------------------------------------

  # Delivery waits out Slack or network trouble for about three hours (45
  # attempts, 1 s doubling to five minutes, `Ryker.Defaults`) and stops at once
  # when Slack refuses in a way a retry cannot change. A retry sends the same
  # saved content; it searches the thread first, so a reply never appears
  # twice. Nothing expires.
  defp delivery(%{delivery_kind: kind} = row, now) do
    cause = slack_cause(row, delivery_code_cause(row))
    parts = delivery_parts(kind)

    %{
      title: parts.title,
      impact: :people,
      lede: "#{parts.affected} #{outlook_short(cause.outlook)}",
      summary: "#{parts.affected} #{cause.short}",
      happened: [parts.happened <> place_words(row) <> "."],
      affects: parts.affects ++ held_words(kind, Map.get(row, :held, 0)),
      tried: [
        tried(row, now),
        "Ryker retries Slack or network trouble for about three hours, and stops at once when Slack refuses in a way a retry cannot change."
      ],
      if_left: parts.left,
      cause: cause,
      outlook: cause.outlook,
      outlook_note: cause.note,
      fix: cause.fix,
      retry: %{
        label: parts.label,
        question: parts.question,
        effect: parts.effect <> late_sentence(row, now, kind)
      }
    }
  end

  # What waits behind a stopped reaction, reply or step: the later ones of its
  # kind, sent only in order. The page said nothing waited on a reaction or a
  # quick reply while later ones sat behind it (2026-10-04 review).
  defp held_words(kind, 0) when kind in [:reaction, :quick_reply],
    do: ["Nothing else waits on it."]

  defp held_words(kind, 1) when kind in [:reaction, :quick_reply],
    do: ["One later response to the same message waits behind it and goes out once it does."]

  defp held_words(kind, held) when kind in [:reaction, :quick_reply] and held > 1,
    do: ["#{held} later responses to the same message wait behind it and go out once it does."]

  defp held_words(:platform_action, 1),
    do: ["One later step of the same kind waits behind it and runs once it does."]

  defp held_words(:platform_action, held) when held > 1,
    do: ["#{held} later steps of the same kind wait behind it and run once it does."]

  defp held_words(_kind, _held), do: []

  defp delivery_parts(:reaction),
    do: %{
      title: "Adding a reaction stopped",
      affected: "The person got no acknowledgement.",
      happened:
        "Ryker decided to acknowledge a message with a reaction instead of a reply, and adding the reaction stopped",
      affects: ["The person who wrote the message saw no reply and no reaction."],
      left: "The reaction is never added.",
      label: "Add the reaction again",
      question: "Add this reaction again?",
      effect:
        "Ryker adds the same reaction to the same message. Slack ignores it if the reaction is already there."
    }

  defp delivery_parts(:quick_reply),
    do: %{
      title: "Sending a quick reply stopped",
      affected: "The person has not received Ryker's answer.",
      happened:
        "Ryker answered a simple message itself, without starting work, and sending that answer stopped",
      affects: ["The person who wrote the message saw no reply."],
      left: "The answer is never sent.",
      label: "Send the reply again",
      question: "Send this reply again?",
      effect:
        "Ryker sends the same words to the same place. If they already arrived, they are not sent twice."
    }

  defp delivery_parts(:clarification),
    do: %{
      title: "Question delivery needs attention",
      affected: "Delivery is unconfirmed; the question may already be visible.",
      happened:
        "Ryker needed one answer before starting work, but could not confirm its question's delivery",
      affects: ["This saved question still needs delivery reconciliation."],
      left: "The question's delivery stays unresolved.",
      label: "Check and retry question delivery",
      question: "Check and retry this clarification's delivery?",
      effect:
        "Ryker checks for the saved question first. It can send it only while its request and sources remain current; an obsolete question is only looked up, never posted. It does not run a model."
    }

  defp delivery_parts(:platform_action),
    do: %{
      title: "A step the task asked for stopped",
      affected: "A message or reaction the task asked for did not happen.",
      happened:
        "While working, the task asked Ryker to post a message or add a reaction, and that stopped",
      affects: [
        "The step never happened. The task itself carried on and knows the step did not go through."
      ],
      left: "The step never happens. The task has already moved on without it.",
      label: "Do the step again",
      question: "Do this step again?",
      effect:
        "Ryker performs the same saved step, a message or a reaction, once more at the same place. The model does not run again."
    }

  defp delivery_parts(:weekly_report),
    do: %{
      title: "Posting the weekly report stopped",
      affected: "The channel has not received this week's report.",
      happened: "Ryker wrote this week's report and posting it stopped",
      affects: [
        "The channel chosen under Settings › Weekly report hasn't received this week's report."
      ],
      left:
        "This week's report is never posted. Next week's report is written and posted as usual.",
      label: "Post the report again",
      question: "Post this weekly report again?",
      effect:
        "Ryker posts the same saved report to the same channel. It checks the channel first, so the report never appears twice."
    }

  defp delivery_parts(:weekly_report_preview),
    do: %{
      title: "Posting a weekly report preview stopped",
      affected: "The channel has not received the preview.",
      happened:
        "Someone sent a preview of the weekly report from Settings and posting it stopped",
      affects: [
        "The channel chosen under Settings › Weekly report has not received the preview. The week's own report is not affected."
      ],
      left: "The preview is never posted. The week's report is written and posted as usual.",
      label: "Post the preview again",
      question: "Post this preview again?",
      effect:
        "Ryker posts the same saved preview to the same channel. It checks the channel first, so the preview never appears twice."
    }

  defp delivery_parts(_message),
    do: %{
      title: "Posting a reply stopped",
      affected: "The reply is written, but the person has not received it.",
      happened: "The reply was written and saved, and posting it stopped",
      affects: [
        "The person who asked has not received the reply. In Slack the thread still says Ryker is preparing a response.",
        "The request stays open, and new messages in it wait behind this reply."
      ],
      left:
        "The reply is never posted. The request stays open, Slack keeps showing that Ryker is preparing a response, and new messages in the request keep waiting.",
      label: "Post the reply again",
      question: "Post this reply again?",
      effect:
        "Ryker posts the same saved reply to the same thread. The model does not run again, and Ryker checks the thread first, so the reply never appears twice."
    }

  # What each delivery code says about why a reply stopped: the cause, whether a
  # retry can pass, and what a retry does.
  @delivery_causes %{
    "store_failed" =>
      {"Ryker could not finish a database operation while posting the reply.", :unknown,
       "Try again when the database is responding. Ryker checks for an earlier copy before posting."},
    "delivery_rate_limited" =>
      {"Slack kept asking Ryker to slow down.", :unknown,
       "It usually works once Slack stops limiting Ryker, within minutes."},
    "delivery_uncertain" =>
      {"Slack did not confirm the post.", :unknown,
       "It should work if Slack is answering normally. Ryker checks the thread first, so it never posts twice."},
    "delivery_transport_unavailable" =>
      {"Ryker could not reach Slack.", :unknown, "It works once Ryker can reach Slack again."},
    "delivery_credentials_unavailable" =>
      {"Ryker had no Slack sign-in to post with.", :auth, nil},
    "delivery_share_pending" =>
      {"Slack took the images but never showed them in the thread.", :unknown,
       "Posting again looks for them in the thread first and uploads them again only if they are still missing."},
    "slack_reconciliation_incomplete" =>
      {"The thread is too long for Ryker to check for an earlier copy, so it did not post, to avoid posting twice.",
       :stuck,
       "It will stop the same way: the thread is still too long to check. Answer in the thread yourself if the reply still matters."},
    "slack_incident_room_inactive" =>
      {"The incident room it posts to is archived, or Ryker was removed from it.", :fix_first,
       "It fails until the room is active and Ryker is in it again."},
    "weekly_report_unscoped" =>
      {"This report was queued before reports were assigned to Work environments.", :unknown,
       "Choose which environments should post under Settings › Weekly report."},
    "weekly_review_source_revoked" =>
      {"The report included source evidence that is no longer available.", :unknown,
       "Ryker keeps the history without sending the withdrawn content."},
    "slack_workspace_not_configured" => {"Slack is not set up for this workspace.", :auth, nil},
    "delivery_adapter_not_configured" => {"Slack is not set up for this workspace.", :auth, nil}
  }

  defp delivery_code_cause(%{summary: code}) do
    Map.get_lazy(@delivery_causes, code, fn ->
      {"Slack refused the post, or the saved reply did not pass a check.", :unknown,
       "Whether it works depends on the cause." <> saved_error(code)}
    end)
  end

  # --- Slack words shared by replies, message updates and incident rooms -----

  @auth_errors ~w(invalid_auth token_revoked token_expired account_inactive not_authed)
  @gone_errors ~w(message_not_found thread_not_found invalid_thread_ts cant_update_message
    edit_window_closed channel_not_found)
  @policy_errors ~w(restricted_action no_permission team_access_not_granted ekm_access_denied)
  @busy_errors ~w(ratelimited fatal_error internal_error request_timeout service_unavailable)

  # Slack's own refusal decides the cause when the saved error carries one;
  # otherwise the kind's own reading of its code does. Each ends in whether a
  # retry should work now, read from what changed since.
  defp slack_cause(row, fallback),
    do: slack_refusal(row[:provider_error], row, Map.get(row, :slack) || %{}, fallback)

  defp slack_refusal("not_in_channel", row, slack, _fallback), do: not_in_channel(row, slack)

  defp slack_refusal(code, row, slack, _fallback) when code in @auth_errors,
    do: slack_auth(row, slack, "Slack no longer accepts Ryker's sign-in (#{words(code)}).")

  defp slack_refusal("missing_scope", row, slack, _fallback) do
    slack_auth(
      row,
      slack,
      "Ryker's Slack app is missing a permission it needs for this.",
      "Reinstall the Slack app with the permissions Ryker asks for"
    )
  end

  defp slack_refusal("is_archived", row, _slack, _fallback) do
    cause(
      "The channel is archived.",
      "Slack refused because the channel was archived.",
      :fix_first,
      "It fails until the channel is unarchived.",
      %{
        label: "Unarchive the channel",
        effect: "Unarchive #{place(row) || "the channel"} in Slack, then try again.",
        href: slack_url(row),
        link: "Open in Slack"
      }
    )
  end

  defp slack_refusal(code, _row, _slack, _fallback) when code in @gone_errors do
    cause(
      "The channel, thread or message it belongs to was deleted.",
      "Slack answered that the #{gone_thing(code)} no longer exists.",
      :stuck,
      "It will stop the same way: what it belongs to is gone. Answer the person another way if it still matters."
    )
  end

  defp slack_refusal(code, _row, _slack, _fallback) when code in @policy_errors do
    cause(
      "A Slack workspace setting stops Ryker from doing this there.",
      "Slack refused with \"#{words(code)}\": the workspace's settings do not allow it.",
      :fix_first,
      "It fails until a Slack admin allows it.",
      %{
        label: "Ask a Slack admin to allow it",
        effect: "A Slack workspace admin has to allow Ryker to post there, then try again."
      }
    )
  end

  defp slack_refusal(code, _row, _slack, _fallback) when code in @busy_errors do
    cause(
      "Slack kept failing or asking Ryker to slow down.",
      "Slack answered \"#{words(code)}\" every time Ryker tried.",
      :unknown,
      "It usually works once Slack answers normally again, within minutes."
    )
  end

  defp slack_refusal(_none, row, slack, fallback), do: from_code(row, slack, fallback)

  defp from_code(row, slack, {short, :auth, _note}), do: slack_auth(row, slack, short)

  defp from_code(row, _slack, {short, :fix_first, note}) do
    cause(short, short, :fix_first, note, %{
      label: "Make the room active again",
      effect: "Unarchive the room's channel in Slack or invite Ryker back, then try again.",
      href: slack_url(row),
      link: "Open in Slack"
    })
  end

  defp from_code(_row, _slack, {short, outlook, note}), do: cause(short, short, outlook, note)

  defp not_in_channel(row, slack) do
    where = place(row) || "the channel"

    if slack[:membership] == :joined do
      cause(
        "Ryker was not in #{where}, but it is again now.",
        "Slack refused because Ryker was not a member of #{where}. It has been added back since.",
        :ready,
        "It should work: Ryker is in #{where} again."
      )
    else
      cause(
        "Ryker is not in #{where}.",
        "Slack refused because Ryker is not a member of #{where}.",
        :fix_first,
        "It fails until Ryker is in #{where} again.",
        %{
          label: "Invite Ryker to the channel",
          href: slack_url(row),
          link: "Open in Slack",
          effect:
            "In Slack, invite Ryker to #{where} (type /invite @Ryker there), then try again."
        }
      )
    end
  end

  defp slack_auth(row, slack, short, label \\ "Reconnect Slack") do
    if renewed_since?(slack[:renewed_at], row[:updated_at]) do
      cause(
        short,
        short <> " Slack's sign-in was saved again after that.",
        :ready,
        "It should work: Slack was reconnected after this stopped."
      )
    else
      cause(
        short,
        short,
        :fix_first,
        "It fails until Slack is connected again with a working sign-in.",
        %{
          label: label,
          href: @slack_settings,
          link: "Open Slack settings",
          effect: "#{label} in Slack settings, then try again."
        }
      )
    end
  end

  defp gone_thing("channel_not_found"), do: "channel"
  defp gone_thing(code) when code in ~w(thread_not_found invalid_thread_ts), do: "thread"
  defp gone_thing(_code), do: "message"

  defp renewed_since?(%DateTime{} = renewed, %DateTime{} = stopped),
    do: DateTime.compare(renewed, stopped) == :gt

  defp renewed_since?(_renewed, _stopped), do: false

  # Slack's own link to a channel, which opens it in the Slack app.
  defp slack_url(row) do
    case FailureProjection.slack_channel(row) do
      {workspace, channel} -> Slack.app_redirect(workspace, channel)
      nil -> nil
    end
  end

  # --- Slack message updates -------------------------------------------------

  # After someone presses a button on a Ryker message, Ryker rebuilds that
  # message from what is true now. Every failure is retried eight times
  # (1 s doubling to 64 s), then the update stops and Slack tells the person
  # the message may be out of date. Blocked records are deleted with other
  # audit data after the retention window.
  defp interaction(row, now) do
    control = control_name(row[:action_id])
    cause = slack_cause(row, interaction_code_cause(row))

    {happened, affected} =
      case row[:outcome] do
        :invalid ->
          {"Someone pressed #{control} on a Ryker message, but it was out of date and did nothing. Ryker then tried to refresh the message so it would stop showing it.",
           "The message still shows a button that no longer works."}

        _confirmed ->
          {"Someone pressed #{control} on a Ryker message and their choice was saved. Ryker then tried to update the message to show it.",
           "The choice was saved, but the message still shows the old buttons."}
      end

    %{
      title: "Updating a Slack message stopped",
      impact: :people,
      lede: "#{affected} #{outlook_short(cause.outlook)}",
      summary: "#{affected} #{cause.short}",
      happened: [happened],
      affects: [
        affected <>
          " Slack told the person who pressed it that the message might be out of date.",
        "Pressing an old button again does nothing twice: Ryker checks every press first."
      ],
      tried: [
        tried(row, now),
        "Ryker retries every failed update eight times over about two minutes, then stops so it does not keep editing a message it cannot update."
      ],
      if_left:
        "The message keeps its old buttons, and this record is deleted with other audit data after the retention period.",
      cause: cause,
      outlook: cause.outlook,
      outlook_note: cause.note,
      fix: cause.fix,
      retry: %{
        label: "Update the message again",
        question: "Update this Slack message again?",
        effect:
          "Ryker rebuilds the same Slack message from what is true now and replaces it in place."
      }
    }
  end

  defp control_name("ryker_confirm_behavior"), do: "Confirm on a rule"
  defp control_name("ryker_confirm_memory"), do: "Confirm on a fact"
  defp control_name("ryker_confirm_schedule"), do: "Confirm on a schedule"
  defp control_name("ryker_confirm_automation"), do: "Confirm on an automation"
  defp control_name("ryker_delete_schedule"), do: "Delete on a schedule"
  defp control_name("ryker_delete_behavior"), do: "Delete on a rule"
  defp control_name("ryker_forget_memory"), do: "Forget on a fact"
  defp control_name("ryker_resume_behavior"), do: "Resume on a rule"
  defp control_name("choice_question_answer"), do: "an answer to a question"
  defp control_name("typed_question_answer"), do: "a typed answer to a question"
  defp control_name(_action), do: "a button"

  defp interaction_code_cause(%{summary: code}) do
    case code do
      code when code in ["slack_interaction_repaint_error", "delivery_rate_limited"] ->
        {"Slack kept refusing the update or asking Ryker to slow down.", :unknown,
         "It usually works once Slack answers normally again, within minutes."}

      "delivery_transport_unavailable" ->
        {"Ryker could not reach Slack.", :unknown, "It works once Ryker can reach Slack again."}

      "delivery_credentials_unavailable" ->
        {"Ryker had no Slack sign-in to update the message with.", :auth, nil}

      other ->
        {"Ryker could not rebuild or update the message.", :unknown,
         "Whether it works depends on the cause." <> saved_error(other)}
    end
  end

  # --- Task cards and thread statuses ----------------------------------------

  # A task's card in Slack is the same message edited in place as the task
  # moves. One Slack would not update was retried every hour for as long as
  # the task existed and listed nowhere: the message had been deleted or its
  # channel archived. Eight failed refreshes block it; Slack saying the
  # message or channel is gone blocks it at once.
  defp task_card(row, now) do
    cause = slack_cause(row, task_card_code_cause(row))

    %{
      title: "Updating a task's card stopped",
      impact: :people,
      lede: "The task's card in Slack is out of date. #{outlook_short(cause.outlook)}",
      summary: "The task's card in Slack is out of date. #{cause.short}",
      happened: [
        "Ryker keeps a card in Slack up to date as an engineering task moves, by editing the same message. Updating it stopped#{place_words(row)}."
      ],
      affects: [
        "The card shows an older state of the task. The task itself is not affected and keeps going; the request page shows its real state.",
        "People reading the thread cannot tell from the card what the task is doing now."
      ],
      tried: [
        tried(row, now),
        "Ryker retries a failed update eight times with growing waits, then stops so it does not keep editing a message it cannot update. It stops at once when Slack says the message or its channel is gone."
      ],
      if_left:
        "The card stays as it is. The task keeps going and finishes on its own; only the card in Slack is stale.",
      cause: cause,
      outlook: cause.outlook,
      outlook_note: cause.note,
      fix: cause.fix,
      retry: %{
        label: "Update the card again",
        question: "Update this task's card again?",
        effect: "Ryker rebuilds the card from what is true now and replaces it in place."
      }
    }
  end

  defp task_card_code_cause(%{summary: code}) do
    case code do
      "task_card_source_not_found" ->
        {"The task this card belonged to no longer exists.", :stuck,
         "It will stop the same way: the task's record is gone, so there is nothing to show. The card can be left as it is."}

      "delivery_rate_limited" ->
        {"Slack kept asking Ryker to slow down.", :unknown,
         "It usually works once Slack stops limiting Ryker, within minutes."}

      "delivery_transport_unavailable" ->
        {"Ryker could not reach Slack.", :unknown, "It works once Ryker can reach Slack again."}

      "delivery_credentials_unavailable" ->
        {"Ryker had no Slack sign-in to update the card with.", :auth, nil}

      "task_card_build_failed" ->
        {"Ryker hit an error in its own code while building the card.", :stuck,
         "It fails the same way until that code is fixed. The error is in Ryker's log."}

      other ->
        {"Ryker could not rebuild or update the card.", :unknown,
         "Whether it works depends on the cause." <> saved_error(other)}
    end
  end

  # Ryker shows what it is doing under a Slack thread while it works and
  # clears it when done. A status Slack refused was written again every
  # minute for as long as the thread existed. Eight failed writes block it;
  # the next thing Ryker wants to show there is a new write with its own
  # attempts, so a blocked status clears itself as soon as the work moves on.
  defp thread_status(row, now) do
    cause = slack_cause(row, thread_status_code_cause(row))

    wanted =
      case row[:desired_text] do
        text when is_binary(text) and text != "" -> "show \"#{text}\" under the thread"
        _clear -> "clear the status under the thread"
      end

    %{
      title: "Showing Ryker's status in a thread stopped",
      impact: :housekeeping,
      lede: "The status under the thread may be wrong. #{outlook_short(cause.outlook)}",
      summary: "The status under the thread may be wrong. #{cause.short}",
      happened: [
        "Ryker shows what it is doing under a Slack thread while it works and clears it when it is done. It tried to #{wanted}#{place_words(row)}, and Slack did not take it."
      ],
      affects: [
        "The thread may show an old status, or none, while Ryker works. The request itself is not affected; replies still arrive."
      ],
      tried: [
        tried(row, now),
        "Ryker retries a failed status write eight times with growing waits, then stops. The next change in what Ryker is doing there starts again on its own. It stops at once when Slack says the thread or its channel is gone."
      ],
      if_left:
        "The status under the thread stays as it is until Ryker's next change there. Nothing else waits on it.",
      cause: cause,
      outlook: cause.outlook,
      outlook_note: cause.note,
      fix: cause.fix,
      retry: %{
        label: "Write the status again",
        question: "Write this thread status again?",
        effect: "Ryker writes the same status under the same thread once more. Nothing is posted."
      }
    }
  end

  defp thread_status_code_cause(%{summary: code}) do
    case code do
      "delivery_rate_limited" ->
        {"Slack kept asking Ryker to slow down.", :unknown,
         "It usually works once Slack stops limiting Ryker, within minutes."}

      "delivery_transport_unavailable" ->
        {"Ryker could not reach Slack.", :unknown, "It works once Ryker can reach Slack again."}

      "delivery_credentials_unavailable" ->
        {"Ryker had no Slack sign-in to write the status with.", :auth, nil}

      other ->
        {"Slack did not take the status.", :unknown,
         "Whether it works depends on the cause." <> saved_error(other)}
    end
  end

  # --- Incident rooms --------------------------------------------------------

  # A room is set up step by step, each step keeping a receipt, so a retry
  # continues where it stopped and never makes a second channel or post.
  # Eight failures in total block it, and some problems block at once. The
  # invite list, name and topic are fixed when the room is requested. A room
  # whose channel is deleted is never blocked: Ryker closes it on its own.
  defp incident(row, now) do
    title = row[:title] || "the incident"
    cause = incident_cause(row)

    %{
      title: "Setting up an incident room stopped",
      impact: :people,
      lede: "No investigation is running for \"#{title}\" yet. #{outlook_short(cause.outlook)}",
      summary: "No investigation is running for \"#{title}\" yet. #{cause.short}",
      happened: [
        "#{if row[:automatic], do: "An alert rule", else: "Someone"} asked for an incident room for \"#{title}\"#{place_words(row)}. Ryker sets a room up in steps: create the channel, post its first message, invite people, set the topic, pin the card, then tell the original thread. It stopped at the step to #{setup_step(row[:setup_step])}."
      ],
      affects: [
        "The investigation starts only when the room is ready, so nothing is being investigated. Nobody in Slack was told that setup stopped.",
        "The room counts toward the limit on open incident rooms until it is set up, or until its channel is deleted in Slack, which closes it."
      ],
      tried: [
        tried(row, now),
        "Ryker tries up to eight times in all, over about two minutes, and stops at once for problems a retry cannot fix, such as an offer that changed since it was made."
      ],
      if_left:
        "The room stays half set up, no investigation starts, and it keeps counting toward the limit on open rooms. The buttons on the original message do nothing. If its channel is deleted in Slack, Ryker closes the room and frees its place.",
      cause: cause,
      outlook: cause.outlook,
      outlook_note: cause.note,
      fix: cause.fix,
      retry: %{
        label: "Continue setting up the room",
        question: "Continue setting up this incident room?",
        effect:
          "Ryker continues from the step that stopped, reusing the channel and everything already posted. The invite list, name and topic stay as they were when the room was requested."
      }
    }
  end

  defp setup_step(:channel), do: "create the channel"
  defp setup_step(:root), do: "post the room's first message"
  defp setup_step(:audience), do: "invite people"
  defp setup_step(:topic), do: "set the topic"
  defp setup_step(:pin), do: "pin the room's card"
  defp setup_step(:handoff), do: "tell the original thread"
  defp setup_step(:finalize), do: "start the investigation"
  defp setup_step(_step), do: "set it up"

  defp incident_cause(%{summary: code})
       when code in ["incident_offer_not_found", "incident_offer_stale"] do
    cause(
      "The incident offer it came from is no longer current.",
      "The room was requested from an offer that has since changed or closed, so Ryker cannot start its investigation.",
      :stuck,
      "It will stop the same way: the offer is gone. Ask for a new incident room if one is still needed."
    )
  end

  defp incident_cause(%{channel_state: state} = row) when state in [:archived, :unavailable] do
    cause(
      if(state == :archived,
        do: "Its channel was archived.",
        else: "Ryker was removed from its channel."
      ),
      "Setup can only continue in an active channel Ryker is a member of.",
      :fix_first,
      "It fails until the channel is active and Ryker is in it again. A retry before that waits silently.",
      %{
        label: if(state == :archived, do: "Unarchive the room", else: "Invite Ryker back"),
        effect:
          if(state == :archived,
            do: "Unarchive the room's channel in Slack, then continue.",
            else: "Invite Ryker back into the room's channel in Slack, then continue."
          ),
        href: room_path(row),
        link: "Open in Slack"
      }
    )
  end

  defp incident_cause(row) do
    slack_cause(
      row,
      {"Slack refused a setup step or kept failing.", :unknown,
       "Whether it works depends on the cause. It continues from where it stopped, so trying costs nothing."}
    )
  end

  defp room_path(%{channel_ref: channel} = row) when is_binary(channel) do
    case row[:destination] do
      "slack:" <> _rest = destination ->
        Slack.app_redirect(Slack.destination_workspace(destination), channel)

      _other ->
        nil
    end
  end

  defp room_path(_row), do: nil

  # A reply owed to an incident room Slack deleted can never be posted there.
  # Ryker moves it, words unchanged, to the alert thread the room was opened
  # from and posts it there on its own, so until it is moved there is nothing
  # to do and nothing to retry. Once moved it posts there like any reply: the
  # row names that thread, and Slack's answer there decides what a retry does.
  defp room_reply(%{incident_room: %{reply: :in_room, channel_name: name}} = row, now) do
    parts = delivery_parts(:message)

    cause =
      cause(
        "Its incident room ##{name} was deleted in Slack.",
        "Slack deletes a channel for good, so Ryker posts the reply in the alert thread the room was opened from instead.",
        :automatic,
        "Ryker moves it to the alert thread and posts it there on its own; nothing here needs doing."
      )

    %{
      title: parts.title,
      impact: :people,
      lede: "#{parts.affected} #{outlook_short(cause.outlook)}",
      summary: "#{parts.affected} #{cause.short}",
      happened: [parts.happened <> place_words(row) <> "."],
      affects: parts.affects,
      tried: [
        tried(row, now),
        "Ryker does not post into a deleted room again: it moves the reply to the alert thread and posts it there."
      ],
      if_left:
        "Ryker moves the reply to the alert thread the room was opened from and posts it there on its own.",
      cause: cause,
      outlook: cause.outlook,
      outlook_note: cause.note,
      fix: cause.fix,
      retry: %{label: parts.label, question: parts.question, effect: parts.effect}
    }
  end

  # Where it went, in one line: the place a person can open, not "the alert
  # thread the room was opened from".
  defp room_reply(%{incident_room: %{reply: :moved, channel_name: name}} = row, now) do
    story = delivery(row, now)

    moved =
      "Moved from the incident room ##{name}, which was deleted in Slack, to the alert thread#{alert_thread_words(row)}."

    %{story | happened: List.insert_at(story.happened, 1, moved)}
  end

  defp alert_thread_words(row) do
    case place_words(row) do
      "" -> " the room was opened from"
      words -> words
    end
  end

  # --- Approvals -------------------------------------------------------------

  # Ryker watches an approval request it made in Emisar, read-only, until
  # Emisar reports a final result, then continues the task. Outages retry
  # forever with backoff up to five minutes; a refusal a retry cannot change
  # stops the watch. Emisar keeps working without Ryker: approvers can still
  # approve and the action can still run. A watch whose task was closed is
  # closed by the monitor and never listed; replacing the account's token
  # starts watching again every watch Emisar stopped for refusing the old one.
  #
  # A task can also wait on a watch that is not stopped but cannot move: the
  # account's approval monitoring is off, or Ryker has no usable token for it.
  # Nothing listed those, so tasks waited for good. There is nothing to retry
  # there; the fix is the account, and the watch goes on by itself after it.
  defp emisar(%{stall: stall} = row, now) when stall in [:monitoring_off, :token_unavailable] do
    live = Map.get(row, :emisar) || %{}
    stalled = emisar_stall(stall, row, now)

    %{
      title: stalled.title,
      impact: :people,
      lede: stalled.lede,
      summary: stalled.summary,
      happened: [
        "A task asked Emisar to run #{action_words(row)}, and Emisar held it for approval. The task waits until Ryker sees a final result."
      ],
      cause: %{short: stalled.long},
      affects:
        Enum.reject(
          [
            "The person who asked sees the approval card frozen and hears nothing more. The task waits.",
            "Approvers can still approve or deny in Emisar, and the action may run; Ryker just will not see or report it.",
            expired_words(live[:expires_at], now)
          ],
          &is_nil/1
        ),
      tried: stalled.tried,
      if_left:
        "The task waits and the card stays frozen. The approval runs its course in Emisar without Ryker reporting it.",
      outlook: :fix_first,
      outlook_note: stalled.note,
      fix: emisar_fix(stalled.fix)
    }
  end

  defp emisar(row, now) do
    live = Map.get(row, :emisar) || %{}
    cause = emisar_cause(row, live)
    expired = expired_words(live[:expires_at], now)

    %{
      title: "Watching an approval stopped",
      impact: :people,
      lede: "Ryker no longer follows this approval. #{outlook_short(cause.outlook)}",
      summary: "Ryker no longer follows this approval, so the task waits. #{cause.short}",
      happened: [
        "A task asked Emisar to run #{action_words(row)}, and Emisar held it for approval. Ryker was watching the request so it could tell the person who asked and continue the task, and the watch stopped."
      ],
      affects:
        Enum.reject(
          [
            "The person who asked sees the approval card frozen and hears nothing more. The task waits.",
            "Approvers can still approve or deny in Emisar, and the action may run; Ryker just will not see or report it.",
            expired
          ],
          &is_nil/1
        ),
      tried: [
        if(Map.get(row, :attempt_count, 0) > 0,
          do: tried(row, now),
          else: "Ryker stopped at the first refusal."
        ),
        "Ryker keeps retrying on its own while Emisar is unreachable or busy. It stops when Emisar refuses in a way a retry cannot change."
      ],
      if_left:
        "The task waits and the card stays frozen. The approval runs its course in Emisar without Ryker reporting it.",
      cause: cause,
      outlook: cause.outlook,
      outlook_note: cause.note,
      fix: cause.fix,
      retry: %{
        label: "Watch the approval again",
        question: "Start watching this approval again?",
        effect:
          "Ryker starts watching the same approval request in Emisar again. It only reads: it does not approve, deny or run anything. When Emisar reports a final result, Ryker tells the person who asked and continues the task."
      }
    }
  end

  defp emisar_stall(:monitoring_off, _row, _now) do
    %{
      title: "Nobody is watching an approval",
      lede:
        "A task waits for this approval, but approval monitoring is off for its Emisar account.",
      summary:
        "A task waits for this approval, but approval monitoring is off for its Emisar account, so Ryker is not watching it.",
      long:
        "Approval monitoring is off for this Emisar account, so Ryker does not check on the request and will not see the decision.",
      tried: [
        "Ryker does not check on approvals for an account whose monitoring is off. It picks this one up by itself once monitoring is on again."
      ],
      note:
        "It stays like this until approval monitoring is on for the account. Then Ryker picks the approval up by itself; there is nothing to retry here.",
      fix:
        "Turn on approval monitoring for this Emisar account. Ryker then picks the approval up by itself."
    }
  end

  defp emisar_stall(:token_unavailable, row, now) do
    %{
      title: "Ryker cannot check on an approval",
      lede:
        "A task waits for this approval, but Ryker has no usable token for its Emisar account.",
      summary:
        "A task waits for this approval, but Ryker has no usable Emisar token for its account, so it cannot check on it.",
      long:
        "The account's token was removed from Ryker or can no longer be read, so every check on the request fails before it reaches Emisar.",
      tried: [
        if(Map.get(row, :attempt_count, 0) > 0,
          do: tried(row, now),
          else: "Ryker has not been able to check on it yet."
        ),
        "Ryker keeps checking every few minutes, and every check fails the same way until the token is replaced."
      ],
      note:
        "It keeps failing until the account's token is replaced. Then the next check goes out at once; there is nothing to retry here.",
      fix:
        "Replace the token for this Emisar account. Ryker then checks the approval again by itself."
    }
  end

  # A task that was closed, or whose wait was answered, closes its watch and is
  # never listed; one that is doing something else for now still refuses it.
  defp emisar_cause(%{request_state: state}, _live)
       when not is_nil(state) and state != :waiting_for_event do
    cause(
      "The task is no longer waiting for it.",
      "The task that asked for this approval has moved on, so there is nothing to continue from it now.",
      :stuck,
      "It will be refused: the task no longer waits for this approval."
    )
  end

  # Monitoring switched off for the connection turns any retry into one that
  # nothing would watch, whatever stopped it.
  defp emisar_cause(row, live) do
    base = emisar_refusal(row[:summary], row, live)

    if live[:monitored] == false and base.outlook in [:ready, :unknown] do
      cause(
        base.short,
        base.long,
        :fix_first,
        "Approval monitoring is off for this Emisar connection, so nothing would watch it.",
        emisar_fix("Turn on approval monitoring for this connection, then watch again.")
      )
    else
      base
    end
  end

  defp emisar_refusal("emisar_approval_identity_mismatch", _row, _live) do
    cause(
      "Emisar reported a different run for this request.",
      "Emisar answered with a run that doesn't match the request Ryker made, so Ryker stopped instead of reporting the wrong result.",
      :stuck,
      "It will stop the same way: the identity will not match."
    )
  end

  defp emisar_refusal(code, row, live) when code in ["emisar_http_401", "emisar_http_403"],
    do: emisar_token(row, live)

  defp emisar_refusal("emisar_http_404", _row, _live) do
    cause(
      "Emisar no longer knows this request.",
      "Emisar answered \"not found\" for the approval request.",
      :unknown,
      "It works only if the Emisar address is wrong and has been corrected since."
    )
  end

  defp emisar_refusal("emisar_review_unreadable", _row, _live) do
    cause(
      "Emisar's answer has a shape this version of Ryker cannot read.",
      "Emisar sent a review in a format Ryker does not accept.",
      :stuck,
      "It will stop the same way until Ryker is upgraded to read it."
    )
  end

  defp emisar_refusal("invalid_emisar_client", _row, _live) do
    cause(
      "The Emisar connection is not set up correctly.",
      "Ryker could not build a client for this Emisar connection.",
      :fix_first,
      "It fails until the Emisar connection is fixed.",
      emisar_fix("Check the Emisar connection in Emisar settings, then watch again.")
    )
  end

  defp emisar_refusal("emisar_approval_presentation_failed", _row, _live) do
    cause(
      "Ryker could not update the approval card.",
      "Emisar answered, but updating the card in the conversation failed in a way a retry cannot change.",
      :unknown,
      "It works if the conversation and Slack connection are healthy now."
    )
  end

  defp emisar_refusal(code, _row, _live) do
    cause(
      "Emisar refused, or answered in a way Ryker did not expect.",
      "The watch stopped on an answer Ryker cannot act on." <> saved_error(code),
      :unknown,
      "Whether it works depends on the cause."
    )
  end

  defp emisar_token(row, live) do
    if renewed_since?(live[:token_changed_at], row[:updated_at]) do
      cause(
        "Emisar refused Ryker's token then, and the token was replaced since.",
        "Emisar refused Ryker's token when it checked on the approval.",
        :ready,
        "It should work: the Emisar token was replaced after this stopped."
      )
    else
      cause(
        "Emisar refused Ryker's token.",
        "Emisar refused Ryker's token when it checked on the approval: it was revoked or lacks access.",
        :fix_first,
        "It fails until Ryker has a working Emisar token.",
        emisar_fix(
          "Replace the Emisar token in Emisar settings. Ryker then watches the approval again by itself."
        )
      )
    end
  end

  defp emisar_fix(effect),
    do: %{
      label: "Fix the Emisar connection",
      href: @emisar_settings,
      link: "Open Emisar settings",
      effect: effect
    }

  defp action_words(%{action_id: action}) when is_binary(action), do: "\"#{action}\""
  defp action_words(_row), do: "an action"

  defp expired_words(%DateTime{} = expires, now) do
    if DateTime.compare(expires, now) == :lt do
      "The approval window ended #{ShortTime.text(expires, now)}; Emisar has settled it without Ryker."
    end
  end

  defp expired_words(_expires, _now), do: nil

  # --- Pull requests ---------------------------------------------------------

  # Temporary failures retry, but remote conflicts and revoked approval wait
  # for a person. The cause owns that distinction on every projection.
  defp publication(row, now) do
    cause = publication_cause(row)

    %{
      title: "Opening a pull request stopped",
      impact: :people,
      lede:
        "The change is ready, but no pull request exists yet. #{outlook_short(cause.outlook)}",
      summary: "The change is ready, but no pull request exists yet. #{cause.short}",
      happened: [
        "A code task finished a change in #{repository_words(row)}. Ryker reviews such a change and then opens a draft pull request for it, and that stopped."
      ],
      affects: [
        "The person who asked has no pull request. The task card in the conversation says it needs attention.",
        "Until it is published, the worker keeps the task's working copy."
      ],
      tried: [tried(row, now)],
      if_left: cause[:left] || cause.note,
      cause: cause,
      outlook: cause.outlook,
      outlook_note: cause.note,
      fix: cause.fix,
      alternative:
        row[:episode_id] &&
          %{
            label: "Open the task",
            href: Paths.request(row.episode_id),
            link: "Open the request",
            effect: "Inspect the task's current state and available recovery actions."
          }
    }
  end

  defp publishing_configured?(%{configured: true}), do: true
  defp publishing_configured?(_publishing), do: false

  defp publication_cause(%{
         summary: "publication_worker_retry",
         diagnosis: %{stage: stage, http_status: status}
       }) do
    response = if status == 0, do: "", else: " The request returned HTTP #{status}."

    cause(
      "The worker failed while #{stage}.",
      "The worker's latest saved publication failure was while #{stage}." <> response,
      :automatic,
      "Ryker retains the reviewed commit and retries the same publication. No new task or policy approval is needed."
    )
  end

  defp publication_cause(%{summary: "publication_repository_not_configured"} = row) do
    if publishing_configured?(row[:publishing]) do
      cause(
        "The repository was not set up for pull requests, and it is now.",
        "Ryker could not publish to #{repository_words(row)}: pull requests were not set up for it. They are now.",
        :automatic,
        "It should go through on Ryker's next attempt, within a minute."
      )
    else
      cause(
        "Pull requests are not set up for #{repository_words(row)}.",
        "Ryker needs a connected GitHub App with access to the repository and pull requests turned on. #{Wording.capitalize(repository_words(row))} is missing one of them.",
        :fix_first,
        "It goes through on its own once the repository is set up; nothing else is needed.",
        %{
          label: "Set up pull requests",
          href: @github_settings,
          link: "Open GitHub settings",
          effect:
            "Connect the GitHub App to #{repository_words(row)} and turn on pull requests in GitHub settings. Ryker publishes on its next attempt."
        }
      )
    end
  end

  # A closed session no longer arrives here: that answer ends the publication.
  # What is left is an answer Ryker could not read.
  defp publication_cause(%{summary: "publication_coop_protocol_error"}) do
    cause(
      "The worker's answer about the change did not match what Ryker expected.",
      "Ryker reviews a change in the worker session that made it. The worker's answer about that session or its review did not match what Ryker recorded, so Ryker did not use it.",
      :automatic,
      "Ryker keeps retrying on its own. If it never succeeds, open the task and discard it or review the latest state."
    )
  end

  defp publication_cause(%{summary: "publication_credentials_unavailable"}) do
    cause(
      "Ryker has no working GitHub access to publish with.",
      "GitHub refused Ryker's app credentials for this repository: the app was removed, suspended or lost access.",
      :fix_first,
      "It goes through on its own once GitHub access is restored.",
      %{
        label: "Restore GitHub access",
        href: @github_settings,
        link: "Open GitHub settings",
        effect:
          "Reconnect the GitHub App, or install it on this repository again. Ryker publishes on its next attempt."
      }
    )
  end

  defp publication_cause(%{summary: "publication_authorization_revoked"}) do
    cause(
      "Ryker could not authorize this publication.",
      "Ryker could not confirm it may publish this reviewed change, so it did not publish it.",
      :fix_first,
      "Automatic retries have stopped. Review latest state on the task checks the change again before a new draft, or discard it."
    )
  end

  # Coop never pushes to a branch whose pull request someone else opened, even
  # once it is closed, and names the newest such pull request.
  defp publication_cause(%{summary: "publication_branch_has_closed_pull_request"} = row) do
    closed =
      case row[:diagnosis] do
        %{closed_pull_request: %{number: number, url: url}} when is_binary(url) ->
          "pull request ##{number} (#{url})"

        %{closed_pull_request: %{number: number}} ->
          "pull request ##{number}"

        _unnamed ->
          "pull request"
      end

    cause(
      "The draft's branch already has a closed #{closed} that Ryker did not open.",
      "Someone else opened that pull request from the branch Ryker chose for this draft, and it was closed. Ryker never reuses such a branch, so it opened no pull request.",
      :fix_first,
      "Automatic retries have stopped. Review latest state on the task publishes the change on a new branch, or discard it."
    )
  end

  # Coop refused with a code this version of Ryker does not know. Coop's rule
  # for that is a final refusal, and its answer is a new branch.
  defp publication_cause(%{summary: "publication_refused"}) do
    cause(
      "The worker refused to publish this change, for a reason this version of Ryker doesn't recognise.",
      "The worker finished the publish as refused. Asking again with the same request gets the same answer, so Ryker stopped. Ryker's log names the worker's reason.",
      :fix_first,
      "Automatic retries have stopped. Review latest state on the task publishes the change on a new branch, or discard it."
    )
  end

  defp publication_cause(%{summary: "publication_push_outcome_unverified"}) do
    cause(
      "The push outcome could not be confirmed.",
      "Ryker attempted to push the reviewed commit, then lost confirmation and could not recheck the result. The commit may already be on the PR.",
      :fix_first,
      "Check the PR and its commit history before starting another fix. Automatic publication has stopped."
    )
  end

  defp publication_cause(%{summary: code})
       when code in [
              "publication_branch_already_exists",
              "publication_branch_changed",
              "publication_existing_pull_request_changed",
              "publication_pull_request_mismatch"
            ] do
    cause(
      "Its branch or pull request changed on GitHub.",
      "Someone changed the branch or pull request on GitHub after Ryker created it, so Ryker stopped to avoid overwriting their work.",
      :fix_first,
      "Ryker stopped retrying this. Choose on the task card whether to review the latest state or discard.",
      nil
    )
  end

  defp publication_cause(%{summary: code}) when code in ["publication_patch_contains_secret"] do
    cause(
      "The change looks like it contains a secret.",
      "Ryker will not publish a change that appears to contain a secret.",
      :stuck,
      "It will stop the same way. Discard the change from the task card, or ask for it again without the secret."
    )
  end

  defp publication_cause(row) do
    cause(
      "Something failed while reviewing or publishing the change.",
      "The saved error does not name a cause Ryker can describe." <> saved_error(row[:summary]),
      :automatic,
      "Ryker keeps retrying on its own. If it never succeeds, open the task and discard or review it again."
    )
  end

  defp repository_words(%{source: repository})
       when is_binary(repository) and repository != "no repository",
       do: "the #{repository} repository"

  defp repository_words(_row), do: "the repository"

  # --- Learning --------------------------------------------------------------

  # Only a batch that nothing will move lands here; one still reconciling a
  # run moves on by itself and is not listed. Replies never wait on learning.
  defp learning(row, now) do
    cause = learning_cause(row)
    messages = Wording.count(row[:input_count] || 0, "message")

    %{
      title: "Learning from a conversation stopped",
      impact: :housekeeping,
      lede:
        "Ryker could not learn from #{messages} here. Decide whether it tries once more or leaves them unlearned.",
      summary: "Ryker is not learning from #{messages} in this conversation. #{cause.short}",
      happened: ["Learning what is worth remembering from #{messages} in this conversation."],
      affects: ["Only learning: replies are unaffected, and newer messages are learned as usual."],
      tried: [
        tried(row, now) <> " It does not start again on its own: each start is a model call."
      ],
      if_left: "These messages stay unlearned, and Ryker stops asking you about them.",
      cause: cause,
      outlook: cause.outlook,
      outlook_note: cause.note,
      fix: learning_fix(row, cause)
    }
  end

  # A topic that lost its sources stops every start the same way, so the step
  # that moves the batch is relearning that topic, not granting another start.
  defp learning_fix(%{summary: "knowledge_target_unavailable", relearn_path: path}, _cause)
       when is_binary(path),
       do: %{
         person: true,
         label: "Relearn the topic",
         href: path,
         effect:
           "Relearn the topic on Learned from the messages that still exist. One more start can then update it with these messages."
       }

  defp learning_fix(_row, %{outlook: :stuck}), do: nil

  defp learning_fix(row, _cause),
    do: %{
      person: true,
      label: "Grant one more start",
      href: row[:learning_path],
      link: "Open its attempts",
      effect:
        "The Learning page shows why each attempt stopped. Grant one more start there and Ryker reads these messages again with the learning settings in place now."
    }

  # Every start was used: the last attempt's own error says why, in words.
  defp learning_cause(%{summary: "learning_retry_exhausted"} = row) do
    cause(
      "Every start it was given was used, and each attempt stopped.",
      attempt_error_words(row[:attempt_error]),
      :unknown,
      "Another start works if what stopped the attempts has changed."
    )
  end

  defp learning_cause(%{summary: "knowledge_target_unavailable", relearn_path: path})
       when is_binary(path) do
    cause(
      "A learned topic these messages would update lost the messages it was learned from.",
      "Ryker does not change a topic whose own messages changed, were removed or expired, so every attempt stopped on it.",
      :fix_first,
      "Another start stops the same way until the topic is relearned from messages that still exist."
    )
  end

  defp learning_cause(%{summary: "knowledge_target_unavailable"}) do
    cause(
      "The topic it stopped on has been relearned or forgotten since.",
      "A learned topic these messages would update had lost the messages it was learned from. It has since been relearned from messages that still exist, or forgotten.",
      :ready,
      "One more start can now read these messages."
    )
  end

  defp learning_cause(%{summary: "learning_provider_limited"}) do
    cause(
      "The model provider rate-limited the learning attempt.",
      "The worker confirmed that the attempt stopped. Its source messages are still saved.",
      :unknown,
      "Grant one more start to retry after the provider cooldown."
    )
  end

  defp learning_cause(%{summary: "knowledge_match_ambiguous"}) do
    cause(
      "More than one learned topic fits these messages.",
      "The messages matched more learned topics than Ryker can safely choose between.",
      :unknown,
      "Another start may settle on one topic; each attempt says which topics fit."
    )
  end

  defp learning_cause(%{summary: "learning_capacity_exceeded"}) do
    cause(
      "These messages and the history they build on are too large to learn from at once.",
      "One learning request has a size limit, and these messages with the topic history they extend go over it.",
      :stuck,
      "Another start reads the same messages and stops the same way."
    )
  end

  defp learning_cause(%{summary: "learning_context_stale"} = row) do
    cause(
      "A topic changed while Ryker was learning.",
      attempt_error_words(row[:attempt_error] || "learning_context_stale"),
      :unknown,
      "Another start uses the current topics."
    )
  end

  defp learning_cause(_row) do
    cause(
      "Learning could not finish.",
      "The attempts stopped without a change Ryker could save.",
      :unknown,
      "Each attempt on the Learning page says what stopped it."
    )
  end

  # --- Anything else ---------------------------------------------------------

  defp generic(row, now) do
    %{
      title: "#{kind_name(row.kind)} stopped",
      impact: :people,
      lede: "This stopped before Ryker could confirm it finished.",
      summary: "This stopped before Ryker could confirm it finished.",
      happened: ["The operation stopped before Ryker could confirm it had finished."],
      affects: ["Open the request to see who is waiting on it."],
      tried: [tried(row, now)],
      if_left: "It stays stopped. Ryker does not retry it by itself.",
      outlook: :unknown,
      outlook_note: "Whether it works depends on the cause, which the saved error does not name.",
      retry: %{
        label: "Try again",
        question: "Try this again?",
        effect: "Ryker runs the step that stopped once more."
      }
    }
  end

  # ---------------------------------------------------------------------------
  # Shared words

  defp attempt_error_words(nil), do: "Each attempt ended without a change Ryker could save."
  defp attempt_error_words(code), do: "The last attempt: " <> LearningActivity.error(code)

  defp tried(row, now) do
    when_text =
      case Map.get(row, :updated_at) do
        nil -> ""
        at -> ", most recently #{ShortTime.text(at, now)}"
      end

    case Map.get(row, :attempt_count, 0) do
      count when not is_integer(count) or count <= 0 -> "Ryker has no count of its attempts."
      1 -> "Ryker tried once#{when_text}."
      count -> "Ryker tried #{count} times#{when_text}."
    end
  end

  defp attempt_words(row) do
    case Map.get(row, :attempt_count, 0) do
      1 -> "once"
      count -> "#{count} times"
    end
  end

  defp outlook_short(:ready), do: "A retry should work now."
  defp outlook_short(:unknown), do: "Check the cause before retrying."
  defp outlook_short(:fix_first), do: "A retry fails until the cause is fixed."
  defp outlook_short(:stuck), do: "A retry would stop the same way."
  defp outlook_short(:automatic), do: "Ryker is still retrying on its own."

  # A reply that goes out much later than it was written says so on the
  # confirmation, because Slack will show it without a note.
  defp late(%{updated_at: at}, now) when not is_nil(at) do
    if DateTime.diff(now, UTCDateTime.to_utc(at), :second) >= 3_600,
      do: " (it stopped #{age(at, now)} ago)",
      else: ""
  end

  defp late(_row, _now), do: ""

  defp late_sentence(%{updated_at: at}, now, :message) when not is_nil(at) do
    if DateTime.diff(now, UTCDateTime.to_utc(at), :second) >= 3_600,
      do: " It arrives #{age(at, now)} late, with no note saying so.",
      else: ""
  end

  defp late_sentence(_row, _now, _kind), do: ""

  defp place_words(row) do
    case place(row) do
      nil -> ""
      "Direct conversation" -> " in a direct conversation"
      "GitHub" -> " on GitHub"
      "Webhook" -> " from a webhook"
      name -> " in #{name}"
    end
  end

  defp seen(%{last_seen_at: %DateTime{} = at}), do: " since #{UTCDateTime.readable(at)}"
  defp seen(_worker), do: " yet"

  defp worker_now(nil), do: nil
  defp worker_now(%{enrolled: false}), do: "Removed from Ryker"

  defp worker_now(%{reporting: true}), do: "Reporting"

  defp worker_now(%{last_seen_at: %DateTime{} = at}),
    do: "Not reporting since #{UTCDateTime.readable(at)}"

  defp worker_now(_worker), do: "Not reporting"

  defp words(code), do: String.replace(code, "_", " ")
end
