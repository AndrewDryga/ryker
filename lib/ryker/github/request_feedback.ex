defmodule Ryker.GitHub.RequestFeedback do
  @moduledoc "Fixed acknowledgments at the authenticated request's own GitHub discussion."
  alias Ryker.CanonicalJSON
  alias Ryker.GitHub.{Client, InertText, Publisher, Target}

  def deliver(binding, input, outcome, client, api \\ Client) do
    ref =
      "github-request:" <>
        CanonicalJSON.digest([binding.name | feedback_identity(input, outcome)])

    with {:ok, target} <-
           Target.destination(input.destination.conversation_ref, input.destination.thread_ref),
         true <- target.binding == binding.name and target.repository_id == binding.repository_id do
      respond(outcome, api, client, binding.repository_full_name, target.thread, ref)
    else
      false -> {:error, :github_feedback_target_mismatch}
      {:error, reason} -> {:error, reason}
    end
  end

  defp feedback_identity(input, {:review_complete, _, _}), do: [input.event_ref, "complete"]
  defp feedback_identity(input, {:review_in_progress, _}), do: [input.event_ref, "working"]
  defp feedback_identity(input, {:review_stale, _}), do: [input.event_ref, "stale"]
  defp feedback_identity(input, _outcome), do: [input.native_input_id, input.revision]

  defp respond(:review_requested, api, client, repository, thread, _ref),
    do: api.remove_pull_label(client, repository, thread.number, "ryker:review")

  defp respond({:review_complete, _, _} = feedback, api, client, repository, thread, ref),
    do: acknowledge_review(feedback, api, client, repository, thread, ref)

  defp respond({:review_in_progress, _} = feedback, api, client, repository, thread, ref),
    do: acknowledge_review(feedback, api, client, repository, thread, ref)

  defp respond(outcome, api, client, repository, thread, ref),
    do: post(api, client, repository, thread, Publisher.marker(ref), message(outcome))

  defp acknowledge_review(feedback, api, client, repository, thread, ref) do
    with :ok <- post(api, client, repository, thread, Publisher.marker(ref), message(feedback)) do
      api.remove_pull_label(client, repository, thread.number, "ryker:review")
    end
  end

  defp message({:review_complete, head, url}),
    do: "I already reviewed `#{String.slice(head, 0, 8)}`. [See the review](#{url})."

  defp message({:review_in_progress, head}),
    do: "A review of `#{String.slice(head, 0, 8)}` is already in progress."

  defp message({:review_stale, head}) do
    "This review request was for `#{String.slice(head, 0, 8)}`. Remove and re-add `ryker:review` to request a review of the current commit."
  end

  defp message({:denied, :maintain}) do
    "I couldn’t accept this confirmation. A repository Maintainer or Admin needs to post the confirmation command."
  end

  defp message({:denied, :write}) do
    "I couldn’t start this request. Someone with Write access or higher needs to ask me in this repository."
  end

  defp message({:denied, :review_acceptance}) do
    "A repository maintainer or administrator can accept this finding by replying `/ryker accept finding <reason>`."
  end

  defp message({:confirmation, "confirmed"}), do: "Confirmed. I’ve accepted the offer."
  defp message({:confirmation, "duplicate"}), do: "This offer was already confirmed."

  defp message({:confirmation, "invalid"}) do
    "I couldn’t accept this confirmation. Copy the exact command from an available offer in this discussion. If the offer is no longer available, ask me for a new one."
  end

  defp post(
         api,
         client,
         repository,
         %{kind: "review_thread", number: number, review_root_id: root},
         marker,
         message
       ) do
    case api.find_review_reply(client, repository, number, root, marker) do
      {:ok, _id} ->
        :ok

      :not_found ->
        with {:ok, _id} <-
               api.create_review_reply(
                 client,
                 repository,
                 number,
                 root,
                 InertText.inert(message) <> "\n\n" <> marker
               ),
             do: :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp post(api, client, repository, %{number: number}, marker, message) do
    case api.find_issue_comment(client, repository, number, marker) do
      {:ok, _id} ->
        :ok

      :not_found ->
        with {:ok, _id} <-
               api.create_issue_comment(
                 client,
                 repository,
                 number,
                 InertText.inert(message) <> "\n\n" <> marker
               ),
             do: :ok

      {:error, reason} ->
        {:error, reason}
    end
  end
end
