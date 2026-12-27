defmodule Ryker.Operator.API do
  @moduledoc "Installation operator contracts. Each operation has one role and a closed argument set."
  alias Ryker.{Crypto, Maps}
  alias Ryker.Operator.Actions
  alias Ryker.Operator.API.{Conversation, Diagnostics, Recovery, Review}
  alias Ryker.Reference
  alias Ryker.Slack

  @operations %{
    "status" => {:read, [], []},
    "workers" => {:read, [], ~w(page)},
    "worker" => {:read, ~w(worker_id), ~w(page)},
    "explain_placement" => {:read, ~w(session_id), ~w(page)},
    "thread" => {:read, ~w(channel thread_ts), ~w(page)},
    "conversation" => {:content, ~w(episode_id), ~w(page)},
    "trace" => {:read, ~w(episode_id), ~w(page)},
    "models" => {:read, [], ~w(page)},
    "usage" => {:read, ~w(episode_id), ~w(page)},
    "learning" => {:read, ~w(episode_id), ~w(page)},
    "failures" => {:read, [], ~w(page)},
    "replay_status" => {:read, ~w(input_ref), []},
    "flywheel_catalog" => {:read, [], []},
    "flywheel_report" => {:read, [], ~w(page)},
    "flywheel_start" => {:review, ~w(request_ref from until source), []},
    "flywheel_resume" => {:review, ~w(run_id), []},
    "flywheel_collect" => {:review, ~w(run_id), []},
    "flywheel_review" => {:review, ~w(run_id digest findings), []},
    "flywheel_gap" => {:review, ~w(run_id status reason), []},
    "flywheel_outcome" => {:review, ~w(run_id finding_id followup_at note outcome), []},
    "flywheel_finish" => {:review, ~w(run_id), []},
    "pause_admission" => {:write, ~w(worker_id action_ref), []},
    "resume_admission" => {:write, ~w(worker_id action_ref stopped_at), []},
    "retry" => {:write, ~w(kind ref action_ref), ~w(expected_recovery)},
    "shadow_replay" => {:write, ~w(input_ref action_ref), []}
  }

  def authorize(operation, role) do
    case Map.fetch(@operations, operation) do
      {:ok, {^role, _required, _optional}} -> :ok
      {:ok, _other} -> {:error, :forbidden}
      :error -> {:error, :not_found}
    end
  end

  def execute(operation, args, operator) do
    {role, required, optional} = Map.fetch!(@operations, operation)

    if Maps.exact_keys?(args, required, optional) and Enum.all?(args, &valid?/1) do
      dispatch(role, operation, args, operator)
    else
      {:error, :invalid_request}
    end
  end

  defp valid?({"page", value}), do: value in 1..1000

  defp valid?({field, id}) when field in ~w(session_id episode_id run_id finding_id),
    do: is_binary(id) and byte_size(id) == 36 and Reference.uuid?(id)

  defp valid?({"input_ref", "ingress-input:" <> id}), do: valid?({"episode_id", id})
  defp valid?({"input_ref", _invalid}), do: false

  defp valid?({field, ref}) when field in ~w(worker_id action_ref), do: Reference.token?(ref)

  defp valid?({"request_ref", ref}), do: Reference.token?(ref) and byte_size(ref) <= 120
  defp valid?({"channel", value}), do: Reference.matches?(value, ~r/\A[A-Z0-9]{1,64}\z/)
  defp valid?({"thread_ts", value}), do: Slack.Timestamp.valid?(value) and byte_size(value) <= 23
  defp valid?({"findings", items}), do: is_list(items) and length(items) <= 5

  defp valid?({"outcome", outcome}) do
    Maps.exact_keys?(
      outcome,
      ~w(verdict version from until requests comparison guardrails evidence)
    ) and
      is_list(outcome["evidence"]) and length(outcome["evidence"]) <= 100
  end

  defp valid?({field, value}) when field in ~w(digest expected_recovery),
    do: Crypto.sha256_hex?(value)

  defp valid?({field, value}) when field in ~w(note reason), do: Reference.valid?(value, 2000)
  defp valid?({_field, value}), do: Reference.valid?(value)

  defp dispatch(:content, "conversation", args, _operator),
    do: Conversation.read(args["episode_id"], Map.get(args, "page", 1))

  defp dispatch(:read, operation, args, _operator),
    do: Diagnostics.read(operation, args, Map.get(args, "page", 1))

  defp dispatch(role, operation, args, operator) do
    case Actions.operator_actor(operator) do
      {:ok, actor} when role == :review -> Review.execute(operation, args, actor)
      {:ok, actor} when role == :write -> Recovery.execute(operation, args, actor)
      _missing -> {:error, :forbidden}
    end
  end
end
