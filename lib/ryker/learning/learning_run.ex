defmodule Ryker.Learning.LearningRun do
  @moduledoc false
  use Ryker, :schema

  schema "conversation_learning_runs" do
    field(:batch_key, :string)
    field(:batch_id, :binary_id)
    field(:batch_budget_version, :integer, default: 0)
    field(:rebuild, Ryker.CanonicalJSON.Type)
    field(:started_at, :utc_datetime_usec)
    field(:start_refunded_at, :utc_datetime_usec)
    field(:submit_revision, :integer)
    field(:submit_started_at, :utc_datetime_usec)
    field(:create_window_started_at, :utc_datetime_usec)
    field(:validation_started_at, :utc_datetime_usec)
    field(:coop_turn_id, :string)
    field(:candidate_attempt, :integer)
    field(:validation_receipt, Ryker.CanonicalJSON.Type)
    field(:stop_receipt, Ryker.CanonicalJSON.Type)
    field(:remote_stopped_at, :utc_datetime_usec)
    field(:reconcile_attempt_count, :integer, default: 0)
    field(:generation, :integer)
    field(:status, Ecto.Enum, values: [:prepared, :responded, :applied, :stale, :rejected])
    field(:inputs, Ryker.CanonicalJSON.Type)
    # The earlier messages of the inputs' thread the run read beside them,
    # as the same manifest (`Ryker.Learning`).
    field(:context_inputs, Ryker.CanonicalJSON.Type, default: [])
    field(:source_dependencies, Ryker.CanonicalJSON.Type)
    field(:knowledge, Ryker.CanonicalJSON.Type)
    field(:omissions, Ryker.CanonicalJSON.Type)
    field(:match_refs, Ryker.CanonicalJSON.Type, default: [])
    field(:policy, :string)
    field(:policy_digest, :string)
    field(:prompt, :string)
    field(:prompt_sha256, :string)
    field(:output_schema, Ryker.CanonicalJSON.Type)
    field(:result, :string)
    field(:result_sha256, :string)
    field(:producer, Ryker.CanonicalJSON.Type, default: %{})
    field(:error_code, :string)
    field(:applied_at, :utc_datetime_usec)
    field(:applied_topic_count, :integer)
    field(:pruned_at, :utc_datetime_usec)
    timestamps()
  end

  @type t :: %__MODULE__{}

  @doc "Whether every proposed topic can be described as saved if its revision details expired."
  def all_topics_applied?(%{applied_topic_count: nil}, _updates), do: true

  def all_topics_applied?(%{applied_topic_count: count}, updates) do
    count == Enum.count(updates, &(&1["action"] in ["create", "update"]))
  end

  @doc "The failure the worker proved, including rate limits recorded under a generic provider error."
  @spec failure_code(map()) :: String.t() | nil
  def failure_code(%{
        error_code: "learning_provider_failed",
        stop_receipt: %{
          "kind" => "terminal_turn",
          "state" => "failed",
          "failure" => %{"state" => "failed", "error_code" => "rate_limited"}
        }
      }),
      do: "learning_provider_limited"

  def failure_code(%{error_code: code}), do: code
end
