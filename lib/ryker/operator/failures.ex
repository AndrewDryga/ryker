defmodule Ryker.Operator.Failures do
  @moduledoc """
  Typed inspection and recovery for retryable durable failures.

  Semantic publication review is deliberately absent: a result judged
  non-publishable is a product decision, not failed infrastructure custody.
  """
  alias Ryker.ControlPlane
  alias Ryker.Crypto
  alias Ryker.GitHub
  alias Ryker.Ingress
  alias Ryker.Operator.{Actions, RetentionAction}
  alias Ryker.Operator.Delivery, as: DeliveryOperator
  alias Ryker.Operator.Emisar, as: EmisarOperator
  alias Ryker.Operator.Retention, as: RetentionOperator
  alias Ryker.Reference
  alias Ryker.Slack
  alias Ryker.Work
  require Logger

  @kinds ~w(admission delivery emisar retention slack_incident slack_interaction slack_task_card slack_thread_status work)
  @spec list(map()) :: {:ok, [map()]} | {:error, term()}
  @doc "Every kind of failure a person can retry, in the one order help texts list them."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  def list(params \\ %{})
  def list(params) when is_map(params), do: ControlPlane.FailureProjection.list(params)
  def list(_params), do: {:error, {:invalid_operator_failure, :params}}

  @spec retry(String.t(), String.t(), keyword()) :: {:ok, term()} | {:error, term()}
  def retry(kind, ref, options) do
    with :ok <- kind(kind),
         :ok <- reference(ref, :ref),
         {:ok, settings} <- settings(options),
         :ok <- recovery_confirmation(kind, settings.expected_recovery) do
      supersession = if kind == "work", do: GitHub.ReviewRecovery.superseding_review(ref)
      settings = Map.put(settings, :supersession, supersession)

      Actions.run(
        %{
          action: :retry,
          action_ref: settings.action_ref,
          actor_ref: settings.actor_ref,
          kind: kind,
          request:
            Map.merge(
              %{"operation" => "retry"},
              if(kind == "work",
                do: %{"expected_recovery" => settings.expected_recovery},
                else: %{}
              )
            ),
          resource_ref: ref
        },
        fn -> retry_with_context(kind, ref, settings) end
      )
    end
  end

  @doc "Reconcile one GitHub review. A missing proof cannot authorize Retry."
  def reconcile_review(after_id) do
    {cursor, proof} = GitHub.ReviewRecovery.next_review(after_id)
    reconcile(proof)
    cursor
  end

  defp reconcile(nil), do: :ok

  defp reconcile(%{admission: entry, operation: operation, evidence: evidence} = proof) do
    ref = Ingress.Inbox.ref(entry)

    audit = %{
      action: :update,
      action_ref: "github-review-admission:#{operation}:#{entry.id}",
      actor_ref: "system:github-review-recovery",
      kind: "admission",
      request: %{"operation" => Atom.to_string(operation)},
      resource_ref: ref
    }

    record_recovery(audit, fn ->
      with {:ok, %{left_at: nil} = failure} <- fetch_failure("admission", ref),
           {:ok, updated} <- GitHub.AdmissionRecovery.settle(proof) do
        receipt = outcome("admission", ref, updated) |> Map.put("evidence", evidence)
        {:ok, %{previous: previous(failure), outcome: receipt}}
      else
        {:ok, _left} -> {:error, :operator_failure_not_found}
        error -> error
      end
    end)
  end

  defp reconcile(%{owner: id, key: key, verdict: verdict, expected_recovery: expected} = proof) do
    audit = %{
      action: :update,
      action_ref: "github-review-superseded:#{id}:#{verdict["review_id"]}",
      actor_ref: "system:github-review-recovery",
      kind: "work",
      request: %{"operation" => "supersede_review", "expected_recovery" => expected},
      resource_ref: key
    }

    record_recovery(audit, fn ->
      retry_with_context("work", key, %{expected_recovery: expected, supersession: proof})
    end)
  end

  defp record_recovery(audit, operation) do
    case Actions.run(audit, operation) do
      {:ok, _receipt} ->
        :ok

      {:error, reason}
      when reason in [:review_changed, :work_recovery_changed, :operator_failure_not_found] ->
        :ok

      {:error, _reason} ->
        Logger.warning("Could not reconcile GitHub review #{audit.action_ref}")
    end
  end

  defp retry_with_context(kind, ref, settings) do
    with {:ok, failure} <- fetch_failure(kind, ref),
         {:ok, result} <- retry_kind(kind, ref, settings) do
      outcome = outcome(kind, ref, result)

      outcome =
        case settings.supersession do
          %{verdict: verdict} -> Map.put(outcome, "superseding_review", verdict)
          nil -> outcome
        end

      {:ok, %{outcome: outcome, previous: previous(failure)}}
    end
  end

  defp fetch_failure(kind, ref) do
    case ControlPlane.FailureProjection.fetch(kind, ref) do
      {:ok, failure} -> {:ok, failure}
      :not_found -> {:error, :operator_failure_not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  defp retry_kind("admission", ref, _settings), do: Ingress.Inbox.rearm(ref)
  defp retry_kind("delivery", ref, _settings), do: DeliveryOperator.rearm(ref)
  defp retry_kind("emisar", ref, _settings), do: EmisarOperator.rearm(ref)
  defp retry_kind("slack_incident", ref, _settings), do: Slack.IncidentRooms.rearm(ref)
  defp retry_kind("slack_interaction", ref, _settings), do: Slack.InteractionAudits.rearm(ref)
  defp retry_kind("slack_task_card", ref, _settings), do: Slack.TaskCards.rearm(ref)
  defp retry_kind("slack_thread_status", ref, _settings), do: Slack.ThreadStatuses.rearm(ref)

  defp retry_kind("work", ref, settings),
    do: Work.Custody.retry_blocked(ref, settings.expected_recovery, settings.supersession)

  defp retry_kind("retention", ref, settings) do
    RetentionOperator.rearm(ref, settings.actor_ref, settings.action_ref)
  end

  defp outcome("admission", ref, %Ingress.Inbox.Entry{} = entry) do
    %{
      "attempt_count" => entry.attempt_count,
      "kind" => "admission",
      "ref" => ref,
      "status" => Atom.to_string(entry.status)
    }
  end

  defp outcome("delivery", ref, item) when is_map(item) do
    %{
      "attempt_count" => item.attempt_count,
      "kind" => "delivery",
      "ref" => ref,
      "retry_generation" => item.retry_generation,
      "status" => Atom.to_string(item.status)
    }
  end

  defp outcome("emisar", ref, item) when is_map(item) do
    %{
      "attempt_count" => item.failure_count,
      "kind" => "emisar",
      "ref" => ref,
      "status" => Atom.to_string(item.status)
    }
  end

  defp outcome("retention", ref, %{
         action: %RetentionAction{} = action,
         outcome: outcome,
         session: %Work.Session{} = session
       }) do
    %{
      "retention_action_ref" => action.action_ref,
      "retention_actor_ref" => action.actor_ref,
      "kind" => "retention",
      "outcome" => Atom.to_string(outcome),
      "ref" => ref,
      "status" => Atom.to_string(session.cleanup_status)
    }
  end

  defp outcome("slack_incident", ref, %Slack.IncidentRoom{} = room) do
    %{
      "attempt_count" => room.attempt_count,
      "kind" => "slack_incident",
      "ref" => ref,
      "status" => Atom.to_string(room.status)
    }
  end

  defp outcome("slack_interaction", ref, %Slack.InteractionAudit{} = audit) do
    %{
      "attempt_count" => audit.attempt_count,
      "kind" => "slack_interaction",
      "ref" => ref,
      "status" => Atom.to_string(audit.repaint_status)
    }
  end

  defp outcome("slack_task_card", ref, %Slack.TaskCard{} = card) do
    %{
      "attempt_count" => card.attempt_count,
      "kind" => "slack_task_card",
      "ref" => ref,
      "status" => Atom.to_string(card.status)
    }
  end

  defp outcome("slack_thread_status", ref, %Slack.ThreadStatus{} = status) do
    %{
      "attempt_count" => status.attempt_count,
      "kind" => "slack_thread_status",
      "ref" => ref,
      "status" => Atom.to_string(status.status)
    }
  end

  defp outcome("work", ref, %{episode: episode, status: status}) do
    outcome("work", ref, episode) |> Map.put("supersession_status", Atom.to_string(status))
  end

  defp outcome("work", ref, episode) do
    %{"kind" => "work", "ref" => ref, "status" => Atom.to_string(episode.state)}
  end

  defp previous(failure) do
    %{
      "attempt_count" => Map.get(failure, :attempt_count, 0),
      "detail" => failure.detail,
      "kind" => failure.kind,
      "ref" => failure.ref,
      "status" => Atom.to_string(failure.status),
      "summary" => failure.summary
    }
  end

  defp settings(options) when is_list(options) do
    if Keyword.keyword?(options) and Enum.uniq(Keyword.keys(options)) == Keyword.keys(options) and
         Keyword.keys(options) -- [:actor_ref, :action_ref, :expected_recovery] == [] do
      with {:ok, actor_ref} <- Keyword.fetch(options, :actor_ref),
           {:ok, action_ref} <- Keyword.fetch(options, :action_ref),
           :ok <- reference(actor_ref, :actor_ref),
           :ok <- reference(action_ref, :action_ref) do
        {:ok,
         %{
           action_ref: action_ref,
           actor_ref: actor_ref,
           expected_recovery: Keyword.get(options, :expected_recovery)
         }}
      else
        :error -> {:error, {:invalid_operator_failure, :options}}
        {:error, reason} -> {:error, reason}
      end
    else
      {:error, {:invalid_operator_failure, :options}}
    end
  end

  defp settings(_options), do: {:error, {:invalid_operator_failure, :options}}

  defp recovery_confirmation("work", value) when is_binary(value) do
    if Crypto.sha256_hex?(value),
      do: :ok,
      else: {:error, {:invalid_operator_failure, :expected_recovery}}
  end

  defp recovery_confirmation(kind, nil) when kind != "work", do: :ok

  defp recovery_confirmation(_kind, _value),
    do: {:error, {:invalid_operator_failure, :expected_recovery}}

  defp kind(kind) when kind in @kinds, do: :ok
  defp kind(_kind), do: {:error, {:invalid_operator_failure, :kind}}

  defp reference(value, field), do: Reference.check(value, field, :invalid_operator_failure)
end
