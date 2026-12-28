defmodule Ryker.Work.Recheck do
  @moduledoc """
  Reconcile a stopped automated observation once. Keep the original live
  episode but restrict the new turn at every tool and delivery boundary.
  """
  alias Ryker.Records
  alias Ryker.Work.{Contract, Final, RecheckCorrection}

  def recheck?("turn:recheck:" <> _), do: true
  def recheck?(_), do: false

  def tool_mode(%{turn: %{turn_ref: ref}}, mode), do: if(recheck?(ref), do: :shadow, else: mode)
  def tool_mode(_, mode), do: mode

  # A verifier runs live and can record observations or park a timer. For
  # Slack and GitHub it gets exactly the same readers as an observation.
  def platform_mode(%{session: %{verification: %{}}, turn: _}, :live), do: :shadow
  def platform_mode(_, mode), do: mode

  def contract(turn, contract) do
    if recheck?(turn.turn_ref),
      do: %{contract | output_schema: Final.json_schema(:shadow)},
      else: contract
  end

  def validate(claim, final, result) do
    if recheck?(claim.turn.turn_ref) do
      with :ok <- settlement(claim.episode, claim.turn, result),
           true <- silent?(final),
           :verified <- evidence_status(claim.turn, final.record_refs) do
        :ok
      else
        :empty -> check_scope(claim)
        {:mixed, reported} -> {:reject, [citation_correction(reported)]}
        _ -> {:error, :work_recheck_unresolved}
      end
    else
      :ok
    end
  end

  defp check_scope(claim) do
    if RecheckCorrection.clarify?(claim.episode, claim.turn) do
      {:reject,
       [
         "Compare the scheduled checks with the later measurements. Keep already disclosed " <>
           "limitations explicit. If every required observation and promised notification is verified, " <>
           "use cite_source for the measured results and include their supporting IDs. If any required " <>
           "check is unverified, keep record_refs empty and identify that check."
       ]}
    else
      {:error, :work_recheck_unresolved}
    end
  end

  defp silent?(%{title: nil, pull_request_body: nil, settled_inputs: [], artifact_refs: []}),
    do: true

  defp silent?(_), do: false

  # A report alongside inspected evidence is a correctable selection.
  # Never silently drop it. The model must check whether its conclusion holds.
  defp citation_correction(reported) do
    refs = reported |> Enum.take(4) |> Enum.join(", ")

    "outcome.record_refs includes reported evidence (#{refs}). " <>
      "Use only supporting cite_source records from this turn with source_basis inspected. " <>
      "A Slack report cannot verify the outcome. Read the independent source and cite its exact line, " <>
      "or omit the report only if the inspected evidence proves every check. " <>
      "If confirmation is incomplete, return empty record_refs and explain what remains unverified."
  end

  defp evidence_status(_, []), do: :empty

  defp evidence_status(turn, refs) when is_list(refs) do
    rows = Records.DiagnosticEvidence.cited(turn.episode_id, refs)

    if length(rows) == length(refs) and
         Enum.all?(rows, &(&1.turn_id == turn.id and &1.payload["relation"] == "supports")) do
      case Enum.split_with(rows, &Records.DiagnosticEvidence.observed?/1) do
        {[], _} -> :unresolved
        {_, []} -> :verified
        {_, reported} -> {:mixed, Enum.map(reported, & &1.ref)}
      end
    else
      :unresolved
    end
  end

  defp evidence_status(_, _), do: :unresolved

  def check_goal(%{turn: %{turn_ref: ref} = turn}, args) do
    if recheck?(ref) and not verified_check?(turn, args),
      do: {:error, :invalid_arguments},
      else: :ok
  end

  def check_goal(_, _), do: :ok

  defp verified_check?(turn, %{"state" => "completed", "goal_id" => id, "evidence_refs" => refs}) do
    evidence_status(turn, refs) == :verified and
      Enum.any?(Records.goals(turn.episode_id), fn
        %{
          "id" => ^id,
          "kind" => "check",
          "authority" => "read_only",
          "successor_id" => nil,
          "state" => state
        }
        when state in ~w(ready working waiting) ->
          true

        _ ->
          false
      end)
  end

  defp verified_check?(_, _), do: false

  def fixed_tool?(%{turn: %{turn_ref: ref}}, :shadow, "update_goal"), do: recheck?(ref)

  def fixed_tool?(%{session: %{verification: %{}}, turn: _}, :live, tool) do
    tool in ~w(wait_for plan_goal update_goal record_guidance_result) or
      Contract.fixed_tool_allowed?(:shadow, tool)
  end

  def fixed_tool?(_, mode, tool), do: Contract.fixed_tool_allowed?(mode, tool)

  def remote(turn, remote) do
    if recheck?(turn.turn_ref) and not isolated?(remote),
      do: {:error, :work_recheck_requires_isolation},
      else: :ok
  end

  defp isolated?(
         %{"repository_read_only" => true, "project_mcp" => false, "project_env" => false} =
           session
       ),
       do: is_nil(session["workspace_task"])

  defp isolated?(_), do: false

  def settlement(episode, turn, result) do
    if recheck?(turn.turn_ref) and not terminal?(episode, result),
      do: {:error, :work_recheck_unresolved},
      else: :ok
  end

  defp terminal?(
         %{queued_input_refs: [], owner_kind: :turn},
         %{delivery: :none, delivery_document: nil, continuation: %{"kind" => "complete"}}
       ),
       do: true

  defp terminal?(_, _), do: false
end
