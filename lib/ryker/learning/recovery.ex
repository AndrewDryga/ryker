defmodule Ryker.Learning.Recovery do
  @moduledoc """
  One recovery decision per exhausted original batch. A completed judgment
  gets a local check first. A new start requires a proven change in the
  correction, or an interrupted turn with a definitive stop.
  """
  alias Ryker.CanonicalJSON
  alias Ryker.Learning

  @timeouts ~w(learning_execution_timeout learning_pickup_timeout learning_model_timeout learning_validation_timeout)

  def review(batch, runs, entries, settings, now) do
    decision(batch, entries, runs, settings)
    |> Map.put("reviewed_at", DateTime.to_iso8601(now))
    |> Map.put("previous_stop", batch.error_code)
    |> Map.put("previous_budget_version", batch.budget_version)
    |> Map.put("previous_start_limit", batch.start_limit)
  end

  defp decision(batch, entries, [_, _, last] = runs, settings)
       when length(entries) == batch.input_count and batch.input_count <= settings.batch_size do
    inputs = Enum.sort(Enum.map(entries, &Learning.manifest/1))

    if Enum.all?(runs, &retained?(&1, inputs)) do
      choose(Enum.map(runs, &stop/1), last, settings)
    else
      hold("unavailable_evidence")
    end
  end

  defp decision(_, _, _, _), do: hold("changed_membership_or_attempts")

  defp retained?(
         %{
           batch_budget_version: 0,
           rebuild: nil,
           pruned_at: nil,
           start_refunded_at: nil,
           applied_at: nil,
           started_at: %DateTime{},
           remote_stopped_at: %DateTime{},
           prompt: prompt
         } = run,
         inputs
       )
       when is_binary(prompt) do
    Enum.sort(run.inputs) == inputs and CanonicalJSON.digest(prompt) == run.prompt_sha256
  end

  defp retained?(_, _), do: false

  defp choose([:contract, :contract, :contract], last, _settings) do
    if Learning.correction_changed?(last),
      do: %{"action" => "retry", "reason" => "changed_correction"},
      else: hold("unchanged_correction")
  end

  defp choose(stops, last, settings) do
    accepted = for {:completed, run} <- stops, do: run

    cond do
      :unknown in stops or length(accepted) > 1 ->
        hold("unproven_or_multiple_results")

      accepted != [] ->
        local(hd(accepted), settings)

      last.error_code in @timeouts and Enum.all?(stops, &(&1 == :interrupted)) ->
        %{"action" => "retry", "reason" => "stopped_timeout"}

      true ->
        hold("unrelated_failure")
    end
  end

  defp local(%{policy: policy, policy_digest: digest} = run, %{
         policy: policy,
         policy_digest: digest
       }),
       do: %{"action" => "apply", "run_id" => run.id, "result_sha256" => run.result_sha256}

  defp local(_, _), do: hold("changed_policy")

  defp hold(reason), do: %{"action" => "hold", "reason" => reason}

  defp stop(%{
         status: :rejected,
         error_code: "output_contract_failed",
         result: nil,
         validation_receipt: nil,
         coop_turn_id: id,
         prompt_sha256: hash,
         stop_receipt: %{
           "kind" => "terminal_turn",
           "id" => id,
           "session_id" => sid,
           "state" => "failed",
           "failure" => %{
             "error_code" => "output_contract_failed",
             "prompt_sha256" => hash,
             "state" => "failed",
             "turn_id" => id,
             "session_id" => sid
           }
         }
       })
       when is_binary(id) and is_binary(sid), do: :contract

  defp stop(
         %{status: :rejected, error_code: error, stop_receipt: %{"state" => "completed"}} = run
       )
       when error in @timeouts do
    if Learning.confirmed_result?(run), do: {:completed, run}, else: :unknown
  end

  defp stop(%{
         status: status,
         error_code: error,
         validation_receipt: nil,
         result: nil,
         coop_turn_id: id,
         stop_receipt: %{
           "kind" => "terminal_turn",
           "id" => id,
           "session_id" => session,
           "state" => "cancelled"
         }
       })
       when is_binary(id) and is_binary(session) and status in [:stale, :rejected] and
              (error in @timeouts or error == "learning_context_stale"),
       do: :interrupted

  defp stop(%{
         status: :rejected,
         error_code: error,
         validation_receipt: nil,
         result: nil,
         coop_turn_id: nil,
         submit_revision: nil,
         stop_receipt: %{"kind" => "never_submitted"}
       })
       when error in @timeouts, do: :interrupted

  defp stop(_), do: :unknown
end
