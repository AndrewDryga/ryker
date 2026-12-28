defmodule Ryker.Work.Session.Changeset do
  @moduledoc false
  use Ryker, :changeset
  alias Ryker.CoopFleet
  alias Ryker.Crypto
  alias Ryker.Work.{PublicationTarget, RepositoryContext, RepositorySource, Session}

  @admission_fields [
    :cleanup_status,
    :create_generation,
    :execution_kind,
    :admission_input_id,
    :external_ref,
    :generation,
    :id,
    :policy,
    :policy_digest
  ]

  @insert_fields [
    :id,
    :episode_id,
    :generation,
    :create_generation,
    :policy,
    :policy_digest,
    :authority_digest,
    :verification,
    :worker_job_document,
    :worker_job_digest,
    :repository_ref,
    :repository_context,
    :repository_source,
    :publication_target,
    :environment_ref,
    :emisar_connection_ref,
    :emisar_account_ref,
    :emisar_rpc_url,
    :external_ref,
    :workspace_task
  ]
  @insert_required [
    :id,
    :episode_id,
    :generation,
    :create_generation,
    :policy,
    :policy_digest,
    :external_ref
  ]

  @spec advance_activity_cursor(Session.t(), non_neg_integer()) :: Ecto.Changeset.t()
  def advance_activity_cursor(%Session{} = session, cursor),
    do: change(session, activity_cursor: cursor)

  @doc """
  A Work session's first row, from its identity (id, episode, generation,
  policy and digests, external ref), its authority (repository, context,
  source, environment, job, workspace task) and its Emisar pin, `emisar`, or
  nil without one.
  """
  def pin_verification(%Session{verification: nil} = session, pin) do
    change(session, verification: pin)
  end

  @spec insert(map()) :: Ecto.Changeset.t()
  def insert(attrs) do
    attrs =
      attrs
      |> Map.get(:emisar)
      |> emisar_pin()
      |> Map.merge(attrs)
      |> Map.put(:create_generation, 1)

    %Session{}
    |> cast(attrs, @insert_fields)
    |> put_change(:guidance_exposures, %{})
    |> put_change(:personalization_exposures, %{"facts" => %{}, "preferences" => %{}})
    |> validate_required(@insert_required)
    |> validate_length(:policy, min: 1, max: 1_024, count: :codepoints)
    |> validate_format(:policy_digest, Crypto.sha256_hex_pattern())
    |> validate_format(:authority_digest, Crypto.sha256_hex_pattern())
    |> validate_worker_job()
    |> validate_length(:repository_ref, min: 1, max: 1_024, count: :codepoints)
    |> validate_length(:external_ref, min: 1, max: 1_024, count: :codepoints)
    |> validate_format(:environment_ref, ~r/\A[a-z0-9][a-z0-9-]{0,63}\z/)
    |> RepositoryContext.validate()
    |> validate_repository_source()
    |> validate_publication_target()
    |> validate_emisar_pin()
    |> validate_workspace_task()
    |> unique_constraint([:episode_id, :generation])
    |> foreign_key_constraint(:episode_id)
    |> check_constraint(:policy, name: :episode_work_session_identity_valid)
    |> check_constraint(:repository_ref, name: :episode_work_session_repository_valid)
    |> check_constraint(:repository_context, name: :episode_work_session_repository_context_valid)
    |> check_constraint(:repository_source, name: :episode_work_session_repository_source_valid)
    |> check_constraint(:publication_target, name: :episode_work_session_publication_target_valid)
    |> check_constraint(:emisar_connection_ref, name: :episode_work_session_emisar_pin_valid)
    |> check_constraint(:environment_ref, name: :episode_work_session_environment_valid)
    |> check_constraint(:worker_job_document, name: :episode_work_session_worker_job_valid)
  end

  @doc """
  The authority current settings give a session no worker ever took. Its job
  is pinned again from them, so the one pinned before is dropped.
  """
  def refresh_authority(%Session{} = session, %{
        policy_digest: policy_digest,
        authority_digest: authority_digest,
        repository_context: repository_context,
        emisar: emisar
      }) do
    attrs =
      emisar
      |> emisar_pin()
      |> Map.merge(%{
        policy_digest: policy_digest,
        authority_digest: authority_digest,
        repository_context: repository_context,
        worker_job_document: nil,
        worker_job_digest: nil
      })

    session
    |> cast(
      attrs,
      [
        :policy_digest,
        :authority_digest,
        :repository_context,
        :emisar_connection_ref,
        :emisar_account_ref,
        :emisar_rpc_url,
        :worker_job_document,
        :worker_job_digest
      ]
    )
    |> validate_required([:policy_digest])
    |> validate_format(:policy_digest, Crypto.sha256_hex_pattern())
    |> validate_format(:authority_digest, Crypto.sha256_hex_pattern())
    |> validate_worker_job()
    |> RepositoryContext.validate()
    |> validate_emisar_pin()
    |> check_constraint(:repository_context, name: :episode_work_session_repository_context_valid)
    |> check_constraint(:emisar_connection_ref, name: :episode_work_session_emisar_pin_valid)
    |> check_constraint(:worker_job_document, name: :episode_work_session_worker_job_valid)
  end

  defp emisar_pin(emisar) do
    %{
      emisar_connection_ref: emisar && emisar.connection_ref,
      emisar_account_ref: emisar && emisar.account_ref,
      emisar_rpc_url: emisar && emisar.rpc_url
    }
  end

  def pin_worker_job(session, document, digest) do
    session
    |> cast(%{worker_job_document: document, worker_job_digest: digest}, [
      :worker_job_document,
      :worker_job_digest
    ])
    |> validate_required([:worker_job_document, :worker_job_digest])
    |> validate_worker_job()
    |> check_constraint(:worker_job_document, name: :episode_work_session_worker_job_valid)
  end

  defp validate_worker_job(changeset) do
    document = get_field(changeset, :worker_job_document)
    digest = get_field(changeset, :worker_job_digest)

    case {document, digest} do
      {nil, nil} ->
        changeset

      {%{} = document, digest} when is_binary(digest) ->
        case {CoopFleet.JobSpec.digest(document),
              document["job_ref"] == get_field(changeset, :external_ref)} do
          {{:ok, ^digest}, true} ->
            changeset

          _invalid ->
            add_error(changeset, :worker_job_document, "does not match its immutable digest")
        end

      _invalid ->
        add_error(changeset, :worker_job_document, "and digest must be pinned together")
    end
  end

  defp validate_emisar_pin(changeset) do
    fields = [:emisar_connection_ref, :emisar_account_ref, :emisar_rpc_url]
    values = Enum.map(fields, &get_field(changeset, &1))

    cond do
      Enum.all?(values, &is_nil/1) ->
        changeset

      Enum.all?(values, &is_binary/1) ->
        changeset
        |> validate_length(:emisar_connection_ref, min: 1, max: 64, count: :codepoints)
        |> validate_length(:emisar_account_ref, min: 1, max: 256, count: :codepoints)
        |> validate_length(:emisar_rpc_url, min: 9, max: 2_048, count: :codepoints)

      true ->
        add_error(changeset, :emisar_connection_ref, "must be pinned as one complete authority")
    end
  end

  @spec bind(Session.t(), String.t()) :: Ecto.Changeset.t()
  def bind(%Session{} = session, coop_session_id) do
    session
    |> cast(%{coop_session_id: coop_session_id}, [:coop_session_id])
    |> validate_required([:coop_session_id])
    |> validate_length(:coop_session_id, min: 1, max: 1_024, count: :codepoints)
    |> unique_constraint(:coop_session_id)
  end

  @spec bind_workspace_task(Session.t(), map()) :: Ecto.Changeset.t()
  def bind_workspace_task(%Session{} = session, workspace_task) do
    session
    |> cast(%{workspace_task: workspace_task}, [:workspace_task])
    |> validate_required([:workspace_task])
    |> validate_workspace_task()
    |> check_constraint(:workspace_task, name: :episode_work_session_workspace_task_valid)
  end

  @spec advance_create(Session.t(), pos_integer()) :: Ecto.Changeset.t()
  def advance_create(%Session{} = session, create_generation) do
    session
    |> cast(%{create_generation: create_generation}, [:create_generation])
    |> validate_required([:create_generation])
    |> check_constraint(:create_generation, name: :episode_work_session_identity_valid)
  end

  @doc "The session routing opens at `at` to decide a message at its generation of admission."
  @spec insert_admission(map(), DateTime.t()) :: Ecto.Changeset.t()
  def insert_admission(attributes, at) do
    %Session{}
    |> cast(attributes, @admission_fields)
    |> validate_required(@admission_fields -- [:admission_input_id])
    |> put_change(:inserted_at, at)
    |> put_change(:updated_at, at)
    |> unique_constraint(:external_ref, name: :episode_work_sessions_admission_external_ref_index)
    |> check_constraint(:execution_kind, name: :episode_work_session_owner_valid)
    |> check_constraint(:policy, name: :episode_work_session_identity_valid)
  end

  @doc "Its work is over at `at`, and cleanup plans what to keep."
  @spec close(Session.t(), DateTime.t()) :: Ecto.Changeset.t()
  def close(%Session{} = session, at),
    do: change(session, cleanup_status: :plan_pending, closed_at: at)

  @doc "A session the ready pool starts ahead of any message (`Ryker.Admission.ReadySessions`)."
  @spec reserve(map()) :: Ecto.Changeset.t()
  def reserve(attributes) do
    %Session{}
    |> change(attributes)
    |> check_constraint(:ready_state, name: :episode_work_session_ready_state_valid)
  end

  @doc "A Work session the ready pool starts ahead of any conversation (`Ryker.Work.ReadySessions`)."
  @spec reserve_work_ready(map()) :: Ecto.Changeset.t()
  def reserve_work_ready(attributes) do
    %Session{}
    |> change(attributes)
    |> validate_emisar_pin()
    |> RepositoryContext.validate()
    |> check_constraint(:execution_kind, name: :episode_work_session_owner_valid)
    |> check_constraint(:ready_state, name: :episode_work_session_ready_state_valid)
    |> check_constraint(:policy, name: :episode_work_session_identity_valid)
    |> check_constraint(:repository_context, name: :episode_work_session_repository_context_valid)
    |> check_constraint(:repository_source, name: :episode_work_session_repository_source_valid)
    |> check_constraint(:emisar_connection_ref, name: :episode_work_session_emisar_pin_valid)
    |> check_constraint(:environment_ref, name: :episode_work_session_environment_valid)
  end

  @doc """
  A conversation's episode takes the Work session kept ready at `at`, as its
  session `generation` (1 for its first) of its work about `repository_ref`,
  one the session mounts.
  """
  @spec claim_work_ready(
          Session.t(),
          Ecto.UUID.t(),
          String.t() | nil,
          pos_integer(),
          DateTime.t()
        ) ::
          Ecto.Changeset.t()
  def claim_work_ready(%Session{} = session, episode_id, repository_ref, generation, at) do
    session
    |> change(
      episode_id: episode_id,
      generation: generation,
      ready_state: :claimed,
      repository_ref: repository_ref,
      updated_at: at
    )
    |> RepositoryContext.validate()
    |> unique_constraint([:episode_id, :generation])
    |> foreign_key_constraint(:episode_id)
    |> check_constraint(:ready_state, name: :episode_work_session_ready_state_valid)
    |> check_constraint(:repository_context, name: :episode_work_session_repository_context_valid)
  end

  @doc "The reserved session's Coop session is open at `at`; a message may claim it."
  @spec mark_ready(Session.t(), String.t(), DateTime.t()) :: Ecto.Changeset.t()
  def mark_ready(%Session{} = session, coop_session_id, at) do
    session
    |> change(coop_session_id: coop_session_id, ready_state: :ready, updated_at: at)
    |> ready_constraints()
  end

  @doc "Coop keeps the ready session's agent running until `warm_until`."
  @spec warm(Session.t(), DateTime.t(), DateTime.t()) :: Ecto.Changeset.t()
  def warm(%Session{} = session, warm_until, at) do
    session
    |> change(warm_until: warm_until, updated_at: at)
    |> ready_constraints()
  end

  @doc "A message takes the ready session at `at`, for its generation of admission."
  @spec claim_ready(Session.t(), Ecto.UUID.t(), pos_integer(), DateTime.t()) ::
          Ecto.Changeset.t()
  def claim_ready(%Session{} = session, input_id, generation, at) do
    session
    |> change(
      admission_input_id: input_id,
      generation: generation,
      ready_state: :claimed,
      updated_at: at
    )
    |> unique_constraint([:admission_input_id, :generation],
      name: :episode_work_sessions_admission_generation_index
    )
  end

  @doc """
  No message claimed the session. Cleanup closes `coop_session_id` on its
  worker when the session became one.
  """
  @spec retire_ready(Session.t(), String.t() | nil, DateTime.t()) :: Ecto.Changeset.t()
  def retire_ready(%Session{} = session, coop_session_id, at) do
    session
    |> change(coop_session_id: coop_session_id, ready_state: :retired, updated_at: at)
    |> ready_constraints()
  end

  @doc """
  A step of the session's cleanup custody (`Ryker.Retention.Custody`). It
  is one function because every step changes cleanup fields under the same
  five checks; the custody function calling it names the step.
  """
  @spec cleanup(Session.t(), map()) :: Ecto.Changeset.t()
  def cleanup(%Session{} = session, attributes) do
    session
    |> change(attributes)
    |> check_constraint(:cleanup_status, name: :episode_work_session_cleanup_state_valid)
    |> check_constraint(:cleanup_lease_ref, name: :episode_work_session_cleanup_lease_valid)
    |> check_constraint(:discard_plan, name: :episode_work_session_discard_plan_valid)
    |> check_constraint(:discard_plan_unchanged_head,
      name: :episode_work_session_unchanged_head_valid
    )
    |> check_constraint(:cleanup_receipt, name: :episode_work_session_cleanup_receipt_valid)
    |> check_constraint(:cleanup_blocked_from, name: :episode_work_session_cleanup_blocked_valid)
  end

  defp ready_constraints(changeset) do
    changeset
    |> unique_constraint(:coop_session_id, name: :episode_work_sessions_coop_session_id_index)
    |> check_constraint(:ready_state, name: :episode_work_session_ready_state_valid)
  end

  defp validate_workspace_task(changeset) do
    validate_change(changeset, :workspace_task, fn :workspace_task, value ->
      case Ryker.CanonicalJSON.validate(value, max_bytes: 64 * 1_024) do
        :ok -> []
        {:error, _reason} -> [workspace_task: "is outside its canonical byte bound"]
      end
    end)
  end

  defp validate_publication_target(changeset) do
    validate_change(changeset, :publication_target, fn :publication_target, value ->
      case PublicationTarget.parse(value) do
        {:ok, target} ->
          publication_target_source(
            target,
            get_field(changeset, :repository_ref),
            get_field(changeset, :repository_source)
          )

        {:error, _reason} ->
          [publication_target: "is not an authorized pull request target"]
      end
    end)
  end

  defp publication_target_source(
         %{"repository_ref" => repository, "head_commit" => head},
         repository,
         %{"kind" => "commit", "sha" => head}
       ),
       do: []

  defp publication_target_source(_target, _repository, _source),
    do: [publication_target: "must match the authorized repository and source"]

  defp validate_repository_source(changeset) do
    validate_change(changeset, :repository_source, fn :repository_source, value ->
      valid? =
        not is_nil(get_field(changeset, :repository_ref)) and
          match?({:ok, ^value}, RepositorySource.parse(value))

      if valid?, do: [], else: [repository_source: "is not an authorized repository source"]
    end)
  end
end
