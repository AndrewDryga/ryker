defmodule Ryker.Operator.API.Recovery do
  @moduledoc "Approved, idempotent recovery. The installation binds the operator, never the caller."
  alias Ryker.CoopFleet
  alias Ryker.Operator.{Actions, Failures, SlackReplay}
  alias Ryker.UTCDateTime

  def execute("retry", args, actor) do
    Failures.retry(args["kind"], args["ref"],
      actor_ref: actor,
      action_ref: args["action_ref"],
      expected_recovery: args["expected_recovery"]
    )
  end

  def execute("shadow_replay", args, actor) do
    SlackReplay.enqueue(args["input_ref"], args["action_ref"],
      actor_ref: actor,
      action_ref: args["action_ref"]
    )
  end

  def execute(operation, args, actor) when operation in ["pause_admission", "resume_admission"] do
    Actions.run(
      %{
        action: :update,
        action_ref: args["action_ref"],
        actor_ref: actor,
        kind: "worker_admission",
        request: %{"operation" => operation, "stopped_at" => args["stopped_at"]},
        resource_ref: args["worker_id"]
      },
      fn ->
        with {:ok, result} <- admission(operation, args, actor) do
          {:ok,
           %{
             previous: %{"stopped_at" => args["stopped_at"]},
             outcome: %{
               "worker_id" => result.worker.id,
               "status" => to_string(result.status),
               "stopped_at" => timestamp(result.worker.admission_stopped_at)
             }
           }}
        end
      end
    )
  end

  defp admission("pause_admission", args, actor),
    do: CoopFleet.WorkerLifecycle.stop_admission(args["worker_id"], actor)

  defp admission("resume_admission", args, actor) do
    case UTCDateTime.parse(args["stopped_at"]) do
      {:ok, stopped_at} ->
        CoopFleet.WorkerLifecycle.start_admission_if_stopped_by(
          args["worker_id"],
          actor,
          stopped_at
        )

      :error ->
        {:error, :invalid_request}
    end
  end

  defp timestamp(nil), do: nil
  defp timestamp(time), do: DateTime.to_iso8601(time)
end
