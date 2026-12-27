defmodule Ryker.GitHub.ReviewRecovery do
  @moduledoc "Identifies failed, revision-only reviews that a native GitHub verdict makes obsolete."
  alias Ryker.Config
  alias Ryker.Episodes
  alias Ryker.GitHub.{AdmissionRecovery, Target}
  alias Ryker.GitObject
  alias Ryker.Ingress
  alias Ryker.Repo
  alias Ryker.Work

  @doc "Looks up proof before the operator action opens its transaction."
  def superseding_review(episode_key), do: proof(episode_key, :operator)

  @doc "Advance past one stop even when GitHub cannot prove its replacement."
  def next_review(nil), do: next_review({:admission, nil})

  def next_review({:admission, after_id}) do
    case Repo.fetch(Ingress.Inbox.Entry.Query.blocked_github_review(after_id)) do
      {:ok, entry} -> {{:admission, entry.id}, AdmissionRecovery.proof(entry)}
      {:error, :not_found} -> next_turn(nil)
    end
  end

  def next_review(after_id), do: next_turn(after_id)

  defp next_turn(after_id) do
    case Repo.fetch(Work.Turn.Query.blocked_github_review(after_id)) do
      {:ok, {id, key}} -> {id, proof(key, id)}
      {:error, :not_found} -> {nil, nil}
    end
  end

  defp proof(episode_key, owner) do
    with {:ok, %Episodes.Episode{owner_kind: :turn} = episode} <-
           Repo.fetch(Episodes.Episode.Query.by_key(episode_key)),
         {:ok, turn} <- Repo.fetch(turn_query(episode)),
         {:ok, session} <- Repo.fetch(Work.Session.Query.by_id(turn.session_id)),
         {:ok, target, binding, lookup} <- authorized_target(episode, session, turn, owner),
         {:ok, %{"review_id" => id, "state" => state, "head_sha" => head} = verdict}
         when is_integer(id) and id > 0 and state in ["APPROVED", "CHANGES_REQUESTED"] <-
           lookup.(binding, target.thread.number, target.head_sha),
         true <- GitObject.id?(head) and head != target.head_sha do
      %{
        target: target,
        verdict: verdict,
        owner: owner,
        key: episode.key,
        expected_recovery: Work.Custody.recovery_fingerprint(turn)
      }
    else
      _unproven -> nil
    end
  end

  @doc "Check the same owner, review inputs and configured App again under lock."
  def confirmed?(episode, session, turn, %{target: expected, owner: owner}) do
    match?({:ok, ^expected, _, _}, authorized_target(episode, session, turn, owner))
  end

  defp authorized_target(episode, session, turn, owner) do
    with %{server: %{bindings: bindings, superseding_review: lookup}}
         when is_function(lookup, 3) <- Config.get_env(:github),
         true <- owner == :operator or automatic?(owner, episode, turn),
         {:ok, target} <- target(episode, session, turn),
         %{repository_id: id, action_grants: grants} = binding <- bindings[target.binding],
         true <- id == target.repository_id and "review" in grants do
      scope =
        Map.merge(target, %{
          installation_id: binding.installation_id,
          actor_id: binding.ryker_actor_id,
          semantic_version: episode.semantic_version
        })

      {:ok, scope, binding, lookup}
    else
      _other -> :none
    end
  end

  # Never displace a person's stop, an answer in custody or an unsettled run.
  # Bound the number of saved inbox entries inspected on one background pass.
  defp automatic?(id, %{active_input_refs: refs}, %Work.Turn{
         id: id,
         operator_stop: nil,
         candidate: nil,
         validation_intent: nil,
         lease_ref: nil,
         remote_operation_kind: nil,
         accepted_at: nil,
         cancellation_intent: %{"action" => "block", "cancel_ref" => nil},
         cancellation_receipt: %{"kind" => "absent_turn"}
       })
       when length(refs) <= 16, do: true

  defp automatic?(_id, _episode, _turn), do: false

  defp turn_query(episode) do
    episode.id
    |> Work.Turn.Query.by_episode_id()
    |> Work.Turn.Query.by_turn_ref(episode.owner_ref)
  end

  @doc "Rechecks the saved scope under the owner lock without calling GitHub."
  def target(
        %Episodes.Episode{
          execution_mode: :live,
          destination_transport: "github",
          state: :working,
          owner_kind: :turn,
          active_input_refs: [_first | _rest] = refs,
          queued_input_refs: []
        } = episode,
        %Work.Session{workspace_task: nil},
        %Work.Turn{status: :blocked, completion_receipt: nil, result_ref: nil, delivery_ref: nil} =
          turn
      ) do
    events = Episodes.active_input_events(episode)
    selected = MapSet.new(turn.selected_input_refs || [])
    found = MapSet.new(events, & &1.dedupe_key)

    with true <- found == MapSet.new(refs) and MapSet.subset?(selected, found),
         {:ok, target} <-
           Target.destination(
             episode.destination_conversation_ref,
             episode.destination_thread_ref
           ),
         true <- target.thread.kind in ["pull", "review_thread"],
         [head] when is_binary(head) <-
           Enum.uniq(Enum.map(events, &event_head(&1, episode, target))) do
      {:ok, Map.put(target, :head_sha, head)}
    else
      _mixed_or_missing -> :none
    end
  end

  def target(_episode, _session, _turn), do: :none

  defp event_head(event, episode, target) do
    with %{
           "event_ref" => event_ref,
           "source" => %{"kind" => "github", "ref" => binding},
           "content" =>
             %{
               "payload" => %{
                 "repository" => %{"id" => repository_id},
                 "pull_request" => %{"number" => number, "head" => %{"sha" => head}}
               }
             } = content
         } <- event.payload["payload"],
         true <-
           binding == target.binding and repository_id == target.repository_id and
             number == target.thread.number and GitObject.id?(head),
         {:ok,
          %Ingress.Inbox.Entry{source_ref: ^binding, execution_mode: :live, actor_kind: :user} =
            entry} <-
           fetch_entry(episode.id, event_ref),
         true <- revision_only?(content, entry.engagement_receipt) do
      head
    else
      _other -> nil
    end
  end

  defp fetch_entry(episode_id, event_ref) do
    episode_id
    |> Ingress.Inbox.Entry.Query.by_episode_id()
    |> Ingress.Inbox.Entry.Query.by_source_event("github", event_ref)
    |> Repo.fetch()
  end

  defp revision_only?(
         %{"event_name" => "pull_request", "payload" => %{"action" => action}},
         %{"reason" => "review_request"}
       )
       when action in ["synchronize", "review_requested"], do: true

  defp revision_only?(
         %{"event_name" => "pull_request_review_thread", "payload" => %{"action" => "resolved"}} =
           content,
         %{"reason" => "continuation"}
       ),
       do: is_nil(content["request"])

  defp revision_only?(_content, _receipt), do: false
end
