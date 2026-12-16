defmodule Ryker.Admission.PullRequestTest do
  use Ryker.DataCase, async: true
  alias Ryker.Admission
  alias Ryker.Admission.Decision
  alias Ryker.Episodes
  alias Ryker.Fixtures.{Answers, GitHubActions, Publication, WorkSessions}
  alias Ryker.Fixtures.Episodes, as: EpisodeFixtures
  alias Ryker.GitHub
  alias Ryker.Ingress.Inbox
  alias Ryker.Work.Session

  @moduletag isolation: "REPEATABLE READ"

  setup do
    entry = Answers.github_message!(binding: "routing-pr", body: "Rebase it")
    %{entry: entry}
  end

  # One task opened a second PR and waited on it in the original PR's thread.
  # Sending the next correction to that wait would update the wrong branch again.
  test "a fresh comment cannot wake work that published a different PR in this thread", %{
    entry: entry
  } do
    %{episode: episode} =
      Publication.published!("crossed-draft",
        thread_ref: entry.destination_thread_ref,
        github_repository: "octo/example",
        pull_request_number: 74,
        workspace_task: true
      )

    # The publication fixture normally delivers to Slack.
    Repo.update_all(Episodes.Episode.Query.by_id(episode.id),
      set: [
        destination_transport: "github",
        destination_conversation_ref: entry.destination_conversation_ref
      ]
    )

    active = open!(entry, episode.id, episode.key)

    assert {:ok, waiting} =
             Episodes.apply(
               EpisodeFixtures.start_wait(%{
                 episode_key: episode.key,
                 expected_turn_ref: active.owner_ref,
                 kind: :event,
                 occurred_at: DateTime.add(entry.occurred_at, -1)
               })
             )

    Repo.update_all(Episodes.RoutingDigest.Query.by_episode_id(episode.id),
      set: [conversation_refs: [entry.destination_conversation_ref]]
    )

    context = context!(entry)
    [candidate] = context.candidates
    assert candidate.episode.id == episode.id
    assert candidate.allowed_relations == [:history_only]
    continue = continuation(candidate)

    for decision <- [continue, %{continue | action: :reply, work_class: :conversational}] do
      assert {:error, {:admission_rejected, :relation_not_allowed, _}} =
               Admission.validate(context, decision)
    end

    fresh = %{continue | action: :start_episode, relation: :history_only}
    assert {:ok, %{episode: started}} = Admission.commit(context, fresh, "new-request")
    refute started.id == episode.id
    assert {:ok, retained} = Repo.fetch(Episodes.Episode.Query.by_id(episode.id))
    assert retained.state == :waiting_for_event
    assert retained.owner_ref == waiting.episode.owner_ref
  end

  test "a pinned PR protects the task before publication and invalidates a stale route", %{
    entry: entry
  } do
    episode = open!(entry)
    context = context!(entry)
    [candidate] = context.candidates
    continue = continuation(candidate)
    assert {:ok, _} = Admission.validate(context, continue)

    pin!(episode, 74)

    assert {:error, {:admission_rejected, :context_stale, _, _}} =
             Admission.commit(context, continue, "stale-route")

    [updated] = context!(entry).candidates
    assert updated.allowed_relations == [:history_only]
  end

  test "work pinned to the requested PR remains continuable", %{entry: entry} do
    episode = open!(entry)
    pin!(episode, 42)
    context = context!(entry)
    [candidate] = context.candidates
    assert {:ok, %{episode: resumed}} = Admission.commit(context, continuation(candidate), "same")
    assert resumed.id == episode.id
  end

  test "an inline review thread limits continuations to its PR, an issue does not", %{
    entry: entry
  } do
    episode = open!(entry)
    pin!(episode, 74)
    payload = entry.content["payload"]
    review = Map.put(Map.delete(payload, "issue"), "pull_request", %{"number" => 42})
    [inline] = comment_context!("pull_request_review_comment", review).candidates
    assert inline.allowed_relations == [:history_only]

    issue =
      payload
      |> Map.put("issue", %{"number" => 12})
      |> put_in(["comment", "id"], 9901)

    [discussion] = comment_context!("issue_comment", issue).candidates
    assert :same_work in discussion.allowed_relations
  end

  test "a revision stays with the task that owns the exact comment", %{entry: entry} do
    original = %Decision{
      action: :start_episode,
      episode_ref: nil,
      relation: :unrelated,
      repository_source: nil,
      reason: "Start the rebase.",
      work_class: :standard
    }

    assert {:ok, %{episode: owner}} = Admission.commit(context!(entry), original, "original")
    pin!(owner, 74)

    edit =
      entry.content["payload"]
      |> Map.put("action", "edited")
      |> put_in(["comment", "updated_at"], "2026-09-27T11:01:00Z")

    context = comment_context!("issue_comment", edit)
    [candidate] = context.candidates
    assert candidate.source_owner

    assert {:ok, %{episode: revised}} =
             Admission.commit(context, continuation(candidate), "edited")

    assert revised.id == owner.id
  end

  defp comment_context!(name, payload) do
    {:ok, binding} =
      GitHub.Binding.new(%{
        name: "routing-pr",
        repository_full_name: "octo/example",
        repository_id: 99,
        installation_id: 41,
        ryker_actor_id: 99
      })

    ref = Ecto.UUID.generate()
    event = %{event_ref: ref, delivery_ref: ref, event_name: name, payload: payload}
    assert {:ok, input} = GitHub.Input.normalize(event, binding)
    assert {:ok, %{entry: entry}} = Inbox.record(input)
    context!(entry)
  end

  defp pin!(episode, number) do
    target =
      GitHubActions.publication_target(%{
        "number" => number,
        "binding_ref" => "routing-pr",
        "repository_id" => 99
      })

    assert {:ok, %Session{}} =
             WorkSessions.pin_episode(episode.id, "work-contributor", String.duplicate("a", 64),
               repository_ref: "ryker",
               repository_source: %{"kind" => "commit", "sha" => target["head_commit"]},
               publication_target: target
             )
  end

  defp open!(entry, id \\ Ecto.UUID.generate(), key \\ "task:original") do
    assert {:ok, active} =
             Episodes.apply(
               EpisodeFixtures.admit_input(%{
                 episode_id: id,
                 episode_key: key,
                 actor_ref: "github:user:7",
                 native_input_id: "previous-instruction",
                 turn_ref: "turn:previous-instruction",
                 occurred_at: DateTime.add(entry.occurred_at, -2),
                 destination: %{
                   transport: entry.destination_transport,
                   conversation_ref: entry.destination_conversation_ref,
                   thread_ref: entry.destination_thread_ref
                 },
                 payload: %{"text" => "Rebase it"}
               })
             )

    active.episode
  end

  defp continuation(candidate) do
    %Decision{
      action: :continue_episode,
      episode_ref: candidate.ref,
      relation: :same_work,
      repository_source: nil,
      reason: "Continue the rebase.",
      work_class: :standard
    }
  end

  defp context!(entry) do
    assert {:ok, context} =
             Admission.context(Inbox.ref(entry),
               now: entry.occurred_at,
               continuation_window: 1800,
               history_window: 86_400,
               candidate_limit: 8
             )

    context
  end
end
