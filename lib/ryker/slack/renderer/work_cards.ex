defmodule Ryker.Slack.Renderer.WorkCards do
  @moduledoc """
  The incident-room and task cards: one pinned or threaded status anchor per
  piece of work, with the exact controls the host authorized for it.
  """
  import Ryker.Slack.Renderer.Blocks
  import Ryker.Slack.Renderer.Fields
  alias Ryker.Crypto
  alias Ryker.Records
  alias Ryker.Slack.Renderer.TaskPublication
  alias Ryker.Slack.TaskCardDetails

  @goal_states Records.InvestigationPayload.goal_states()
  # A room that set more goals than this is not asking a responder to read them
  # all on a phone; the projection sends the first eight, each compacted.
  @incident_goals 8
  @goal_outcome 200
  @incident_statuses ~w(provisioning investigating action_required waiting_for_input waiting_for_event stopping resolved cancelled paused)
  @task_statuses ~w(queued working waiting_for_input waiting_for_event blocked verification_incomplete action_required stopping stopped reviewing ready_to_publish published completed discarded cancelled)
  # Every key a task card may carry. The function head requires all but the
  # optional links, the request and the resume reference.
  @task_fields ~w(action_needed controls publication question_url repository repository_url request resume_ref stages status summary task_ref title ui_revision updated_at verification verification_only)
  # The work document is shared with the control-plane card, which owns diff
  # reading. `view_diff` stays a valid document control there and never becomes
  # a Slack control: Slack links out and never pages a patch.
  @work_controls ~w(stop resume view_diff close timeline evidence handoff recovery postmortem)
  @work_buttons ~w(stop resume close)
  @record_controls ~w(timeline evidence handoff recovery postmortem)

  @spec incident_room(map()) :: {:ok, map()} | {:error, term()}
  def incident_room(
        %{
          "action_needed" => action_needed,
          "alert" => alert,
          "controls" => controls,
          "goals" => goals,
          "opened_at" => opened_at,
          "opened_by" => opened_by,
          "repository" => repository,
          "room_ref" => room_ref,
          "source_channel_ref" => source_channel_ref,
          "status" => status,
          "summary" => summary,
          "title" => title,
          "ui_revision" => ui_revision,
          "updated_at" => updated_at
        } = room
      )
      when map_size(room) == 14 and status in @incident_statuses do
    with :ok <- incident_reference(room_ref),
         :ok <- bounded_text(opened_by, 1_024),
         :ok <- optional_bounded_text(repository, 256),
         :ok <- bounded_text(title, 200),
         :ok <- bounded_text(summary, 2_000),
         :ok <- optional_bounded_text(action_needed, 2_000),
         true <- slack_reference?(source_channel_ref),
         :ok <- incident_alert(alert),
         :ok <- incident_goals(goals),
         :ok <- work_controls(controls),
         # An incident card carries no recovery fingerprint to resume against.
         :ok <- resume_reference(nil, controls),
         :ok <- positive_integer(ui_revision),
         :ok <- iso8601(opened_at),
         :ok <- iso8601(updated_at) do
      label = incident_status_label(status)

      # The title first, as on a task card: Slack cuts a notification short.
      text =
        "#{escape(title)}: #{label}. #{escape(summary)}" <> action_needed_text(action_needed)

      # Who opened it, from where and when, in Slack's own mentions and dates. The
      # card printed the source's channel and message ids, the request's state
      # name, the session number, the room's id, "Severity: not supplied" on every
      # card and a footer about "the durable status anchor" (2026-10-04 review).
      blocks =
        [
          section("*Incident · #{escape(title)}*\n_Status: #{escape(label)}_"),
          section(escape(summary)),
          incident_alert_block(alert),
          incident_goals_block(goals),
          incident_action_block(action_needed),
          if(repository, do: fact_fields([{"Repository", %{"ref" => repository, "url" => nil}}])),
          work_controls_block(room_ref, controls, :incident, nil),
          context(
            "Opened by #{opener(opened_by)} from <##{source_channel_ref}> · " <>
              "#{slack_date(opened_at)} · Updated #{slack_date(updated_at)}"
          )
        ]
        |> Enum.reject(&is_nil/1)

      {:ok, %{"blocks" => blocks, "text" => text}}
    else
      _invalid -> {:error, {:invalid_slack_render, :incident_room}}
    end
  end

  def incident_room(_room), do: {:error, {:invalid_slack_render, :incident_room}}

  defp opener("slack:user:" <> user_ref) do
    if slack_reference?(user_ref), do: mention(user_ref), else: "a teammate"
  end

  defp opener("slack:app:" <> _app_ref), do: "an alert"
  defp opener(_actor_ref), do: "Ryker"

  # "What have we actually established" is the whole question on an incident
  # card, so it lists each goal with where it stands, bounded, in the order the
  # investigation set them.
  defp incident_goals_block([]), do: nil

  defp incident_goals_block(goals) do
    rendered =
      Enum.map_join(goals, "\n", fn goal ->
        "#{TaskCardDetails.goal_glyph(goal["state"])} #{escape(goal["outcome"])}#{incident_goal_detail(goal["detail"])}"
      end)

    section("*What this investigation is establishing*\n#{rendered}")
  end

  defp incident_goal_detail(nil), do: ""
  defp incident_goal_detail(detail), do: " · #{escape(detail)}"

  @spec task_card(map()) :: {:ok, map()} | {:error, term()}
  def task_card(
        %{
          "action_needed" => action_needed,
          "controls" => controls,
          "publication" => publication,
          "repository" => repository,
          "stages" => _stages,
          "status" => status,
          "summary" => summary,
          "task_ref" => task_ref,
          "title" => title,
          "ui_revision" => ui_revision,
          "updated_at" => updated_at
        } = task
      )
      when status in @task_statuses do
    repository_url = Map.get(task, "repository_url")

    with true <- Map.keys(task) -- @task_fields == [],
         :ok <- work_controls(controls),
         :ok <- resume_reference(task["resume_ref"], controls),
         true <- TaskCardDetails.valid?(task),
         :ok <- task_reference(task_ref),
         :ok <- bounded_text(repository, 256),
         :ok <- bounded_text(summary, 2_000),
         :ok <- bounded_text(title, 200),
         :ok <- optional_bounded_text(action_needed, 2_000),
         :ok <- optional_bounded_text(task["verification"], 500),
         :ok <- optional_https_url(repository_url),
         :ok <- optional_https_url(task["question_url"]),
         :ok <- TaskPublication.validate(publication),
         :ok <- positive_integer(ui_revision),
         :ok <- iso8601(updated_at) do
      label = task_status_label(status)

      # Slack truncates a notification, so what survives is the front of this
      # string: the title, which is how a person recognizes the work.
      text =
        "#{escape(title)}: #{label}. " <>
          task_summary(status, summary, task["verification"]) <>
          notice_text(status, action_needed)

      {publication_blocks, controls_block} =
        one_row(
          TaskPublication.blocks(task_ref, repository, publication, task["stages"]),
          work_controls_block(task_ref, controls, :task, task["resume_ref"])
        )

      blocks =
        ([section("*#{escape(title)}*"), verification_result(task)] ++
           TaskCardDetails.blocks(task) ++
           [
             stopped_line(status, action_needed),
             fact_fields([{"Repository", %{"ref" => repository, "url" => repository_url}}])
           ] ++
           publication_blocks ++
           [
             verification_line(status, task["verification"]),
             action_line(status, action_needed, task["question_url"]),
             controls_block,
             context("_Updated #{display_time(updated_at)}_")
           ])
        |> Enum.reject(&is_nil/1)

      {:ok, %{"blocks" => blocks, "text" => text}}
    else
      _invalid -> {:error, {:invalid_slack_render, :task_card}}
    end
  end

  def task_card(_task), do: {:error, {:invalid_slack_render, :task_card}}

  defp task_reference(value) do
    if is_binary(value) and Regex.match?(~r/\Atask-card:[A-Za-z0-9_.:-]{1,240}\z/, value),
      do: :ok,
      else: {:error, :invalid_task_reference}
  end

  defp work_controls(controls) do
    if unique_subset?(controls, @work_controls), do: :ok, else: {:error, :invalid_work_controls}
  end

  # A resume button is only as safe as the fingerprint it carries, so the card
  # may not offer the control without one, and may not carry one it cannot use.
  defp resume_reference(nil, controls) do
    if "resume" in controls, do: {:error, :invalid_work_controls}, else: :ok
  end

  defp resume_reference(reference, controls) when is_binary(reference) do
    with true <- "resume" in controls,
         [work_ref, fingerprint] <- String.split(reference, "|", parts: 2),
         :ok <- task_reference(work_ref),
         true <- Crypto.sha256_hex?(fingerprint) do
      :ok
    else
      _invalid -> {:error, :invalid_work_controls}
    end
  end

  defp resume_reference(_reference, _controls), do: {:error, :invalid_work_controls}

  # The task's own buttons and its "…" menu join the publication's row when it has one
  # (Andrew, 2026-09-30: "can ... button be in the same row?").
  defp one_row(publication_blocks, nil), do: {publication_blocks, nil}

  defp one_row(publication_blocks, %{"elements" => controls} = controls_block) do
    case List.last(publication_blocks) do
      %{"type" => "actions", "elements" => elements} = row ->
        {List.replace_at(publication_blocks, -1, %{row | "elements" => elements ++ controls}),
         nil}

      _no_row ->
        {publication_blocks, controls_block}
    end
  end

  defp work_controls_block(_work_ref, [], _kind, _resume_ref), do: nil

  defp work_controls_block(work_ref, controls, kind, resume_ref) do
    buttons =
      controls
      |> Enum.filter(&(&1 in @work_buttons))
      |> Enum.map(&work_button(&1, if(&1 == "resume", do: resume_ref, else: work_ref), kind))

    records = Enum.filter(controls, &(&1 in record_controls(kind)))

    elements =
      buttons ++
        evidence_button(work_ref, controls, kind) ++
        if records == [], do: [], else: [work_record_overflow(work_ref, records)]

    actions("#{work_ref}:controls", elements)
  end

  # What an investigation found is the subject of its card, so an incident opens
  # its evidence in one tap. A task's records are the aside to its work and stay
  # in the menu.
  defp record_controls(:incident), do: @record_controls -- ["evidence"]
  defp record_controls(_kind), do: @record_controls

  defp evidence_button(work_ref, controls, :incident) do
    if "evidence" in controls,
      do: [plain_button("ryker_open_evidence", "Open evidence", "#{work_ref}|evidence")],
      else: []
  end

  defp evidence_button(_work_ref, _controls, _kind), do: []

  # Only a control that throws work away is red (Andrew, 2026-09-30: "not too many red buttons in
  # the same state?"). Stopping a run or closing work keeps the task, its notes and its working
  # copy, and each still asks first.
  defp work_button("stop", work_ref, _kind) do
    button(
      "ryker_stop_work",
      "Stop current run",
      work_ref,
      nil,
      "Stop current run",
      "Cancel only the active agent turn. The task, session context, queue, and working copy remain available for a later correction.",
      "Stop run"
    )
  end

  # Pressing this carries the recovery fingerprint of the turn the card was
  # rendered against, so a stale card cannot restart work that has already
  # moved on. It starts a new run in which the model works on the task again,
  # so it says that, in the words the Failures page uses for the same step:
  # this dialog once promised that nothing already done would be repeated.
  defp work_button("resume", resume_ref, _kind) do
    button(
      "ryker_resume_work",
      "Run the task again",
      resume_ref,
      "primary",
      "Run this task again?",
      "Ryker starts the task again as a new run, and the model works on it again. Changes the stopped run did not save may be lost, so save any unfinished changes you need first.",
      "Run the task again"
    )
  end

  defp work_button("close", work_ref, :incident) do
    button(
      "ryker_close_work",
      "Close incident",
      work_ref,
      nil,
      "Close incident",
      "Stop remaining agent work and close this incident. Its durable record and retained repository state remain available.",
      "Close incident"
    )
  end

  defp work_button("close", work_ref, :task) do
    button(
      "ryker_close_work",
      "Close task",
      work_ref,
      nil,
      "Close task",
      "Stop remaining agent work and close this task. Its durable record and retained repository state remain available.",
      "Close task"
    )
  end

  defp work_record_overflow(work_ref, records) do
    %{
      "action_id" => "ryker_work_record",
      "options" => Enum.map(records, &work_record_option(work_ref, &1)),
      "type" => "overflow"
    }
  end

  defp work_record_option(work_ref, kind) do
    label =
      case kind do
        "timeline" -> "Timeline"
        "evidence" -> "Evidence"
        "handoff" -> "Handoff summary"
        "recovery" -> "Review recovery"
        "postmortem" -> "Postmortem draft"
      end

    %{"text" => plain_text(label), "value" => "#{work_ref}|#{kind}"}
  end

  defp task_status_label("queued"), do: "Queued"
  defp task_status_label("working"), do: "Working"
  defp task_status_label("waiting_for_input"), do: "Waiting for input"
  defp task_status_label("waiting_for_event"), do: "Waiting for verification"
  defp task_status_label("blocked"), do: "Verification blocked"
  defp task_status_label("verification_incomplete"), do: "Verification stopped"
  defp task_status_label("action_required"), do: "Action required"
  defp task_status_label("stopping"), do: "Stopping current work"
  defp task_status_label("stopped"), do: "Stopped"
  # Every publication status folded in here is a step before the change is
  # public. "Review or publication in progress" named the host's two internal
  # phases and left the reader unable to say when they would see it.
  defp task_status_label("reviewing"), do: "Checking the change before it is published"
  defp task_status_label("ready_to_publish"), do: "Reviewed and ready for operator publication"
  defp task_status_label("published"), do: "Draft pull request published"
  defp task_status_label("completed"), do: "Completed"
  defp task_status_label("discarded"), do: "Discarded"
  defp task_status_label("cancelled"), do: "Closed"

  defp incident_status_label("provisioning"), do: "Provisioning"
  defp incident_status_label("investigating"), do: "Investigating"
  defp incident_status_label("action_required"), do: "Action required"
  defp incident_status_label("waiting_for_input"), do: "Waiting for input"
  defp incident_status_label("waiting_for_event"), do: "Waiting for verification"
  defp incident_status_label("stopping"), do: "Stopping current work"
  defp incident_status_label("resolved"), do: "Resolved"
  defp incident_status_label("cancelled"), do: "Cancelled"
  defp incident_status_label("paused"), do: "Paused"

  defp incident_alert(nil), do: :ok

  defp incident_alert(%{"impact" => impact, "verdict" => verdict} = alert)
       when map_size(alert) == 2 do
    with :ok <- bounded_text(impact, 1_000) do
      bounded_text(verdict, 120)
    end
  end

  defp incident_alert(_alert), do: {:error, :invalid_incident_alert}

  defp incident_alert_block(nil), do: nil

  defp incident_alert_block(%{"impact" => impact, "verdict" => verdict}) do
    section("*Latest alert assessment · #{escape(verdict)}*\n#{escape(impact)}")
  end

  defp incident_action_block(nil), do: nil
  defp incident_action_block(value), do: section(":warning: *Action needed*\n#{escape(value)}")

  # The question a task waits on, with a link to where it was asked: the card
  # worked the link out and never showed it (2026-10-04 review).
  defp task_action_block(value, nil), do: incident_action_block(value)
  defp task_action_block(nil, _question_url), do: nil

  defp task_action_block(value, question_url) do
    section(
      ":warning: *Action needed*\n#{escape(value)}\n#{link(question_url, "Open the question")}"
    )
  end

  # A run a person stopped says so plainly under its progress, as the approved
  # mock put it (V2, 2026-10-12): under a warning sign it read like a fault.
  # Anything else that needs a person keeps the warning.
  defp stopped_line("stopped", value) when is_binary(value), do: section(escape(value))
  defp stopped_line(_status, _value), do: nil

  defp action_line("stopped", _value, _question_url), do: nil
  defp action_line(_status, value, question_url), do: task_action_block(value, question_url)

  defp notice_text("stopped", value) when is_binary(value), do: " " <> escape(value)
  defp notice_text(_status, value), do: action_needed_text(value)

  # A finished check's result belongs above a potentially long request.
  # Progress notes written while the worker was running can now be stale.
  defp verification_result(%{"status" => "verification_incomplete", "verification" => text})
       when is_binary(text),
       do: section("*Verification stopped*\n#{escape(text)}")

  defp verification_result(_task), do: nil

  defp task_summary("verification_incomplete", _summary, text) when is_binary(text),
    do: escape(text)

  defp task_summary(_status, summary, text), do: escape(summary) <> verification_text(text)

  defp verification_line("verification_incomplete", _text), do: nil
  defp verification_line(_status, nil), do: nil
  defp verification_line("blocked", text), do: section("*Verification blocked*\n#{escape(text)}")
  defp verification_line(_status, text), do: section("*Verification*\n#{escape(text)}")

  defp verification_text(nil), do: ""
  defp verification_text(value), do: " Verification: #{escape(value)}"

  # Slack reads the notification line as markup too, so it escapes the same
  # values the blocks do.
  defp action_needed_text(nil), do: ""
  defp action_needed_text(value), do: " Action needed: #{escape(value)}"

  defp incident_goals(goals) when is_list(goals) and length(goals) <= @incident_goals do
    if Enum.all?(goals, &incident_goal?/1), do: :ok, else: {:error, :invalid_incident_goals}
  end

  defp incident_goals(_goals), do: {:error, :invalid_incident_goals}

  defp incident_goal?(
         %{"detail" => detail, "id" => id, "outcome" => outcome, "state" => state} = goal
       )
       when map_size(goal) == 4 and state in @goal_states do
    bounded_text(id, 120) == :ok and bounded_text(outcome, @goal_outcome) == :ok and
      optional_bounded_text(detail, @goal_outcome) == :ok
  end

  defp incident_goal?(_goal), do: false

  defp incident_reference(value) do
    if is_binary(value) and Regex.match?(~r/\Aincident-room:[0-9a-f-]{36}\z/, value),
      do: :ok,
      else: {:error, :invalid_incident_reference}
  end
end
