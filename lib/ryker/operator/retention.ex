defmodule Ryker.Operator.Retention do
  @moduledoc """
  Audited local-operator recovery for retained Coop cleanup custody.

  Rearm restores the exact cleanup phase captured when automation blocked. An
  explicit discard never skips Coop review: it clears the old plan and asks Coop
  for a fresh plan that accepts what the person let go of, unmerged commits or
  uncommitted changes. Automatic acceptance of unmerged commits needs separate
  proof of publication or an unchanged read-only source; it never accepts dirty work.
  """
  alias Ryker.AdvisoryLock
  alias Ryker.CanonicalJSON
  alias Ryker.Crypto
  alias Ryker.Operator.{Actions, RetentionAction}
  alias Ryker.Reference
  alias Ryker.Repo
  alias Ryker.Retention
  alias Ryker.Work

  @pending_statuses [:close_pending, :plan_pending, :discard_pending]

  @spec rearm(String.t(), String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def rearm(session_ref, actor_ref, action_ref),
    do: change(:rearm, session_ref, nil, actor_ref, action_ref)

  @doc """
  Requests a fresh cleanup plan for the observed retained copy, accepting its
  unmerged commits. Returns `{:ok, %{outcome: :discard_requested | :duplicate,
  action: action, session: session}}` or `{:error, reason}`: a changed plan is
  `:retention_discard_plan_stale`, dirty work is `:retention_dirty_workspace`,
  a missing/incompatible plan is `:retention_unmerged_plan_missing` or
  `:retention_unmerged_discard_unavailable`, a missing session is
  `:retention_session_not_found`, and a reused action key with a different
  request is `:retention_operator_action_conflict`. Malformed references or
  plan fingerprints return `{:invalid_retention_operator, field}` reasons.
  """
  @spec discard_unmerged(String.t(), String.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, term()}
  def discard_unmerged(session_ref, expected_plan_fingerprint, actor_ref, action_ref) do
    change(
      :discard_unmerged,
      session_ref,
      expected_plan_fingerprint,
      actor_ref,
      action_ref
    )
  end

  @doc """
  Requests a fresh cleanup plan for the observed copy's uncommitted changes
  and any unmerged commits it holds. Returns `{:ok, %{outcome:
  :discard_requested | :duplicate, action: action, session: session}}` or
  `{:error, reason}`: `:retention_discard_plan_stale` for a changed plan,
  `:retention_changes_discard_unavailable` for an incompatible current state,
  `:retention_session_not_found`, or `:retention_operator_action_conflict`.
  Malformed references or plan fingerprints return
  `{:invalid_retention_operator, field}` reasons. No worker deletion runs here.
  """
  @spec discard_changes(String.t(), String.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, term()}
  def discard_changes(session_ref, expected_plan_fingerprint, actor_ref, action_ref),
    do: change(:discard_changes, session_ref, expected_plan_fingerprint, actor_ref, action_ref)

  defp change(action, session_ref, expected_plan_fingerprint, actor_ref, action_ref) do
    with :ok <- reference(session_ref, :session_ref),
         :ok <- expected_fingerprint(action, expected_plan_fingerprint),
         :ok <- reference(actor_ref, :actor_ref),
         :ok <- reference(action_ref, :action_ref) do
      request = %{
        "action" => Atom.to_string(action),
        "actor_ref" => actor_ref,
        "session_ref" => session_ref
      }

      request =
        if is_binary(expected_plan_fingerprint),
          do: Map.put(request, "expected_plan_fingerprint", expected_plan_fingerprint),
          else: request

      request_fingerprint = CanonicalJSON.digest(request)

      Repo.transaction(fn ->
        change_locked(
          action,
          session_ref,
          expected_plan_fingerprint,
          actor_ref,
          action_ref,
          request_fingerprint
        )
      end)
    end
  end

  defp change_locked(
         action,
         session_ref,
         expected_plan_fingerprint,
         actor_ref,
         action_ref,
         fingerprint
       ) do
    AdvisoryLock.hold!(action_ref)

    locked =
      action_ref
      |> RetentionAction.Query.by_action_ref()
      |> RetentionAction.Query.lock_for_update()

    case Repo.fetch(locked) do
      {:ok, %RetentionAction{request_fingerprint: ^fingerprint} = action} ->
        session = Repo.fetch!(Work.Session.Query.by_id(action.session_id))
        %{action: action, outcome: :duplicate, session: session}

      {:ok, %RetentionAction{}} ->
        Repo.rollback(:retention_operator_action_conflict)

      {:error, :not_found} ->
        session =
          session_ref
          |> Work.Session.Query.by_external_ref()
          |> Work.Session.Query.lock_for_update()
          |> Repo.peek() || Repo.rollback(:retention_session_not_found)

        {outcome, previous_status, previous_plan_fingerprint, updated} =
          transition(action, session, expected_plan_fingerprint)

        action =
          insert_action!(
            updated,
            action,
            actor_ref,
            action_ref,
            fingerprint,
            previous_status,
            previous_plan_fingerprint
          )

        %{action: action, outcome: outcome, session: updated}
    end
  end

  defp transition(:rearm, %Work.Session{cleanup_status: :blocked} = session, nil)
       when session.cleanup_blocked_from in @pending_statuses do
    previous_status = session.cleanup_status

    updated =
      Retention.Custody.persist(session, %{
        cleanup_attempt_count: 0,
        cleanup_blocked_from: nil,
        cleanup_last_error_code: nil,
        cleanup_last_error_detail: nil,
        cleanup_lease_expires_at: nil,
        cleanup_lease_owner: nil,
        cleanup_lease_ref: nil,
        # Due now, and due from now: readiness ages a resumed step from here.
        cleanup_next_attempt_at: Repo.now!(),
        cleanup_status: session.cleanup_blocked_from
      })

    {:rearmed, previous_status, session.discard_plan_fingerprint, updated}
  end

  defp transition(:rearm, %Work.Session{cleanup_status: :blocked}, nil),
    do: Repo.rollback(:retention_blocked_phase_unknown)

  defp transition(:rearm, %Work.Session{}, nil),
    do: Repo.rollback(:retention_cleanup_not_blocked)

  defp transition(:discard_unmerged, %Work.Session{retained_reason: "dirty"}, _expected),
    do: Repo.rollback(:retention_dirty_workspace)

  defp transition(
         :discard_unmerged,
         %Work.Session{
           cleanup_status: :retained,
           discard_plan: %{"workspace" => workspace},
           discard_plan_fingerprint: fingerprint,
           retained_reason: "unpublished_unmerged"
         } = session,
         expected_plan_fingerprint
       )
       when is_map(workspace) and is_binary(fingerprint) do
    cond do
      expected_plan_fingerprint != fingerprint ->
        Repo.rollback(:retention_discard_plan_stale)

      workspace["dirty"] == true ->
        Repo.rollback(:retention_dirty_workspace)

      workspace["unmerged"] != true ->
        Repo.rollback(:retention_unmerged_plan_missing)

      true ->
        updated =
          Retention.Custody.persist(session, %{
            cleanup_attempt_count: 0,
            cleanup_blocked_from: nil,
            cleanup_last_error_code: nil,
            cleanup_last_error_detail: nil,
            cleanup_lease_expires_at: nil,
            cleanup_lease_owner: nil,
            cleanup_lease_ref: nil,
            # Due now, and due from now: readiness ages the decision from here.
            cleanup_next_attempt_at: Repo.now!(),
            cleanup_status: :plan_pending,
            discard_plan: nil,
            discard_plan_accept_unmerged: true,
            discard_plan_unchanged_head: workspace["head"],
            discard_plan_expected_revision: nil,
            discard_plan_fingerprint: nil,
            discard_plan_generation: session.discard_plan_generation + 1,
            discard_plan_operation_id: nil,
            retained_reason: nil
          })

        {:discard_requested, :retained, fingerprint, updated}
    end
  end

  defp transition(:discard_unmerged, %Work.Session{}, _expected_plan_fingerprint),
    do: Repo.rollback(:retention_unmerged_discard_unavailable)

  defp transition(
         :discard_changes,
         %Work.Session{
           cleanup_status: :retained,
           discard_plan: %{"workspace" => %{"dirty" => true} = workspace},
           discard_plan_fingerprint: fingerprint,
           retained_reason: "dirty"
         } = session,
         expected_plan_fingerprint
       )
       when is_map(workspace) and is_binary(fingerprint) do
    if expected_plan_fingerprint != fingerprint do
      Repo.rollback(:retention_discard_plan_stale)
    else
      updated =
        Retention.Custody.persist(session, %{
          cleanup_attempt_count: 0,
          cleanup_blocked_from: nil,
          cleanup_last_error_code: nil,
          cleanup_last_error_detail: nil,
          cleanup_lease_expires_at: nil,
          cleanup_lease_owner: nil,
          cleanup_lease_ref: nil,
          cleanup_next_attempt_at: Repo.now!(),
          cleanup_status: :plan_pending,
          discard_plan: nil,
          discard_plan_accept_dirty: true,
          discard_plan_accept_unmerged: workspace["unmerged"] == true,
          discard_plan_unchanged_head: nil,
          discard_plan_expected_revision: nil,
          discard_plan_fingerprint: nil,
          discard_plan_generation: session.discard_plan_generation + 1,
          discard_plan_operation_id: nil,
          retained_reason: nil
        })

      {:discard_requested, :retained, fingerprint, updated}
    end
  end

  defp transition(:discard_changes, %Work.Session{}, _expected_plan_fingerprint),
    do: Repo.rollback(:retention_changes_discard_unavailable)

  defp insert_action!(
         session,
         action,
         actor_ref,
         action_ref,
         fingerprint,
         previous_status,
         previous_plan_fingerprint
       ) do
    occurred_at = Repo.now!()

    %{
      id: Repo.generate_id(),
      session_id: session.id,
      action_ref: action_ref,
      request_fingerprint: fingerprint,
      actor_ref: actor_ref,
      action: action,
      previous_status: previous_status,
      result_status: session.cleanup_status,
      previous_plan_fingerprint: previous_plan_fingerprint,
      occurred_at: occurred_at
    }
    |> RetentionAction.Changeset.insert()
    |> Repo.insert!()
    |> tap(&Actions.broadcast_action_recorded(&1.id))
  end

  defp reference(value, _field) when is_binary(value) do
    if Reference.valid?(value), do: :ok, else: {:error, {:invalid_retention_operator, :reference}}
  end

  defp reference(_value, field), do: {:error, {:invalid_retention_operator, field}}

  defp expected_fingerprint(:rearm, nil), do: :ok

  defp expected_fingerprint(action, value) when action in [:discard_unmerged, :discard_changes] do
    if Crypto.sha256_hex?(value),
      do: :ok,
      else: {:error, {:invalid_retention_operator, :expected_plan_fingerprint}}
  end

  defp expected_fingerprint(_action, _value),
    do: {:error, {:invalid_retention_operator, :expected_plan_fingerprint}}
end
