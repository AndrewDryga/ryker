defmodule Ryker.Work.Session do
  @moduledoc false
  use Ryker, :schema

  schema "episode_work_sessions" do
    belongs_to(:episode, Ryker.Episodes.Episode)
    belongs_to(:admission_input, Ryker.Ingress.Inbox.Entry)
    belongs_to(:learning_run, Ryker.Learning.LearningRun)
    # A session of one self-analysis turn (`Ryker.Improvement`).
    belongs_to(:improvement_run, Ryker.Improvement.AnalysisRun)
    # A session of one repository knowledge turn (`Ryker.RepositoryKnowledge`).
    belongs_to(:knowledge_run, Ryker.RepositoryKnowledge.Run)

    belongs_to(:weekly_review, Ryker.WeeklyReport.Review)

    belongs_to(:completion_review, Ryker.Work.CompletionReview.Run)

    field(:execution_kind, Ecto.Enum,
      values: [
        :work,
        :admission,
        :learning,
        :improvement,
        :knowledge,
        :completion_review,
        :weekly_review
      ],
      default: :work
    )

    field(:policy, :string)
    field(:policy_digest, :string)
    field(:authority_digest, :string)
    field(:verification, :map)
    field(:worker_job_document, Ryker.CanonicalJSON.Type)
    field(:worker_job_digest, :string)
    field(:repository_ref, :string)
    field(:repository_context, Ryker.CanonicalJSON.Type)
    field(:repository_source, Ryker.CanonicalJSON.Type)
    field(:publication_target, Ryker.CanonicalJSON.Type)
    # The environment the work ran in. History outlives the settings row, so
    # this is a recorded ref, never a foreign key.
    field(:environment_ref, :string)
    field(:emisar_connection_ref, :string)
    field(:emisar_account_ref, :string)
    field(:emisar_rpc_url, :string)
    field(:external_ref, :string)
    field(:generation, :integer, default: 1)
    field(:create_generation, :integer, default: 1)
    field(:coop_session_id, :string)
    field(:activity_cursor, :integer, default: 0)
    field(:activity_sync_pending, :boolean, default: false)
    field(:workspace_task, Ryker.CanonicalJSON.Type)
    field(:source_exposure_count, :integer)
    field(:knowledge_exposure_count, :integer)
    field(:guidance_exposures, Ryker.CanonicalJSON.Type, default: %{})

    field(:personalization_exposures, Ryker.CanonicalJSON.Type,
      default: %{"facts" => %{}, "preferences" => %{}}
    )

    # Only a routing session started ahead of time has one: `starting` while
    # Coop creates it, `ready` once open, `claimed` by exactly one message's
    # routing generation, or `retired` when it is given up unused
    # (`Ryker.Admission.ReadySessions`).
    field(:ready_state, Ecto.Enum, values: [:starting, :ready, :claimed, :retired])
    # When Coop stops the agent it started for a session kept ready: unset
    # until the pool asks, and a time already past when Coop could not start
    # it.
    field(:warm_until, :utc_datetime_usec)

    field(:cleanup_status, Ecto.Enum,
      values: [
        :active,
        :close_pending,
        :grace,
        :plan_pending,
        :discard_pending,
        :retained,
        :discarded,
        :blocked
      ],
      default: :active
    )

    field(:cleanup_attempt_count, :integer, default: 0)
    field(:cleanup_lease_ref, :string)
    field(:cleanup_lease_owner, :string)
    field(:cleanup_lease_expires_at, :utc_datetime_usec)
    field(:cleanup_next_attempt_at, :utc_datetime_usec)
    field(:cleanup_last_error_code, :string)
    field(:cleanup_last_error_detail, :string)

    field(:cleanup_blocked_from, Ecto.Enum,
      values: [:close_pending, :plan_pending, :discard_pending]
    )

    field(:close_generation, :integer, default: 1)
    field(:close_expected_revision, :integer)
    field(:closed_at, :utc_datetime_usec)
    field(:discard_after, :utc_datetime_usec)
    field(:discard_plan_generation, :integer, default: 1)
    field(:discard_plan_expected_revision, :integer)
    field(:discard_plan_accept_unmerged, :boolean, default: false)
    field(:discard_plan_accept_dirty, :boolean, default: false)
    field(:discard_plan_unchanged_head, :string)
    field(:discard_plan_operation_id, :string)
    field(:discard_plan, Ryker.CanonicalJSON.Type)
    field(:discard_plan_fingerprint, :string)
    field(:discard_generation, :integer, default: 1)
    field(:cleanup_receipt, Ryker.CanonicalJSON.Type)
    field(:cleanup_receipt_fingerprint, :string)
    field(:retained_reason, :string)
    field(:discarded_at, :utc_datetime_usec)

    timestamps()
  end

  @type t :: %__MODULE__{
          id: Ecto.UUID.t() | nil,
          episode_id: Ecto.UUID.t() | nil,
          execution_kind:
            :work
            | :admission
            | :learning
            | :improvement
            | :knowledge
            | :completion_review
            | :weekly_review,
          policy: String.t() | nil,
          policy_digest: String.t() | nil,
          authority_digest: String.t() | nil,
          verification: map() | nil,
          worker_job_document: map() | nil,
          worker_job_digest: String.t() | nil,
          repository_ref: String.t() | nil,
          repository_context: map() | nil,
          repository_source: map() | nil,
          environment_ref: String.t() | nil,
          emisar_connection_ref: String.t() | nil,
          emisar_account_ref: String.t() | nil,
          emisar_rpc_url: String.t() | nil,
          external_ref: String.t() | nil,
          generation: pos_integer(),
          create_generation: pos_integer(),
          coop_session_id: String.t() | nil,
          activity_cursor: non_neg_integer(),
          activity_sync_pending: boolean(),
          workspace_task: map() | nil,
          source_exposure_count: non_neg_integer() | nil,
          knowledge_exposure_count: non_neg_integer() | nil,
          guidance_exposures: map() | nil,
          personalization_exposures: map() | nil,
          ready_state: :starting | :ready | :claimed | :retired | nil,
          warm_until: DateTime.t() | nil,
          cleanup_status:
            :active
            | :close_pending
            | :grace
            | :plan_pending
            | :discard_pending
            | :retained
            | :discarded
            | :blocked,
          cleanup_attempt_count: non_neg_integer(),
          cleanup_lease_ref: String.t() | nil,
          cleanup_lease_owner: String.t() | nil,
          cleanup_lease_expires_at: DateTime.t() | nil,
          cleanup_next_attempt_at: DateTime.t() | nil,
          cleanup_last_error_code: String.t() | nil,
          cleanup_last_error_detail: String.t() | nil,
          cleanup_blocked_from: :close_pending | :plan_pending | :discard_pending | nil,
          close_generation: pos_integer(),
          close_expected_revision: pos_integer() | nil,
          closed_at: DateTime.t() | nil,
          discard_after: DateTime.t() | nil,
          discard_plan_generation: pos_integer(),
          discard_plan_expected_revision: pos_integer() | nil,
          discard_plan_accept_unmerged: boolean(),
          discard_plan_accept_dirty: boolean(),
          discard_plan_unchanged_head: String.t() | nil,
          discard_plan_operation_id: String.t() | nil,
          discard_plan: map() | nil,
          discard_plan_fingerprint: String.t() | nil,
          discard_generation: pos_integer(),
          cleanup_receipt: map() | nil,
          cleanup_receipt_fingerprint: String.t() | nil,
          retained_reason: String.t() | nil,
          discarded_at: DateTime.t() | nil
        }

  @doc "The stable task identity presented to Coop across replacement generations."
  @spec coop_task_ref(t()) :: String.t() | nil
  def coop_task_ref(%__MODULE__{workspace_task: %{"offer_ref" => offer_ref}})
      when is_binary(offer_ref) and byte_size(offer_ref) in 1..1_024,
      do: offer_ref

  def coop_task_ref(%__MODULE__{external_ref: external_ref}), do: external_ref

  @doc "A retired routing pool session that never had a request or workspace."
  def unused_admission_pool?(%__MODULE__{
        execution_kind: :admission,
        ready_state: :retired,
        admission_input_id: nil,
        episode_id: nil,
        repository_ref: nil,
        workspace_task: nil
      }),
      do: true

  def unused_admission_pool?(_session), do: false

  @doc "Whether two retained session rows name the same episode's native transcript."
  def same_identity?(%__MODULE__{id: id, episode_id: episode_id}, %__MODULE__{
        id: id,
        episode_id: episode_id
      })
      when is_binary(id) and is_binary(episode_id),
      do: true

  def same_identity?(_producer, _receiver), do: false
end
