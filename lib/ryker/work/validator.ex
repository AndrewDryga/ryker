defmodule Ryker.Work.Validator do
  @moduledoc """
  Deterministic semantic admission for one universal final candidate.

  This validator gates only host-owned facts: references exist, an explicit
  human request is not silently dropped, and a waiting outcome names the exact
  durable wait that will resume it. It deliberately does not grade arbitrary
  prose, infer cause, or impose alert-specific checklists.
  """
  alias Ryker.Artifacts
  alias Ryker.CoopFleet
  alias Ryker.Maps
  alias Ryker.Reference
  alias Ryker.Slack
  alias Ryker.UTCDateTime
  alias Ryker.Work
  alias Ryker.Work.{Final, Result}

  @context_fields ~w(artifact_delivery_supported artifact_metadata artifact_refs execution_mode guidance_requirements open_required_goals read_only_checks_open records saved_issue_reply settlement_choices slack_mentions visible_reply_required workspace)
  @shadow_record_kinds ~w(evidence coverage finding progress alert_assessment)
  @artifact_filename ~r/\b[\p{L}\p{N}][\p{L}\p{N}_.() -]*\.(?:png|jpe?g|gif|webp|svg|pdf|csv|xlsx?|docx?|pptx?|zip)\b/iu
  @artifact_action ~r/(?:\A|[.!?]\s+)(?:I(?:'ve| have)?|we(?:'ve| have)?|Ryker has)?\s*(?:attached|created|exported|generated|made|produced|rendered|saved)\b/iu
  @artifact_presentation ~r/\A\s*(?:[-*]\s*)?`?[\p{L}\p{N}][\p{L}\p{N}_.() -]*\.(?:png|jpe?g|gif|webp|svg|pdf|csv|xlsx?|docx?|pptx?|zip)\b/iu

  @type accepted :: %{final: Final.t(), result: Result.t()}
  @type outcome :: {:accept, accepted()} | {:reject, [String.t()]} | {:error, term()}

  @doc """
  The violation an answer gets when its destination cannot show it safely,
  with the presentation check's reason.
  """
  @spec presentation_violation(term()) :: String.t()
  def presentation_violation(reason) do
    "The final response cannot be rendered safely for this destination: #{inspect(reason, limit: 8, printable_limit: 256)}"
  end

  @doc "A staged answer can still be corrected before the worker saves the workspace."
  @spec checkpoint_file_violation(:paths | :files) :: String.t()
  def checkpoint_file_violation(limit) do
    cause =
      case limit do
        :paths ->
          "The list of untracked paths is too large to save."

        :files ->
          "The working copy exceeds the limit of #{CoopFleet.WorkspaceCheckpoint.untracked_file_limit()} untracked files."
      end

    cause <>
      " Move only scratch files you created outside the copy. Preserve the submitted inputs and intended changes, then return the corrected answer in this turn."
  end

  @spec validate(String.t(), map(), DateTime.t()) :: outcome()
  def validate(candidate, context, %DateTime{} = now) do
    with {:ok, context} <- prepare_context(context),
         {:ok, final} <- parse_candidate(candidate) do
      violations = semantic_violations(final, context, now)

      case violations do
        [] -> accept(final, context, now)
        [_first | _rest] -> {:reject, violations}
      end
    else
      {:reject, _violations} = rejection -> rejection
      {:error, reason} -> {:error, reason}
    end
  end

  def validate(_candidate, _context, _now),
    do: {:error, {:invalid_work_validation_context, :now}}

  defp parse_candidate(candidate) when is_binary(candidate) do
    case Jason.decode(candidate) do
      {:ok, %{} = document} ->
        parse_final(document)

      {:ok, _other} ->
        reject(
          "Return one JSON object matching the attached output schema; the candidate is not a JSON object."
        )

      {:error, _reason} ->
        reject(
          "Return one JSON object matching the attached output schema; the candidate is not valid JSON."
        )
    end
  end

  defp parse_candidate(_candidate) do
    reject(
      "Return one JSON object matching the attached output schema; the candidate is not valid JSON."
    )
  end

  defp parse_final(document) do
    case Final.parse(document) do
      {:ok, final} -> {:ok, final}
      {:error, {:invalid_work_final, field}} -> reject(final_violation(field))
    end
  end

  defp semantic_violations(final, context, now) do
    []
    |> shadow_violations(final, context)
    |> mention_violations(final, context)
    |> visibility_violations(final, context)
    |> question_delivery_violations(final, context)
    |> platform_action_violations(final, context)
    |> missing_record_violations(final, context, now)
    |> missing_artifact_violations(final, context)
    |> unselected_artifact_violations(final, context)
    |> artifact_claim_violations(final)
    |> artifact_delivery_violations(final, context)
    |> due_wait_violations(final, context, now)
    |> abandoned_wait_violations(final, context, now)
    |> continuation_violations(final, context, now)
    |> checkpoint_violations(context)
    |> workspace_violations(final, context)
    |> open_goal_violations(final, context)
    |> guidance_violations(final, context)
    |> Enum.reverse()
  end

  defp shadow_violations(violations, final, %{execution_mode: :shadow, records: records}) do
    unsafe_refs =
      Enum.filter(final.record_refs, fn ref ->
        case Map.get(records, ref) do
          %{kind: kind} -> kind not in @shadow_record_kinds
          _missing -> false
        end
      end)

    violations =
      if final.delivery == :none do
        violations
      else
        [
          "This is an observe-only shadow evaluation. Set delivery to none and summarize what would have happened in decision_reason; nothing may be posted or reacted."
          | violations
        ]
      end

    if unsafe_refs == [] do
      violations
    else
      [
        "Remove effectful or waiting records from this shadow result: #{Enum.join(unsafe_refs, ", ")}. Shadow may retain only evidence, coverage, findings, progress, and alert assessments."
        | violations
      ]
    end
  end

  defp shadow_violations(violations, _final, _context), do: violations

  defp mention_violations(violations, %{message: nil}, _context), do: violations

  defp mention_violations(violations, %{message: message}, %{slack_mentions: authority}) do
    Slack.Mentions.violations(message, authority) ++ violations
  end

  defp open_goal_violations(violations, %{state: :complete}, %{open_required_goals: goals})
       when goals != [] do
    summary =
      goals
      |> Enum.take(5)
      |> Enum.map_join(", ", fn goal ->
        "#{goal.id} (#{goal.requested_outcome}; #{goal.state})"
      end)
      |> String.byte_slice(0, 3_000)

    [
      "Do not complete while required goals remain open: #{summary}. Continue independent work and use update_goal when a check is settled. For a pending result, keep its wait ref and the matching waiting state. If the remaining required goals are read-only checks or checks on a bound repository task and cannot run, report the blocker with outcome.state blocked and its current goal_state ref."
      | violations
    ]
  end

  defp open_goal_violations(violations, _final, _context), do: violations

  defp guidance_violations(violations, _final, %{execution_mode: :shadow}), do: violations

  defp guidance_violations(violations, final, context),
    do: Work.GuidanceRequirements.violations(context.guidance_requirements, final) ++ violations

  defp checkpoint_violations(violations, %{workspace: %{"checkpoint_untracked_count" => count}}) do
    if count > CoopFleet.WorkspaceCheckpoint.untracked_file_limit(),
      do: [checkpoint_file_violation(:files) | violations],
      else: violations
  end

  defp checkpoint_violations(violations, _context), do: violations

  # A disposable check that ends with a partial result still has to leave
  # the admitted source unchanged. Operator fleet jobs own their own waits.
  defp workspace_violations(violations, %{state: :blocked}, context) do
    if disposable_check?(context.workspace),
      do: workspace_violations(violations, %{state: :complete}, context),
      else: violations
  end

  defp workspace_violations(violations, %{state: :complete}, %{
         workspace: %{"purpose" => "verification", "submitted_input_unchanged" => unchanged}
       }) do
    if unchanged,
      do: violations,
      else: ["Restore the submitted working copy before completing verification." | violations]
  end

  defp workspace_violations(violations, %{state: :complete}, %{
         workspace: %{"purpose" => "verification"} = workspace
       }) do
    dirty =
      Enum.sum(
        Enum.map(~w(staged_count unstaged_count untracked_count conflict_count), &workspace[&1])
      )

    changed_tree =
      is_binary(workspace["admitted_source_tree"]) and
        workspace["fork_tree"] != workspace["admitted_source_tree"]

    source_commit = Map.get(workspace, "admitted_source_commit", workspace["base_commit"])

    if dirty == 0 and workspace["fork_head"] == source_commit and not changed_tree,
      do: violations,
      else: [
        "Do not complete verification with source changes or new commits. Preserve the requested no-change scope and remove only changes this verification created; do not commit them."
        | violations
      ]
  end

  defp workspace_violations(violations, %{state: :complete}, %{workspace: workspace})
       when is_map(workspace) do
    violations
    |> dirty_workspace_violations(workspace)
    |> missing_engineering_change_violations(workspace)
  end

  defp workspace_violations(violations, _final, _context), do: violations

  defp dirty_workspace_violations(violations, workspace) do
    dirty =
      ~w(staged_count unstaged_count untracked_count conflict_count)
      |> Enum.map(&workspace[&1])
      |> Enum.sum()

    if dirty > 0 do
      [
        "Do not complete while the engineering workspace has #{dirty} uncommitted or conflicted path(s). Commit the intended task changes and return the corrected final in this same turn."
        | violations
      ]
    else
      violations
    end
  end

  defp missing_engineering_change_violations(violations, %{
         "admitted_source_tree" => admitted_source_tree,
         "fork_tree" => fork_tree
       })
       when is_binary(admitted_source_tree) do
    if fork_tree == admitted_source_tree do
      [
        "Do not complete: this workspace has no committed task changes beyond the admitted source it started from. Continue the implementation in this same turn."
        | violations
      ]
    else
      violations
    end
  end

  defp missing_engineering_change_violations(violations, %{"committed_count" => 0}) do
    [
      "Do not complete: this workspace has no committed task changes. Continue the implementation and commit the intended changes in this same turn."
      | violations
    ]
  end

  defp missing_engineering_change_violations(violations, _workspace), do: violations

  defp visibility_violations(violations, %{settled_inputs: [_ | _] = settled}, context) do
    choices = context.settlement_choices

    covered? =
      length(settled) == map_size(choices) and
        Enum.all?(settled, fn item ->
          item["update_id"] in Map.get(choices, item["source_event_id"], [])
        end)

    if context.visible_reply_required and context.execution_mode == :live and covered?,
      do: violations,
      else: [
        "Answer every outstanding request. Only cite an exposed, later update from its requester, or a teammate's takeover of an unrequested observation. A separate question still needs its answer."
        | violations
      ]
  end

  defp visibility_violations(
         violations,
         %{delivery: :none} = final,
         %{visible_reply_required: true} = context
       ) do
    if delivered_reaction_referenced?(final, context) or timer_only_wait?(final, context) do
      violations
    else
      [
        "Set delivery to reply and answer the user, or reference a delivered reaction addition covering the exact sole current human source item: an explicit human request cannot be silently discarded. Report the results the person asked for and keep any future check scheduled. Reaction removals, reactions to another item, and one reaction for multiple human inputs do not count."
        | violations
      ]
    end
  end

  defp visibility_violations(violations, _final, _context), do: violations

  defp question_delivery_violations(
         violations,
         %{delivery: :none, state: :waiting_for_input} = final,
         context
       ) do
    questions =
      final.record_refs
      |> Enum.map(&context.records[&1])
      |> Enum.filter(fn record -> is_map(record) and record.kind == "input_request" end)

    delivered? = questions != [] and Enum.all?(questions, &Map.get(&1, :delivered, false))

    if delivered? do
      violations
    else
      [
        "This question has not been delivered. Set delivery to reply so the person can answer; only an already delivered question may remain open silently."
        | violations
      ]
    end
  end

  defp question_delivery_violations(violations, _final, _context), do: violations

  defp timer_only_wait?(
         %{state: :waiting_for_event, record_refs: [_ | _] = refs, artifact_refs: []},
         context
       ),
       do: Enum.all?(refs, &timer_wait?(context.records[&1]))

  defp timer_only_wait?(_final, _context), do: false

  defp timer_wait?(%{kind: "event_wait", wait_mode: :timer}), do: true
  defp timer_wait?(_record), do: false

  defp platform_action_violations(violations, final, %{records: records}) do
    unresolved =
      records
      |> Enum.filter(fn {ref, record} ->
        record.kind == "platform_action" and
          (record.status in [:pending, :blocked] or
             (record.status in [:held, :retired] and ref in final.record_refs))
      end)
      |> Enum.map(fn {ref, record} -> "#{ref} (#{record.status})" end)

    if unresolved == [] do
      violations
    else
      [
        "Do not complete while platform actions are unresolved: #{Enum.join(unresolved, ", ")}. Wait for delivery or use host recovery for a blocked action."
        | violations
      ]
    end
  end

  defp delivered_reaction_referenced?(final, context) do
    Enum.any?(final.record_refs, fn ref ->
      case context.records[ref] do
        %{
          action: :add,
          action_kind: :reaction,
          current_human_inputs: [%{source_item_ref: source_item_ref}],
          kind: "platform_action",
          source_item_ref: source_item_ref,
          status: :delivered
        }
        when is_binary(source_item_ref) ->
          true

        _other ->
          false
      end
    end)
  end

  defp missing_record_violations(violations, final, context, now) do
    case Enum.reject(final.record_refs, &Map.has_key?(context.records, &1)) do
      [] ->
        violations

      missing ->
        # Fit one correction beside any state or wait errors. Never infer the
        # intended record, even when only one alternative is available.
        choices = missing_record_choices(missing, final, context, now)

        [
          missing_record_notice(missing) <>
            " Read get_work_state for exact saved record_ref values. Keep valid refs and open waits." <>
            choices
          | violations
        ]
    end
  end

  defp missing_record_notice([ref]) do
    "outcome.record_refs has unknown ref #{inspect(ref)} for this episode. Remove it if optional."
  end

  defp missing_record_notice(refs) do
    listed = refs |> Enum.take(5) |> Enum.map_join(", ", &inspect/1)
    more = if length(refs) > 5, do: " and #{length(refs) - 5} more", else: ""

    "outcome.record_refs has unknown refs for this episode: #{listed}#{more}. Remove only optional refs."
  end

  defp missing_record_choices(missing, final, context, now) do
    kinds =
      for kind <- ~w(goal_state event_wait input_request),
          Enum.any?(missing, &String.starts_with?(&1, "record:#{kind}:")),
          do: kind

    choices =
      for {ref, %{kind: kind} = record} <- context.records,
          kind in kinds,
          kind != "goal_state" or final.state != :blocked,
          ref not in final.record_refs,
          not due?(record, now),
          do: ref

    hint =
      if length(choices) in 1..5,
        do: " Saved choices: #{Enum.join(Enum.sort(choices), ", ")}.",
        else: ""

    if kinds == [] or Enum.any?(missing, &String.starts_with?(&1, "record:evidence:")) do
      hint <>
        " For needed evidence, reuse a supporting ref or call cite_source if offered and use its returned record_ref. Qualify or remove unsupported claims."
    else
      hint
    end
  end

  defp missing_artifact_violations(violations, final, context) do
    Enum.reduce(final.artifact_refs, violations, fn ref, accumulated ->
      if MapSet.member?(context.artifact_refs, ref) do
        accumulated
      else
        [missing_artifact_violation(ref, context.artifact_metadata) | accumulated]
      end
    end)
  end

  defp missing_artifact_violation(ref, metadata) do
    case Enum.filter(metadata, &(&1.name == ref)) do
      [%{id: id}] ->
        "Replace outcome.artifact_refs entry #{inspect(ref)} with the host-issued reference #{inspect(id)}; the generated file exists under that exact reference."

      _missing_or_ambiguous ->
        "outcome.artifact_refs contains #{inspect(ref)}, which does not identify a deliverable artifact from this episode. Use the exact ref for the intended generated file. If it is missing, generate it with an available tool or remove the entry and explain what could be delivered."
    end
  end

  defp unselected_artifact_violations(
         violations,
         %{artifact_refs: [], delivery: :reply},
         %{artifact_delivery_supported: true, artifact_refs: available}
       ) do
    refs = available |> MapSet.to_list() |> Enum.sort()

    if refs == [] do
      violations
    else
      [
        "Generated output artifacts are available from this turn: #{Enum.join(refs, ", ")}. Include at least one intended host-issued reference in outcome.artifact_refs, return the corrected candidate, and do not report that the host returned no reference."
        | violations
      ]
    end
  end

  defp unselected_artifact_violations(violations, _final, _context), do: violations

  defp artifact_claim_violations(
         violations,
         %{artifact_refs: [], delivery: :reply, message: message}
       )
       when is_binary(message) do
    filename? = Regex.match?(@artifact_filename, message)

    claim? =
      Regex.match?(@artifact_action, message) or Regex.match?(@artifact_presentation, message)

    if filename? and claim? do
      [
        "Do not claim or present a generated file without its reference. Return an available built-in image result inline, or render a chart into the runtime's writable output directory when advertised. Include the returned reference in outcome.artifact_refs; if Coop has not assigned it yet, include only the exact filename actually saved there and repair it to the host-issued reference at completion. If creation failed, say so without presenting a filename as delivered."
        | violations
      ]
    else
      violations
    end
  end

  defp artifact_claim_violations(violations, _final), do: violations

  defp artifact_delivery_violations(
         violations,
         %{artifact_refs: [_first | _rest]},
         %{artifact_delivery_supported: false}
       ) do
    [
      "Set outcome.artifact_refs to [] because the bound destination cannot deliver generated files. Describe the result and the delivery limit in the message."
      | violations
    ]
  end

  defp artifact_delivery_violations(violations, _final, _context), do: violations

  # A wait whose deadline passed can no longer resume its task, so an answer
  # that names one counts on a wake-up that will not come. Left out, it is
  # answered as the turn's result is accepted
  # (`Ryker.Records.answer_elapsed_waits_in_transaction/3`).
  defp due_wait_violations(violations, final, context, now) do
    due = final |> referenced_waits(context) |> Enum.filter(&due?(&1, now))

    case due do
      [] ->
        violations

      due ->
        refs = Enum.map_join(due, ", ", &inspect(&1.ref))

        [
          "These waits can no longer resume the task because their deadlines passed: #{refs}. Leave them out of outcome.record_refs, and either do now what each asks or set a new wait with wait_for and name that instead."
          | violations
        ]
    end
  end

  defp abandoned_wait_violations(violations, final, context, now) do
    referenced = MapSet.new(final.record_refs)

    abandoned =
      context.records
      |> Enum.flat_map(fn
        {ref, %{continuation: continuation} = record} when is_map(continuation) ->
          if continuation_kind(continuation) != nil and not MapSet.member?(referenced, ref) and
               not due?(record, now),
             do: [ref],
             else: []

        {_ref, _record} ->
          []
      end)
      |> Enum.sort()

    case abandoned do
      [] ->
        violations

      refs ->
        shown = refs |> Enum.take(5) |> Enum.map_join(", ", &inspect/1)
        remaining = length(refs) - min(length(refs), 5)
        suffix = if remaining > 0, do: ", and #{remaining} more", else: ""

        [
          "Open durable waits cannot be abandoned: #{shown}#{suffix}. Keep every open wait in outcome.record_refs, with outcome.state waiting_for_input when one of them is a question and waiting_for_event otherwise; a task cannot complete while a wait is open."
          | violations
        ]
    end
  end

  defp continuation_violations(violations, %{state: :blocked} = final, context, _now) do
    supported_scope = context.workspace["bound_task"] == true or context.read_only_checks_open
    current = current_blockers(context)

    if context.execution_mode == :live and supported_scope and
         Enum.all?(
           context.open_required_goals,
           &(&1.state == "blocked" or Map.get(&1, :blocked_by_dependency, false))
         ) and
         Enum.any?(current, &(&1 in final.record_refs)) and
         referenced_waits(final, context) == [] do
      violations
    else
      [
        "Use blocked for a bound repository task or when every remaining required goal is a read-only check. Include at least one current required blocked goal_state in outcome.record_refs after finishing all independent required checks. Keep a real question, approval or event on its own waiting outcome." <>
          blocker_hint(current)
        | violations
      ]
    end
  end

  defp continuation_violations(violations, final, context, now) do
    named = referenced_waits(final, context)

    case primary_waits(named, final.state, now) do
      # Every wait it names is due, and `due_wait_violations/4` says what to do.
      [] when named != [] -> violations
      waits -> continuation_violations(violations, final.state, waits)
    end
  end

  defp continuation_violations(violations, state, waits) do
    case {state, waits} do
      {:complete, []} ->
        violations

      {:complete, [_first | _rest]} ->
        [
          "Keep the pending durable wait in outcome.record_refs and change outcome.state to waiting_for_input for a question or waiting_for_event for a timer, event, or approval. complete cannot reference a pending durable wait."
          | violations
        ]

      {:waiting_for_input, [record]} ->
        validate_wait(violations, record, :input)

      {:waiting_for_event, [record]} ->
        validate_wait(violations, record, :event)

      {:waiting_for_input, []} ->
        [
          "No input wait was referenced. For waiting_for_input, include the existing question's ref or use request_input and include its returned record_ref."
          | violations
        ]

      {:waiting_for_event, []} ->
        [
          "No event wait was referenced. For waiting_for_event, include the existing wait ref or use wait_for or record_emisar_approval and include the returned record_ref. Choose complete if the work is finished."
          | violations
        ]

      {:waiting_for_input, waits} ->
        [
          "outcome.state waiting_for_input must reference exactly one durable input wait, but #{length(waits)} wait records were referenced."
          | violations
        ]

      {:waiting_for_event, waits} ->
        [
          "outcome.state waiting_for_event must reference exactly one durable event wait, but #{length(waits)} wait records were referenced."
          | violations
        ]
    end
  end

  # The wait an outcome hands its task, of those it names. A due wait never
  # holds one (`due_wait_violations/4`).
  defp primary_waits(waits, state, now),
    do: waits |> Enum.reject(&due?(&1, now)) |> pending_primary(state)

  # A question owns continuation while any number of event-only watches stay
  # armed beside it. This matched a two-element list, so an episode holding a
  # question and two open watches had no valid answer at all: referencing all
  # three failed "exactly one durable input wait", and dropping the extras
  # failed "open durable waits cannot be abandoned". Production hit it on
  # episode 0b0c3590 and burned the turn's three attempts against itself.
  # Pending Emisar approvals ride beside a question the same way, and their
  # outcome waits for its answer (`Ryker.Emisar.Approvals`).
  defp pending_primary(waits, :waiting_for_input) do
    case Enum.split_with(waits, &(continuation_kind(&1.continuation) == :input)) do
      {[question], riders} ->
        if Enum.all?(riders, &(event_only_watch?(&1) or &1.kind == "emisar_approval")),
          do: [question],
          else: waits

      _other ->
        waits
    end
  end

  # A task may wait on several Emisar approvals at once, with event-only
  # watches beside them: production ran two governed actions in one turn on
  # 2026-10-08, and with only "exactly one durable event wait" and "open
  # durable waits cannot be abandoned" no answer was valid. The same task's
  # retry then held a timer beside them, and stopped again (episode 8e0de29c).
  # A timer fires only while it owns its task's wait, so the timed wait that
  # falls due first owns it and the rest ride along: approvals are watched on
  # their own and whichever settles first resumes the task
  # (`Ryker.Emisar.Approvals`), a later timer is waited on again then, and a
  # watch's event reaches the task with whatever resumes it. With no timed
  # wait, the approval that expires first owns it; with only watches, the
  # first owns it and an event for any of them wakes the task
  # (`Ryker.Admission`).
  defp pending_primary(waits, :waiting_for_event) do
    {timed, riders} = Enum.split_with(waits, &timed_event_wait?/1)
    {approvals, watches} = Enum.split_with(riders, &(&1.kind == "emisar_approval"))

    cond do
      not Enum.all?(watches, &event_only_watch?/1) -> waits
      timed != [] -> [Enum.min_by(timed, &{expiry(&1), &1.ref})]
      approvals != [] -> [Enum.min_by(approvals, &{expiry(&1), &1.ref})]
      watches != [] -> [Enum.min_by(watches, & &1.ref)]
      true -> waits
    end
  end

  defp pending_primary(waits, _state), do: waits

  # An event wait whose deadline has passed is due: it fired only if its task
  # was waiting on it then, so one whose time came while the task worked or
  # was stopped stays open and can no longer resume it.
  defp due?(%{kind: "event_wait", continuation: %{"deadline_at" => deadline_at}}, now)
       when is_binary(deadline_at) do
    case UTCDateTime.parse(deadline_at) do
      {:ok, deadline} -> DateTime.compare(deadline, now) != :gt
      _unreadable -> false
    end
  end

  defp due?(_wait, _now), do: false

  defp timed_event_wait?(%{
         kind: "event_wait",
         continuation: %{"wait_kind" => "event", "deadline_at" => deadline_at}
       }),
       do: is_binary(deadline_at)

  defp timed_event_wait?(_wait), do: false

  # A wait's deadline in microseconds; one without a readable deadline comes
  # last.
  defp expiry(%{continuation: %{"deadline_at" => deadline_at}}) do
    case UTCDateTime.parse(deadline_at) do
      {:ok, deadline} -> DateTime.to_unix(deadline, :microsecond)
      _unreadable -> :infinity
    end
  end

  # A deadline-free source watch never falls due, so it rides beside any wait.
  defp event_only_watch?(%{
         kind: "event_wait",
         continuation: %{"wait_kind" => "event", "deadline_at" => nil}
       }),
       do: true

  defp event_only_watch?(_wait), do: false

  # A due event wait never gets here (`primary_waits/3`), and an approval's
  # wait ends with its run (`accepted_continuation/3`).
  defp validate_wait(violations, %{continuation: continuation} = wait, expected_kind) do
    case continuation_kind(continuation) do
      ^expected_kind ->
        violations

      actual_kind ->
        [
          "outcome.state waiting_for_#{expected_kind} must reference an #{expected_kind} wait, but #{inspect(wait.ref)} is an #{actual_kind || :invalid} wait."
          | violations
        ]
    end
  end

  defp referenced_waits(final, context) do
    final.record_refs
    |> Enum.flat_map(fn ref ->
      case context.records[ref] do
        %{continuation: continuation, kind: kind} when is_map(continuation) ->
          [%{continuation: continuation, kind: kind, ref: ref}]

        _not_a_wait ->
          []
      end
    end)
    |> Enum.sort_by(&{continuation_kind(&1.continuation) != :input, &1.ref})
  end

  defp accept(
         %{state: :complete, delivery: :reply, artifact_refs: []} = final,
         %{saved_issue_reply: true} = context,
         now
       ) do
    if Enum.all?(
         final.record_refs,
         &(context.records[&1].kind in ~w(evidence coverage finding progress source_citation alert_assessment guidance_result goal goal_state))
       ) do
      with {:ok, result} <-
             Result.new(:none, nil, "The saved issue result is delivered in its GitHub comment."),
           do: {:accept, %{final: final, result: result}}
    else
      accept_result(final, context, now)
    end
  end

  defp accept(final, context, now), do: accept_result(final, context, now)

  defp accept_result(final, context, now) do
    continuation = accepted_continuation(final, context, now)

    result =
      case final.delivery do
        :reply -> Result.new(:reply, Final.delivery_document(final), nil, continuation)
        :none -> Result.new(:none, nil, final.decision_reason, continuation)
      end

    with {:ok, result} <- result,
         :ok <- Result.validate_at(result, now) do
      {:accept, %{final: final, result: result}}
    else
      {:error, reason} -> {:error, {:work_validator_result_invalid, reason}}
    end
  end

  defp accepted_continuation(%{state: :complete}, _context, _now), do: %{"kind" => "complete"}

  # A disposable check has no candidate to move through review or CI. Its
  # blocked answer still goes to the incident and must be delivered before
  # the episode can finish. A real pending decision or event has its own wait.
  defp accepted_continuation(%{state: :blocked} = final, context, _now) do
    if disposable_check?(context.workspace) do
      %{"kind" => "complete"}
    else
      # A saved implementation can resume on its review or a later input.
      ref = Enum.find(current_blockers(context), &(&1 in final.record_refs))
      %{"kind" => "wait", "wait_kind" => "event", "deadline_at" => nil, "wait_ref" => ref}
    end
  end

  # A wait on an approval ends when its run does, never by the clock: Emisar
  # cancels the run of an expired approval within minutes and the watcher
  # reports that (`Ryker.Emisar.Approvals`). An approval whose deadline passed
  # before the answer was ready could neither be waited on nor left behind, so
  # its wait goes without the deadline instead.
  defp accepted_continuation(final, context, now) do
    waits = final |> referenced_waits(context) |> primary_waits(final.state, now)

    case waits do
      [%{kind: "emisar_approval", continuation: continuation}] ->
        if elapsed?(continuation, now),
          do: %{continuation | "deadline_at" => nil},
          else: continuation

      [%{continuation: continuation}] ->
        continuation
    end
  end

  # For a bound task the executor supplies the offer as its sole workspace goal.
  defp disposable_check?(%{
         "bound_task" => true,
         "purpose" => "verification",
         "goal_ids" => ["record:task_offer:" <> _]
       }),
       do: true

  defp disposable_check?(_workspace), do: false

  defp blocker_hint([]) do
    " No current blocked goal_state is available. Finish any independent checks first."
  end

  defp blocker_hint(refs),
    do: " Current blocked goal_state refs: #{Enum.join(Enum.take(refs, 5), ", ")}."

  defp current_blockers(context) do
    for %{blocked_ref: ref} <- context.open_required_goals,
        get_in(context.records, [ref, :kind]) == "goal_state",
        do: ref
  end

  defp prepare_context(%{} = context) do
    context =
      context
      |> Map.put_new("read_only_checks_open", false)
      |> Map.put_new("saved_issue_reply", false)
      |> Map.put_new("settlement_choices", %{})

    with :ok <- exact_context_fields(context),
         true <- is_boolean(context["artifact_delivery_supported"]),
         true <- is_boolean(context["visible_reply_required"]),
         true <- is_boolean(context["read_only_checks_open"]),
         true <- is_boolean(context["saved_issue_reply"]),
         true <- valid_settlement_choices?(context["settlement_choices"]),
         {:ok, execution_mode} <- execution_mode(context["execution_mode"]),
         {:ok, artifacts} <- prepare_artifacts(context["artifact_refs"]),
         {:ok, artifact_metadata} <-
           prepare_artifact_metadata(context["artifact_metadata"], artifacts),
         true <- Work.GuidanceRequirements.valid_context?(context["guidance_requirements"]),
         {:ok, goals} <- prepare_open_goals(context["open_required_goals"]),
         {:ok, records} <- prepare_records(context["records"]),
         {:ok, _mentions} <- Slack.Mentions.prepare_authority(context["slack_mentions"]),
         {:ok, workspace} <- prepare_workspace(context["workspace"]) do
      {:ok,
       %{
         artifact_delivery_supported: context["artifact_delivery_supported"],
         artifact_metadata: artifact_metadata,
         artifact_refs: artifacts,
         execution_mode: execution_mode,
         guidance_requirements: context["guidance_requirements"],
         open_required_goals: goals,
         read_only_checks_open: context["read_only_checks_open"],
         records: records,
         saved_issue_reply: context["saved_issue_reply"],
         settlement_choices: context["settlement_choices"],
         slack_mentions: context["slack_mentions"],
         visible_reply_required: context["visible_reply_required"],
         workspace: workspace
       }}
    else
      false -> {:error, {:invalid_work_validation_context, :boolean}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp prepare_context(_context), do: {:error, {:invalid_work_validation_context, :type}}

  defp execution_mode("live"), do: {:ok, :live}
  defp execution_mode("shadow"), do: {:ok, :shadow}
  defp execution_mode(_mode), do: {:error, {:invalid_work_validation_context, :execution_mode}}

  defp valid_settlement_choices?(choices) when is_map(choices) do
    Enum.all?(choices, fn {event, updates} ->
      Reference.uuid?(event) and is_list(updates) and Enum.all?(updates, &Reference.uuid?/1)
    end)
  end

  defp valid_settlement_choices?(_), do: false

  defp exact_context_fields(context) do
    if Maps.exact_keys?(context, @context_fields),
      do: :ok,
      else: {:error, {:invalid_work_validation_context, :fields}}
  end

  defp prepare_artifacts(refs) when is_list(refs) do
    if Enum.uniq(refs) == refs and Enum.all?(refs, &Reference.token?/1),
      do: {:ok, MapSet.new(refs)},
      else: {:error, {:invalid_work_validation_context, :artifact_refs}}
  end

  defp prepare_artifacts(_refs),
    do: {:error, {:invalid_work_validation_context, :artifact_refs}}

  defp prepare_artifact_metadata(values, artifact_refs)
       when is_list(values) and length(values) <= 10 do
    # Up to five worker images plus five local charts may be available. The
    # final still selects at most five, with one shared delivery byte bound.
    prepared =
      Enum.map(values, fn
        %{"id" => id, "name" => name} = value when map_size(value) == 2 ->
          if Reference.token?(id) and Artifacts.Outputs.valid_name?(name),
            do: %{id: id, name: name}

        _invalid ->
          nil
      end)

    ids = Enum.map(prepared, &if(&1, do: &1.id))

    if Enum.all?(prepared) and Enum.uniq(ids) == ids and MapSet.new(ids) == artifact_refs,
      do: {:ok, prepared},
      else: {:error, {:invalid_work_validation_context, :artifact_metadata}}
  end

  defp prepare_artifact_metadata(_values, _artifact_refs),
    do: {:error, {:invalid_work_validation_context, :artifact_metadata}}

  defp prepare_open_goals(goals) when is_list(goals) and length(goals) <= 64 do
    Enum.reduce_while(goals, {:ok, []}, fn goal, {:ok, prepared} ->
      case prepare_open_goal(goal) do
        {:ok, goal} -> {:cont, {:ok, [goal | prepared]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, prepared} ->
        prepared = Enum.reverse(prepared)

        if Enum.uniq_by(prepared, & &1.id) == prepared,
          do: {:ok, prepared},
          else: {:error, {:invalid_work_validation_context, :open_required_goals}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp prepare_open_goals(_goals),
    do: {:error, {:invalid_work_validation_context, :open_required_goals}}

  defp prepare_open_goal(%{"blocked_by_dependency" => true} = goal) do
    with {:ok, prepared} <- prepare_open_goal(Map.delete(goal, "blocked_by_dependency")) do
      {:ok, Map.put(prepared, :blocked_by_dependency, true)}
    end
  end

  defp prepare_open_goal(%{"state" => "blocked", "blocked_ref" => ref} = goal) do
    with true <- Reference.token?(ref),
         {:ok, prepared} <- prepare_open_goal(Map.delete(goal, "blocked_ref")) do
      {:ok, Map.put(prepared, :blocked_ref, ref)}
    else
      _invalid -> {:error, {:invalid_work_validation_context, :open_required_goals}}
    end
  end

  defp prepare_open_goal(
         %{
           "id" => id,
           "requested_outcome" => requested_outcome,
           "state" => state
         } = goal
       )
       when map_size(goal) == 3 do
    if Reference.token?(id) and Reference.text?(requested_outcome, 500) and
         state in ~w(ready working waiting blocked) do
      {:ok, %{id: id, requested_outcome: requested_outcome, state: state}}
    else
      {:error, {:invalid_work_validation_context, :open_required_goals}}
    end
  end

  defp prepare_open_goal(_goal),
    do: {:error, {:invalid_work_validation_context, :open_required_goals}}

  defp prepare_records(records) when is_map(records) do
    Enum.reduce_while(records, {:ok, %{}}, fn {ref, record}, {:ok, prepared} ->
      case prepare_record(ref, record) do
        {:ok, record} -> {:cont, {:ok, Map.put(prepared, ref, record)}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp prepare_records(_records), do: {:error, {:invalid_work_validation_context, :records}}

  defp prepare_record(ref, %{"continuation" => continuation, "kind" => kind} = record)
       when map_size(record) == 2 do
    with true <- Reference.token?(ref),
         true <- Reference.token?(kind),
         {:ok, continuation} <- prepare_record_continuation(continuation) do
      {:ok, %{continuation: continuation, kind: kind}}
    else
      false -> {:error, {:invalid_work_validation_context, :record}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp prepare_record(
         ref,
         %{"continuation" => continuation, "kind" => "input_request", "delivered" => delivered} =
           record
       )
       when map_size(record) == 3 and is_boolean(delivered) do
    with true <- Reference.token?(ref),
         {:ok, continuation} <- prepare_record_continuation(continuation) do
      {:ok, %{continuation: continuation, kind: "input_request", delivered: delivered}}
    else
      false -> {:error, {:invalid_work_validation_context, :record}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp prepare_record(
         ref,
         %{
           "continuation" => continuation,
           "kind" => "event_wait",
           "wait_mode" => wait_mode
         } = record
       )
       when map_size(record) == 3 and wait_mode in ["external", "timer"] do
    with true <- Reference.token?(ref),
         {:ok, continuation} <- prepare_record_continuation(continuation) do
      {:ok, %{continuation: continuation, kind: "event_wait", wait_mode: wait_mode(wait_mode)}}
    else
      false -> {:error, {:invalid_work_validation_context, :record}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp prepare_record(
         ref,
         %{
           "action" => action,
           "action_kind" => action_kind,
           "continuation" => nil,
           "current_human_inputs" => current_human_inputs,
           "kind" => "platform_action",
           "source_item_ref" => source_item_ref,
           "status" => status,
           "tool" => tool
         } = record
       )
       when map_size(record) == 8 do
    with true <- Reference.token?(ref),
         {:ok, action_kind} <- platform_action_kind(action_kind),
         {:ok, action, source_item_ref} <-
           prepare_platform_action_identity(action_kind, action, source_item_ref),
         {:ok, current_human_inputs} <- prepare_current_human_inputs(current_human_inputs),
         {:ok, status} <- platform_action_status(status),
         true <-
           tool in ~w(set_slack_reaction post_slack_message post_slack_update set_github_reaction) do
      {:ok,
       %{
         action: action,
         action_kind: action_kind,
         continuation: nil,
         current_human_inputs: current_human_inputs,
         kind: "platform_action",
         source_item_ref: source_item_ref,
         status: status,
         tool: tool
       }}
    else
      _invalid -> {:error, {:invalid_work_validation_context, :record}}
    end
  end

  defp prepare_record(_ref, _record),
    do: {:error, {:invalid_work_validation_context, :record}}

  defp platform_action_kind("message"), do: {:ok, :message}
  defp platform_action_kind("reaction"), do: {:ok, :reaction}
  defp platform_action_kind(_kind), do: {:error, :kind}

  defp prepare_platform_action_identity(:message, nil, nil), do: {:ok, nil, nil}

  defp prepare_platform_action_identity(:reaction, action, source_item_ref)
       when action in ["add", "remove"] do
    if Reference.valid?(source_item_ref),
      do: {:ok, String.to_existing_atom(action), source_item_ref},
      else: {:error, :source_item_ref}
  end

  defp prepare_platform_action_identity(_kind, _action, _source_item_ref),
    do: {:error, :identity}

  defp prepare_current_human_inputs(inputs) when is_list(inputs) and length(inputs) <= 64 do
    Enum.reduce_while(inputs, {:ok, []}, fn input, {:ok, prepared} ->
      case prepare_current_human_input(input) do
        {:ok, input} -> {:cont, {:ok, [input | prepared]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, prepared} ->
        prepared = Enum.reverse(prepared)

        if Enum.uniq_by(prepared, & &1.input_ref) == prepared,
          do: {:ok, prepared},
          else: {:error, :current_human_inputs}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp prepare_current_human_inputs(_inputs), do: {:error, :current_human_inputs}

  defp prepare_current_human_input(
         %{"input_ref" => input_ref, "source_item_ref" => source_item_ref} = input
       )
       when map_size(input) == 2 do
    if Reference.token?(input_ref) and
         (is_nil(source_item_ref) or Reference.valid?(source_item_ref)) do
      {:ok, %{input_ref: input_ref, source_item_ref: source_item_ref}}
    else
      {:error, :current_human_input}
    end
  end

  defp prepare_current_human_input(_input), do: {:error, :current_human_input}

  defp platform_action_status("pending"), do: {:ok, :pending}
  defp platform_action_status("held"), do: {:ok, :held}
  defp platform_action_status("retired"), do: {:ok, :retired}
  defp platform_action_status("blocked"), do: {:ok, :blocked}
  defp platform_action_status("delivered"), do: {:ok, :delivered}
  defp platform_action_status(_status), do: {:error, :status}

  defp wait_mode("external"), do: :external
  defp wait_mode("timer"), do: :timer

  defp prepare_record_continuation(nil), do: {:ok, nil}

  defp prepare_record_continuation(continuation) when is_map(continuation) do
    case Result.new(:reply, %{"message" => "validation"}, nil, continuation) do
      {:ok, result} -> {:ok, result.continuation}
      {:error, _reason} -> {:error, {:invalid_work_validation_context, :continuation}}
    end
  end

  defp prepare_record_continuation(_continuation),
    do: {:error, {:invalid_work_validation_context, :continuation}}

  defp prepare_workspace(nil), do: {:ok, nil}

  defp prepare_workspace(%{} = workspace) do
    fields =
      ~w(admitted_source_tree base_commit committed_count conflict_count fork_head fork_tree goal_ids repository staged_count unstaged_count untracked_count)

    with true <-
           Maps.exact_keys?(
             workspace,
             fields,
             ~w(purpose admitted_source_commit submitted_input_unchanged bound_task checkpoint_untracked_count)
           ),
         true <- is_boolean(Map.get(workspace, "submitted_input_unchanged", false)),
         true <- is_boolean(Map.get(workspace, "bound_task", false)),
         true <-
           Map.get(workspace, "purpose", "implementation") in ~w(implementation verification),
         true <-
           is_nil(workspace["admitted_source_commit"]) or
             Reference.valid?(workspace["admitted_source_commit"], 256),
         true <-
           Enum.all?(~w(base_commit fork_head fork_tree), &Reference.valid?(workspace[&1], 256)),
         true <-
           is_nil(workspace["admitted_source_tree"]) or
             Reference.valid?(workspace["admitted_source_tree"], 256),
         true <- Reference.valid?(workspace["repository"], 256),
         true <- valid_goal_ids?(workspace["goal_ids"]),
         true <- valid_workspace_counts?(workspace) do
      {:ok, workspace}
    else
      false -> {:error, {:invalid_work_validation_context, :workspace}}
    end
  end

  defp prepare_workspace(_workspace),
    do: {:error, {:invalid_work_validation_context, :workspace}}

  defp valid_goal_ids?(ids) when is_list(ids) and ids != [] and length(ids) <= 64,
    do: Enum.uniq(ids) == ids and Enum.all?(ids, &Reference.token?/1)

  defp valid_goal_ids?(_ids), do: false

  defp valid_workspace_counts?(workspace) do
    Enum.all?(
      ~w(committed_count conflict_count staged_count unstaged_count untracked_count),
      &(is_integer(workspace[&1]) and workspace[&1] >= 0)
    ) and checkpoint_count_valid?(workspace)
  end

  defp checkpoint_count_valid?(%{
         "checkpoint_untracked_count" => count,
         "untracked_count" => total
       }),
       do: is_integer(count) and count in 0..total//1

  defp checkpoint_count_valid?(_workspace), do: true

  defp continuation_kind(%{"kind" => "wait", "wait_kind" => "input"}), do: :input
  defp continuation_kind(%{"kind" => "wait", "wait_kind" => "event"}), do: :event
  defp continuation_kind(_continuation), do: nil

  defp elapsed?(%{"deadline_at" => nil}, _now), do: false

  defp elapsed?(%{"deadline_at" => deadline_at}, now) do
    case UTCDateTime.parse(deadline_at) do
      {:ok, deadline} -> DateTime.compare(deadline, now) != :gt
      _invalid -> true
    end
  end

  defp reject(violation), do: {:reject, [violation]}

  defp final_violation(:type),
    do: "Return one JSON object matching the attached output schema."

  defp final_violation(:fields) do
    "The top-level object must match the attached output schema. Remove unknown fields and add missing required fields."
  end

  defp final_violation(:pull_request_body),
    do: "Set pull_request_body to null or a nonblank Markdown description of at most 8000 bytes."

  defp final_violation(:delivery),
    do: "delivery must be exactly reply or none."

  defp final_violation(:message) do
    "For delivery reply, message must be nonblank text with no NUL character and at most 20,000 Unicode characters."
  end

  defp final_violation(:decision_reason) do
    "For delivery none, decision_reason must be nonblank text with no NUL character and at most 240 Unicode characters."
  end

  defp final_violation(:delivery_shape) do
    "For delivery reply, provide message and set decision_reason to null; for delivery none, set message to null and provide decision_reason."
  end

  defp final_violation(:settled_inputs) do
    "Use settled_inputs only for a silent completion with no records or artifacts. Match each distinct current source_event_id with its later update_id."
  end

  defp final_violation(:outcome) do
    "outcome must contain exactly artifact_refs, record_refs, and state using the attached output schema."
  end

  defp final_violation(:state),
    do: "outcome.state must be complete, waiting_for_input, waiting_for_event, or blocked."

  defp final_violation(:blocked_requires_visible_reply) do
    "Send a visible reply with the failed check and observed limit. Keep the required blocked goal_state in outcome.record_refs."
  end

  defp final_violation(:blocked_goal_required) do
    "outcome.state blocked must reference the latest update of a required blocked goal."
  end

  defp final_violation(:record_refs) do
    "outcome.record_refs must contain at most 64 unique host-issued references using only letters, numbers, underscore, dot, colon, or hyphen, each at most 256 characters."
  end

  defp final_violation(:artifact_refs) do
    "outcome.artifact_refs must contain at most 5 unique host-issued references using only letters, numbers, underscore, dot, colon, or hyphen, each at most 256 characters."
  end

  defp final_violation(:state_requires_visible_reply) do
    "A silent waiting outcome must reference its durable wait record. An input wait may be silent only when its question was already delivered."
  end

  defp final_violation(:title) do
    "title must be null to keep the episode's current title, or one line of nonblank text naming the episode's work in at most 80 Unicode characters."
  end

  defp final_violation(:waiting_state_requires_record) do
    "A waiting outcome must reference the durable request_input, wait_for, or record_emisar_approval record that will resume it."
  end
end
