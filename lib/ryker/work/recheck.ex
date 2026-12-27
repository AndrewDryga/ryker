defmodule Ryker.Work.Recheck do
  @moduledoc """
  Reconcile a stopped automated observation once. Keep the original live
  episode but restrict the new turn at every tool and delivery boundary.
  """
  alias Ryker.Records
  alias Ryker.Work.{Contract, Final}

  def recheck?("turn:recheck:" <> _), do: true
  def recheck?(_), do: false

  def tool_mode(%{turn: %{turn_ref: ref}}, mode), do: if(recheck?(ref), do: :shadow, else: mode)
  def tool_mode(_, mode), do: mode

  def contract(turn, contract) do
    if recheck?(turn.turn_ref),
      do: %{contract | output_schema: Final.json_schema(:shadow)},
      else: contract
  end

  def validate(claim, final, result) do
    if recheck?(claim.turn.turn_ref) do
      with :ok <- settlement(claim.episode, claim.turn, result),
           true <- silent?(final),
           true <- evidence?(claim.turn, final.record_refs) do
        :ok
      else
        _ -> {:error, :work_recheck_unresolved}
      end
    else
      :ok
    end
  end

  defp silent?(%{title: nil, pull_request_body: nil, settled_inputs: [], artifact_refs: []}),
    do: true

  defp silent?(_), do: false

  # Old reports and model text cannot close a case. The controller must
  # have returned the cited bytes to this turn and classified the citation.
  defp evidence?(turn, refs) when is_list(refs) and refs != [] do
    rows = Records.DiagnosticEvidence.cited(turn.episode_id, refs)

    length(rows) == length(refs) and
      Enum.all?(rows, &(&1.turn_id == turn.id and &1.payload["relation"] == "supports")) and
      Records.DiagnosticEvidence.supported?(rows)
  end

  defp evidence?(_, _), do: false

  def check_goal(%{turn: %{turn_ref: ref} = turn}, args) do
    if recheck?(ref) and not verified_check?(turn, args),
      do: {:error, :invalid_arguments},
      else: :ok
  end

  def check_goal(_, _), do: :ok

  defp verified_check?(turn, %{"state" => "completed", "goal_id" => id, "evidence_refs" => refs}) do
    evidence?(turn, refs) and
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
