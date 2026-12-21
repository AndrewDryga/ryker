defmodule Ryker.Work.ValidationContext do
  @moduledoc """
  What the validator is told about a turn's answer: the episode's mode, its
  open goals and records, the Slack mentions the answer may use, whether its
  artifacts can be delivered, and whether a person is waiting for a visible
  reply. The executor builds this context while holding the owning episode
  and turn locks, then freezes the verdict before sending it to Coop.

  A reply is required only for live work whose current inputs include a
  person's. A continuation's original request was answered by an earlier
  accepted turn, so later automated observations never force a notification.
  """
  alias Ryker.Artifacts
  alias Ryker.Delivery
  alias Ryker.Episodes
  alias Ryker.GitHub
  alias Ryker.GitHubActions
  alias Ryker.Records
  alias Ryker.Work
  alias Ryker.Work.{Custody, Turn}

  @doc "The context for `turn` of `episode`, before any artifact or workspace is known."
  @spec build(Episodes.Episode.t(), Turn.t()) :: %{String.t() => term()}
  def build(%Episodes.Episode{} = episode, %Turn{} = turn) do
    saved_issue_reply =
      GitHubActions.IssueInstructions.saved_reply?(%{episode: episode, turn: turn})

    items = current_inputs(submission_context(turn))

    goal_context = Records.validation_goals(episode.id)

    Map.merge(goal_context, %{
      "settlement_choices" => Work.ThreadUpdates.settlement_choices(episode, turn, items),
      "saved_issue_reply" => saved_issue_reply,
      "artifact_delivery_supported" => Artifacts.Outputs.delivery_supported?(episode),
      "artifact_metadata" => [],
      "artifact_refs" => [],
      "execution_mode" => Atom.to_string(episode.execution_mode),
      "guidance_requirements" => Work.GuidanceRequirements.context(turn),
      "records" =>
        Map.merge(
          Records.validation_records(episode.id),
          Delivery.PlatformActionCustody.validation_records(episode.id, turn.id)
        ),
      "slack_mentions" => Custody.Delivery.answer_mentions(episode, turn),
      "visible_reply_required" =>
        episode.execution_mode == :live and not saved_issue_reply and
          reply_required?(items),
      "workspace" => nil
    })
  end

  defp submission_context(%Turn{submission: %{"context" => context}}), do: context
  defp submission_context(_unsubmitted), do: nil

  defp current_inputs(%{"mode" => "full", "inputs" => %{"items" => items}}),
    do: Enum.filter(items, &(&1["current"] == true))

  defp current_inputs(%{"mode" => "continuation", "current_inputs" => %{"items" => items}}),
    do: items

  defp current_inputs(_context), do: []

  defp reply_required?(items) do
    resolved =
      for item <- items,
          content = github_content(item),
          content["event_name"] == "pull_request_review_thread",
          GitHub.Input.passive_review_update?(content),
          head = GitHub.Input.review_head(content),
          into: MapSet.new(),
          do: head

    Enum.any?(items, fn item ->
      content = github_content(item)

      String.contains?(item["actor_ref"] || "", ":user:") and
        not GitHub.Input.passive_review_update?(content) and
        not MapSet.member?(resolved, GitHub.Input.description_update_head(content))
    end)
  end

  defp github_content(%{
         "actor_ref" => "github:user:" <> _,
         "content" => %{"source" => %{"kind" => "github"}, "content" => content}
       }),
       do: content

  defp github_content(_other), do: nil
end
