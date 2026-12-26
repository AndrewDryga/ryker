defmodule Ryker.Slack.TaskCardProjection do
  @moduledoc """
  Builds one bounded, host-owned engineering-task card from canonical state.

  TaskCard projections reauthorize their source context before external Slack
  publication. Record projections are retained operator audit views only.
  """
  alias Ryker.CanonicalJSON
  alias Ryker.ConversationRef
  alias Ryker.Emisar
  alias Ryker.Episodes
  alias Ryker.GitHub
  alias Ryker.Knowledge
  alias Ryker.Publication
  alias Ryker.Records
  alias Ryker.Repo
  alias Ryker.Settings
  alias Ryker.Slack.{Names, ReplyRecords, TaskCard, WorkControls}
  alias Ryker.Slack.Renderer.Fields
  alias Ryker.StateTools
  alias Ryker.Wording
  alias Ryker.Work

  @ui_revision 9
  @publication_conflicts ~w(publication_branch_already_exists publication_branch_changed publication_existing_pull_request_changed publication_pull_request_mismatch)
  # Why a refused grant stopped the draft, in words: the card said "needs operator attention:
  # `publication_authorization_revoked`" (2026-09-30). The recovery is on the card itself.
  @refused_grant "Ryker couldn't get permission to publish this reviewed change."
  # Refusals a new branch answers: Update publishes there (`Ryker.Publication.Custody`).
  @new_branch_refusals ~w(publication_authorization_revoked publication_branch_has_closed_pull_request publication_refused)
  # The card printed `:publication_existing_pull_request_changed` once a draft was closed on
  # GitHub while Ryker updated it (manual test, 2026-10-01). These are the Failures page's words.
  @changed_on_github "Someone changed this draft's branch or pull request on GitHub, so Ryker stopped to avoid overwriting their work."
  # What an attempt records while Coop is still working on it, or while the next attempt is
  # already due: Ryker's own wait ended before a long review did, the worker has not finished,
  # the session is changing placement, a lost review is being asked again. Each clears by
  # itself, so none is a person's action (Andrew, 2026-09-30: "Action needed: ...
  # coop_worker_command_timeout. again!!").
  @in_flight ~w(coop_worker_command_timeout coop_unavailable coop_session_replacement_pending publication_review_generation_spent)

  @spec build(TaskCard.t()) ::
          {:ok, %{document: map(), fingerprint: String.t(), ui_revision: pos_integer()}}
          | {:error, term()}
  def build(%TaskCard{} = card) do
    # Snapshot and source checks finish before either caller performs Slack I/O.
    # A later withdrawal is handled by the next refresh, not a lock over HTTP.
    case Repo.transaction(fn -> build_public(card) end,
           timeout: Knowledge.KnowledgeSnapshot.authorization_timeout()
         ) do
      {:ok, result} -> result
      error -> error
    end
  end

  @doc false
  @spec build(Records.Record.t()) ::
          {:ok, %{document: map(), fingerprint: String.t(), ui_revision: pos_integer()}}
          | {:error, term()}
  def build(
        %Records.Record{
          kind: "task_offer",
          status: :confirmed,
          confirmed_episode_id: episode_id
        } = record
      )
      when is_binary(episode_id) do
    case Repo.fetch(Episodes.Episode.Query.by_id(episode_id)) do
      {:ok, %Episodes.Episode{} = episode} ->
        project(record, episode, record.ref, snapshot(episode))

      {:error, :not_found} ->
        {:error, :task_card_source_not_found}
    end
  end

  def build(_card), do: {:error, :invalid_task_card}

  @doc """
  The task as its own page in the control plane shows it: the card's document
  with the causes the card says only where its sources may be shown, since
  the page is the operator's.
  """
  @spec page(Records.Record.t()) :: {:ok, map()} | {:error, term()}
  def page(
        %Records.Record{kind: "task_offer", status: :confirmed, confirmed_episode_id: episode_id} =
          record
      )
      when is_binary(episode_id) do
    case Repo.fetch(Episodes.Episode.Query.by_id(episode_id)) do
      {:ok, %Episodes.Episode{} = episode} ->
        snapshot = snapshot(episode)
        {:ok, projection} = project(record, episode, record.ref, snapshot)
        {:ok, public_errors(projection, snapshot)}

      {:error, :not_found} ->
        {:error, :task_card_source_not_found}
    end
  end

  def page(_record), do: {:error, :invalid_task_card}

  defp build_public(card) do
    case Repo.fetch(Records.Record.Query.by_id(card.record_id)) do
      {:ok, record} -> build_record(card, record)
      {:error, :not_found} -> {:error, :task_card_source_not_found}
    end
  end

  defp build_record(card, %{status: :open} = record) do
    document =
      if public_offer?(card, record),
        do: %{"task_offer" => hd(ReplyRecords.documents("slack", record.episode_id, [record]))},
        else: %{
          "message" => "This task offer is unavailable until its source context can be checked."
        }

    {:ok,
     %{document: document, fingerprint: CanonicalJSON.digest(document), ui_revision: @ui_revision}}
  end

  defp build_record(card, %{status: :confirmed} = record) do
    case Repo.fetch(Episodes.Episode.Query.by_id(record.confirmed_episode_id)) do
      {:ok, episode} ->
        snapshot = snapshot(episode)
        {:ok, projection} = project(record, episode, card.ref, snapshot)

        case public_sources(card, record, episode, snapshot) do
          :public -> {:ok, public_errors(projection, snapshot)}
          :stale -> {:ok, receipt_progress(projection, card, snapshot.publication)}
          :withdrawn -> {:ok, neutral(projection)}
          {:error, reason} -> {:error, reason}
        end

      {:error, :not_found} ->
        {:error, :task_card_source_not_found}
    end
  end

  defp build_record(_card, _record) do
    document = %{"message" => "This task offer is no longer available."}

    {:ok,
     %{document: document, fingerprint: CanonicalJSON.digest(document), ui_revision: @ui_revision}}
  end

  defp public_offer?(card, record) do
    with {:ok, episode, session} <- offer_owner(record),
         true <- same_destination?(card, episode),
         {:ok, turn} <- Repo.fetch(Work.Turn.Query.by_id(record.turn_id)),
         true <- turn.status == :settled,
         true <- record.ref in (get_in(turn.delivery_document, ["outcome", "record_refs"]) || []),
         {:ok, _} <-
           Records.DerivedContext.resolve(
             [
               Records.DerivedContext.delivery(Records.DerivedContext.delivery_document(turn)),
               Records.DerivedContext.record(Records.Record.document(record))
             ],
             episode,
             session.repository_ref,
             session
           ) do
      true
    else
      _ -> false
    end
  end

  defp project(record, episode, task_ref, snapshot) do
    %{
      turn: turn,
      session: session,
      publication: publication,
      wait: wait,
      publication_offer: publication_offer
    } = snapshot

    fix = snapshot.automatic_fix
    settled? = settled_on_github?(snapshot.followup)

    attention = if settled?, do: nil, else: publication_attention(snapshot)

    # A settled pull request leaves no prepared change waiting to be reviewed.
    offer = if settled?, do: nil, else: publication_offer

    projection = %{
      "action_needed" =>
        held_work(snapshot.workspace_hold, publication) || fix_line(fix, :stopped) ||
          action_needed(episode, turn, wait, attention) ||
          unstarted_review(episode, publication, offer),
      "controls" =>
        controls(record, episode, turn, session, publication, snapshot.workspace_hold),
      "publication" => publication(publication, snapshot.followup, fix),
      "request" =>
        record.payload["prompt"] |> StateTools.TaskTools.request() |> Fields.cut(12_000),
      "repository" => repository_name(record.payload["repository"]),
      "repository_url" => repository_url(publication),
      "stages" =>
        Work.TaskStages.build(%{
          episode: episode,
          followup: snapshot.followup,
          plan: Records.plan_from_records(snapshot.goal_records),
          publication: publication,
          publication_offer: publication_offer,
          session: session,
          turn: turn,
          workspace_hold: snapshot.workspace_hold
        }),
      "question_url" => question_url(wait),
      "verification" => verification(wait),
      "status" => wait_status(status(episode, turn, attention, offer), wait),
      "summary" => summary(record, snapshot.progress_record),
      "task_ref" => task_ref,
      "title" => record.payload["title"],
      "ui_revision" => @ui_revision,
      "updated_at" => DateTime.to_iso8601(updated_at(episode, publication)),
      "resume_ref" => resume_ref(task_ref, turn, snapshot.workspace_hold)
    }

    document = %{"task_card" => verification_result(projection, snapshot)}

    {:ok,
     %{
       document: document,
       fingerprint: CanonicalJSON.digest(document),
       ui_revision: @ui_revision
     }}
  end

  # Finishing the task after delivery only ends the run. Its answer still
  # says which check could not run. Use only the blocked updates cited by
  # this answer, already covered by the public source check for goal_records.
  defp verification_result(task, snapshot) do
    if Work.TaskStages.verification_only?(snapshot) do
      task |> Map.put("verification_only", true) |> verification_status(snapshot)
    else
      task
    end
  end

  defp verification_status(%{"status" => "completed"} = task, %{
         turn: %Work.Turn{
           status: :settled,
           delivery_document: %{"outcome" => %{"state" => "blocked", "record_refs" => refs}}
         },
         goal_records: records
       }) do
    reasons =
      records
      |> Records.cited_blockers(refs)
      |> Enum.map(&verification/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    detail =
      case reasons do
        [] -> "I couldn’t finish all the required checks."
        _ -> reasons |> Enum.join(" ") |> Fields.cut(500)
      end

    %{task | "status" => "verification_incomplete", "verification" => detail}
  end

  defp verification_status(task, _snapshot), do: task

  defp snapshot(episode) do
    publication = latest_publication(episode.id)
    turn = Repo.peek(Work.Turn.Query.current(episode))

    %{
      automatic_fix: Publication.FixLoop.progress(publication, episode),
      turn: turn,
      session: Repo.peek(Work.Session.Query.latest_of_episode(episode.id)),
      publication: publication,
      followup: followup(publication),
      wait: active_wait(episode),
      publication_offer: latest_publication_offer(episode.id),
      goal_records: Records.goal_records(episode.id),
      progress_record: latest_progress(episode.id),
      workspace_hold: Work.Recovery.workspace_hold(turn)
    }
  end

  defp active_wait(%Episodes.Episode{state: state, owner_ref: ref, id: id})
       when state in [:waiting_for_input, :waiting_for_event] do
    id
    |> Records.Record.Query.by_episode_id()
    |> Records.Record.Query.by_ref(ref)
    |> Records.Record.Query.open_or_question()
    |> Repo.peek()
  end

  defp active_wait(_episode), do: nil

  defp followup(nil), do: nil

  defp followup(%Publication.Publication{id: id}),
    do: Repo.peek(Publication.Followup.Query.by_publication_id(id))

  # What the person asked for, as the task offer wrote it: the card showed
  # "Sources: slack-source:v1:…" once it stopped cutting the request at 600
  # characters (2026-09-28).

  # A repository by the name people know it by, owner/repo, from the
  # repository Ryker added; one no longer added keeps the name the task
  # recorded (Andrew, 2026-09-28: "why repo name is andrewdryga-emisar while
  # it's andrewdryga/emisar?").
  defp repository_name(ref) when is_binary(ref) do
    github_repository =
      ref
      |> Settings.Repository.Query.by_ref()
      |> Settings.Repository.Query.select_github_repositories()
      |> Repo.one()

    github_repository || ref
  end

  defp repository_name(ref), do: ref

  # A repository links out only from the trusted GitHub binding its own
  # publication receipt recorded; a display label never becomes a URL.
  defp repository_url(%Publication.Publication{github_repository: repository})
       when is_binary(repository),
       do: GitHub.repository_url(repository)

  defp repository_url(_publication), do: nil

  defp latest_progress(episode_id) do
    episode_id
    |> Records.Record.Query.by_episode_id()
    |> Records.Record.Query.by_kind("progress")
    |> Records.Record.Query.in_use()
    |> Records.Record.Query.not_feedback_progress()
    |> Records.Record.Query.ordered_by_sequence_desc()
    |> Records.Record.Query.limit_to(1)
    |> Repo.peek()
  end

  defp public_sources(card, record, episode, snapshot) do
    with true <- record.confirmed_episode_id == episode.id,
         true <- same_destination?(card, episode),
         {:ok, source_episode, source_session} <- offer_owner(record),
         true <- same_destination?(card, source_episode),
         {:ok, _} <-
           Records.DerivedContext.resolve(
             [Records.DerivedContext.record(Records.Record.document(record))],
             source_episode,
             source_session.repository_ref,
             source_session
           ),
         %Work.Session{} = session <- snapshot.session,
         {:ok, _} <-
           Records.DerivedContext.resolve(
             snapshot_documents(snapshot),
             episode,
             session.repository_ref,
             session
           ) do
      :public
    else
      # A concurrent turn may hold the source session while this card refreshes.
      # Keep the published card until the check can finish. A stale proof
      # withholds all prose, even when the task has its own GitHub receipt.
      {:error, {:work_knowledge_context_stale, _, _}} ->
        :stale

      {:error, reason} when reason != :task_card_source_not_found ->
        {:error, reason}

      _ ->
        :withdrawn
    end
  end

  defp offer_owner(record) do
    with {:ok, %Episodes.Episode{} = episode} <-
           Repo.fetch(Episodes.Episode.Query.by_id(record.episode_id)),
         {:ok, %Work.Turn{episode_id: episode_id} = turn} <-
           Repo.fetch(Work.Turn.Query.by_id(record.turn_id)),
         true <- episode_id == episode.id,
         {:ok, %Work.Session{} = session} <- Repo.fetch(Work.Session.Query.by_id(turn.session_id)) do
      {:ok, episode, session}
    else
      _ -> {:error, :task_card_source_not_found}
    end
  end

  defp same_destination?(card, episode) do
    episode.destination_transport == "slack" and
      episode.destination_conversation_ref ==
        ConversationRef.slack(card.workspace_ref, card.channel_ref)
  end

  defp snapshot_documents(snapshot) do
    # Check the records the card draws. Operator history also includes
    # replaced measurements that cannot supply a current proof.
    records =
      List.wrap(snapshot.wait) ++ snapshot.goal_records ++ List.wrap(snapshot.progress_record)

    (Enum.map(records, &Records.Record.document/1) ++ List.wrap(snapshot.publication_offer))
    |> Enum.uniq_by(& &1["ref"])
    |> Enum.map(&Records.DerivedContext.record/1)
  end

  defp public_errors(projection, snapshot) do
    fix = snapshot.automatic_fix

    attention = publication_attention(snapshot)

    task = projection.document["task_card"]

    cond do
      # Why the pull request could not be made is said once, on the
      # publication's own line above Review latest state and Discard (Andrew,
      # 2026-09-28: the card said "PR creation is blocked" with its buttons,
      # then the same again as Action needed).
      match?(%Publication.Publication{status: :blocked}, attention) and
        is_map(task["publication"]) and
          is_nil(snapshot.workspace_hold) ->
        reason = fix_line(fix, :stopped) || blocked_cause(attention)

        task =
          task
          |> Map.put("action_needed", nil)
          |> put_in(["publication", "blocked_reason"], reason)

        replace_task(projection, task)

      message =
          fix_line(fix, :stopped) ||
            public_error(attention, snapshot.turn, snapshot.workspace_hold) ->
        task = Map.put(task, "action_needed", message)
        replace_task(projection, task)

      true ->
        projection
    end
  end

  defp publication_attention(%{automatic_fix: {state, _line}})
       when state in [:fixing, :waiting],
       do: nil

  defp publication_attention(snapshot), do: snapshot.publication

  # A review's refusal in the host's own words for Coop's codes; a refusal
  # the host has no words for names only its code, which is the host's own.
  defp blocked_cause(%Publication.Publication{} = publication) do
    case Publication.Review.refusal(publication.review_document) do
      [] ->
        blocked_code(publication.last_error_code)

      causes ->
        [
          Wording.list(causes) <> ".",
          Publication.Review.findings_summary(publication.review_document)
        ]
        |> Enum.reject(&(&1 == ""))
        |> Enum.join(" ")
        |> Ryker.Text.cut(700)
    end
  end

  defp blocked_code(code) when is_binary(code) and code != "", do: "`#{code}`."
  defp blocked_code(_code), do: nil

  # The generic notice exists so untrusted error text never reaches Slack. A held
  # workspace already carries a host-authored explanation and the worker's own
  # redacted reply for this exact destination, and replacing that with "open the
  # episode for details" is what hid the runner's actual question for two days.
  defp public_error(_publication, _turn, hold) when is_map(hold), do: nil

  defp public_error(
         %Publication.Publication{last_error_code: "publication_authorization_revoked"},
         _turn,
         _hold
       ),
       do: @refused_grant

  defp public_error(
         %Publication.Publication{last_error_code: "publication_branch_has_closed_pull_request"} =
           publication,
         _turn,
         _hold
       ),
       do: closed_pull_request(publication)

  defp public_error(%Publication.Publication{last_error_code: code}, _turn, _hold)
       when code in @publication_conflicts,
       do: @changed_on_github

  defp public_error(%Publication.Publication{last_error_code: code}, _turn, _hold)
       when is_binary(code) and code not in @in_flight,
       do: attention("Making the draft pull request stopped and needs a person")

  # The generic notice keeps untrusted error text out of Slack, and for a task
  # that never started it was also everything the card ever said — above a
  # Workspace setup row printing the saved term. When the host can characterise
  # that same error, its own words are the only line an operator can act on; the
  # term still never travels, and an error naming nothing keeps the notice.
  # The cause ends in a worker's own sentence, which owes the host no full stop,
  # so the step answering it starts its own line rather than running on. A
  # person's Stop keeps the sentence its control wrote, which is Ryker's own:
  # the notice read a Stop pressed in Slack as a failure (2026-10-09).
  defp public_error(_publication, %Work.Turn{status: :blocked} = turn, _hold) do
    turn
    |> Work.FailureCause.summary(attention("Task work stopped and needs a person"))
    |> Fields.cut(2_000)
  end

  defp public_error(_publication, _turn, _hold), do: nil

  # "Open the episode for details" pointed a Slack reader at a page bound to
  # loopback, which their client cannot reach; it is the dead end that hid a
  # runner's question for two days. The worker's own sentence may be untrusted,
  # and the card then printed Ryker's own error code, but a Slack card carries
  # no codes (Andrew, 2026-09-30): it says where the cause is written.
  defp attention(statement), do: "#{statement}. The cause is on Ryker's Failures page."

  # Coop names the newest pull request someone else opened and closed on the
  # draft's branch; Ryker checked its number and URL when it saved them.
  defp closed_pull_request(%Publication.Publication{last_error_detail: detail}) do
    closed =
      case Ryker.Operator.FailureDetail.closed_pull_request(detail) do
        %{number: number} -> "closed pull request ##{number}"
        nil -> "closed pull request"
      end

    "This draft's branch already has a #{closed} that Ryker didn't open, so Ryker won't use it. Update publishes the change on a new branch."
  end

  # This task's card is also the delivery receipt for its GitHub updates.
  # The publication has its own destination and repository binding. It can
  # establish progress there without disclosing the original task text.
  defp receipt_progress(
         projection,
         %TaskCard{episode_id: id, message_ref: message} = card,
         %Publication.Publication{
           episode_id: id,
           status: :published,
           publication_receipt: receipt,
           github_repository: repository
         } = publication
       )
       when is_binary(message) and is_map(receipt) and is_binary(repository) do
    if Publication.Completion.task?(publication) and same_destination?(card, publication) and
         publication.destination_thread_ref == card.thread_ref do
      neutral(projection, %{
        "repository" => repository,
        "repository_url" => repository_url(publication),
        "stages" => Work.TaskStages.published_progress(projection.document["task_card"]["stages"])
      })
    else
      neutral(projection)
    end
  end

  defp receipt_progress(projection, _card, _publication), do: neutral(projection)

  defp neutral(projection, progress \\ %{}) do
    task = projection.document["task_card"]

    safe =
      task
      |> Map.take(~w(task_ref ui_revision updated_at))
      |> Map.merge(%{
        "status" =>
          if(task["status"] == "verification_incomplete", do: "stopped", else: task["status"]),
        "title" => "Engineering task",
        "summary" => "Task details are unavailable until their source context can be checked.",
        "action_needed" => nil,
        "repository" => "Repository details unavailable",
        "repository_url" => nil,
        "request" => nil,
        "stages" => Work.TaskStages.unknown(),
        "publication" => nil,
        "controls" => Enum.filter(task["controls"], &(&1 in ~w(stop close timeline)))
      })
      |> Map.merge(progress)

    replace_task(projection, safe)
  end

  defp replace_task(projection, task) do
    document = %{"task_card" => task}
    %{projection | document: document, fingerprint: CanonicalJSON.digest(document)}
  end

  # When the task last moved: its episode, its progress, or GitHub's last word on its pull
  # request. A draft closed a day after the task finished still read "Updated" the day before.
  defp updated_at(episode, publication) do
    progress =
      episode.id
      |> Records.Record.Query.by_episode_id()
      |> Records.Record.Query.by_kinds(["progress", "goal", "goal_state"])
      |> Records.Record.Query.in_use()
      |> Records.Record.Query.not_feedback_progress()
      |> Records.Record.Query.select_latest_insert()
      |> Repo.one()

    [episode.updated_at, progress, github_moved_at(publication)]
    |> Enum.reject(&is_nil/1)
    |> Enum.max(DateTime)
  end

  defp github_moved_at(%Publication.Publication{id: id}) do
    id
    |> Publication.LifecycleEvent.Query.by_publication_id()
    |> Publication.LifecycleEvent.Query.select_latest_occurrence()
    |> Repo.one()
  end

  defp github_moved_at(nil), do: nil

  defp latest_publication(episode_id) do
    episode_id
    |> Publication.Publication.Query.by_episode_id()
    |> Publication.Publication.Query.ordered_by_recent()
    |> Publication.Publication.Query.limit_to(1)
    |> Repo.peek()
  end

  # A run a person stopped is their choice, not a fault to act on (V2).
  defp status(
         _episode,
         %Work.Turn{status: :blocked, last_error_code: "operator_stop"},
         _publication,
         _offer
       ),
       do: "stopped"

  defp status(
         %Episodes.Episode{state: :working},
         %Work.Turn{status: :blocked},
         _publication,
         _offer
       ),
       do: "action_required"

  defp status(
         _episode,
         _turn,
         %Publication.Publication{status: :published, expected_remote_head_sha: head_sha},
         _offer
       )
       when is_binary(head_sha),
       do: "action_required"

  defp status(_episode, _turn, %Publication.Publication{status: :published}, _offer),
    do: "published"

  defp status(_episode, _turn, %Publication.Publication{last_error_code: code}, _offer)
       when is_binary(code) and code not in @in_flight,
       do: "action_required"

  defp status(_episode, _turn, %Publication.Publication{status: status}, _offer)
       when status in [:review_pending, :review_ready, :publish_pending, :published_ready],
       do: "reviewing"

  defp status(_episode, _turn, %Publication.Publication{status: :reviewed}, _offer),
    do: "ready_to_publish"

  defp status(_episode, _turn, %Publication.Publication{status: :blocked}, _offer),
    do: "action_required"

  # A discarded change is not a finished one: "Completed" read as if it had
  # shipped (2026-10-12).
  defp status(_episode, _turn, %Publication.Publication{status: :discarded}, _offer),
    do: "discarded"

  defp status(%Episodes.Episode{state: :cancelled}, _turn, _publication, _offer), do: "cancelled"

  defp status(%Episodes.Episode{state: :complete}, _turn, nil, %{"status" => "open"}),
    do: "action_required"

  defp status(%Episodes.Episode{state: :complete}, _turn, _publication, _offer), do: "completed"

  defp status(%Episodes.Episode{state: :waiting_for_input}, _turn, _publication, _offer),
    do: "waiting_for_input"

  defp status(%Episodes.Episode{state: :waiting_for_event}, _turn, _publication, _offer),
    do: "waiting_for_event"

  # Between confirming a task and a worker being asked for anything there is no
  # turn at all, and the card said "Working" for it. Nothing was.
  defp status(%Episodes.Episode{state: :working}, nil, nil, _offer), do: "queued"

  defp status(_episode, %Work.Turn{status: :cancel_pending}, _publication, _offer), do: "stopping"
  defp status(_episode, _turn, _publication, _offer), do: "working"

  # The worker's answer and its unsaved working copy are what an operator can act
  # on; `{:invalid_work_executor, :workspace_checkpoint_api}` is not, and neither
  # is "open the episode for details". Both are what the card said about the
  # hosted-runner bump while the runner's own answer sat retained and unread.
  defp held_work(nil, _publication), do: nil

  defp held_work(%{closed: closed?, held: held, report: report}, publication) do
    [held_cause(held), held_draft(publication), held_restore(closed?), held_report(report)]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
    |> Fields.cut(2_000)
  end

  # A pull request opened earlier stays reachable, but it predates the work the
  # host could not keep. Leaving "Draft PR created. Open it to review the
  # changes." as the only word about it offers an older snapshot as the current one.
  defp held_draft(%Publication.Publication{status: status, pull_request_number: number})
       when status in [:published, :published_ready] and is_integer(number),
       do: "Draft PR ##{number} stays open, but it is an earlier snapshot without this work."

  defp held_draft(_publication), do: "Nothing was published."

  defp held_cause(:workspace),
    do: "The worker finished, but I couldn't save its working copy, so its reply is still held."

  defp held_cause(:reply),
    do: "The worker finished, but saving its result stopped, so its reply is still held."

  defp held_restore(true) do
    "Keep its working copy and task notes: the worker session is closed, so a retry can't recover them."
  end

  defp held_restore(false),
    do: "Keep its working copy and task notes until they are restored into a bound workspace."

  defp held_report(nil), do: nil

  defp held_report(report),
    do: "The worker's own report, which is not a check result: \"#{Fields.cut(report, 900)}\""

  defp unstarted_review(%Episodes.Episode{state: :complete}, nil, %{"status" => "open"}) do
    "Prepared changes are saved, but checks have not started. Open the request's timeline to review how to recover the working copy."
  end

  defp unstarted_review(_episode, _publication, _offer), do: nil

  defp action_needed(
         _episode,
         _turn,
         _records,
         %Publication.Publication{status: :blocked} = publication
       ) do
    Fields.cut(
      publication.last_error_detail || "Draft pull-request work needs operator attention.",
      500
    )
  end

  defp action_needed(
         _episode,
         _turn,
         _records,
         %Publication.Publication{status: :published, expected_remote_head_sha: head_sha}
       )
       when is_binary(head_sha) do
    "The draft pull-request head changed outside this reviewed publication. Review the latest state or discard publication custody."
  end

  defp action_needed(
         _episode,
         _turn,
         _records,
         %Publication.Publication{last_error_code: "publication_authorization_revoked"}
       ),
       do: @refused_grant

  defp action_needed(
         _episode,
         _turn,
         _records,
         %Publication.Publication{last_error_code: "publication_branch_has_closed_pull_request"} =
           publication
       ),
       do: closed_pull_request(publication)

  defp action_needed(_episode, _turn, _records, %Publication.Publication{last_error_code: code})
       when code in @publication_conflicts,
       do: @changed_on_github

  # The saved detail is a term ("{:coop_error, 0, \"repository_unavailable\", …}" on the
  # Chat card, 2026-10-09), so the card says what Slack's already did.
  defp action_needed(_episode, _turn, _records, %Publication.Publication{last_error_code: code})
       when is_binary(code) and code not in @in_flight,
       do: attention("Making the draft pull request stopped and needs a person")

  defp action_needed(
         %Episodes.Episode{state: :waiting_for_input},
         _turn,
         %Records.Record{kind: "input_request", payload: payload},
         _publication
       ) do
    Fields.cut(payload["question"], 500)
  end

  defp action_needed(%Episodes.Episode{state: :waiting_for_input}, _turn, _wait, _publication),
    do: "An operator response is required."

  defp action_needed(
         _episode,
         _turn,
         %Records.Record{kind: "emisar_approval"} = wait,
         _publication
       ) do
    case Repo.peek(Emisar.Approval.Query.by_record_id(wait.id)) do
      %Emisar.Approval{remote_status: "pending_approval"} ->
        Fields.cut(
          "Review #{wait.payload["action_id"]} in Emisar using the approval link in the reply.",
          500
        )

      _observed ->
        nil
    end
  end

  defp action_needed(_episode, %Work.Turn{status: :blocked} = turn, _records, _publication) do
    turn
    |> Work.FailureCause.summary(
      "The task stopped and needs a person. The cause is on Ryker's Failures page."
    )
    |> Fields.cut(500)
  end

  defp action_needed(_episode, _turn, _records, _publication), do: nil

  defp verification(%Records.Record{kind: "event_wait", payload: payload}),
    do: Fields.cut(payload["verification"], 500)

  defp verification(%Records.Record{
         kind: "goal_state",
         payload: %{"state" => "blocked"} = payload
       }),
       do: Fields.cut(payload["detail"], 500)

  defp verification(_wait), do: nil

  defp wait_status(_status, %Records.Record{
         kind: "goal_state",
         payload: %{"state" => "blocked"}
       }),
       do: "blocked"

  defp wait_status(status, _wait), do: status

  # A card that says an operator response is required could not point at the
  # question: a Slack message link needs the workspace origin, and the host
  # stored every other part of it. With the origin unset this stays nil and the
  # card describes the question instead of linking nowhere.
  defp question_url(%Records.Record{kind: "input_request", turn_id: turn_id})
       when not is_nil(turn_id) do
    case Repo.peek(Work.Turn.Query.by_id(turn_id)) do
      %Work.Turn{
        external_receipt:
          %{"conversation_ref" => conversation, "message_ref" => message} = receipt
      } ->
        Names.conversation_message_url(conversation, message, receipt["thread_ref"])

      _unbuilt ->
        nil
    end
  end

  defp question_url(_wait), do: nil

  defp summary(record, nil),
    do: record.payload["prompt"] |> StateTools.TaskTools.request() |> Fields.cut(500)

  defp summary(_record, progress), do: Fields.cut(progress.payload["summary"], 600)

  defp publication(nil, _followup, _fix), do: nil

  defp publication(%Publication.Publication{} = publication, followup, fix) do
    %{
      "automatic_fix" => fix_line(fix, :fixing) || fix_line(fix, :waiting),
      "blocked_reason" => nil,
      "branch" => publication.branch_ref,
      "controls" =>
        cond do
          fix_line(fix, :fixing) || fix_line(fix, :waiting) -> ["discard"]
          settled_on_github?(followup) -> ["open"]
          true -> publication_controls(publication)
        end,
      "discarded_reason" => discarded_reason(publication),
      "publication_ref" => publication.ref,
      "pull_request_number" => publication.pull_request_number,
      "pull_request_state" => pull_request_state(followup),
      "pull_request_url" => publication.pull_request_url,
      "recovery_generation" => publication.recovery_generation,
      "status" => Atom.to_string(publication.status),
      "unverified" => unverified(publication)
    }
  end

  # Only a person closes or merges a pull request on GitHub; its follow-up records which.
  defp pull_request_state(%Publication.Followup{pr_state: state})
       when state in [:closed, :merged],
       do: Atom.to_string(state)

  defp pull_request_state(_followup), do: nil

  # What the task asked for is settled on GitHub, so the card asks nothing more
  # of anyone and offers only the pull request. A merge moves its head, and the
  # card said the head "changed outside this reviewed publication", asked for
  # action and offered Update and Discard on a merged pull request (2026-10-04
  # review).
  defp settled_on_github?(followup), do: not is_nil(pull_request_state(followup))

  # Andrew, 2026-09-28: a change the trusted review refused for something the
  # task's own work can fix goes back to that work without a person, three
  # rounds at most (`Ryker.Publication.FixLoop`). While a round runs the card
  # says so beside Discard, and the refusal neither sets the task's status nor
  # asks for action: the work is doing what a person used to be asked to
  # request. Once the rounds are spent it says so plainly, as the action
  # needed, with Review latest state and Discard where they always were.

  defp fix_line({state, line}, state), do: line
  defp fix_line(_fix, _state), do: nil

  # Why Ryker ended a publication itself; nil for one a person discarded, which
  # the operator audit already names. The card said "PR preparation stopped"
  # for both, so a closed worker session read like somebody's decision.
  defp discarded_reason(%Publication.Publication{status: :discarded, discarded_reason: reason})
       when is_atom(reason) and not is_nil(reason),
       do: Atom.to_string(reason)

  defp discarded_reason(_publication), do: nil

  # Which required check has no result, in the operator's words. Without it a
  # blocked candidate can only say that something is missing, which is how a
  # missing tool, a failed assertion and a policy finding read the same — and a
  # draft opened on that candidate then read as an ordinary checked pull request.
  defp unverified(%Publication.Publication{status: status, review_document: review})
       when status in [:blocked, :publish_pending, :published_ready, :published] do
    case Publication.Review.draft_verdict(review) do
      %{"shareable" => true, "incomplete_checks" => [reason | _rest]} -> Fields.cut(reason, 500)
      _decided -> nil
    end
  end

  defp unverified(_publication), do: nil

  defp publication_controls(%Publication.Publication{
         status: status,
         last_error_code: code,
         expected_remote_head_sha: head_sha,
         pull_request_number: number,
         pull_request_url: url
       })
       when status == :publish_pending and code in @publication_conflicts and is_binary(head_sha) and
              is_integer(number) and is_binary(url),
       do: ["open", "update", "discard"]

  defp publication_controls(%Publication.Publication{
         status: :publish_pending,
         last_error_code: code
       })
       when code in @publication_conflicts,
       do: ["discard"]

  # A refused grant cannot be retried, since the worker finished that publish as refused; a fresh
  # review can (`Ryker.Publication.Custody`). The card offered Retry here until 2026-09-30.
  defp publication_controls(%Publication.Publication{
         status: :publish_pending,
         last_error_code: code,
         pull_request_number: number,
         pull_request_url: url
       })
       when code in @new_branch_refusals do
    if is_integer(number) and is_binary(url),
      do: ["open", "update", "discard"],
      else: ["update", "discard"]
  end

  # A check takes minutes, and the card offered nothing while it ran (Andrew,
  # 2026-09-28): a person can always drop a change that is being checked.
  defp publication_controls(%Publication.Publication{
         status: :review_pending,
         last_error_code: code
       }) do
    if(is_binary(code) and code not in @in_flight, do: ["retry", "discard"], else: ["discard"])
  end

  defp publication_controls(%Publication.Publication{status: status, last_error_code: code})
       when status in [:review_ready, :publish_pending, :published_ready] and is_binary(code) and
              code not in @in_flight,
       do: ["retry"]

  # A reviewed candidate only rests here when no task grant covers its draft,
  # so this is the genuinely unauthorized path; an authorized one is already
  # publishing and offers nothing to click.
  defp publication_controls(%Publication.Publication{status: :reviewed}),
    do: ["publish", "update", "discard"]

  # A safe snapshot whose checks could not run is a person's decision, not the
  # host's: offer the draft explicitly, never open it automatically. A repository
  # with no checks answers every review of a change the same way, and a newer
  # finished run is reviewed without a click, so there a re-check could only
  # repeat itself (Andrew, 2026-09-30: "why do I even need to click to review
  # latest state?").
  defp publication_controls(%Publication.Publication{status: :blocked, review_document: review}) do
    cond do
      not Publication.Review.draft_shareable?(review) -> ["update", "discard"]
      Publication.Review.no_checks?(review) -> ["publish", "discard"]
      true -> ["publish", "update", "discard"]
    end
  end

  defp publication_controls(%Publication.Publication{
         status: :published,
         expected_remote_head_sha: head_sha
       })
       when is_binary(head_sha),
       do: ["open", "update", "discard"]

  # Ryker looks at an open pull request every ten minutes and at once on each check, workflow or
  # pull request event, so the card has nothing to offer for refreshing it (Andrew, 2026-09-30, of
  # "Check delivery": "not clear wtf this button does?").
  defp publication_controls(%Publication.Publication{status: :published}), do: ["open"]
  defp publication_controls(%Publication.Publication{status: :published_ready}), do: ["open"]
  defp publication_controls(_publication), do: []

  defp latest_publication_offer(episode_id) do
    episode_id
    |> Records.Record.Query.delivered_publication_offers()
    |> Repo.all()
    |> Enum.find_value(fn {record, delivery_document} ->
      record_refs = get_in(delivery_document || %{}, ["outcome", "record_refs"])

      if host_publication_offer?(record) or
           (is_list(record_refs) and record.ref in record_refs),
         do: Records.Record.document(record)
    end)
  end

  defp host_publication_offer?(%{operation_id: "host:publication:ready"}), do: true
  defp host_publication_offer?(_record), do: false

  # A workspace the host never saved has no changes page to open, so the diff
  # control would link to nothing; recovery is the control that state allows.
  defp controls(record, episode, turn, session, publication, hold) do
    shown = [
      {WorkControls.stoppable?(episode, turn), "stop"},
      {is_nil(hold) and resumable?(turn), "resume"},
      {is_nil(hold) and WorkControls.diff_available?(session), "view_diff"},
      {close_allowed?(episode, turn, publication), "close"},
      {true, "timeline"},
      {true, "evidence"},
      {true, "handoff"},
      {not is_nil(hold), "recovery"},
      {incident?(record), "postmortem"}
    ]

    for {true, control} <- shown, do: control
  end

  # A run an operator stopped could only be continued from the control plane, so
  # a person who stopped one in Slack had nowhere to say "carry on" from. The
  # button carries the recovery fingerprint the card was rendered against, which
  # is the same guard the control-plane action uses: a card that has gone stale
  # cannot resume a turn that has moved on.
  defp resumable?(%Work.Turn{status: :blocked, cancellation_intent: %{"action" => "block"}}),
    do: true

  defp resumable?(_turn), do: false

  defp resume_ref(task_ref, %Work.Turn{} = turn, nil) do
    if resumable?(turn), do: "#{task_ref}|#{Work.Custody.recovery_fingerprint(turn)}"
  end

  defp resume_ref(_task_ref, _turn, _hold), do: nil

  defp incident?(%Records.Record{payload: %{"kind" => "incident"}}), do: true
  defp incident?(_record), do: false

  defp close_allowed?(%Episodes.Episode{state: state}, _turn, _publication)
       when state in [:complete, :cancelled],
       do: false

  defp close_allowed?(_episode, %Work.Turn{status: status}, _publication)
       when status in [:cancel_pending, :delivery_pending],
       do: false

  defp close_allowed?(_episode, _turn, %Publication.Publication{status: status})
       when status in [:review_pending, :review_ready, :publish_pending, :published_ready],
       do: false

  defp close_allowed?(_episode, _turn, _publication), do: true
end
