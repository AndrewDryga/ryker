defmodule Ryker.Work.Custody.Sessions do
  @moduledoc """
  Episode pinning and the Coop session generations under an episode.

  Pinning freezes the trusted policy and repository authority before any worker
  can claim the episode. A session binds to exactly one remote Coop session;
  when that remote session is exhausted, lost, or cleaned up, the next
  generation copies the pinned authority verbatim rather than resolving it again.
  """
  import Ryker.Work.Custody.Locks
  alias Ryker.CoopFleet
  alias Ryker.Emisar
  alias Ryker.Episodes
  alias Ryker.Repo
  alias Ryker.Work.Custody
  alias Ryker.Work.Custody.{Delivery, Turns}
  alias Ryker.Work.{OperationKeys, ReadySessions, RepositoryContext, RepositorySource, Session}
  alias Ryker.Work.Turn

  @pin_options [
    :authority_digest,
    :environment_ref,
    :ready,
    :verification,
    :repository_context,
    :repository_ref,
    :publication_target,
    :repository_source
  ]

  @doc """
  Pins an episode's first session with the environment it runs in.

  The session records the environment; the Emisar account is resolved from
  that environment once, here, and every later generation copies the pin.
  `options` name what else the session holds, each absent unless given:
  `authority_digest`, `repository_ref` with its `repository_context` and
  `repository_source`, and `environment_ref`. An eight-place ladder of
  arities stood here, one a value longer each (2026-10-04 review).

  `ready: true`, given only for a new conversation, lets the episode take a
  Work session kept ready for exactly this pin as its first session
  (`Ryker.Work.ReadySessions`) instead of creating one.
  """
  @spec pin_episode_in_transaction(Ecto.UUID.t(), String.t(), String.t(), keyword()) ::
          {:ok, Session.t()} | {:error, term()}
  def pin_episode_in_transaction(episode_id, policy, policy_digest, options \\ []) do
    options = Keyword.validate!(options, @pin_options)
    authority_digest = options[:authority_digest]
    environment_ref = options[:environment_ref]
    repository_context = options[:repository_context]
    repository_ref = options[:repository_ref]

    with :ok <- transaction_open(),
         {:ok, episode_id} <- uuid(episode_id, :episode_id),
         :ok <- reference(policy, :policy),
         :ok <- sha256(policy_digest, :policy_digest),
         :ok <- optional_sha256(authority_digest, :authority_digest),
         :ok <- optional_reference(repository_ref, :repository_ref),
         :ok <- repository_context(repository_context, repository_ref),
         {:ok, repository_source} <-
           repository_source(options[:repository_source], repository_ref),
         :ok <- environment_ref(environment_ref) do
      {:ok,
       pin_episode_locked(episode_id, %{
         authority_digest: authority_digest,
         environment_ref: environment_ref,
         policy: policy,
         policy_digest: policy_digest,
         ready: options[:ready] == true,
         verification: options[:verification],
         repository_context: repository_context,
         repository_ref: repository_ref,
         repository_source: repository_source,
         publication_target: options[:publication_target]
       })}
    end
  end

  @doc """
  Pins a task's episode as `pin_episode_in_transaction/4` does, in
  `repository_ref`, and binds the session to `workspace_task`, or to none for
  a task that only reads. `options` are `repository_context`,
  `repository_source` and `environment_ref`.
  """
  @spec pin_task_episode_in_transaction(
          Ecto.UUID.t(),
          String.t(),
          String.t(),
          String.t(),
          map() | nil,
          keyword()
        ) :: {:ok, Session.t()} | {:error, term()}
  def pin_task_episode_in_transaction(
        episode_id,
        policy,
        policy_digest,
        repository_ref,
        workspace_task,
        options \\ []
      ) do
    options =
      options
      |> Keyword.validate!([
        :environment_ref,
        :repository_context,
        :repository_source,
        :publication_target
      ])
      |> Keyword.put(:repository_ref, repository_ref)

    with {:ok, session} <-
           pin_episode_in_transaction(episode_id, policy, policy_digest, options) do
      case session.workspace_task do
        ^workspace_task ->
          {:ok, session}

        nil ->
          session
          |> Session.Changeset.bind_workspace_task(workspace_task)
          |> Repo.update()
          |> persistence_result(:work_session_workspace_task)

        _different ->
          {:error, :work_session_workspace_task_conflict}
      end
    end
  end

  @spec bind_session(
          Ecto.UUID.t(),
          String.t(),
          String.t(),
          pos_integer(),
          pos_integer(),
          String.t()
        ) ::
          {:ok, Session.t()} | {:error, term()}
  def bind_session(
        episode_id,
        turn_ref,
        lease_ref,
        generation,
        create_generation,
        coop_session_id
      ) do
    with {:ok, episode_id} <- uuid(episode_id, :episode_id),
         :ok <- reference(turn_ref, :turn_ref),
         :ok <- reference(lease_ref, :lease_ref),
         :ok <- positive_integer(generation, :session_generation),
         :ok <- positive_integer(create_generation, :create_generation),
         :ok <- reference(coop_session_id, :coop_session_id) do
      Repo.transaction(fn ->
        bind_session_locked(
          episode_id,
          turn_ref,
          lease_ref,
          generation,
          create_generation,
          coop_session_id
        )
      end)
    end
  end

  @doc false
  @spec advance_session_create(Ecto.UUID.t(), String.t(), String.t(), pos_integer()) ::
          {:ok, Session.t()} | {:error, term()}
  def advance_session_create(episode_id, turn_ref, lease_ref, expected_generation) do
    with {:ok, episode_id} <- uuid(episode_id, :episode_id),
         :ok <- reference(turn_ref, :turn_ref),
         :ok <- reference(lease_ref, :lease_ref),
         :ok <- positive_integer(expected_generation, :create_generation) do
      Repo.transaction(fn ->
        advance_session_create_locked(episode_id, turn_ref, lease_ref, expected_generation)
      end)
    end
  end

  @doc false
  @spec release_session_create(Ecto.UUID.t(), String.t(), String.t(), String.t()) ::
          {:ok, Turn.t()} | {:error, term()}
  def release_session_create(episode_id, turn_ref, lease_ref, operation_key) do
    with {:ok, episode_id} <- uuid(episode_id, :episode_id),
         :ok <- reference(turn_ref, :turn_ref),
         :ok <- reference(lease_ref, :lease_ref),
         :ok <- reference(operation_key, :operation_key) do
      Repo.transaction(fn ->
        {_session, turn} = leased!(episode_id, turn_ref, lease_ref)
        Turns.clear_remote_operation!(turn, :create_session, operation_key)
      end)
    end
  end

  @doc false
  @spec rotate_session(Ecto.UUID.t(), String.t(), String.t(), pos_integer()) ::
          {:ok, %{session: Session.t(), turn: Turn.t()}} | {:error, term()}
  def rotate_session(episode_id, turn_ref, lease_ref, expected_generation) do
    with {:ok, episode_id} <- uuid(episode_id, :episode_id),
         :ok <- reference(turn_ref, :turn_ref),
         :ok <- reference(lease_ref, :lease_ref),
         :ok <- positive_integer(expected_generation, :session_generation) do
      Repo.transaction(fn ->
        rotate_session_locked(episode_id, turn_ref, lease_ref, expected_generation)
      end)
    end
  end

  @doc false
  @spec replace_session_after_placement_loss(
          Ecto.UUID.t(),
          String.t(),
          String.t(),
          pos_integer()
        ) :: {:ok, %{session: Session.t(), turn: Turn.t()}} | {:error, term()}
  def replace_session_after_placement_loss(
        episode_id,
        turn_ref,
        lease_ref,
        expected_generation
      ) do
    with {:ok, episode_id} <- uuid(episode_id, :episode_id),
         :ok <- reference(turn_ref, :turn_ref),
         :ok <- reference(lease_ref, :lease_ref),
         :ok <- positive_integer(expected_generation, :session_generation) do
      Repo.transaction(fn ->
        rotate_session_locked(
          episode_id,
          turn_ref,
          lease_ref,
          expected_generation,
          :placement_lost
        )
      end)
    end
  end

  defp pin_episode_locked(episode_id, authority) do
    locked =
      episode_id |> Episodes.Episode.Query.by_id() |> Episodes.Episode.Query.lock_for_update()

    case Repo.fetch(locked) do
      {:error, :not_found} -> Repo.rollback(:episode_not_found)
      {:ok, %Episodes.Episode{} = episode} -> pin_session_locked(episode, authority)
    end
  end

  defp pin_session_locked(episode, authority) do
    case fetch_and_lock_latest_session(episode.id) do
      {:error, :not_found} ->
        emisar = emisar_pin(authority.environment_ref)

        case claim_ready(episode, authority, emisar) do
          {:ok, session} -> pin_verification!(session, authority.verification)
          :none -> insert_first_session!(episode, authority, emisar)
        end

      {:ok, %Session{cleanup_status: :active} = session} ->
        session

      {:ok,
       %Session{
         cleanup_status: :grace,
         cleanup_lease_ref: nil,
         closed_at: nil,
         discard_after: %DateTime{}
       } = session} ->
        reuse_or_replace_grace(episode, session)

      {:ok, %Session{} = session} ->
        successor_or_rollback(episode, session)
    end
  end

  defp pin_verification!(session, nil), do: session

  defp pin_verification!(session, pin) do
    session
    |> Session.Changeset.pin_verification(pin)
    |> Repo.update()
    |> unwrap_or_rollback(:work_session)
  end

  defp claim_ready(
         %Episodes.Episode{execution_mode: :live} = episode,
         %{ready: true} = authority,
         emisar
       ) do
    if ReadySessions.pooled_source?(authority.repository_source) do
      ReadySessions.claim_in_transaction(
        episode.id,
        ReadySessions.pin(authority, emisar),
        authority.repository_ref
      )
    else
      :none
    end
  end

  defp claim_ready(_episode, _authority, _emisar), do: :none

  defp insert_first_session!(episode, authority, emisar) do
    session_id = Repo.generate_id()

    Session.Changeset.insert(%{
      id: session_id,
      episode_id: episode.id,
      generation: 1,
      policy: authority.policy,
      policy_digest: authority.policy_digest,
      repository_ref: authority.repository_ref,
      external_ref: session_external_ref(episode.id, 1),
      authority_digest: authority.authority_digest,
      verification: Map.get(authority, :verification),
      environment_ref: authority.environment_ref,
      repository_context: authority.repository_context,
      repository_source: authority.repository_source,
      publication_target: Map.get(authority, :publication_target),
      emisar: emisar,
      workspace_task: nil
    })
    |> Repo.insert()
    |> unwrap_or_rollback(:work_session)
  end

  defp reuse_or_replace_grace(episode, session) do
    if reusable_grace?(session),
      do: reactivate_grace!(session),
      else: successor_or_rollback(episode, session)
  end

  # A conversation picked up again after its session closed takes a session kept ready for the
  # same pin, as a new conversation does, before Coop is asked to create one
  # (`ReadySessions.claim_successor_in_transaction/2`).
  defp successor(_episode, %Session{retained_reason: "quarantine_recovery_pending"}),
    do: {:error, :quarantine_recovery_pending}

  defp successor(episode, session) do
    case claim_ready_successor(episode, session) do
      {:ok, claimed} -> {:ok, claimed}
      :none -> insert_session(episode.id, session.generation + 1, session_authority(session))
    end
  end

  defp successor_or_rollback(episode, session) do
    case successor(episode, session) do
      {:ok, next} -> next
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp claim_ready_successor(
         %Episodes.Episode{execution_mode: :live, key: "ingress-input:" <> _input} = episode,
         session
       ) do
    case ReadySessions.claim_successor_in_transaction(episode.id, session) do
      {:ok, claimed} -> {:ok, pin_verification!(claimed, session.verification)}
      :none -> :none
    end
  end

  defp claim_ready_successor(_episode, _session), do: :none

  @doc false
  def current_session(episode) do
    case fetch_and_lock_latest_session(episode.id) do
      {:error, :not_found} ->
        {:error, :work_policy_not_pinned}

      {:ok, %Session{cleanup_status: :active} = session} ->
        {:ok, session}

      {:ok,
       %Session{
         cleanup_status: :grace,
         cleanup_lease_ref: nil,
         closed_at: nil,
         discard_after: %DateTime{}
       } = session} ->
        if reusable_grace?(session),
          do: {:ok, reactivate_grace!(session)},
          else: successor(episode, session)

      {:ok, %Session{} = session} ->
        successor(episode, session)
    end
  end

  defp fetch_and_lock_latest_session(episode_id) do
    episode_id
    |> Session.Query.latest_of_episode()
    |> Session.Query.lock_for_update()
    |> Repo.fetch()
  end

  defp reusable_grace?(%Session{
         cleanup_status: :grace,
         cleanup_lease_ref: nil,
         closed_at: nil,
         discard_after: %DateTime{} = discard_after
       }) do
    DateTime.compare(discard_after, Repo.now!()) == :gt
  end

  defp reusable_grace?(_session), do: false

  defp reactivate_grace!(session) do
    session
    |> Ecto.Changeset.change(%{
      cleanup_attempt_count: 0,
      cleanup_last_error_code: nil,
      cleanup_last_error_detail: nil,
      cleanup_next_attempt_at: nil,
      cleanup_status: :active,
      discard_after: nil
    })
    |> Repo.update!()
    |> tap(&Custody.broadcast_session_updated/1)
  end

  @doc false
  def ensure_session_and_turn(%Episodes.Episode{owner_kind: :turn} = episode) do
    case fetch_turn_identity(episode.id, episode.owner_ref) do
      {:error, :work_turn_not_found} ->
        with {:ok, session} <- current_session(episode),
             {:ok, session} <- isolate_transferred_owner(episode, session),
             {:ok, session} <- investigation_session(episode, session),
             {:ok, turn} <- insert_turn(episode, session) do
          {:ok, session, turn}
        end

      {:ok, identity} ->
        with {:ok, session} <- fetch_and_lock_session(episode.id, identity.session_id),
             {:ok, turn} <- fetch_and_lock_turn(episode.id, episode.owner_ref) do
          {:ok, session, turn}
        end
    end
  end

  def ensure_session_and_turn(%Episodes.Episode{owner_kind: :delivery} = episode) do
    delivery = episode |> Turn.Query.current() |> Turn.Query.select_identity()

    with {:ok, identity} <- Repo.fetch(delivery),
         {:ok, session} <- fetch_and_lock_session(episode.id, identity.session_id),
         {:ok, turn} <- fetch_and_lock_turn(episode.id, identity.turn_ref) do
      {:ok, session, turn}
    else
      {:error, :not_found} -> {:error, :work_delivery_turn_not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc false
  def insert_turn(episode, session) do
    Repo.generate_id()
    |> Turn.Changeset.insert(episode.id, session.id, episode.owner_ref)
    |> Repo.insert()
    |> persistence_result(:work_turn)
  end

  @doc """
  Stops an episode's owner turn for a person when no claim of it can ever
  succeed. A claim that failed before it made the turn left nothing to wait
  on, so the turn is made here, on the episode's latest session.
  """
  @spec block_unrunnable_owner(Ecto.UUID.t(), String.t(), String.t()) ::
          {:ok, Turn.t() | nil} | {:error, term()}
  def block_unrunnable_owner(episode_id, code, detail) do
    Repo.transaction(fn ->
      with {:ok, %Episodes.Episode{owner_kind: :turn} = found} <-
             Repo.fetch(Episodes.Episode.Query.by_id(episode_id)),
           {:ok, episode} <- fetch_and_lock_episode_owner(episode_id, :turn, found.owner_ref),
           {:ok, session} <- fetch_and_lock_latest_session(episode_id),
           {:ok, turn} <- owner_turn(episode, session) do
        block_owner_turn(episode, turn, code, detail)
      else
        {:ok, %Episodes.Episode{}} -> nil
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp owner_turn(episode, session) do
    with {:error, :work_turn_not_found} <- fetch_and_lock_turn(episode.id, episode.owner_ref),
         do: insert_turn(episode, session)
  end

  defp block_owner_turn(episode, %Turn{status: :pending} = turn, code, detail) do
    changeset =
      Turn.Changeset.block(turn, %{
        last_error_code: code,
        last_error_detail: detail,
        lease_expires_at: nil,
        lease_owner: nil,
        lease_ref: nil,
        next_attempt_at: nil,
        status: :blocked
      })

    case persist_update(changeset, :work_unrunnable_turn) do
      {:ok, blocked} ->
        Delivery.notify_blocked_request(episode, blocked)
        blocked

      {:error, reason} ->
        Repo.rollback(reason)
    end
  end

  defp block_owner_turn(_episode, %Turn{} = turn, _code, _detail), do: turn

  # A new human request or escalation gets a fresh full briefing. A worker
  # job binds a specific policy, so it cannot follow the policy change.
  defp investigation_session(episode, %Session{verification: %{} = pin} = session) do
    if Ryker.Work.Verification.continue?(episode, pin) do
      {:ok, session}
    else
      original = %{
        session_authority(session)
        | policy: pin["policy"],
          policy_digest: pin["policy_digest"],
          verification: nil,
          worker_job_document: nil,
          worker_job_digest: nil
      }

      insert_session(episode.id, session.generation + 1, original)
    end
  end

  defp investigation_session(_episode, session), do: {:ok, session}

  defp isolate_transferred_owner(episode, session) do
    stale_turns =
      episode
      |> Turn.Query.left_by_transfer(session.id)
      |> Turn.Query.lock_for_update()
      |> Repo.all()

    case stale_turns do
      [] ->
        {:ok, session}

      turns ->
        case block_transferred_turns(turns) do
          :ok ->
            insert_session(episode.id, session.generation + 1, session_authority(session))

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  defp block_transferred_turns(turns) do
    Enum.reduce_while(turns, :ok, fn
      %Turn{status: :blocked}, :ok ->
        {:cont, :ok}

      %Turn{} = turn, :ok ->
        changeset =
          Turn.Changeset.block(turn, %{
            last_error_code: "owner_transferred",
            last_error_detail:
              "The episode moved to another logical turn before this work settled.",
            lease_expires_at: nil,
            lease_owner: nil,
            lease_ref: nil,
            next_attempt_at: nil,
            status: :blocked
          })

        case persist_update(changeset, :work_transferred_turn) do
          {:ok, _turn} -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, reason}}
        end
    end)
  end

  # Replacement generations copy the predecessor's authority verbatim, including
  # an absent selector. A rotation is the same custody, never a new resolution.
  @doc false
  def session_authority(%Session{} = session) do
    %{
      authority_digest: session.authority_digest,
      verification: session.verification,
      worker_job_document: session.worker_job_document,
      worker_job_digest: session.worker_job_digest,
      environment_ref: session.environment_ref,
      policy: session.policy,
      policy_digest: session.policy_digest,
      repository_context: session.repository_context,
      repository_ref: session.repository_ref,
      repository_source: session.repository_source,
      publication_target: session.publication_target,
      emisar: %{
        connection_ref: session.emisar_connection_ref,
        account_ref: session.emisar_account_ref,
        rpc_url: session.emisar_rpc_url
      },
      workspace_task: session.workspace_task
    }
  end

  @doc false
  def insert_session(episode_id, generation, authority) do
    session_id = Repo.generate_id()
    external_ref = session_external_ref(episode_id, generation)

    # A replacement gets a new request identity, not newly resolved authority,
    # except that it gives up companion repositories Ryker no longer has: none
    # could ever be fetched again (2026-09-28). Rebinding verifies the frozen
    # digest; the companions are narrowed on the job that will run.
    with {:ok, job, job_digest} <-
           CoopFleet.JobSpec.rebind(
             Map.get(authority, :worker_job_document),
             Map.get(authority, :worker_job_digest),
             external_ref
           ),
         rebound =
           Map.merge(authority, %{worker_job_document: job, worker_job_digest: job_digest}),
         {:ok, authority} <- CoopFleet.JobAuthority.without_removed_repositories(rebound) do
      job = authority.worker_job_document
      job_digest = authority.worker_job_digest

      Session.Changeset.insert(%{
        id: session_id,
        episode_id: episode_id,
        generation: generation,
        policy: authority.policy,
        policy_digest: authority.policy_digest,
        repository_ref: authority.repository_ref,
        external_ref: external_ref,
        authority_digest: authority.authority_digest,
        verification: Map.get(authority, :verification),
        worker_job_document: job,
        worker_job_digest: job_digest,
        environment_ref: authority.environment_ref,
        repository_context: authority.repository_context,
        repository_source: authority.repository_source,
        publication_target: Map.get(authority, :publication_target),
        emisar: present_emisar(authority.emisar),
        workspace_task: authority.workspace_task
      })
      |> Repo.insert()
      |> persistence_result(:work_session)
    end
  end

  # The account belongs to the environment the session runs in; work outside
  # an environment, or in one without an open account, pins none.
  defp emisar_pin(nil), do: nil

  defp emisar_pin(environment_ref) do
    with {:ok, settings} <- Ryker.Settings.fetch(),
         {:ok, pin} <- Emisar.Connections.resolve(settings, environment_ref) do
      pin
    else
      _unconfigured -> nil
    end
  end

  defp present_emisar(%{connection_ref: ref, account_ref: account, rpc_url: url})
       when is_binary(ref) and is_binary(account) and is_binary(url),
       do: %{connection_ref: ref, account_ref: account, rpc_url: url}

  defp present_emisar(_pin), do: nil

  defp bind_session_locked(
         episode_id,
         turn_ref,
         lease_ref,
         generation,
         create_generation,
         coop_session_id
       ) do
    {session, turn} = leased!(episode_id, turn_ref, lease_ref)

    _turn =
      Turns.clear_remote_operation!(turn, :create_session, OperationKeys.create(session))

    cond do
      session.generation != generation ->
        Repo.rollback({:work_session_generation_conflict, session.generation})

      session.create_generation != create_generation ->
        Repo.rollback({:work_session_create_generation_conflict, session.create_generation})

      session.coop_session_id == nil ->
        session
        |> Session.Changeset.bind(coop_session_id)
        |> Repo.update()
        |> unwrap_or_rollback(:work_session_binding)

      session.coop_session_id == coop_session_id ->
        session

      true ->
        Repo.rollback({:work_session_conflict, session.coop_session_id})
    end
  end

  defp advance_session_create_locked(episode_id, turn_ref, lease_ref, expected_generation) do
    {session, turn} = leased!(episode_id, turn_ref, lease_ref)

    cond do
      session.coop_session_id != nil ->
        Repo.rollback(:work_session_already_bound)

      session.create_generation != expected_generation ->
        Repo.rollback({:work_session_create_generation_conflict, session.create_generation})

      true ->
        _turn =
          Turns.clear_remote_operation!(turn, :create_session, OperationKeys.create(session))

        session
        |> Session.Changeset.advance_create(session.create_generation + 1)
        |> Repo.update()
        |> unwrap_or_rollback(:work_session_create_generation)
    end
  end

  defp rotate_session_locked(episode_id, turn_ref, lease_ref, expected_generation) do
    rotate_session_locked(
      episode_id,
      turn_ref,
      lease_ref,
      expected_generation,
      :remote_terminal
    )
  end

  defp rotate_session_locked(
         episode_id,
         turn_ref,
         lease_ref,
         expected_generation,
         reason
       ) do
    {session, turn} = leased!(episode_id, turn_ref, lease_ref)

    cond do
      session.generation != expected_generation ->
        Repo.rollback({:work_session_generation_conflict, session.generation})

      session.coop_session_id == nil and reason != :placement_lost ->
        Repo.rollback(:work_session_not_bound)

      turn.coop_turn_id != nil ->
        Repo.rollback(:work_turn_already_bound)

      turn.remote_operation_kind != nil ->
        Repo.rollback(:work_remote_operation_in_flight)

      # A briefing frozen for the old session, which Coop never had, is built
      # again for the new one; refusing it stopped the request for a person
      # (2026-10-04 review).
      true ->
        with {:ok, replacement} <-
               insert_session(
                 session.episode_id,
                 session.generation + 1,
                 session_authority(session)
               ),
             {:ok, turn} <- persist_update(Turn.Changeset.thaw(turn), :work_submission),
             {:ok, turn} <-
               persist_update(
                 Turn.Changeset.rebind_session(turn, replacement.id),
                 :work_turn_session
               ) do
          %{session: replacement, turn: turn}
        else
          {:error, reason} -> Repo.rollback(reason)
        end
    end
  end

  defp session_external_ref(episode_id, generation),
    do: "ryker-work:#{episode_id}:session:#{generation}"

  defp environment_ref(nil), do: :ok

  defp environment_ref(value) do
    if is_binary(value) and Regex.match?(~r/\A[a-z0-9][a-z0-9-]{0,63}\z/, value),
      do: :ok,
      else: {:error, {:invalid_work_custody, :environment_ref}}
  end

  defp repository_context(value, repository_ref) do
    case RepositoryContext.restore(value, repository_ref) do
      {:ok, _context} -> :ok
      {:error, :invalid} -> {:error, {:invalid_work_custody, :repository_context}}
    end
  end

  # Repository-backed work always carries a source; the host supplies `default`
  # when nobody chose. Workspace-free work never carries one.
  defp repository_source(nil, nil), do: {:ok, nil}
  defp repository_source(nil, _repository_ref), do: {:ok, RepositorySource.default()}

  defp repository_source(_value, nil),
    do: {:error, {:invalid_work_custody, :repository_source}}

  defp repository_source(value, _repository_ref) do
    case RepositorySource.parse(value) do
      {:ok, source} -> {:ok, source}
      {:error, _reason} -> {:error, {:invalid_work_custody, :repository_source}}
    end
  end
end
