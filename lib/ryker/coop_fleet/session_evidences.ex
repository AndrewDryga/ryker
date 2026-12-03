defmodule Ryker.CoopFleet.SessionEvidences do
  @moduledoc """
  Durable custody for worker-exported session evidence.

  A worker keeps no task or network transition ledger, so what it can honestly
  offer is the session as it stands right now. Ryker records a series of
  those snapshots, keyed on the capture's content rather than its clock: a poll
  that found nothing changed advances the times on the state already recorded,
  and only a genuinely different session records a new row.

  That is also the idempotency rule. A redelivered command, a retried capture
  and two concurrent captures of the same state all converge on one row; the
  unique index is the arbiter, not a read-then-write in application code.
  """
  alias Ecto.Changeset
  alias Ryker.CanonicalJSON
  alias Ryker.CoopFleet.SessionEvidence
  alias Ryker.CoopFleet.SessionEvidenceDocument, as: Document
  alias Ryker.Repo
  alias Ryker.UTCDateTime
  alias Ryker.Work

  @doc """
  Records one validated export against its exact session, worker and placement.

  Returns `{:ok, %{evidence: row, recorded: :inserted | :unchanged}}`. `:unchanged`
  means this exact state was already recorded -- the capture still counts and its
  time still advances, but no new snapshot is invented.
  """
  @spec record(Ecto.UUID.t(), map(), keyword()) ::
          {:ok, %{evidence: SessionEvidence.t(), recorded: :inserted | :unchanged}}
          | {:error, term()}
  def record(session_id, document, options \\ [])

  def record(session_id, %{} = document, options) when is_binary(session_id) do
    with {:ok, evidence} <- Document.validate(document),
         {:ok, worker_id} <- worker_id(options),
         {:ok, generation} <- placement_generation(options) do
      Repo.transaction(fn ->
        unwrap!(insert_locked(session_id, evidence, worker_id, generation))
      end)
    end
  end

  def record(_session_id, _document, _options),
    do: {:error, {:invalid_coop_session_evidence, :document}}

  @doc """
  The latest capture per session for one episode, newest last.

  A card reads the newest state; the earlier rows stay available for the history
  behind it. An episode with no capture returns an empty list, which the caller
  must render as "not recorded" -- never as a session with no network.
  """
  @spec latest_for_episode(Ecto.UUID.t()) :: [SessionEvidence.t()]
  def latest_for_episode(episode_id) when is_binary(episode_id),
    do: Repo.all(SessionEvidence.Query.latest_for_episode(episode_id))

  def latest_for_episode(_episode_id), do: []

  @doc "The decoded document of one recorded capture."
  @spec document(SessionEvidence.t()) :: {:ok, map()} | {:error, term()}
  def document(%SessionEvidence{document: document}), do: Document.decode(document)

  defp unwrap!({:ok, result}), do: result
  defp unwrap!({:error, reason}), do: Repo.rollback(reason)

  defp insert_locked(session_id, evidence, worker_id, generation) do
    case Repo.fetch(Work.Session.Query.by_id(session_id)) do
      {:error, :not_found} ->
        {:error, :work_session_not_found}

      {:ok, %Work.Session{coop_session_id: remote} = session} when remote != nil ->
        if remote == evidence["session_id"] do
          upsert(session, evidence, worker_id, generation)
        else
          {:error, {:coop_session_evidence_session_conflict, evidence["session_id"]}}
        end

      {:ok, %Work.Session{}} ->
        # An unbound local session has no remote identity to check the export
        # against, and binding it from the export would let a worker name the
        # session it is reporting on.
        {:error, {:coop_session_evidence_session_conflict, evidence["session_id"]}}
    end
  end

  defp upsert(session, evidence, worker_id, generation) do
    fingerprint = Document.content_fingerprint(evidence)
    captured_at = captured_at(evidence)

    attributes = %{
      id: Repo.generate_id(),
      session_id: session.id,
      episode_id: session.episode_id,
      coop_session_id: evidence["session_id"],
      worker_id: worker_id,
      placement_generation: generation,
      evidence_version: evidence["version"],
      content_fingerprint: fingerprint,
      document: CanonicalJSON.encode!(evidence),
      session_revision: evidence["revision"],
      session_state: evidence["state"],
      network_mode: evidence["network"]["mode"],
      task_status: evidence["task"]["status"],
      first_captured_at: captured_at,
      last_captured_at: captured_at,
      capture_count: 1
    }

    attributes
    |> SessionEvidence.Changeset.insert()
    |> Repo.insert(
      conflict_target: [:session_id, :content_fingerprint],
      on_conflict: SessionEvidence.Query.observe_again(),
      returning: true
    )
    |> case do
      {:ok, %SessionEvidence{capture_count: 1} = stored} ->
        {:ok, %{evidence: stored, recorded: :inserted}}

      {:ok, stored} ->
        {:ok, %{evidence: stored, recorded: :unchanged}}

      {:error, %Changeset{errors: errors}} ->
        {:error, {:coop_session_evidence_store, errors}}
    end
  end

  defp captured_at(evidence) do
    {:ok, captured_at} = UTCDateTime.parse(evidence["captured_at"])
    captured_at
  end

  defp worker_id(options) do
    case Keyword.get(options, :worker_id) do
      value when is_binary(value) and byte_size(value) in 1..256 -> {:ok, value}
      _invalid -> {:error, {:invalid_coop_session_evidence, :worker_id}}
    end
  end

  defp placement_generation(options) do
    case Keyword.get(options, :placement_generation) do
      value when is_integer(value) and value > 0 -> {:ok, value}
      _invalid -> {:error, {:invalid_coop_session_evidence, :placement_generation}}
    end
  end
end
