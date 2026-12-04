defmodule Ryker.Publication.Followups.Signals do
  @moduledoc """
  What outside sources record against a published pull request: deployment
  and Terraform signals after it merged, and authenticated GitHub review
  feedback while it is open.

  A signal must come from a webhook authorized for publication lifecycle and
  carry an exact recorded PR URL, branch, head SHA or merge SHA before it can
  wake the source task. Feedback must name the exact open pull request of one
  publication; other GitHub conversation stays with ordinary admission. The
  same delivery recorded twice is one event.
  """
  alias Ryker.CanonicalJSON
  alias Ryker.Episodes
  alias Ryker.GitHub
  alias Ryker.Ingress
  alias Ryker.Learning
  alias Ryker.Memories
  alias Ryker.Publication.{DeploymentSignal, Followup, LifecycleEvent}
  alias Ryker.Publication.Followups.Store
  alias Ryker.Publication.Publication
  alias Ryker.Repo
  alias Ryker.Waits

  def observe_input(
        %Ingress.Input{
          actor: %{kind: :system},
          source: %{kind: "webhook"},
          source_capabilities: %{"publication_lifecycle" => authority}
        } = input
      ) do
    with {:ok, signal} <- DeploymentSignal.prepare(input.content),
         :ok <- DeploymentSignal.authorize(signal, authority) do
      Store.transaction(fn -> observe_input_locked(input, signal) end)
    else
      _untrusted_or_untyped -> {:ok, 0}
    end
  end

  def observe_input(%Ingress.Input{}), do: {:ok, 0}
  def observe_input(_input), do: {:error, {:invalid_publication_lifecycle_input, :input}}

  def observe_github_feedback(%Ingress.Input{} = input) do
    case github_feedback_identity(input) do
      {:ok, repository, pull_request_number} ->
        Store.transaction(fn ->
          observe_github_feedback_locked(input, repository, pull_request_number)
        end)

      :unmatched ->
        {:ok, :unmatched}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def observe_github_feedback(_input),
    do: {:error, {:invalid_publication_review_feedback, :input}}

  # --- deployment and Terraform signals -------------------------------------

  defp observe_input_locked(input, signal) do
    now = Repo.now!()
    references = signal["payload"]["references"]
    repository = signal["payload"]["repository"]
    branch_references = Enum.map(references, &("refs/heads/" <> &1))

    active = matching_lifecycle_followups(repository, references, branch_references, now)

    Enum.reduce(active, 0, &observe_publication_input(&1, input, signal, references, &2))
  end

  defp matching_lifecycle_followups(repository, references, branch_references, now) do
    repository
    |> Followup.Query.merged_matching(references, branch_references, now)
    |> Repo.all()
  end

  defp observe_publication_input(
         {followup, publication},
         input,
         signal,
         references,
         count
       ) do
    if exact_reference?(references, publication, followup) do
      event = Store.lifecycle_event(publication, source_event(input, publication, signal))

      case Store.insert_lifecycle_event(event) do
        {:ok, _event} -> count + 1
        {:duplicate, _event} -> count
      end
    else
      count
    end
  end

  defp exact_reference?(supplied, publication, followup) do
    references =
      [
        publication.pull_request_url,
        publication.branch_ref,
        String.replace_prefix(publication.branch_ref || "", "refs/heads/", ""),
        publication.commit_sha,
        followup.merge_sha
      ]
      |> Enum.filter(&(is_binary(&1) and &1 != ""))

    Enum.any?(supplied, &(&1 in references))
  end

  defp source_event(input, publication, signal) do
    %{"kind" => kind, "state" => state} = signal["payload"]

    key =
      Store.lifecycle_key([
        publication.id,
        input.source.kind,
        input.source.ref,
        input.event_ref,
        Integer.to_string(input.revision),
        kind,
        state
      ])

    %{
      key: key,
      kind: kind,
      observation: signal,
      occurred_at: input.occurred_at,
      source: %{
        conversation_ref: input.destination.conversation_ref,
        item_ref: input.source_item_ref || input.event_ref,
        transport: input.destination.transport
      },
      state: state,
      summary: source_summary(publication, kind, state),
      wakeup?: state in ~w(succeeded failed)
    }
  end

  defp source_summary(publication, kind, state) do
    label = if kind == "terraform", do: "Terraform", else: "Deployment"

    "#{label} #{state} for draft PR ##{publication.pull_request_number}; the source named this pull request."
  end

  # --- GitHub review feedback -----------------------------------------------

  defp github_feedback_identity(%Ingress.Input{
         source: %{kind: "github"},
         content: %{
           "event_name" => "issue_comment",
           "payload" => %{
             "issue" => %{"number" => number, "pull_request" => %{}},
             "repository" => %{"full_name" => repository}
           }
         }
       })
       when is_binary(repository) and is_integer(number) and number > 0,
       do: {:ok, repository, number}

  defp github_feedback_identity(%Ingress.Input{
         source: %{kind: "github"},
         content: %{
           "event_name" => event_name,
           "payload" => %{
             "pull_request" => %{"number" => number},
             "repository" => %{"full_name" => repository}
           }
         }
       })
       when event_name in ~w(pull_request_review pull_request_review_comment) and
              is_binary(repository) and is_integer(number) and number > 0,
       do: {:ok, repository, number}

  defp github_feedback_identity(%Ingress.Input{source: %{kind: "github"}}), do: :unmatched

  defp github_feedback_identity(_input),
    do: {:error, {:invalid_publication_review_feedback, :source}}

  defp observe_github_feedback_locked(input, repository, pull_request_number) do
    matches = github_feedback_publications(input, repository, pull_request_number)

    case matches do
      [] ->
        :unmatched

      [%Publication{} = publication] ->
        {status, stored} = record_github_feedback(input, publication)

        with :ok <-
               Learning.Observations.record_publication_feedback_in_transaction(
                 stored,
                 publication
               ),
             :ok <- withdraw_cases(input, status) do
          %{event: stored, status: if(status == :ok, do: :recorded, else: :duplicate)}
        else
          {:error, reason} -> Repo.rollback(reason)
        end

      [_first, _second] ->
        Repo.rollback(:publication_review_feedback_ambiguous)
    end
  end

  # A review comment deleted on GitHub, or edited by the person who wrote it,
  # takes its words back, as a person's message does when Ryker receives it
  # (`Ryker.Ingress.Inbox`): the cases built from it are withdrawn
  # (`Ryker.Memories.Cases`). GitHub reports an edit only when the words
  # change; a bot updating its own comment takes nothing back. A repeated
  # delivery withdrew them the first time.
  defp withdraw_cases(%Ingress.Input{event_kind: :delete, native_input_id: native_input_id}, :ok),
    do: Memories.Cases.withdraw_message_in_transaction(native_input_id)

  defp withdraw_cases(
         %Ingress.Input{
           event_kind: :edit,
           actor: %{kind: :user},
           native_input_id: native_input_id
         },
         :ok
       ),
       do: Memories.Cases.withdraw_message_in_transaction(native_input_id)

  defp withdraw_cases(_input, _status), do: :ok

  # The pull request stays the task's through every update of it: a comment made while a newer
  # change is in review or publishing still reaches the task (Andrew, 2026-09-30: a comment on
  # PR #2 was filed as noise while its update was pending). Polling alone waits for the update.
  defp github_feedback_publications(input, repository, pull_request_number) do
    repository
    |> Publication.Query.for_review_feedback(pull_request_number, human_open_comment?(input))
    |> Publication.Query.lock_for_update()
    |> Repo.all()
  end

  # The tracking deadline ends automatic polling. An authenticated person's
  # comment on a still-open PR can wake the retained task on its published head.
  defp human_open_comment?(%Ingress.Input{
         actor: %{kind: :user},
         event_kind: kind,
         content: %{
           "event_name" => "issue_comment",
           "payload" => %{"issue" => %{"state" => "open"}}
         }
       })
       when kind in [:message, :edit, :delete],
       do: true

  defp human_open_comment?(_input), do: false

  defp record_github_feedback(input, publication) do
    # The publication lock serializes equivalent deliveries. Preserve the first
    # receipt: another serialization must not create a competing wakeup for the
    # same native revision, nor replace the source receipt used by warm Work.
    # READ COMMITTED is required so the lookup after a lock wait sees the
    # preceding transaction's committed receipt.
    document = input |> Ingress.Input.document() |> feedback_document()

    existing =
      publication.id
      |> LifecycleEvent.Query.review_feedback(input.occurred_at)
      |> Repo.all()
      |> Enum.find(&(not is_nil(document) and feedback_document(&1.observation) == document))

    case existing do
      nil ->
        publication
        |> Store.lifecycle_event(github_feedback_event(input, publication))
        |> Store.insert_lifecycle_event()

      event ->
        {:duplicate, event}
    end
  end

  defp feedback_document(%{"content" => %{}, "event_ref" => ref} = document) do
    if Store.reference(ref, :event_ref) == :ok do
      document
      |> Map.delete("event_ref")
      |> update_in(["content"], &Map.delete(&1, "delivery_ref"))
      |> CanonicalJSON.encode!()
    end
  end

  defp feedback_document(_document), do: nil

  defp github_feedback_event(input, publication) do
    key =
      Store.lifecycle_key([
        publication.id,
        input.source.kind,
        input.source.ref,
        input.event_ref,
        Integer.to_string(input.revision),
        "review_feedback"
      ])

    notice? = GitHub.Input.review_notice?(input.content)
    resume? = notice? and matching_review_wait?(publication, input)

    summary =
      cond do
        resume? ->
          GitHub.Input.notice_summary(input.content["payload"]) <>
            " This matched the task’s review wait."

        notice? ->
          GitHub.Input.notice_summary(input.content["payload"]) <> " No work requested."

        true ->
          "GitHub review feedback arrived for PR ##{publication.pull_request_number}; continuing the task."
      end

    %{
      key: key,
      kind: :review_feedback,
      observation: Ingress.Input.document(input),
      occurred_at: input.occurred_at,
      source: %{
        conversation_ref: input.destination.conversation_ref,
        item_ref: input.source_item_ref || input.event_ref,
        transport: input.destination.transport
      },
      state: :pending,
      summary: summary,
      wakeup?: not notice? or resume?
    }
  end

  defp matching_review_wait?(publication, input) do
    episode = Repo.fetch!(Episodes.Episode.Query.by_id(publication.episode_id))

    is_binary(publication.commit_sha) and
      get_in(input.content, ["payload", "review", "commit_id"]) == publication.commit_sha and
      Waits.Inputs.review_wait?(episode, input)
  end
end
