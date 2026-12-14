defmodule Ryker.GitHub.CIRepairRecovery do
  @moduledoc """
  Reconciles the untouched opening of an automatic repair under the poller's
  repair lock. Never restarts a task, an operator stop, or a second turn.
  """
  alias Ryker.CoopFleet
  alias Ryker.Episodes
  alias Ryker.GitObject
  alias Ryker.Ingress
  alias Ryker.Records
  alias Ryker.Repo
  alias Ryker.Work

  @source_failure "work_retry_exhausted: {:work_retry_exhausted, :coop_worker_source_unavailable}"

  # Repeated polling of the same failed checks cannot start more work.
  def reconcile(
        %{allowed: true, observation: %{"head" => head, "checks" => %{"state" => "pending"}}},
        %{
          repair: %{
            allowed: true,
            status: "running",
            observation: %{"head" => head, "checks" => %{"state" => "failing"}}
          },
          round: %{head: head, finished_at: nil} = round
        } = projected
      ) do
    with %Episodes.Episode{} = episode <- opening(round),
         [
           %Work.Turn{
             status: :blocked,
             last_error_code: "work_execution_blocked",
             cancellation_intent: %{
               "action" => "block",
               "cancel_ref" => nil,
               "reason" => @source_failure
             },
             cancellation_receipt: %{"kind" => "absent_turn"}
           } = turn
         ] <- untouched_turns(episode) do
      case Work.Custody.retry_blocked(episode.key, Work.Custody.recovery_fingerprint(turn)) do
        {:ok, _resumed} -> :ok
        {:error, reason} -> Repo.rollback(reason)
      end
    end

    projected
  end

  # Losing authority alone can mean an opt-out. Only a verified replacement
  # commit supersedes an untouched repair of the previous revision.
  def reconcile(
        _previous,
        %{
          stop: true,
          repair: %{status: "head_changed", observation: %{"head" => head}},
          round: %{head: old, finished_at: nil} = round
        } = projected
      )
      when head != old do
    with true <- GitObject.id?(head),
         %Episodes.Episode{} = episode <- opening(round),
         true <- unopened?(untouched_turns(episode)) do
      reason = "A newer commit superseded this automatic repair before work began."

      case Work.Custody.cancel_current(episode, "ci-repair-superseded:#{round.id}", reason) do
        {:ok, _cancelled} -> %{projected | stop: false}
        {:error, error} -> Repo.rollback(error)
      end
    else
      _other -> projected
    end
  end

  def reconcile(_previous, projected), do: projected

  # An earlier episode can supply background. The round must still own
  # an independent episode whose only admitted input is this system entry.
  defp opening(%{entry_id: id, id: round_id}) do
    ref = "github-ci-repair:" <> round_id
    locked = id |> Episodes.Episode.Query.by_id() |> Episodes.Episode.Query.lock_for_update()

    with %Ingress.Inbox.Entry{
           status: :decided,
           decision_action: :start_episode,
           actor_kind: :system,
           source_kind: "github",
           episode_id: ^id,
           event_ref: ^ref,
           native_input_id: ^ref,
           revision: 1
         } <- Repo.peek(Ingress.Inbox.Entry.Query.by_id(id)),
         %Episodes.Episode{
           owner_kind: :turn,
           state: :working,
           active_input_refs: [_],
           queued_input_refs: [],
           input_revisions: revisions
         } = episode <-
           Repo.peek(locked),
         true <- revisions == %{ref => 1},
         false <- Repo.exists?(Records.Record.Query.by_episode_id(id)),
         [%Work.Session{workspace_task: nil} = session] <-
           Repo.all(Work.Session.Query.by_episode_id(id)),
         true <- CoopFleet.JobAuthority.unstarted?(session) do
      episode
    else
      _other -> nil
    end
  end

  defp untouched_turns(episode) do
    case Repo.all(Work.Turn.Query.by_episode_id(episode.id)) do
      [] ->
        []

      [
        %Work.Turn{
          turn_ref: ref,
          submission: nil,
          lease_ref: nil,
          coop_turn_id: nil,
          remote_operation_kind: nil,
          candidate: nil,
          validation_intent: nil,
          completion_receipt: nil,
          delivery_ref: nil,
          result_ref: nil
        }
      ] = turns
      when ref == episode.owner_ref ->
        turns

      _started ->
        :started
    end
  end

  defp unopened?([]), do: true
  defp unopened?([%Work.Turn{status: :pending, cancellation_intent: nil}]), do: true
  defp unopened?(_other), do: false
end
