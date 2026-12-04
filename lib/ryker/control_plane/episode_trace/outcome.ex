defmodule Ryker.ControlPlane.EpisodeTrace.Outcome do
  @moduledoc """
  "What came of it": platform actions and their confirmations, incident rooms
  and schedules the episode created, publications it offered, and the current
  follow-through on anything still outstanding.
  """
  import Ryker.ControlPlane.EpisodeTrace.Step
  alias Ryker.ControlPlane.Emoji
  alias Ryker.ControlPlane.Paths
  alias Ryker.Delivery
  alias Ryker.GitHub
  alias Ryker.InspectionRedactor
  alias Ryker.Publication
  alias Ryker.Repo
  alias Ryker.Schedules
  alias Ryker.Slack

  @doc "The episode's newest 200 platform actions, oldest first."
  def platform_actions(episode_id) do
    episode_id
    |> Delivery.PlatformAction.Query.by_episode_id()
    |> Delivery.PlatformAction.Query.ordered_by_recent()
    |> Delivery.PlatformAction.Query.limit_to(200)
    |> Repo.all()
    |> Enum.reverse()
  end

  @doc """
  Each platform action as Ryker asked for it, and as its platform confirmed
  it when it did. History cards stay as they were at their time, so the first
  one says what was asked rather than a state ("Queued") that went stale
  beside its own confirmation (Andrew, 2026-09-26). A reply's supporting
  record links to the first card.
  """
  def platform_action_steps(actions) do
    Enum.flat_map(actions, fn action ->
      platform = platform(action.transport)

      asked =
        step(
          "platform-action-#{action.id}",
          :outcome,
          action.inserted_at,
          %{
            actor: platform,
            owner: action_owner(action),
            details:
              compact_details([
                {"Action", action.action_ref, identifier: true},
                {"Conversation", action.conversation_ref, identifier: true},
                {"Thread", action.thread_ref, identifier: true}
              ]),
            record_ref: action.action_ref,
            stage: "Platform action",
            state: nil,
            summary: "Asked #{platform} to #{platform_action_request(action)}.",
            title: request_title(action, platform),
            message: message(action),
            tone: nil
          }
        )

      if action.delivered_at do
        [
          asked,
          step("platform-action-#{action.id}-confirmed", :outcome, action.delivered_at, %{
            actor: platform,
            owner: action_owner(action),
            delivery_ref: action.action_ref,
            details: [],
            stage: "Platform action",
            state: "confirmed",
            title: confirmation_title(action, platform),
            message: message(action),
            summary: "#{platform} #{platform_action_done(action)}.",
            tone: :good
          })
        ]
      else
        [asked]
      end
    end)
  end

  defp action_owner(%Delivery.PlatformAction{turn_id: nil}), do: :episode
  defp action_owner(%Delivery.PlatformAction{turn_id: id}), do: {:turn, id}

  defp message(%Delivery.PlatformAction{kind: :message, document: document})
       when is_map(document) do
    artifact =
      InspectionRedactor.artifact(document["message"] || document["text"], max_bytes: 12_000)

    if artifact.text, do: %{text: artifact.text}
  end

  defp message(_action), do: nil

  defp request_title(%Delivery.PlatformAction{kind: :message}, platform),
    do: "Message queued for #{platform}"

  defp request_title(action, _platform), do: platform_action_title(action.tool)

  defp confirmation_title(%Delivery.PlatformAction{kind: :message}, platform),
    do: "Message sent to #{platform}"

  defp confirmation_title(action, _platform),
    do: platform_action_title(action.tool) <> " confirmed"

  defp platform_action_request(%Delivery.PlatformAction{kind: :reaction, document: document}) do
    case reaction(document) do
      {"remove", emoji} -> "remove #{emoji} from the message"
      {_add, emoji} -> "add #{emoji} to the message"
    end
  end

  defp platform_action_request(_action), do: "post the message"

  defp platform_action_done(%Delivery.PlatformAction{kind: :reaction, document: document}) do
    case reaction(document) do
      {"remove", emoji} -> "removed #{emoji} from the message"
      {_add, emoji} -> "added #{emoji} to the message"
    end
  end

  defp platform_action_done(_action), do: "posted the message"

  defp reaction(%{"action" => action, "emoji_name" => name}) when is_binary(name),
    do: {action, Emoji.glyph(name)}

  defp reaction(_document), do: {"add", "the reaction"}

  @doc "Incident rooms the episode requested or was opened from."
  def incident_steps(episode_id) do
    episode_id
    |> Slack.IncidentRoom.Query.by_episode_or_source()
    |> Slack.IncidentRoom.Query.ordered_by_requested_at_desc()
    |> Slack.IncidentRoom.Query.limit_to(50)
    |> Repo.all()
    |> Enum.reverse()
    |> Enum.map(fn room ->
      step(
        "incident-#{room.id}",
        :outcome,
        room.requested_at || room.inserted_at,
        %{
          actor: "Ryker",
          details:
            compact_details([
              {"Incident room", room.ref, identifier: true},
              {"Repository", room.repository_ref}
            ]),
          href: Paths.incident_room(room.ref),
          stage: "Incident",
          state: nil,
          summary: "An incident room was requested. Open the room for its current state.",
          title: "Incident room requested",
          tone: nil
        }
      )
    end)
  end

  @doc "The episode's newest 50 publications, oldest first."
  def publications(episode_id) do
    episode_id
    |> Publication.Publication.Query.by_episode_id()
    |> Publication.Publication.Query.ordered_by_recent()
    |> Publication.Publication.Query.limit_to(50)
    |> Repo.all()
    |> Enum.reverse()
  end

  @doc "Each publication as requested, and as published when it was."
  def publication_steps(publications) do
    Enum.flat_map(publications, fn publication ->
      requested =
        step(
          "publication-#{publication.id}",
          :outcome,
          publication.inserted_at,
          %{
            actor: "Ryker",
            details:
              compact_details([
                {"Publication", publication.ref, identifier: true},
                {"Repository", publication.repository}
              ]),
            stage: "Publication",
            state: nil,
            summary: "Changes were offered for review before publication.",
            title: "Publication requested",
            tone: nil
          }
        )

      if publication.published_at do
        [
          requested,
          step("publication-#{publication.id}-published", :outcome, publication.published_at, %{
            actor: "Ryker",
            stage: "Publication",
            state: nil,
            title: "Draft pull request published",
            summary: "Pull request ##{publication.pull_request_number}",
            details:
              compact_details([
                {"Repository", publication.repository},
                {"Branch", publication.branch_ref},
                {"Commit", publication.commit_sha, identifier: true}
              ]),
            tone: :good
          })
        ]
      else
        [requested]
      end
    end)
  end

  @doc "What GitHub and deployment providers reported, at the time of each observation."
  def lifecycle_steps(episode_id) do
    notices =
      episode_id
      |> GitHub.Event.Query.recent_for_episode(200)
      |> Repo.all()
      |> Enum.map(&notice_step/1)

    episode_id
    |> Publication.LifecycleEvent.Query.recent_for_episode(200)
    |> Repo.all()
    |> Enum.reject(&comment_feedback?/1)
    |> Enum.map(&lifecycle_step/1)
    |> Enum.concat(notices)
  end

  # A comment already has a conversation card with the person's words.
  defp comment_feedback?(%{kind: :review_feedback, observation: observation}) do
    payload = get_in(observation, ["content", "payload"]) || %{}

    payload["action"] != "dismissed" and
      get_in(payload, ["review", "state"]) not in ["approved", "changes_requested"]
  end

  defp comment_feedback?(_event), do: false

  defp notice_step(event) do
    payload = event.timeline_notice

    {:ok, observed_at, _offset} = DateTime.from_iso8601(payload["observed_at"])

    kind =
      case payload do
        %{"action" => "closed", "pull_request" => %{"merged" => true}} -> :merged
        %{"action" => "closed"} -> :closed
        %{"check" => %{}} -> :check_run
        _review -> :review_feedback
      end

    lifecycle_step(%{
      id: event.id,
      kind: kind,
      occurred_at: observed_at,
      observation: %{"content" => %{"payload" => payload}},
      summary: GitHub.Input.notice_summary(payload) <> " No work requested."
    })
  end

  defp lifecycle_step(event) do
    payload = get_in(event.observation, ["content", "payload"]) || %{}
    actor = get_in(payload, ["sender", "login"])

    commit =
      get_in(payload, ["review", "commit_id"]) || get_in(payload, ["check", "head_sha"]) ||
        event.observation["head_sha"]

    href =
      Enum.find_value(
        ~w(review comment check pull_request),
        github_url(event.observation["url"]),
        &github_url(get_in(payload, [&1, "html_url"]))
      )

    {title, tone} = lifecycle_title(event, payload)

    step("publication-event-#{event.id}", :outcome, observed_at(event, payload), %{
      actor: actor || "Publication",
      stage: "Publication update",
      title: title,
      summary: event.summary,
      tone: tone,
      href: href,
      details:
        compact_details([
          {"Reported by", actor},
          {"Repository", get_in(payload, ["repository", "full_name"])},
          {"Commit", commit, identifier: true}
        ])
    })
  end

  defp observed_at(%{inserted_at: received_at} = event, %{
         "action" => "dismissed",
         "review" => review
       }) do
    if review["updated_at"], do: event.occurred_at, else: received_at
  end

  defp observed_at(event, _payload), do: event.occurred_at

  defp github_url(url) when is_binary(url) do
    if String.starts_with?(url, GitHub.web_url() <> "/"), do: url
  end

  defp github_url(_url), do: nil

  defp lifecycle_title(%{kind: :check_run}, payload),
    do: {GitHub.Input.notice_title(payload), nil}

  defp lifecycle_title(%{kind: :review_feedback}, %{"action" => "dismissed"}),
    do: {"Review dismissed", nil}

  defp lifecycle_title(%{kind: :review_feedback}, %{"review" => %{"state" => "approved"}}),
    do: {"Pull request approved", :good}

  defp lifecycle_title(%{kind: :review_feedback}, %{"review" => %{"state" => "changes_requested"}}),
       do: {"Changes requested", :warn}

  defp lifecycle_title(%{kind: :review_feedback}, _payload), do: {"Pull request feedback", nil}

  defp lifecycle_title(%{kind: :checks, state: :succeeded}, _payload),
    do: {"Checks passed", :good}

  defp lifecycle_title(%{kind: :checks, state: :failed}, _payload), do: {"Checks failed", :bad}
  defp lifecycle_title(%{kind: :merged}, _payload), do: {"Pull request merged", :good}
  defp lifecycle_title(%{kind: :closed}, _payload), do: {"Pull request closed", nil}

  defp lifecycle_title(%{kind: kind, state: state}, _payload),
    do: {capitalize(human(kind)) <> " " <> human(state), state_tone(state)}

  @doc """
  What is still outstanding, as it stands now.

  Current follow-through is deliberately outside historical timeline events.
  Retrying may change this status; it must not rewrite the original request.
  """
  def follow_through(actions, publications, source) do
    action_status =
      for action <- actions,
          action.status != :delivered,
          action.status == :blocked or not is_nil(action.last_error_code) do
        %{
          id: "platform-action-#{action.id}",
          title: platform_action_title(action.tool),
          state: capitalize(human(action.status)),
          error: InspectionRedactor.artifact(action.last_error_code).text,
          href: if(action.status == :blocked, do: Paths.failure("delivery", action.action_ref)),
          link_label: "Open recovery"
        }
      end

    # A discarded draft ended; nothing more will happen to it (2026-10-04 review).
    publication_status =
      for publication <- publications, publication.status not in [:published, :discarded] do
        %{
          id: "publication-#{publication.id}",
          title: InspectionRedactor.artifact(publication.title).text,
          state: capitalize(human(publication.status)),
          error: InspectionRedactor.artifact(publication.last_error_code).text,
          href: if(source, do: source.href),
          link_label: "Open conversation"
        }
      end

    action_status ++ publication_status
  end

  @doc "Schedules the episode created."
  def schedule_steps(episode_id) do
    episode_id
    |> Schedules.Schedule.Query.by_source_episode_id()
    |> Schedules.Schedule.Query.ordered_by_confirmed_at_desc()
    |> Schedules.Schedule.Query.limit_to(50)
    |> Repo.all()
    |> Enum.reverse()
    |> Enum.map(fn schedule ->
      step(
        "schedule-#{schedule.id}",
        :outcome,
        schedule.confirmed_at || schedule.inserted_at,
        %{
          actor: "Ryker",
          details:
            compact_details([
              {"Schedule", schedule.ref, identifier: true}
            ]),
          href: Paths.schedule(schedule.ref),
          stage: "Schedule",
          state: nil,
          summary: "A schedule was created. Open it for its configuration and next run.",
          title: "Schedule created",
          tone: nil
        }
      )
    end)
  end

  defp platform_action_title(:post_slack_message), do: "Additional message"
  defp platform_action_title(:post_slack_update), do: "Update"
  defp platform_action_title(:set_slack_reaction), do: "Slack reaction"
  defp platform_action_title(:github_blocked_notice), do: "GitHub blocker notice"
  defp platform_action_title(:slack_stop_notice), do: "Slack stop confirmation"
  defp platform_action_title(:set_github_reaction), do: "GitHub reaction"
  defp platform_action_title(tool), do: human(tool)
end
