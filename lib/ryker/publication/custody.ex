defmodule Ryker.Publication.Custody do
  @moduledoc """
  Durable review, approval, publication, and notification custody.

  A model-created publication offer is inert. This module binds it to the
  delivered episode, its immutable Coop session generation, and one trusted
  repository before any review or GitHub mutation can run.

  A publication requested, reviewed, approved, published or followed up is
  announced after the outermost commit (`subscribe_publications/0`), on its
  request's topics too.
  """
  alias Ryker.CoopFleet
  alias Ryker.Delivery
  alias Ryker.Episodes
  alias Ryker.GitHub
  alias Ryker.GitObject
  alias Ryker.Lease
  alias Ryker.Maps
  alias Ryker.Publication.{Card, CheckOverride, Completion, ConflictReceipt, Description}
  alias Ryker.Publication.{FixLoop, Followup, Followups, GateOutput, Publication, Receipt, Review}
  alias Ryker.Records
  alias Ryker.Reference
  alias Ryker.Repo
  alias Ryker.UTCDateTime
  alias Ryker.Work

  @claimable [:review_pending, :review_ready, :publish_pending, :published_ready]
  @checkpointed_candidate ~w(repository_ref base_revision committed_revision candidate_tree_sha256)
  @source_refused "publication_source_changed"
  # Refusals a first draft recovers from only on a new branch, by Update.
  @new_branch_refusals ~w(publication_authorization_revoked publication_branch_has_closed_pull_request publication_refused)
  @publication_conflicts ~w(publication_branch_already_exists publication_branch_changed publication_existing_pull_request_changed publication_pull_request_mismatch publication_authorization_revoked publication_push_outcome_unverified publication_branch_has_closed_pull_request publication_refused)
  @request_fields [:actor_ref, :occurred_at, :record_ref, :request_ref, :target]
  @approval_fields [:actor_ref, :approval_ref, :occurred_at, :publication_ref, :target]
  @target_fields [:conversation_ref, :message_ref, :thread_ref, :transport]

  @spec request_review(keyword() | map()) ::
          {:ok, %{publication: Publication.t(), status: :requested | :duplicate}}
          | {:error, term()}
  def request_review(attributes) do
    with {:ok, attributes} <- attributes(attributes, @request_fields, :invalid_publication_review),
         :ok <- reference(attributes.actor_ref, :actor_ref),
         :ok <- reference(attributes.record_ref, :record_ref),
         :ok <- reference(attributes.request_ref, :request_ref),
         {:ok, occurred_at} <- utc_datetime(attributes.occurred_at),
         {:ok, target} <- target(attributes.target) do
      Repo.transaction(fn ->
        request_review_locked(%{attributes | occurred_at: occurred_at, target: target})
      end)
    end
  end

  @doc "Queue a confirmed task's ordinary checks inside accepted Work-result custody."
  def ensure_task_review_in_transaction(episode, session, turn, settling_ref \\ nil)

  def ensure_task_review_in_transaction(
        _episode,
        %Work.Session{workspace_task: %{"purpose" => "verification"}},
        _turn,
        _settling_ref
      ),
      do: :ok

  def ensure_task_review_in_transaction(
        %Episodes.Episode{} = episode,
        %Work.Session{workspace_task: %{"offer_ref" => _}, repository_ref: repository} = session,
        %Work.Turn{continuation: %{"kind" => "complete"}} = turn,
        settling_ref
      )
      when is_binary(repository) and is_binary(session.coop_session_id) do
    with :ok <- queue_task_review(episode, session, turn, settling_ref),
         do: finish_unchanged_pr_repair(episode, session, turn, settling_ref)
  end

  def ensure_task_review_in_transaction(_episode, _session, _turn, _settling_ref), do: :ok

  # A repair that ended with the same checkpoint does not arm a new review.
  # Its original retained commit still needs a decision once the repair stops.
  defp finish_unchanged_pr_repair(
         episode,
         %Work.Session{publication_target: %{"kind" => "existing_pull_request"}} = session,
         %Work.Turn{} = turn,
         nil
       ) do
    with {:ok, %Publication{status: :blocked} = publication} <-
           fetch_and_lock_episode_publication(episode.id),
         true <- session.id == publication.session_id,
         {:ok, generation} <- GitHub.PushOffers.completed_repair_generation(publication, turn),
         true <-
           __MODULE__.push_offer_eligible?(
             %{publication | fix_review_generation: nil},
             session.publication_target
           ) do
      now = Repo.now!()

      publication
      |> update!(%{fix_review_generation: nil, recovery_generation: generation}, now)
      |> GitHub.PushOffers.record_in_transaction(now)
    end

    :ok
  end

  defp finish_unchanged_pr_repair(_episode, _session, _turn, _settling_ref), do: :ok

  defp queue_task_review(
         episode,
         %Work.Session{workspace_task: %{"offer_ref" => task_ref}, repository_ref: repository} =
           session,
         turn,
         settling_ref
       ) do
    case fetch_confirmed_task_readiness(episode, turn, task_ref) do
      {:ok, {%Records.Record{} = offer, %Records.Record{} = task}} ->
        # The confirmed task grant authorizes its checks. The task's pinned
        # destination is the real thread where it started, even when its
        # source conversation has not delivered an acknowledgement. A webhook
        # routed to a channel has no source message: keep that provenance nil.
        attributes = %{
          actor_ref: task.confirmed_by_actor_ref,
          body: offer.payload["body"],
          occurred_at: turn.accepted_at,
          request_ref: "task-readiness:#{turn.id}",
          target: %{
            message_ref: episode.destination_thread_ref,
            thread_ref: episode.destination_thread_ref
          },
          title: offer.payload["title"]
        }

        # Later completed turns belong to the task's existing publication,
        # including its pull request and recovery history. Re-arm that one for a
        # fresh review; never open a second draft workflow for the same task.
        case fetch_and_lock_episode_publication(episode.id) do
          {:error, :not_found} ->
            _request = insert_review_request(offer, episode, session, repository, attributes)
            :ok

          {:ok, %Publication{} = publication} ->
            rearm_task_review(publication, session, turn, repository, attributes, settling_ref)
        end

      {:error, :not_found} ->
        :ok
    end
  end

  @doc "Whether this task turn's new local candidate lacks verified publication."
  @spec task_review_pending?(Episodes.Episode.t(), Work.Session.t(), Work.Turn.t()) :: boolean()
  def task_review_pending?(
        %Episodes.Episode{} = episode,
        %Work.Session{workspace_task: %{"offer_ref" => task_ref}, repository_ref: repository},
        %Work.Turn{} = turn
      )
      when is_binary(repository) do
    case fetch_confirmed_task_readiness(episode, turn, task_ref) do
      {:ok, _readiness} -> task_publication_unverified?(episode, turn)
      {:error, :not_found} -> false
    end
  end

  def task_review_pending?(_episode, _session, _turn), do: false

  defp task_publication_unverified?(episode, turn) do
    case fetch_and_lock_episode_publication(episode.id) do
      {:error, :not_found} ->
        true

      {:ok, publication} ->
        not unchanged_since_requested?(publication, turn)
    end
  end

  defp fetch_confirmed_task_readiness(episode, turn, task_ref),
    do: Repo.fetch(Records.Record.Query.task_readiness(episode.id, turn.id, task_ref))

  defp fetch_and_lock_episode_publication(episode_id) do
    episode_id
    |> Publication.Query.by_episode_id()
    |> Publication.Query.ordered_by_recent()
    |> Publication.Query.limit_to(1)
    |> Publication.Query.lock_for_update()
    |> Repo.fetch()
  end

  # A corrected candidate is the same task's work, so it belongs on the pull
  # request that task already opened. Before this the second review was refused
  # outright: the correction's checks never ran, the open draft never moved, and
  # the operator's only routes back were "Review latest state" or retyping the
  # whole task. The review generation, not the row, is what is superseded — the
  # pull request, the branch and the review history all stay.
  defp rearm_task_review(publication, session, turn, repository, attributes, settling_ref) do
    cond do
      # Accepting one result twice is ordinary Work custody; the turn that armed
      # the current generation is named on the publication, so a replay is inert.
      publication.review_request_ref == attributes.request_ref ->
        :ok

      unchanged_since_requested?(publication, turn) ->
        :ok

      rearmable?(publication, repository) or
          settling_ready?(publication, repository, settling_ref) ->
        now = Repo.now!()

        changes =
          publication
          |> fresh_review_attributes(now)
          |> Map.merge(FixLoop.new_request_attributes(publication, turn))
          |> Map.merge(%{
            body: attributes.body,
            title: attributes.title,
            approval_ref: nil,
            approved_at: nil,
            approved_by_actor_ref: nil,
            publication_receipt: nil,
            publication_receipt_fingerprint: nil,
            published_at: nil,
            published_delivery_receipt: nil,
            published_delivery_receipt_fingerprint: nil,
            discarded_reason: nil,
            recovery_generation: publication.recovery_generation + 1,
            review_request_ref: attributes.request_ref,
            review_requested_at: attributes.occurred_at,
            review_requested_by_actor_ref: attributes.actor_ref,
            session_id: session.id
          })
          |> Map.merge(ended_pull_request(publication))

        _rearmed = update!(publication, changes, now)
        :ok

      publication.repository == repository and publication.status in @claimable and
          publication.last_error_code not in @publication_conflicts ->
        :ok

      true ->
        Completion.reject_candidate_in_transaction(
          publication,
          turn,
          candidate_blocker(publication, repository)
        )
    end
  end

  defp settling_ready?(
         %Publication{status: :review_ready, repository: repository, ref: ref, lease_ref: lease},
         repository,
         ref
       )
       when is_binary(lease), do: true

  defp settling_ready?(_publication, _repository, _ref), do: false

  defp candidate_blocker(%Publication{repository: other}, repository) when other != repository,
    do: "publication_repository_mismatch"

  defp candidate_blocker(%Publication{status: :discarded}, _repository),
    do: "publication_discarded"

  defp candidate_blocker(%Publication{last_error_code: code}, _repository) when is_binary(code),
    do: code

  defp candidate_blocker(_publication, _repository), do: "publication_branch_changed"

  # A merged or closed pull request cannot take a new candidate: the next
  # generation reused its number, Coop refused it
  # (`publication_existing_pull_request_changed`) and Discard was the only way
  # out (2026-10-04 review). Work after a merge or close opens a new draft; the
  # ended one stays in the task's lifecycle history.
  defp ended_pull_request(%Publication{status: :published} = publication) do
    # The remote identity is whole or absent (`episode_publication_remote_identity_valid`).
    if ended?(publication),
      do: %{
        branch_ref: nil,
        commit_sha: nil,
        expected_remote_head_sha: nil,
        github_repository: nil,
        pull_request_number: nil,
        pull_request_url: nil
      },
      else: %{}
  end

  defp ended_pull_request(_publication), do: %{}

  defp ended?(publication) do
    publication.id
    |> Followup.Query.by_publication_id()
    |> Followup.Query.ended()
    |> Repo.exists?()
  end

  @doc """
  Whether completed task turn `turn` left its workspace as the turn that armed
  the task's current publication generation left it. Such a turn has nothing to publish, so
  Work offers nothing for it. A workspace that was not saved is never the same.
  """
  @spec unchanged_since_requested?(Work.Turn.t()) :: boolean()
  def unchanged_since_requested?(%Work.Turn{episode_id: episode_id} = turn)
      when is_binary(episode_id) do
    latest =
      episode_id
      |> Publication.Query.by_episode_id()
      |> Publication.Query.ordered_by_recent()
      |> Publication.Query.limit_to(1)
      |> Repo.peek()

    if replacing_deferred_review?(latest, turn) do
      false
    else
      case Completion.report_source(turn) do
        %Work.Turn{} = source -> same_checkpoint?(source, turn)
        nil -> unchanged_since_requested?(latest, turn)
      end
    end
  end

  def unchanged_since_requested?(_turn), do: false

  defp replacing_deferred_review?(
         %Publication{status: :discarded, discarded_reason: :review_session_closed} = publication,
         turn
       )
       when publication.session_id != turn.session_id do
    match?(
      %Work.Turn{continuation: %{"wait_ref" => "record:goal_state:" <> _}},
      Completion.source_turn(publication)
    )
  end

  defp replacing_deferred_review?(_publication, _turn), do: false

  # Answering a question on the pull request is a completed task turn too. It
  # re-armed the published draft with nothing changed, and Ryker force-pushed a
  # new commit of the same tree to AndrewDryga/test#4 (manual test,
  # 2026-10-01). A turn that leaves the workspace exactly as the published
  # generation's turn left it has nothing to publish. This also prevents a
  # publication-outcome reply from rearming a refused candidate unchanged.
  defp unchanged_since_requested?(
         %Publication{review_request_ref: "task-readiness:" <> armed_id} = publication,
         %Work.Turn{} = turn
       ) do
    with false <- replacing_deferred_review?(publication, turn),
         {:ok, armed_id} <- Ecto.UUID.cast(armed_id),
         {:ok, %Work.Turn{} = armed_turn} <- Repo.fetch(Work.Turn.Query.by_id(armed_id)),
         %{} = published <- checkpointed_candidate(armed_turn) do
      published == checkpointed_candidate(turn)
    else
      _unknown -> false
    end
  end

  defp unchanged_since_requested?(_publication, _turn), do: false

  defp same_checkpoint?(source, turn) do
    checkpoint = checkpointed_candidate(source)
    is_map(checkpoint) and checkpoint == checkpointed_candidate(turn)
  end

  # Every completed task turn checkpoints its workspace before it is accepted.
  defp checkpointed_candidate(%Work.Turn{} = turn) do
    turn
    |> Work.OperationKeys.checkpoint()
    |> CoopFleet.WorkspaceCheckpointTransfer.Query.latest_descriptor()
    |> Repo.peek()
    |> case do
      %{} = descriptor ->
        candidate = Map.take(descriptor, @checkpointed_candidate)
        if map_size(candidate) == length(@checkpointed_candidate), do: candidate

      nil ->
        nil
    end
  end

  # Only a settled generation of this task's own repository is re-armable. A
  # review, approval or publish phase still in flight keeps the publication it
  # holds; a discarded candidate is never resurrected; and a head that moved
  # outside this publication is not the agent's to reconcile, which is why the
  # operator's "Review latest state" recovery stays the route through it.
  defp rearmable?(
         %Publication{status: :published, expected_remote_head_sha: nil, repository: repository},
         repository
       ),
       do: true

  defp rearmable?(
         %Publication{status: :published, repository: repository} = publication,
         repository
       ),
       do: ended?(publication)

  defp rearmable?(
         %Publication{status: status, approval_ref: nil, repository: repository},
         repository
       )
       when status in [:reviewed, :blocked],
       do: true

  # Ryker ended this one because its worker session closed, not because anyone
  # decided against publishing. A later completed turn runs in a new session,
  # so its candidate can be reviewed; without this the task's publication
  # stayed discarded and every later candidate went unreviewed.
  defp rearmable?(
         %Publication{
           status: :discarded,
           discarded_reason: :review_session_closed,
           approval_ref: nil,
           repository: repository
         },
         repository
       ),
       do: true

  defp rearmable?(_publication, _repository), do: false

  @spec claim_next(String.t(), pos_integer()) ::
          {:ok,
           nil | %{lease_ref: String.t(), publication: Publication.t(), session: Work.Session.t()}}
          | {:error, term()}
  def claim_next(worker_ref, lease_seconds) do
    with :ok <- reference(worker_ref, :worker_ref),
         :ok <- positive(lease_seconds, :lease_seconds),
         :ok <- Completion.resume_pending(@publication_conflicts) do
      claim_or_queue(worker_ref, lease_seconds)
    end
  end

  defp claim_or_queue(worker_ref, lease_seconds) do
    case Repo.transaction(fn -> claim_next_locked(worker_ref, lease_seconds) end) do
      {:ok, nil} -> queue_and_claim(worker_ref, lease_seconds)
      result -> result
    end
  end

  defp queue_and_claim(worker_ref, lease_seconds) do
    with :queued <- queue_blocked_draft() do
      Repo.transaction(fn -> claim_next_locked(worker_ref, lease_seconds) end)
    end
  end

  # This also picks up work that settled before the controller could publish
  # it. Use its existing task grant and checkpoint, with the usual readiness
  # record and independent Coop review before any GitHub write.
  defp queue_blocked_draft do
    Publication.Query.blocked_draft_tasks()
    |> Repo.all()
    |> Stream.filter(fn {episode, _turn_id, repository} ->
      Records.only_local_verification_open?(episode, repository)
    end)
    |> Enum.find_value({:ok, nil}, &queue_one_draft/1)
  end

  defp queue_one_draft({episode, turn_id, _repository}) do
    case Repo.transaction(fn -> queue_blocked_draft_locked(episode, turn_id) end) do
      {:ok, :queued} -> :queued
      {:ok, :ineligible} -> nil
      {:error, reason} -> {:error, reason}
    end
  end

  defp queue_blocked_draft_locked(%Episodes.Episode{id: episode_id} = candidate, turn_id) do
    with :ok <- Episodes.ConversationLock.lock(Completion.episode_destination(candidate)),
         {:ok, %{id: ^episode_id}} <-
           Episodes.fetch_and_lock_current_in_transaction(candidate.key),
         # The poller can observe a moved or closed PR until we hold its publication lock.
         current <- fetch_and_lock_episode_publication(episode_id),
         {episode, turn, session, task} <-
           Repo.peek(Publication.Query.blocked_draft_task(episode_id, turn_id)),
         true <- repair_source_current?(current, turn),
         true <- Completion.turn_owns_verification_wait?(turn, episode),
         true <- Records.only_local_verification_open?(episode, session.repository_ref),
         commit when is_binary(commit) <- blocked_checkpoint_commit(turn, session),
         false <- __MODULE__.unchanged_since_requested?(turn),
         {:ok, %Work.Result{delivery: :reply}} <-
           Work.ValidationIntent.result(turn.validation_intent) do
      body =
        Description.authored_body(turn) ||
          "Local verification is incomplete. GitHub CI can check the change.\n\n" <>
            "Ryker saved implementation commit `#{commit}`."

      payload = %{
        "title" => task.payload["title"],
        "body" =>
          Description.with_discussion(
            body,
            get_in(turn.submission, ["context", "publication_source_url"])
          )
      }

      with {:ok, _offer} <-
             Records.create_blocked_task_offer_in_transaction(episode, turn, payload),
           :ok <- queue_task_review(episode, session, turn, nil) do
        :queued
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    else
      _ineligible -> :ineligible
    end
  end

  defp repair_source_current?({:ok, %Publication{status: :blocked} = publication}, turn),
    do: match?({:ok, _}, GitHub.PushOffers.completed_repair_generation(publication, turn))

  defp repair_source_current?(_other, _turn), do: true

  defp blocked_checkpoint_commit(turn, session) do
    case Repo.peek(
           CoopFleet.WorkspaceCheckpointTransfer.Query.saved_by(
             session.id,
             Work.OperationKeys.checkpoint(turn)
           )
         ) do
      %{
        descriptor: %{
          "committed_revision" => commit,
          "base_revision" => base,
          "repository_ref" => repository
        }
      }
      when repository == session.repository_ref and commit != base ->
        source = get_in(turn.submission || %{}, ["context", "workspace", "source"])

        if GitObject.id?(commit) and commit != (source || %{})["selected_commit"], do: commit

      _no_committed_change ->
        nil
    end
  end

  @doc """
  The earliest moment after `since` at which a publication step becomes
  claimable by the clock alone: its retry's backoff ends, or the lease of a
  claim nobody renewed runs out. Nil when no step waits on the clock; a review
  waiting for its request's Work turn waits on a change to the request, which
  is announced.
  """
  @spec next_due_at(DateTime.t()) :: DateTime.t() | nil
  def next_due_at(%DateTime{} = since) do
    since
    |> Publication.Query.select_next_due_after(@claimable)
    |> Repo.one()
    |> UTCDateTime.earliest()
  end

  def freeze_review_revision(publication_ref, lease_ref, revision) do
    with :ok <- reference(publication_ref, :publication_ref),
         :ok <- reference(lease_ref, :lease_ref),
         :ok <- positive(revision, :review_expected_revision) do
      Repo.transaction(fn ->
        freeze_review_revision_locked(publication_ref, lease_ref, revision)
      end)
    end
  end

  def advance_review_generation(publication_ref, lease_ref, generation) do
    with :ok <- reference(publication_ref, :publication_ref),
         :ok <- reference(lease_ref, :lease_ref),
         :ok <- positive(generation, :review_generation) do
      Repo.transaction(fn ->
        advance_review_generation_locked(publication_ref, lease_ref, generation)
      end)
    end
  end

  @doc """
  Stores Coop's review of the frozen generation, with what the host kept of its
  failed gate's output for a fix round (`Ryker.Publication.GateOutput`), or nil.
  """
  def store_review(publication_ref, lease_ref, generation, review, gate_output) do
    with :ok <- reference(publication_ref, :publication_ref),
         :ok <- reference(lease_ref, :lease_ref),
         :ok <- positive(generation, :review_generation),
         {:ok, gate_output} <- GateOutput.prepare(gate_output) do
      Repo.transaction(fn ->
        store_review_locked(publication_ref, lease_ref, generation, review, gate_output)
      end)
    end
  end

  @spec delivery_request(Publication.t()) :: {:ok, Delivery.Request.t()} | {:error, term()}
  def delivery_request(%Publication{status: :review_ready} = publication) do
    ci_only? = is_map(CheckOverride.ci_only(publication))

    authorized? =
      (Review.publishable?(publication.review_document) or ci_only?) and
        is_binary(draft_grant(publication))

    # A refusal the task's own work is about to fix is news, not a question:
    # the card asked the reader to relay the review to the agent, which is
    # the step the fix round takes for them.
    cond do
      ci_only? and authorized? ->
        delivery_request(
          publication,
          review_delivery_ref(publication),
          "No local check is configured. I'm updating the existing pull request and will follow GitHub CI."
        )

      fix_round?(publication) ->
        delivery_request(
          publication,
          review_delivery_ref(publication),
          FixLoop.notice(publication)
        )

      true ->
        delivery_request(
          publication,
          review_delivery_ref(publication),
          review_delivery_message(publication, authorized?),
          Card.review(publication, authorized?)
        )
    end
  end

  def delivery_request(%Publication{status: :published_ready} = publication) do
    receipt = publication.publication_receipt

    message =
      "Published revision #{receipt["commit_sha"]} to #{receipt["pull_request_url"]}. Merging and deploying remain separate steps."

    delivery_request(
      publication,
      result_delivery_ref(publication),
      message,
      Card.published(publication)
    )
  end

  def delivery_request(_publication), do: {:error, :publication_delivery_not_pending}

  defp review_delivery_message(publication, true) do
    if existing_pull_request?(publication) do
      "The selected fixes passed the repository's checks. I'm updating the existing pull request."
    else
      "The committed change passed the trusted review. I'm opening the draft pull request for it now; merging and deploying stay with you."
    end
  end

  defp review_delivery_message(publication, false) do
    cond do
      Review.publishable?(publication.review_document) ->
        "The committed change passed review. A person can publish it as a draft pull request."

      exhausted = FixLoop.exhausted(publication) ->
        exhausted

      true ->
        reasons = Enum.join(Review.refusal(publication.review_document), "; ")

        findings =
          publication.review_document["policy_findings"]
          |> Review.findings()
          |> Enum.take(3)
          |> Enum.flat_map(fn
            {path, problem} -> [finding_notice(path, problem)]
            :unrecognized -> []
          end)

        Enum.join(["The local change is not published: #{reasons}." | findings], " ")
    end
  end

  # A repository controls its filenames. They must remain literal in both
  # Slack and GitHub Markdown, including the delimiter itself.
  defp finding_notice(path, problem) do
    if String.contains?(path, ["`", "\n", "\r"]),
      do: "A file #{problem}.",
      else: "File `#{path}` #{problem}."
  end

  @doc "Advance an automatic task phase without posting a canned chat message."
  def settle_task_phase(publication_ref, lease_ref) do
    with :ok <- reference(publication_ref, :publication_ref),
         :ok <- reference(lease_ref, :lease_ref) do
      task_transaction(publication_ref, fn ->
        settle_task_phase_locked(publication_ref, lease_ref)
      end)
    end
  end

  defp settle_task_phase_locked(publication_ref, lease_ref) do
    with {:ok, publication, now} <- fetch_and_lock_leased(publication_ref, lease_ref),
         true <- Completion.task?(publication),
         true <- publication.status in [:review_ready, :published_ready] do
      settle_task_candidate(publication, now)
    else
      false -> Repo.rollback(:publication_not_task_phase)
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp settle_task_candidate(%Publication{status: :review_ready} = publication, now) do
    episode = Repo.fetch!(Episodes.Episode.Query.by_id(publication.episode_id))
    latest = rearm_completed_candidate(publication, episode, publication.ref)

    if latest.review_generation != publication.review_generation do
      resume_superseded_result(publication, latest, now)
      latest
    else
      settle_task_outcome(publication, now)
    end
  end

  defp settle_task_candidate(publication, now), do: settle_task_outcome(publication, now)

  defp settle_task_outcome(publication, now) do
    publication |> confirm_phase_delivery(nil, nil, now) |> finish_task_phase(now)
  end

  defp resume_superseded_result(publication, latest, now) do
    case Completion.resume_superseded_in_transaction(publication, latest, now) do
      :ok -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp finish_task_phase(%Publication{status: status} = publication, now)
       when status in [:published, :blocked, :reviewed] do
    episode = Repo.fetch!(Episodes.Episode.Query.by_id(publication.episode_id))
    latest = rearm_completed_candidate(publication, episode)

    cond do
      latest.review_generation != publication.review_generation ->
        resume_superseded_result(publication, latest, now)
        latest

      latest.status == :blocked and latest.fix_review_generation == latest.review_generation ->
        latest

      true ->
        resume_publication_result(latest, now)
        latest
    end
  end

  defp finish_task_phase(publication, _now), do: publication

  defp task_transaction(publication_ref, operation),
    do: Repo.transaction(fn -> with_task_lock(publication_ref, operation) end)

  defp with_task_lock(publication_ref, operation) do
    case Completion.lock_task_in_transaction(publication_ref) do
      :ok -> operation.()
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp resume_publication_result(publication, now) do
    case Completion.resume_in_transaction(publication, now) do
      :ok -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp rearm_completed_candidate(publication, episode, settling_ref \\ nil)

  defp rearm_completed_candidate(
         publication,
         %Episodes.Episode{state: :cancelled},
         _settling_ref
       ),
       do: publication

  defp rearm_completed_candidate(publication, episode, settling_ref) do
    case Repo.peek(
           Work.Turn.Query.latest_publication_candidate(episode.id, publication.repository)
         ) do
      {%Work.Turn{} = turn, session} ->
        :ok = ensure_task_review_in_transaction(episode, session, turn, settling_ref)
        Repo.fetch!(Publication.Query.by_id(publication.id))

      nil ->
        publication
    end
  end

  def confirm_delivery(publication_ref, lease_ref, external_receipt) do
    with :ok <- reference(publication_ref, :publication_ref),
         :ok <- reference(lease_ref, :lease_ref),
         {:ok, receipt} <- Work.DeliveryReceipt.prepare(external_receipt) do
      Repo.transaction(fn -> confirm_delivery_after_task(publication_ref, lease_ref, receipt) end)
    end
  end

  # A delivered refusal may start a fix round, which admits input into the
  # task's episode; its locks come before the publication's.
  defp confirm_delivery_after_task(publication_ref, lease_ref, receipt) do
    case Completion.lock_task_in_transaction(publication_ref) do
      :ok -> confirm_delivery_locked(publication_ref, lease_ref, receipt)
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  def approve(attributes) do
    with {:ok, attributes} <-
           attributes(attributes, @approval_fields, :invalid_publication_approval),
         :ok <- reference(attributes.actor_ref, :actor_ref),
         :ok <- reference(attributes.approval_ref, :approval_ref),
         :ok <- reference(attributes.publication_ref, :publication_ref),
         {:ok, occurred_at} <- utc_datetime(attributes.occurred_at),
         {:ok, target} <- target(attributes.target) do
      Repo.transaction(fn ->
        approve_locked(%{attributes | occurred_at: occurred_at, target: target})
      end)
    end
  end

  def store_publication(publication_ref, lease_ref, receipt) do
    with :ok <- reference(publication_ref, :publication_ref),
         :ok <- reference(lease_ref, :lease_ref) do
      Repo.transaction(fn -> store_publication_locked(publication_ref, lease_ref, receipt) end)
    end
  end

  def store_conflict(publication_ref, lease_ref, code, receipt) do
    with :ok <- reference(publication_ref, :publication_ref),
         :ok <- reference(lease_ref, :lease_ref),
         {:ok, code} <- publication_conflict(code) do
      Repo.transaction(fn -> store_conflict_locked(publication_ref, lease_ref, code, receipt) end)
    end
  end

  @doc """
  Asks again, under the next publish key, for a publish the worker was refused a grant for.

  The approval and the reviewed change stay exactly as they are, so a person is asked for
  nothing: whatever the grant rests on is checked afresh when the worker asks for it.
  """
  @spec publish_again(String.t(), String.t(), non_neg_integer()) ::
          {:ok, Publication.t()} | {:error, term()}
  def publish_again(publication_ref, lease_ref, round) when is_integer(round) and round >= 0 do
    with :ok <- reference(publication_ref, :publication_ref),
         :ok <- reference(lease_ref, :lease_ref) do
      Repo.transaction(fn -> publish_again_locked(publication_ref, lease_ref, round) end)
    end
  end

  def renew(publication_ref, lease_ref, lease_seconds) do
    with :ok <- reference(publication_ref, :publication_ref),
         :ok <- reference(lease_ref, :lease_ref),
         :ok <- positive(lease_seconds, :lease_seconds) do
      Repo.transaction(fn -> renew_locked(publication_ref, lease_ref, lease_seconds) end)
    end
  end

  def defer(publication_ref, lease_ref, retry_seconds, code, detail) do
    with :ok <- reference(publication_ref, :publication_ref),
         :ok <- reference(lease_ref, :lease_ref),
         :ok <- positive(retry_seconds, :retry_seconds),
         :ok <- bounded_error(code, :last_error_code),
         :ok <- bounded_error(detail, :last_error_detail) do
      task_transaction(publication_ref, fn ->
        publication_ref
        |> defer_locked(lease_ref, retry_seconds, code, detail)
        |> report_retry_failure(code)
      end)
    end
  end

  defp report_retry_failure(publication, code) do
    if publication.attempt_count >= 3 or code in @publication_conflicts,
      do: resume_publication_result(publication, Repo.now!())

    publication
  end

  @doc """
  Ends a review whose worker session closed for good.

  The change exists only in the session that made it, and a closed Coop
  session never reopens, so no retry can run this review. The publication is
  discarded with that reason instead of being deferred to ask the same session
  again. Its request, attempts and review generations stay as history, and the
  recovery generation advances so a stale operator action cannot act on it.
  """
  @spec discard_unreviewable(String.t(), String.t(), :review_session_closed) ::
          {:ok, Publication.t()} | {:error, term()}
  def discard_unreviewable(publication_ref, lease_ref, :review_session_closed = reason) do
    with :ok <- reference(publication_ref, :publication_ref),
         :ok <- reference(lease_ref, :lease_ref) do
      task_transaction(publication_ref, fn ->
        discarded = discard_unreviewable_locked(publication_ref, lease_ref, reason)
        resume_publication_result(discarded, Repo.now!())
        discarded
      end)
    end
  end

  defp discard_unreviewable_locked(publication_ref, lease_ref, reason) do
    with {:ok, publication, now} <- fetch_and_lock_leased(publication_ref, lease_ref),
         :ok <- status(publication, :review_pending) do
      attributes =
        publication.recovery_generation
        |> discard_attributes()
        |> Map.put(:discarded_reason, reason)

      update!(publication, attributes, now)
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  @doc """
  Recovers one exact publication generation.

  Retry rearms a deferred executable phase without changing its frozen review
  state. Update invalidates the prior review and queues a fresh one, including a
  review_pending phase whose own failure no retry can clear. Discard is terminal
  and preserves the prior review as operator evidence. Every action is fenced by
  `recovery_generation`, and an active executor lease wins over every action but
  a discard of a review still running: a review changes nothing outside Ryker,
  and each write its executor makes afterwards is fenced by the lease it lost.
  """
  @spec recover(String.t(), :retry | :update | :discard, pos_integer()) ::
          {:ok, %{previous: map(), publication: Publication.t()}} | {:error, term()}
  def recover(publication_ref, action, expected_generation) do
    with :ok <- reference(publication_ref, :publication_ref),
         :ok <- recovery_action(action),
         :ok <- positive(expected_generation, :recovery_generation) do
      Repo.transaction(fn -> recover_locked(publication_ref, action, expected_generation) end)
    end
  end

  defp recover_locked(publication_ref, action, expected_generation) do
    case fetch_and_lock_publication(publication_ref) do
      {:error, :not_found} ->
        Repo.rollback(:publication_not_found)

      {:ok, publication} ->
        now = Repo.now!()

        with :ok <- recovery_generation(publication, expected_generation),
             :ok <- no_live_recovery_lease(publication, action, now),
             {:ok, attributes} <- recovery_attributes(publication, action, now) do
          previous = recovery_snapshot(publication)
          recovered = update!(publication, attributes, now)
          %{previous: previous, publication: recovered}
        else
          {:error, reason} -> Repo.rollback(reason)
        end
    end
  end

  defp recovery_generation(%Publication{recovery_generation: expected}, expected), do: :ok

  defp recovery_generation(_publication, _expected),
    do: {:error, :publication_recovery_generation_stale}

  # Andrew, 2026-09-28: after "Review latest state" the card offered nothing for
  # the minutes Coop checked. Any other running phase may be midway through a
  # change on GitHub or Slack, and keeps its lease.
  defp no_live_recovery_lease(%Publication{status: :review_pending}, :discard, _now), do: :ok
  defp no_live_recovery_lease(%Publication{lease_ref: nil}, _action, _now), do: :ok

  defp no_live_recovery_lease(
         %Publication{lease_expires_at: %DateTime{} = expires_at},
         _action,
         now
       ) do
    if DateTime.compare(expires_at, now) == :gt,
      do: {:error, :publication_recovery_lease_active},
      else: :ok
  end

  defp no_live_recovery_lease(_publication, _action, _now),
    do: {:error, :publication_recovery_lease_active}

  defp recovery_attributes(
         %Publication{last_error_code: "publication_push_outcome_unverified"},
         action,
         _now
       )
       when action in [:retry, :update],
       do: {:error, :publication_requires_reconciliation}

  defp recovery_attributes(
         %Publication{status: status, last_error_code: code, recovery_generation: generation},
         :retry,
         now
       )
       when status in @claimable and is_binary(code) and code not in @publication_conflicts do
    {:ok,
     %{
       last_error_code: nil,
       last_error_detail: nil,
       lease_expires_at: nil,
       lease_owner: nil,
       lease_ref: nil,
       next_attempt_at: now,
       recovery_generation: generation + 1
     }}
  end

  defp recovery_attributes(
         %Publication{
           status: :published,
           expected_remote_head_sha: head_sha,
           recovery_generation: generation
         } = publication,
         :update,
         now
       )
       when is_binary(head_sha) do
    with :ok <- Followups.rearm_stale_in_transaction(publication, now) do
      {:ok,
       publication
       |> fresh_review_attributes(now)
       |> Map.merge(%{
         approval_ref: nil,
         approved_at: nil,
         approved_by_actor_ref: nil,
         publication_receipt: nil,
         publication_receipt_fingerprint: nil,
         published_at: nil,
         published_delivery_receipt: nil,
         published_delivery_receipt_fingerprint: nil,
         recovery_generation: generation + 1
       })}
    end
  end

  defp recovery_attributes(
         %Publication{
           status: :publish_pending,
           expected_remote_head_sha: head_sha,
           last_error_code: code,
           recovery_generation: generation
         } = publication,
         :update,
         now
       )
       when is_binary(head_sha) and code in @publication_conflicts do
    with :ok <- Followups.rearm_conflict_in_transaction(publication, now) do
      {:ok,
       publication
       |> fresh_review_attributes(now)
       |> Map.merge(%{
         approval_ref: nil,
         approved_at: nil,
         approved_by_actor_ref: nil,
         recovery_generation: generation + 1
       })}
    end
  end

  # A refused grant ends that publish attempt: the worker finished it as refused, so a retry only
  # replays the refusal. A first draft has no remote head to reconcile, and Discard was the only way
  # out of a change a person had approved (2026-09-30). Update asks again from a fresh review under
  # new keys; the draft then needs its confirmation again unless the task's grant covers it.
  # A branch with someone else's closed pull request, and a refusal Coop added after this
  # version, end the same way, and Coop's answer to both is a new branch: the next recovery
  # generation names one (`Ryker.Publication.Request`).
  defp recovery_attributes(
         %Publication{
           status: :publish_pending,
           last_error_code: code,
           recovery_generation: generation
         } = publication,
         :update,
         now
       )
       when code in @new_branch_refusals do
    {:ok,
     publication
     |> fresh_review_attributes(now)
     |> Map.merge(%{
       approval_ref: nil,
       approved_at: nil,
       approved_by_actor_ref: nil,
       recovery_generation: generation + 1
     })}
  end

  # A review phase can fail in a way no retry can clear: the operation it is reconciling belongs to
  # a placement that has been replaced, and reconciliation never re-places that lookup. Retry only
  # rearms the same doomed call, and before this clause nothing else applied to review_pending — so
  # the publication deferred once a minute forever with no operator exit. Update queues a FRESH
  # review generation, which asks a new question instead of re-asking the unanswerable one. It
  # requires a recorded failure: a review that is merely slow is not stuck.
  defp recovery_attributes(
         %Publication{
           status: :review_pending,
           approval_ref: nil,
           last_error_code: code,
           recovery_generation: generation
         } = publication,
         :update,
         now
       )
       when is_binary(code) do
    {:ok,
     publication
     |> fresh_review_attributes(now)
     |> Map.put(:recovery_generation, generation + 1)}
  end

  defp recovery_attributes(
         %Publication{status: status, approval_ref: nil, recovery_generation: generation} =
           publication,
         :update,
         now
       )
       when status in [:reviewed, :blocked] do
    {:ok,
     publication
     |> fresh_review_attributes(now)
     |> Map.put(:recovery_generation, generation + 1)}
  end

  defp recovery_attributes(
         %Publication{
           status: :published,
           expected_remote_head_sha: head_sha,
           recovery_generation: generation
         },
         :discard,
         _now
       )
       when is_binary(head_sha) do
    {:ok, discard_attributes(generation)}
  end

  defp recovery_attributes(
         %Publication{
           status: :publish_pending,
           last_error_code: code,
           recovery_generation: generation
         },
         :discard,
         _now
       )
       when code in @publication_conflicts do
    {:ok, discard_attributes(generation)}
  end

  defp recovery_attributes(
         %Publication{status: status, approval_ref: nil, recovery_generation: generation},
         :discard,
         _now
       )
       when status in [:review_pending, :reviewed, :blocked] do
    {:ok, discard_attributes(generation)}
  end

  defp recovery_attributes(_publication, _action, _now),
    do: {:error, :publication_recovery_not_allowed}

  defp discard_attributes(generation) do
    %{
      last_error_code: nil,
      last_error_detail: nil,
      lease_expires_at: nil,
      lease_owner: nil,
      lease_ref: nil,
      next_attempt_at: nil,
      recovery_generation: generation + 1,
      status: :discarded
    }
  end

  defp recovery_snapshot(publication) do
    snapshot = %{
      "last_error_code" => publication.last_error_code,
      "recovery_generation" => publication.recovery_generation,
      "status" => Atom.to_string(publication.status)
    }

    if is_binary(publication.expected_remote_head_sha),
      do: Map.put(snapshot, "expected_remote_head_sha", publication.expected_remote_head_sha),
      else: snapshot
  end

  defp fresh_review_attributes(publication, now) do
    %{
      last_error_code: nil,
      last_error_detail: nil,
      lease_expires_at: nil,
      lease_owner: nil,
      lease_ref: nil,
      next_attempt_at: now,
      review_delivery_receipt: nil,
      review_delivery_receipt_fingerprint: nil,
      review_document: nil,
      review_expected_revision: nil,
      review_fingerprint: nil,
      review_gate_output: nil,
      review_generation: publication.review_generation + 1,
      publish_round: 0,
      review_patch: nil,
      reviewed_at: nil,
      status: :review_pending
    }
  end

  defp freeze_review_revision_locked(publication_ref, lease_ref, revision) do
    with {:ok, publication, now} <- fetch_and_lock_leased(publication_ref, lease_ref),
         :ok <- status(publication, :review_pending) do
      case publication.review_expected_revision do
        nil -> update!(publication, %{review_expected_revision: revision}, now)
        ^revision -> publication
        _other -> Repo.rollback(:publication_review_revision_conflict)
      end
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp advance_review_generation_locked(publication_ref, lease_ref, generation) do
    with {:ok, publication, now} <- fetch_and_lock_leased(publication_ref, lease_ref),
         :ok <- status(publication, :review_pending),
         true <- publication.review_generation == generation do
      update!(
        publication,
        %{review_expected_revision: nil, review_generation: generation + 1},
        now
      )
    else
      false -> Repo.rollback(:publication_review_generation_stale)
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp store_review_locked(publication_ref, lease_ref, generation, review, gate_output) do
    with {:ok, publication, now} <- fetch_and_lock_leased(publication_ref, lease_ref),
         :ok <- status(publication, :review_pending),
         true <- publication.review_generation == generation,
         {:ok, session} <- session(publication.session_id),
         {:ok, prepared} <-
           Review.prepare(review, %{
             revision: publication.review_expected_revision,
             session_id: session.coop_session_id
           }),
         :ok <- exact_review_job(prepared, session) do
      cond do
        not same_checkpoint_source?(publication, session, prepared) ->
          persist_review(publication, prepared, gate_output, now, %{
            last_error_code: @source_refused,
            last_error_detail: "The trusted review did not check the saved implementation."
          })

        FixLoop.recheck?(publication, prepared) ->
          update!(publication, FixLoop.recheck_attributes(publication, now), now)

        true ->
          persist_review(publication, prepared, gate_output, now)
      end
    else
      false -> Repo.rollback(:publication_review_generation_stale)
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp same_checkpoint_source?(publication, session, review) do
    case Completion.source_turn(publication) do
      %Work.Turn{continuation: %{"wait_ref" => "record:goal_state:" <> _}} = turn ->
        source = get_in(turn.submission || %{}, ["context", "workspace", "source"])
        commit = blocked_checkpoint_commit(turn, session)

        is_binary(commit) and commit == review["source_head"] and
          (is_nil(source) or
             (is_binary(source["admitted_tree"]) and
                source["admitted_tree"] != review["source_tree"]))

      _ordinary_review ->
        true
    end
  end

  # A phase that completes clears the failure an earlier attempt recorded. The
  # stale code used to ride along into every later phase, so a publication that
  # had recovered on its own stayed on the Failures page as broken.
  defp persist_review(publication, prepared, gate_output, now, refusal \\ %{}) do
    attributes =
      Map.merge(
        %{
          review_document: prepared,
          review_fingerprint: Review.fingerprint(prepared),
          review_gate_output: gate_output,
          reviewed_at: now,
          last_error_code: nil,
          last_error_detail: nil,
          lease_expires_at: nil,
          lease_owner: nil,
          lease_ref: nil,
          status: :review_ready
        },
        refusal
      )

    update!(publication, attributes, now)
  end

  defp store_publication_locked(publication_ref, lease_ref, receipt) do
    with {:ok, publication, now} <- fetch_and_lock_leased(publication_ref, lease_ref),
         :ok <- status(publication, :publish_pending),
         {:ok, session} <- Repo.fetch(Work.Session.Query.by_id(publication.session_id)),
         {:ok, receipt} <-
           Receipt.prepare(
             receipt,
             publication.review_document,
             publication.repository,
             session.publication_target
           ) do
      persist_publication(publication, receipt, now)
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp store_conflict_locked(publication_ref, lease_ref, code, receipt) do
    with {:ok, publication, now} <- fetch_and_lock_leased(publication_ref, lease_ref),
         :ok <- status(publication, :publish_pending),
         {:ok, receipt} <- ConflictReceipt.prepare(receipt, publication.repository) do
      update!(
        publication,
        %{
          branch_ref: receipt["branch_ref"],
          commit_sha: receipt["candidate_commit_sha"],
          expected_remote_head_sha: receipt["observed_head_sha"],
          github_repository: receipt["github_repository"],
          last_error_code: code,
          pull_request_number: receipt["pull_request_number"],
          pull_request_url: receipt["pull_request_url"]
        },
        now
      )
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp persist_publication(publication, receipt, now) do
    update!(
      publication,
      %{
        branch_ref: receipt["branch_ref"],
        commit_sha: receipt["commit_sha"],
        expected_remote_head_sha: nil,
        github_repository: github_repository!(receipt["pull_request_url"]),
        last_error_code: nil,
        last_error_detail: nil,
        publication_receipt: receipt,
        publication_receipt_fingerprint: Receipt.fingerprint(receipt),
        pull_request_number: receipt["pull_request_number"],
        pull_request_url: receipt["pull_request_url"],
        published_at: now,
        lease_expires_at: nil,
        lease_owner: nil,
        lease_ref: nil,
        status: :published_ready
      },
      now
    )
  end

  defp publish_again_locked(publication_ref, lease_ref, round) do
    with {:ok, publication, now} <- fetch_and_lock_leased(publication_ref, lease_ref),
         :ok <- status(publication, :publish_pending),
         true <- publication.publish_round == round do
      update!(
        publication,
        %{
          last_error_code: nil,
          last_error_detail: nil,
          lease_expires_at: nil,
          lease_owner: nil,
          lease_ref: nil,
          next_attempt_at: now,
          publish_round: round + 1
        },
        now
      )
    else
      false -> Repo.rollback(:publication_publish_round_stale)
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp renew_locked(publication_ref, lease_ref, lease_seconds) do
    case fetch_and_lock_leased(publication_ref, lease_ref) do
      {:ok, publication, now} ->
        update!(
          publication,
          %{lease_expires_at: DateTime.add(now, lease_seconds, :second)},
          now
        )

      {:error, reason} ->
        Repo.rollback(reason)
    end
  end

  defp defer_locked(publication_ref, lease_ref, retry_seconds, code, detail) do
    case fetch_and_lock_leased(publication_ref, lease_ref) do
      {:ok, publication, now} ->
        update!(
          publication,
          %{
            last_error_code: code,
            last_error_detail: detail,
            lease_expires_at: nil,
            lease_owner: nil,
            lease_ref: nil,
            next_attempt_at: DateTime.add(now, retry_seconds, :second)
          },
          now
        )

      {:error, reason} ->
        Repo.rollback(reason)
    end
  end

  defp request_review_locked(attributes) do
    case fetch_and_lock_publication_for_record(attributes.record_ref) do
      {:ok, %Publication{} = publication} ->
        if publication.review_request_ref == attributes.request_ref and
             publication.review_requested_by_actor_ref == attributes.actor_ref do
          %{publication: publication, status: :duplicate}
        else
          Repo.rollback(:publication_offer_already_requested)
        end

      {:error, :not_found} ->
        create_review_request(attributes)
    end
  end

  defp create_review_request(attributes) do
    with {:ok, record, episode, turn, session} <- delivered_offer(attributes.record_ref),
         :ok <- delivered_offer_proof(record, episode, turn, attributes.target),
         {:ok, repository} <- repository(session, episode.id),
         true <- is_binary(session.coop_session_id) do
      insert_review_request(record, episode, session, repository, attributes)
    else
      false -> Repo.rollback(:publication_session_not_bound)
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp insert_review_request(record, episode, session, repository, attributes) do
    id = Repo.generate_id()

    publication =
      Publication.Changeset.insert(%{
        body: record.payload["body"],
        destination_conversation_ref: episode.destination_conversation_ref,
        destination_thread_ref: attributes.target.thread_ref || attributes.target.message_ref,
        destination_transport: episode.destination_transport,
        episode_id: episode.id,
        id: id,
        offer_message_ref: attributes.target.message_ref,
        record_id: record.id,
        ref: "publication:#{id}",
        repository: repository,
        review_request_ref: attributes.request_ref,
        review_requested_at: attributes.occurred_at,
        review_requested_by_actor_ref: attributes.actor_ref,
        session_id: session.id,
        status: :review_pending,
        title: record.payload["title"]
      })
      |> Repo.insert()

    case publication do
      {:ok, publication} ->
        broadcast_publication_updated(publication)
        %{publication: publication, status: :requested}

      {:error, changeset} ->
        Repo.rollback({:publication_persistence_failed, changeset.errors})
    end
  end

  defp fetch_and_lock_publication_for_record(record_ref) do
    record_ref
    |> Publication.Query.by_record_ref()
    |> Publication.Query.lock_for_update()
    |> Repo.fetch()
  end

  defp delivered_offer(record_ref) do
    case Repo.fetch(Records.Record.Query.publication_offer(record_ref)) do
      {:ok,
       {%Records.Record{} = record, %Episodes.Episode{} = episode,
        %Work.Turn{status: :settled} = turn, %Work.Session{} = session}} ->
        {:ok, record, episode, turn, session}

      {:error, :not_found} ->
        {:error, :publication_offer_not_found}

      {:ok, _not_delivered} ->
        {:error, :publication_offer_not_delivered}
    end
  end

  defp check_delivery(episode, turn, target) do
    case Records.CardDelivery.check(episode, turn, target) do
      :ok -> :ok
      {:error, :mismatch} -> {:error, :publication_offer_delivery_mismatch}
      {:error, :not_delivered} -> {:error, :publication_offer_not_delivered}
    end
  end

  defp delivered_offer_proof(record, episode, turn, target) do
    with :ok <- check_delivery(episode, turn, target),
         do: record_was_delivered(turn, record.ref)
  end

  defp record_was_delivered(
         %Work.Turn{delivery_document: %{"outcome" => %{"record_refs" => refs}}},
         record_ref
       )
       when is_list(refs) do
    if record_ref in refs, do: :ok, else: {:error, :publication_offer_not_delivered}
  end

  defp record_was_delivered(_turn, _record_ref), do: {:error, :publication_offer_not_delivered}

  defp repository(%Work.Session{repository_ref: repository, workspace_task: task}, _episode_id)
       when is_binary(repository) and is_map(task),
       do: {:ok, repository}

  defp repository(_session, episode_id) do
    case Records.repository_write_goals(episode_id) do
      [%{"writable_repository" => repository} | rest] ->
        if Enum.all?(rest, &(&1["writable_repository"] == repository)),
          do: {:ok, repository},
          else: {:error, :publication_repository_conflict}

      [] ->
        {:error, :publication_repository_not_bound}
    end
  end

  defp claim_next_locked(worker_ref, lease_seconds) do
    now = Repo.now!()

    case Repo.fetch(Publication.Query.next_claimable(now, @claimable, @publication_conflicts)) do
      {:error, :not_found} ->
        nil

      {:ok, {publication, session}} ->
        # The joined session is locked by the claim. Recheck Work
        # custody after acquiring it, before starting Coop's exclusive review.
        if publication.status != :review_pending or not working_on_turn?(session.episode_id) do
          lease_publication(publication, session, worker_ref, lease_seconds, now)
        end
    end
  end

  @doc """
  Every publication a worker may lease at `now`, with its session; readiness
  counts these (`Ryker.Observability.Queues`).
  """
  def claimable(now), do: Publication.Query.claimable_at(now, @claimable, @publication_conflicts)

  defp working_on_turn?(episode_id) do
    episode_id
    |> Episodes.Episode.Query.by_id()
    |> Episodes.Episode.Query.working_on_turns()
    |> Repo.exists?()
  end

  defp lease_publication(publication, session, worker_ref, lease_seconds, now) do
    lease_ref = "publication-lease:#{Ecto.UUID.generate()}"

    publication =
      update!(
        publication,
        %{
          attempt_count: publication.attempt_count + 1,
          lease_expires_at: DateTime.add(now, lease_seconds, :second),
          lease_owner: worker_ref,
          lease_ref: lease_ref,
          next_attempt_at: nil
        },
        now
      )

    %{lease_ref: lease_ref, publication: publication, session: session}
  end

  defp confirm_delivery_locked(publication_ref, lease_ref, receipt) do
    publication =
      case fetch_and_lock_publication(publication_ref) do
        {:ok, publication} -> publication
        {:error, :not_found} -> Repo.rollback(:publication_not_found)
      end

    fingerprint = Work.DeliveryReceipt.fingerprint(receipt)

    cond do
      publication.review_delivery_receipt_fingerprint == fingerprint and
          publication.status in [:reviewed, :blocked] ->
        publication

      publication.published_delivery_receipt_fingerprint == fingerprint and
          publication.status == :published ->
        publication

      true ->
        now = Repo.now!()

        with :ok <- live_lease(publication, lease_ref, now),
             :ok <- exact_delivery_receipt(publication, receipt) do
          confirm_phase_delivery(publication, receipt, fingerprint, now)
        else
          {:error, reason} -> Repo.rollback(reason)
        end
    end
  end

  defp confirm_phase_delivery(%Publication{status: :review_ready} = publication, receipt, fp, now) do
    delivered = %{
      last_error_code: nil,
      last_error_detail: nil,
      lease_expires_at: nil,
      lease_owner: nil,
      lease_ref: nil,
      review_delivery_receipt: receipt,
      review_delivery_receipt_fingerprint: fp
    }

    cond do
      publication.last_error_code == @source_refused ->
        update!(
          publication,
          %{
            delivered
            | last_error_code: @source_refused,
              last_error_detail: publication.last_error_detail
          }
          |> Map.put(:status, :blocked),
          now
        )

      publish_after_review?(publication) ->
        update!(publication, reviewed_or_authorized_draft(publication, delivered, now), now)

      # The notice just delivered said the task's work is fixing it; its round
      # starts in the same transaction, or not at all.
      fix_round?(publication) ->
        attributes =
          delivered
          |> Map.put(:status, :blocked)
          |> Map.merge(FixLoop.round_attributes(publication))

        fixing = update!(publication, attributes, now)

        case FixLoop.admit_in_transaction(fixing, now) do
          :ok -> fixing
          {:error, reason} -> Repo.rollback(reason)
        end

      # Andrew, 2026-10-01: "Nobody should be clicking to update draft pr
      # manually." A change whose checks could not run goes to the task's own
      # draft under the same grant, marked unverified on the PR and the card;
      # without a grant it still waits for a person.
      Review.draft_shareable?(publication.review_document) ->
        publication
        |> update!(unverified_draft(publication, delivered, now), now)
        |> GitHub.PushOffers.record_in_transaction(now)

      true ->
        blocked = Map.put(delivered, :status, :blocked)
        publication |> update!(blocked, now) |> GitHub.PushOffers.record_in_transaction(now)
    end
  end

  defp confirm_phase_delivery(
         %Publication{status: :published_ready} = publication,
         receipt,
         fp,
         now
       ) do
    published =
      update!(
        publication,
        %{
          last_error_code: nil,
          last_error_detail: nil,
          lease_expires_at: nil,
          lease_owner: nil,
          lease_ref: nil,
          published_delivery_receipt: receipt,
          published_delivery_receipt_fingerprint: fp,
          status: :published
        },
        now
      )

    _followup = Followups.arm_published_in_transaction(published, now)
    published
  end

  defp confirm_phase_delivery(_publication, _receipt, _fp, _now),
    do: Repo.rollback(:publication_delivery_not_pending)

  # The person who confirmed the task already authorized this work in the
  # repository they named, so opening a draft pull request from the exact
  # candidate that work produced asks them for nothing new. Merge, deployment
  # and any other repository remain separate decisions, and a candidate the
  # gate did not clear never reaches here.
  defp reviewed_or_authorized_draft(publication, delivered, now) do
    case draft_grant(publication) do
      actor_ref when is_binary(actor_ref) ->
        Map.merge(delivered, host_draft_approval(publication, actor_ref, now))

      nil ->
        Map.put(delivered, :status, :reviewed)
    end
  end

  defp unverified_draft(publication, delivered, now) do
    case {draft_grant(publication), existing_pull_request?(publication)} do
      {actor_ref, false} when is_binary(actor_ref) ->
        Map.merge(delivered, host_draft_approval(publication, actor_ref, now))

      _unverified ->
        Map.put(delivered, :status, :blocked)
    end
  end

  defp existing_pull_request?(publication) do
    match?(
      %Work.Session{publication_target: %{}},
      Repo.peek(Work.Session.Query.by_id(publication.session_id))
    )
  end

  defp publish_after_review?(publication) do
    Review.publishable?(publication.review_document) or
      (is_map(CheckOverride.ci_only(publication)) and is_binary(draft_grant(publication)))
  end

  defp host_draft_approval(publication, actor_ref, now) do
    %{
      approval_ref: "host:publication:draft:#{publication.id}",
      approved_at: now,
      approved_by_actor_ref: actor_ref,
      status: :publish_pending
    }
  end

  # The grant is the confirmed task record itself: revoke the confirmation or
  # name a different repository and there is no authority left to carry.
  defp draft_grant(%Publication{episode_id: episode_id, repository: repository} = publication)
       when is_binary(episode_id) and is_binary(repository) do
    if draft_candidate_current?(publication),
      do: Repo.peek(Records.Record.Query.task_grant(episode_id, repository))
  end

  defp draft_grant(_publication), do: nil

  defp draft_candidate_current?(%Publication{last_error_code: @source_refused}), do: false

  defp draft_candidate_current?(publication) do
    case Completion.source_turn(publication) do
      %Work.Turn{continuation: %{"wait_ref" => "record:goal_state:" <> _}} = turn ->
        episode = Repo.peek(Episodes.Episode.Query.by_id(turn.episode_id))
        Completion.turn_owns_verification_wait?(turn, episode)

      _ordinary_review ->
        true
    end
  end

  # The same confirmation that grants the task's draft grants its own work
  # another turn; without it there is nobody's task left to continue.
  defp fix_round?(publication),
    do: FixLoop.round_due?(publication) and is_binary(draft_grant(publication))

  @doc "Whether this blocked PR review can become a one-time offer to run CI."
  defdelegate push_offer_eligible?(publication, target), to: CheckOverride, as: :eligible?

  @doc "Applies the trusted PR decision while the offer and publication are locked."
  def apply_push_decision_in_transaction(publication, offer, decision, actor, now) do
    with true <- CheckOverride.eligible?(publication, offer.target),
         true <- CheckOverride.matches?(publication, offer),
         true <-
           offer.decision == decision and offer.actor_id == actor.id and
             offer.actor_login == actor.login,
         true <- GitHub.id?(actor.id) and GitHub.login?(actor.login) do
      apply_checked_decision(publication, offer, decision, actor, now)
    else
      _changed -> {:error, :publication_push_offer_changed}
    end
  end

  defp apply_checked_decision(publication, offer, :approve, actor, now) do
    update!(
      publication,
      %{
        approval_ref: CheckOverride.approval_ref(offer),
        approved_at: now,
        approved_by_actor_ref: "github-user:#{actor.id}",
        next_attempt_at: now,
        status: :publish_pending
      },
      now
    )

    :ok
  end

  defp apply_checked_decision(publication, offer, :keep_trying, actor, now) do
    FixLoop.admit_requested_in_transaction(publication, offer.id, actor, now)
  end

  @doc "Returns the exact authority for a pending publish, including who approved a local-check exception."
  def publication_authority(%Publication{status: :publish_pending} = publication) do
    with true <-
           is_binary(publication.approval_ref) and is_binary(publication.approved_by_actor_ref),
         true <- is_struct(publication.approved_at, DateTime),
         {:ok, offer} <- CheckOverride.approved(publication),
         true <- approved_review?(publication, offer) do
      {:ok, offer}
    else
      _unproven -> {:error, :publication_not_authorized}
    end
  end

  def publication_authority(_publication), do: {:error, :publication_not_authorized}

  defp approved_review?(publication, %{target: _target} = exception)
       when not is_map_key(exception, :actor_id),
       do: draft_grant(publication) == publication.approved_by_actor_ref

  defp approved_review?(_publication, %{actor_id: _actor}), do: true

  defp approved_review?(publication, nil) do
    if publication.approval_ref == "host:publication:draft:#{publication.id}" do
      draft_grant(publication) == publication.approved_by_actor_ref and
        (Review.publishable?(publication.review_document) or
           Review.draft_shareable?(publication.review_document))
    else
      draft_candidate_current?(publication) and
        Review.draft_shareable?(publication.review_document)
    end
  end

  defp approve_locked(attributes) do
    case fetch_and_lock_publication(attributes.publication_ref) do
      {:error, :not_found} ->
        Repo.rollback(:publication_not_found)

      {:ok, %Publication{approval_ref: approval_ref} = publication}
      when is_binary(approval_ref) ->
        if exact_approval?(publication, attributes),
          do: %{publication: publication, status: :duplicate},
          else: Repo.rollback(:publication_approval_conflict)

      {:ok, %Publication{status: status} = publication} when status in [:reviewed, :blocked] ->
        with true <- approvable?(publication),
             :ok <- exact_approval_target(publication, attributes.target) do
          approved =
            update!(
              publication,
              %{
                approval_ref: attributes.approval_ref,
                approved_at: attributes.occurred_at,
                approved_by_actor_ref: attributes.actor_ref,
                status: :publish_pending
              },
              Repo.now!()
            )

          %{publication: approved, status: :approved}
        else
          false -> Repo.rollback(:publication_not_publishable)
          {:error, reason} -> Repo.rollback(reason)
        end

      {:ok, _not_reviewed} ->
        Repo.rollback(:publication_not_reviewed)
    end
  end

  # Merge readiness releases the ordinary publish path. A blocked candidate is
  # releasable only on the separate draft-shareability verdict, and only by an
  # explicit operator approval: a task's own grant opens one before it blocks.
  @doc """
  Whether a person can approve `publication` now: a reviewed one that is
  publishable, or a blocked one whose draft the review found safe to share.
  The chat card offers approval by the same rule.
  """
  @spec approvable?(Publication.t()) :: boolean()
  def approvable?(%Publication{last_error_code: @source_refused}), do: false

  def approvable?(%Publication{status: :reviewed, review_document: review} = publication),
    do: draft_candidate_current?(publication) and Review.publishable?(review)

  def approvable?(%Publication{status: :blocked, review_document: review} = publication) do
    # An existing PR needs the maintainer's exact GitHub offer. A generic
    # "publish draft" approval used to leave these changes stuck at dispatch.
    Review.draft_shareable?(review) and not existing_pull_request?(publication) and
      draft_candidate_current?(publication)
  end

  defp exact_approval?(publication, attributes) do
    publication.approval_ref == attributes.approval_ref and
      publication.approved_by_actor_ref == attributes.actor_ref and
      publication.approved_at == attributes.occurred_at and
      exact_approval_target(publication, attributes.target) == :ok
  end

  defp exact_approval_target(publication, target) do
    receipt = publication.review_delivery_receipt

    expected = %{
      conversation_ref: publication.destination_conversation_ref,
      message_ref: receipt && receipt["message_ref"],
      thread_ref: publication.destination_thread_ref,
      transport: publication.destination_transport
    }

    if expected == target,
      do: :ok,
      else: {:error, :publication_review_delivery_mismatch}
  end

  defp fetch_and_lock_leased(publication_ref, lease_ref) do
    case fetch_and_lock_publication(publication_ref) do
      {:error, :not_found} ->
        {:error, :publication_not_found}

      {:ok, publication} ->
        now = Repo.now!()

        case live_lease(publication, lease_ref, now) do
          :ok -> {:ok, publication, now}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp fetch_and_lock_publication(publication_ref) do
    publication_ref
    |> Publication.Query.by_ref()
    |> Publication.Query.lock_for_update()
    |> Repo.fetch()
  end

  defp live_lease(publication, lease_ref, now) do
    if publication.status in @claimable and Lease.held?(publication, lease_ref, now),
      do: :ok,
      else: {:error, :publication_lease_lost}
  end

  defp exact_delivery_receipt(publication, receipt) do
    expected_ref =
      case publication.status do
        :review_ready -> review_delivery_ref(publication)
        :published_ready -> result_delivery_ref(publication)
        _other -> nil
      end

    if is_binary(expected_ref) and receipt["delivery_ref"] == expected_ref and
         receipt["transport"] == publication.destination_transport and
         receipt["conversation_ref"] == publication.destination_conversation_ref and
         receipt["thread_ref"] == publication.destination_thread_ref do
      :ok
    else
      {:error, :publication_delivery_receipt_mismatch}
    end
  end

  # Two review generations of one publication are two facts, not one message.
  # Slack reconciles a repeat delivery ref onto the message that already carries
  # it, so a ref naming only the publication landed a re-armed review silently
  # on the card its superseded generation had posted.
  defp review_delivery_ref(publication),
    do: "publication-review:#{publication.id}:g#{publication.review_generation}"

  defp result_delivery_ref(publication),
    do: "publication-result:#{publication.id}:g#{publication.review_generation}"

  defp delivery_request(publication, ref, message, record),
    do: publication_message(publication, ref, %{"message" => message, "records" => [record]})

  defp delivery_request(publication, ref, message),
    do: publication_message(publication, ref, %{"message" => message})

  defp publication_message(publication, ref, document) do
    Delivery.Request.new(%{
      conversation_ref: publication.destination_conversation_ref,
      document: document,
      frozen_at: publication.inserted_at,
      kind: :message,
      ref: ref,
      source_item_ref: nil,
      thread_ref: publication.destination_thread_ref,
      transport: publication.destination_transport
    })
  end

  defp exact_review_job(%{"job_digest" => digest}, %{worker_job_digest: digest})
       when is_binary(digest), do: :ok

  defp exact_review_job(_review, _session),
    do: {:error, :publication_review_job_mismatch}

  defp session(session_id) do
    case Repo.fetch(Work.Session.Query.by_id(session_id)) do
      {:ok, %Work.Session{coop_session_id: coop_session_id} = session}
      when is_binary(coop_session_id) ->
        {:ok, session}

      _missing ->
        {:error, :publication_session_not_bound}
    end
  end

  defp status(%Publication{status: expected}, expected), do: :ok
  defp status(_publication, _expected), do: {:error, :publication_status_changed}

  # A renewal only moves the lease's expiry, which no page shows.
  defp update!(publication, %{lease_expires_at: _expiry} = attributes, now)
       when map_size(attributes) == 1 do
    attributes = Map.put(attributes, :updated_at, now)

    publication
    |> Publication.Changeset.update(attributes)
    |> Repo.update!()
  end

  defp update!(publication, attributes, now) do
    attributes =
      publication
      |> phase_attempts(attributes)
      |> Map.put(:updated_at, now)

    publication
    |> Publication.Changeset.update(attributes)
    |> Repo.update!()
    |> tap(&broadcast_publication_updated/1)
  end

  # Backoff and failure reports count attempts at the current step. Keep the
  # last count on terminal outcomes. Spending a failed review key under its
  # existing lease still retries the same step, even with a new key.
  defp phase_attempts(publication, attributes) do
    status = Map.get(attributes, :status, publication.status)
    lease = Map.get(attributes, :lease_ref, publication.lease_ref)

    changes =
      Map.take(attributes, [:status, :review_generation, :recovery_generation, :publish_round])

    if status in @claimable and is_nil(lease) and
         Enum.any?(changes, fn {key, value} -> value != Map.fetch!(publication, key) end),
       do: Map.put(attributes, :attempt_count, 0),
       else: attributes
  end

  defp attributes(attributes, fields, error) when is_list(attributes) do
    if Keyword.keyword?(attributes) and
         Enum.uniq(Keyword.keys(attributes)) == Keyword.keys(attributes),
       do: attributes |> Map.new() |> attributes(fields, error),
       else: {:error, {error, :fields}}
  end

  defp attributes(attributes, fields, error) when is_map(attributes) do
    if Maps.exact_keys?(attributes, fields),
      do: {:ok, attributes},
      else: {:error, {error, :fields}}
  end

  defp attributes(_attributes, _fields, error), do: {:error, {error, :fields}}

  defp target(target) when is_map(target) do
    if Maps.exact_keys?(target, @target_fields) do
      with :ok <- reference(target.transport, :transport),
           :ok <- reference(target.conversation_ref, :conversation_ref),
           :ok <- optional_reference(target.thread_ref, :thread_ref),
           :ok <- reference(target.message_ref, :message_ref) do
        {:ok, target}
      end
    else
      {:error, {:invalid_publication_target, :fields}}
    end
  end

  defp target(_target), do: {:error, {:invalid_publication_target, :fields}}

  defp optional_reference(nil, _field), do: :ok
  defp optional_reference(value, field), do: reference(value, field)

  defp reference(value, field), do: Reference.check(value, field, :invalid_publication)

  defp bounded_error(value, field) do
    if is_binary(value) and String.valid?(value) and byte_size(value) in 1..4_096,
      do: :ok,
      else: {:error, {:invalid_publication, field}}
  end

  defp positive(value, _field) when is_integer(value) and value > 0, do: :ok
  defp positive(_value, field), do: {:error, {:invalid_publication, field}}

  defp recovery_action(action) when action in [:retry, :update, :discard], do: :ok

  defp recovery_action(_action),
    do: {:error, {:invalid_publication, :recovery_action}}

  @doc "Whether publication stopped at a conflict that an automatic retry cannot resolve."
  def publication_conflict?(code), do: code in @publication_conflicts

  defp publication_conflict(code) when is_atom(code) do
    code = Atom.to_string(code)

    if code in @publication_conflicts,
      do: {:ok, code},
      else: {:error, {:invalid_publication, :conflict_code}}
  end

  defp publication_conflict(_code),
    do: {:error, {:invalid_publication, :conflict_code}}

  defp utc_datetime(%DateTime{} = value) do
    case UTCDateTime.exact(value) do
      {:ok, value} -> {:ok, value}
      :error -> {:error, {:invalid_publication, :occurred_at}}
    end
  end

  defp utc_datetime(_value), do: {:error, {:invalid_publication, :occurred_at}}

  defp github_repository!(url) do
    web_host = GitHub.web_host()
    %URI{host: ^web_host, path: path} = URI.parse(url)
    [owner, repository, "pull", _number] = path |> String.trim_leading("/") |> String.split("/")
    "#{owner}/#{repository}"
  end

  # -- PubSub ------------------------------------------------------------------

  @doc """
  Subscribes the caller to publication changes: `{:publication_updated,
  publication_id}` once a code change Ryker offered is requested for review,
  reviewed, approved, published, followed up or given up, and that change has
  committed.
  """
  def subscribe_publications, do: Ryker.PubSub.subscribe(publications_topic())

  def unsubscribe_publications, do: Ryker.PubSub.unsubscribe(publications_topic())

  @doc """
  Internal — announces, after the outermost commit, that a publication, its
  follow-up or one of its lifecycle events changed. Takes the publication, or
  its id: its request is then read after the commit.
  """
  @spec broadcast_publication_updated(Publication.t() | Ecto.UUID.t()) :: :ok
  def broadcast_publication_updated(%Publication{id: id, episode_id: episode_id}) do
    Ryker.Episodes.broadcast_episode_updated(episode_id)
    Repo.after_commit(fn -> broadcast_committed_publication(id) end)
  end

  def broadcast_publication_updated(publication_id) when is_binary(publication_id) do
    Repo.after_commit(fn ->
      publication_id
      |> episode_of_publication()
      |> Ryker.Episodes.broadcast_episode_updated()

      broadcast_committed_publication(publication_id)
    end)
  end

  defp publications_topic, do: "publications"

  defp episode_of_publication(publication_id) do
    publication_id
    |> Publication.Query.by_id()
    |> Publication.Query.select_episode_ids()
    |> Repo.one()
  end

  defp broadcast_committed_publication(publication_id),
    do: Ryker.PubSub.broadcast(publications_topic(), {:publication_updated, publication_id})
end
