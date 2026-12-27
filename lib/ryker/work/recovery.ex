defmodule Ryker.Work.Recovery do
  @moduledoc "A shared recovery brief: host facts and attributed final output, never raw diagnostics or thoughts."
  alias Ryker.Crypto
  alias Ryker.InspectionRedactor
  alias Ryker.Settings
  alias Ryker.Work.{CodeEditingSetup, Custody, FailureCause, Final, Turn}

  # What a brief says when the saved error names no cause. A surface with its
  # own sentence for that case reads `explained` instead of comparing text.
  @unexplained_cause "The saved error doesn't say what went wrong. If the worker wrote a final answer, it's shown below and may say more."
  @checkpoint_credential_refusal ~s({:coop_error, 409, "invalid_session_state", "workspace checkpoint contains a credential that neither the session base nor the job's default branch holds"})

  @doc """
  The brief for a live turn, with the host facts every surface must share.

  The recovery page, the episode trace and the Slack recovery record described
  the same failure from separately gathered facts once, and disagreed. There is
  one gatherer now; `project/4` stays pure for tests and recorded turns.
  """
  @spec brief(Turn.t()) :: map()
  def brief(%Turn{} = turn) do
    recovery = Custody.completed_workspace_recoverable(turn)
    supported? = CodeEditingSetup.checkpoint_supported?()
    base = project(turn, recovery, supported?)

    # Only this state can act on the answer, and the failures page renders a
    # brief per row, so the fleet is asked once for the rows that could resume
    # rather than once for every row on the page.
    if base.action == :retry and base.kind == :execution,
      do: project(turn, recovery, supported?, named(Custody.portable_workspace(turn))),
      else: base
  end

  # People know a repository by its GitHub name, not the ref Ryker keeps for it
  # (audit F07, 2026-10-12).
  defp named(%{repository_ref: ref} = workspace),
    do: Map.put(workspace, :repository, Settings.repository_name(ref))

  defp named(workspace), do: workspace

  def project(
        %Turn{} = turn,
        workspace_recovery,
        checkpoint_supported? \\ CodeEditingSetup.checkpoint_supported?(),
        portable_workspace \\ nil
      ) do
    saved = saved_output(turn)
    closed = get_in(turn.cancellation_receipt, ["session_state"]) in ["closed", "discarded"]
    unsupported = FailureCause.checkpoint_unsupported?(turn.last_error_detail)

    finalizing = completion_pending?(turn)
    repair = workspace_repair(turn, finalizing)

    stranded = workspace_recovery == {:error, :work_completed_workspace_recovery_required}

    {headline, cause, next_step, depends} =
      if repair,
        do: repair_explanation(turn, finalizing, repair),
        else: explanation(turn, unsupported, finalizing, closed, saved)

    action =
      if unrunnable?(turn),
        do: nil,
        else: recovery_action(stranded, unsupported, checkpoint_supported?)

    resumable = if action == :retry and not finalizing, do: portable_workspace

    brief = %{
      kind: if(finalizing, do: :completion, else: :execution),
      headline: headline,
      cause: cause,
      depends: depends,
      next_step: if(stranded, do: stranded_recovery(), else: next_step),
      fingerprint: Custody.recovery_fingerprint(turn),
      model_output: saved,
      delivery:
        if(is_nil(turn.external_receipt),
          do: "This response has not been sent.",
          else:
            "Ryker has a record that the answer was delivered, so check the conversation before sending it again."
        ),
      workspace: workspace_status(unsupported, finalizing, closed),
      setup_href: if(unsupported, do: "/settings/advanced#code-editing"),
      not_started: not_started?(turn),
      action: action,
      action_label: action_label(finalizing, resumable),
      resume: resumable,
      workspace_repair_required: not is_nil(repair),
      retry_effect: retry_effect(finalizing, resumable)
    }

    brief = startup_explanation(brief, checkpoint_supported?)
    Map.put(brief, :explained, brief.cause != @unexplained_cause)
  end

  defp completion_pending?(%Turn{
         completion_receipt: receipt,
         cancellation_intent: nil,
         result_ref: nil,
         delivery_ref: nil
       })
       when is_map(receipt), do: true

  defp completion_pending?(_), do: false

  defp workspace_repair(
         %Turn{last_error_code: "coop_error", last_error_detail: @checkpoint_credential_refusal},
         true
       ) do
    %{
      cause: "The worker detected a credential in the changes it was asked to save.",
      next_step:
        "Remove the credential from the retained working copy, including the commits being saved.",
      depends:
        "The save will fail until the credential is removed from the retained working copy."
    }
  end

  defp workspace_repair(turn, _finalizing),
    do: FailureCause.checkpoint_repair(turn.last_error_detail)

  defp repair_explanation(_turn, true, repair),
    do: completion_explanation(repair.cause, repair.next_step, repair.depends)

  defp repair_explanation(turn, false, repair) do
    headline =
      if retained_draft?(turn),
        do: "Ryker kept the draft, but validation did not finish",
        else: "Ryker could not save the working copy"

    {headline, repair.cause,
     repair.next_step <>
       " Check the timeline for earlier results and replies before repeating any work.",
     repair.depends}
  end

  # Check only the bytes on this turn. A proposed reply can be retained before
  # validation, but its text and claims never become a saved answer here.
  defp retained_draft?(%Turn{
         status: :blocked,
         operational_pruned_at: nil,
         validation_intent: nil,
         validation_receipt: nil,
         accepted_at: nil,
         external_receipt: nil,
         completion_receipt: nil,
         result_ref: nil,
         delivery_ref: nil,
         candidate: body,
         candidate_attempt: attempt,
         candidate_sha256: digest
       })
       when is_integer(attempt) and attempt > 0 and is_binary(body) do
    with true <- Crypto.sha256_hex(body) == digest,
         {:ok, document} <- Jason.decode(body),
         {:ok, %Final{delivery: :reply}} <- Final.parse(document) do
      true
    else
      _ -> false
    end
  end

  defp retained_draft?(_turn), do: false

  @doc """
  What a finished worker left the host holding, or `nil` when nothing is held.

  The recovery page and the Slack card must describe one failure from one set of
  facts, so this decides it once: `:workspace` when the connection could not
  snapshot the working copy, `:reply` when finalization stopped before the saved
  answer was released. A turn that never started holds nothing — there is no
  working copy to restore and no answer to release.
  """
  @spec workspace_hold(term()) ::
          %{closed: boolean(), held: :reply | :workspace, report: String.t() | nil} | nil
  def workspace_hold(%Turn{status: :blocked} = turn) do
    cond do
      not_started?(turn) -> nil
      completion_pending?(turn) -> hold(turn, :reply)
      FailureCause.checkpoint_unsupported?(turn.last_error_detail) -> hold(turn, :workspace)
      true -> nil
    end
  end

  def workspace_hold(_turn), do: nil

  defp hold(turn, held) do
    %{
      closed: get_in(turn.cancellation_receipt, ["session_state"]) in ["closed", "discarded"],
      held: held,
      report: saved_output(turn)
    }
  end

  # Each label names what pressing it does, and every surface that offers the
  # retry (the Failures page, the request page, the confirmation) uses it.
  defp action_label(true, _resumable), do: "Finish saving the result"
  defp action_label(_finalizing, nil), do: "Run the task again"
  defp action_label(_finalizing, _resumable), do: "Continue on another worker"

  defp retry_effect(true, _resumable) do
    "Ryker picks up the finished task where saving stopped: it saves the working copy and sends the answer the worker already wrote. The model does not run again."
  end

  defp retry_effect(_finalizing, nil) do
    "Ryker starts the task again as a new run, and the model works on it again. Changes the stopped run did not save may be lost, so save any unfinished changes you need first."
  end

  # The host holds this exact tree, so the next placement restores it instead of
  # starting from the repository. Saying what the resume does not do matters as
  # much: a snapshot whose checks never ran is the thing an operator is most
  # likely to read as a waiver.
  defp retry_effect(_finalizing, %{byte_size: bytes, repository_ref: ref} = workspace) do
    "Ryker restores the saved working copy of #{Map.get(workspace, :repository, ref)} (#{size(bytes)}) onto another eligible worker and continues the task there. Every check still runs, and nothing is merged or deployed."
  end

  defp size(bytes) when bytes < 1_024, do: "#{bytes} bytes"
  defp size(bytes) when bytes < 1_048_576, do: "#{Float.round(bytes / 1_024, 1)} KB"
  defp size(bytes), do: "#{Float.round(bytes / 1_048_576, 1)} MB"

  # Every run of a task copies the setup it was started with, so a task whose
  # setup today's workers refuse stops again however it is restarted. Its page
  # offered "Run the task again" and an unexplained cause, while the Failures
  # page already said to start a new task (audit F07, 2026-10-12).
  defp unrunnable?(%Turn{last_error_code: "invalid_coop_worker_job"}), do: true
  defp unrunnable?(_turn), do: false

  defp recovery_action(true, _, _), do: nil
  defp recovery_action(_, true, false), do: nil
  defp recovery_action(_, _, _), do: :retry

  defp startup_explanation(%{not_started: true} = brief, checkpoint_supported?) do
    %{
      brief
      | headline: "I couldn't start the code changes",
        cause:
          "The code-editing service could not save a recoverable copy of its work. I stopped before editing any files.",
        next_step:
          if checkpoint_supported? do
            "The connection now supports saving work. An administrator should check that a compatible coding worker is available, then retry this task."
          else
            "An administrator needs to fix the code-editing setup. Retrying before that will fail for the same reason."
          end,
        workspace: "No files changed. No checks ran.",
        delivery: "No task reply was sent.",
        action_label: "Start the task",
        retry_effect:
          "Ryker starts the approved task. No coding work ran in the attempt that stopped."
    }
  end

  defp startup_explanation(brief, _checkpoint_supported?), do: brief

  def not_started?(%Turn{status: :blocked, last_error_detail: error} = turn),
    do: FailureCause.checkpoint_unsupported?(error) and retained_absent_submission?(turn)

  def not_started?(_), do: false

  # Absence alone is not evidence: retention also clears submission and result
  # fields. The explicit absent-session receipt proves no start even after a
  # close or retry replaces the turn's status and error, but not after pruning.
  defp retained_absent_submission?(%Turn{
         operational_pruned_at: nil,
         submission: nil,
         submission_fingerprint: nil,
         coop_turn_id: nil,
         remote_started_at: nil,
         remote_finished_at: nil,
         candidate: nil,
         validation_intent: nil,
         completion_receipt: nil,
         result_ref: nil,
         delivery_ref: nil,
         external_receipt: nil,
         cancellation_receipt: %{
           "kind" => "absent_turn",
           "remote_session_id" => nil,
           "submit_operation_ref" => nil
         }
       }),
       do: true

  defp retained_absent_submission?(_), do: false

  defp explanation(_turn, true, _finalizing, closed, saved) do
    headline =
      if saved,
        do: "The worker finished, but its workspace could not be saved",
        else: "This worker cannot safely run repository changes"

    next_step =
      if closed do
        "Keep the working copy and task notes. Connect a worker that can save its work, then restore the work onto it. Running the task again won't fix this closed session."
      else
        "Connect a worker that can save its work before starting repository work. The direct worker connection can't save these changes."
      end

    {headline,
     "The worker connection can't save the working copy. This is a setup problem in Ryker, and the code checks did not fail.",
     next_step, nil}
  end

  defp explanation(turn, false, true, _closed, _saved) do
    {cause, step} = completion_failure(turn.last_error_code, turn.last_error_detail)
    completion_explanation(cause, step, nil)
  end

  defp explanation(turn, false, false, _closed, _saved) do
    case turn.last_error_code do
      code when code in ~w(coop_unavailable coop_transport_error) ->
        {"The worker connection failed", "Ryker could not confirm what the worker did.",
         "Reconnect the worker and check its last confirmed step before trying again.", nil}

      "invalid_coop_worker_job" ->
        {"This task was started by an older Ryker",
         "Today's workers can't run the setup this task was started with.",
         "Start a new task for it, then close this one. Running it again, or replying in the thread, uses the same old setup and stops again.",
         nil}

      _ ->
        {cause, step, depends} = execution_failure(turn.last_error_detail || "")
        {"The task stopped before it could finish", cause, step, depends}
    end
  end

  # The saved error usually names the blocker outright, and the code alone never
  # can. The Slack card's stage ledger and action line read the same saved detail
  # for the same turn, so FailureCause owns the reading and this page only says
  # what it does when nothing there can be characterised.
  defp execution_failure(detail) do
    case FailureCause.explain(detail) do
      %{cause: cause, next_step: next_step} = explanation ->
        {cause, next_step, explanation[:depends]}

      nil ->
        {@unexplained_cause,
         "Read the saved answer and the error, fix what they point to, and keep any unfinished changes before trying again.",
         nil}
    end
  end

  defp completion_explanation(cause, step, depends) do
    {"The worker finished, but saving its result stopped", cause,
     step <> " Then resume saving this result and do not rerun the completed task.", depends}
  end

  # A save Coop refused because it could not check the default branch is
  # retried under a new key each time, and says so once those run out. Its code
  # is only `work_retry_exhausted`, which says nothing.
  defp completion_failure(code, detail) do
    if FailureCause.default_branch_unchecked?(detail) do
      {FailureCause.explain(detail).cause,
       "Wait a few minutes, and check that the worker can reach GitHub and that the GitHub App can still read the repository."}
    else
      completion_failure(code)
    end
  end

  # The dispatcher records the reason a completion stopped as the turn's error
  # code, so the explanation reads that code and never the inspected detail.
  defp completion_failure(code) when code in ~w(coop_unavailable coop_transport_error) do
    {"The worker connection failed while Ryker was saving the completed result.",
     "Reconnect the worker and check that the finished session is still there."}
  end

  defp completion_failure("coop_session_replacement_required") do
    {"The completed worker session is no longer available on its recorded worker.",
     "Recover the original session and its working copy. A new session would lose the finished work."}
  end

  # Its page said "The saved error doesn't say more" for the answer to a
  # question on PR AndrewDryga/test#24 (2026-10-12).
  defp completion_failure("coop_worker_command_timeout") do
    {"The worker did not take one of the steps of saving the finished answer in time.",
     "Check that the worker is reporting. The step is saved, so finishing the save picks up the same one."}
  end

  defp completion_failure("coop_protocol_error") do
    {"The worker response did not match what Ryker recorded for the completed run.",
     "Check that worker run and settle the difference before continuing."}
  end

  defp completion_failure(_code) do
    {"A step Ryker takes to finish the answer failed before the reply was sent. The saved error doesn't say more.",
     "Check the step that failed and fix what caused it."}
  end

  defp stranded_recovery do
    "Keep the working copy and task notes. Connect a worker that can save its work, then restore the work onto it. Running the task again won't fix this closed session."
  end

  defp workspace_status(true, _finalizing, true) do
    "The worker session was closed and no saved copy of its work was confirmed, so don't delete its working copy."
  end

  defp workspace_status(_unsupported, true, _closed) do
    "Ryker left the finished worker running. Its working copy isn't confirmed saved yet, and a repository task needs that before the answer goes out."
  end

  defp workspace_status(_unsupported, _finalizing, _closed),
    do: "The working copy isn't confirmed saved yet. Keep any unfinished changes until it is."

  defp saved_output(%Turn{
         operational_pruned_at: nil,
         validation_intent: %{
           "verdict" => "accept",
           "result" => %{"delivery_document" => %{"message" => message}}
         }
       })
       when is_binary(message),
       do: InspectionRedactor.artifact(message, max_bytes: 32_000).text

  defp saved_output(_turn), do: nil
end
