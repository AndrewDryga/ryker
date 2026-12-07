defmodule Ryker.Records.Findings do
  @moduledoc """
  Settles investigation findings while retaining each turn's original conclusion and citations.
  A resolution points to an evidence-backed finding in that investigation. The target keeps
  its own turn and normal recall permissions. An older bare acknowledgement has no such link.
  """
  alias Ryker.Episodes
  alias Ryker.Memories
  alias Ryker.Records
  alias Ryker.Records.Record
  alias Ryker.Repo

  def forget(id), do: change_finding(id, &dismiss/1)
  def file_on_timeline(id, actor \\ "maintenance"), do: change_finding(id, &file(&1, actor))

  def restore_to_findings(id, revision, actor),
    do: change_finding(id, &restore(&1, revision, actor))

  def unlink_related(id, revision, actor), do: change_finding(id, &unlink(&1, revision, actor))

  @doc "Retain every timeline entry and group exact copies only after both records exist."
  def group_exact_repeat(
        %Record{kind: "finding", related_finding_id: nil, payload: %{"cause_evidence" => [_ | _]}} =
          record
      ) do
    evidence = evidence_payloads(record)

    if record.payload["status"] != "checkpoint" and evidence != [] do
      candidates = Repo.all(Record.Query.repeated_findings(record))

      compare_candidates(candidates, record, evidence)
    else
      :ok
    end
  end

  def group_exact_repeat(_record), do: :ok

  defp compare_candidates(candidates, record, evidence) do
    Enum.reduce_while(candidates, :ok, fn candidate, :ok ->
      if exact_repeat?(record, candidate, evidence), do: {:halt, :ok}, else: {:cont, :ok}
    end)
  end

  defp exact_repeat?(record, candidate, evidence) do
    with true <-
           Map.delete(candidate.payload, "cause_evidence") ==
             Map.delete(record.payload, "cause_evidence"),
         true <- evidence == evidence_payloads(candidate) do
      [canonical, repeated] = Enum.sort([record.id, candidate.id])
      match?({:ok, _record}, link_related(repeated, canonical, "ryker:exact-repeat"))
    end
  end

  defp evidence_payloads(record) do
    refs = record.payload["cause_evidence"] || []

    payloads =
      record.episode_id
      |> Record.Query.current_evidence()
      |> Record.Query.by_refs(refs)
      |> Record.Query.select_payloads()
      |> Repo.all()

    if length(payloads) == length(refs), do: Enum.sort(payloads), else: []
  end

  @doc "Link a reviewed occurrence without copying any text or sources between requests."
  def link_related(id, canonical_id, actor \\ "maintenance") do
    with {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, target_id} when target_id != id <- Ecto.UUID.cast(canonical_id) do
      Repo.transaction(fn -> link_locked(id, target_id, actor) end)
    else
      _invalid -> {:error, :finding_relation_unproven}
    end
  end

  defp link_locked(id, target_id, actor) do
    lock_producing_episodes([id, target_id])

    records =
      [id, target_id]
      |> Record.Query.by_ids()
      |> Record.Query.by_kind("finding")
      |> Record.Query.ordered_by_id()
      |> Record.Query.lock_for_update()
      |> Repo.all()
      |> Map.new(&{&1.id, &1})

    case {records[id], records[target_id]} do
      {%Record{related_finding_id: ^target_id} = record, %Record{}} ->
        record

      {%Record{status: :open, related_finding_id: nil} = record,
       %Record{status: :open, related_finding_id: nil} = target} ->
        link_open(record, target, actor)

      _unavailable ->
        Repo.rollback(:finding_relation_unproven)
    end
  end

  defp link_open(record, target, actor) do
    if Repo.exists?(Record.Query.related_to(record.id)) or
         not verified_occurrence?(record, target),
       do: Repo.rollback(:finding_relation_unproven)

    linked =
      record |> Record.Changeset.link_finding(target.id, actor, Repo.now!()) |> Repo.update!()

    reviewed(linked, "group", actor, target.id)

    if linked.diagnosis_confirmed_by,
      do: Memories.Cases.refresh_after_finding_change(linked.episode_id)

    Records.broadcast_record_updated(linked)
    linked
  end

  # A model-provided source URL cannot establish a cross-request occurrence.
  @doc "Whether both findings still have current, same-scope evidence for the same occurrence."
  def verified_occurrence?(a, b) do
    producers = producers([a.id, b.id])
    scope = producers[a.id]

    not is_nil(scope) and scope == producers[b.id] and citations_current?(a) and
      citations_current?(b) and same_occurrence?(a, b, scope)
  end

  defp citations_current?(record) do
    refs = Enum.uniq(record.payload["cause_evidence"] || [])

    count =
      record.episode_id
      |> Record.Query.current_evidence()
      |> Record.Query.by_refs(refs)
      |> Repo.aggregate(:count)

    count == length(refs)
  end

  defp same_occurrence?(%{turn_id: turn} = a, %{turn_id: turn} = b, _scope) do
    not MapSet.disjoint?(
      MapSet.new(a.payload["cause_evidence"] || []),
      MapSet.new(b.payload["cause_evidence"] || [])
    )
  end

  defp same_occurrence?(a, b, %{environment: environment}) when is_binary(environment) do
    case {occurrences(a.episode_id), occurrences(b.episode_id)} do
      {[identity], [identity]} -> true
      _other -> false
    end
  end

  defp same_occurrence?(_a, _b, _scope), do: false

  defp occurrences(episode_id) do
    episode_id
    |> Episodes.CorrelationClaim.Query.by_episode_id()
    |> Repo.all()
    |> Enum.map(&{&1.scope_ref, &1.namespace, &1.occurrence_ref})
    |> Enum.uniq()
  end

  defp producers(ids), do: ids |> Record.Query.finding_producers() |> Repo.all() |> Map.new()

  @doc "Evidence-backed findings still available under the original request's producer scope."
  def explanations(record) do
    query = Record.Query.supported_explanations(record.episode_id)

    query =
      if record.resolution_finding_id,
        do: Record.Query.by_id(query, record.resolution_finding_id),
        else: query

    available = query |> Record.Query.limit_to(100) |> Repo.all()
    producers = producers([record.id | Enum.map(available, & &1.id)])

    Enum.filter(
      available,
      &(not is_nil(producers[record.id]) and producers[record.id] == producers[&1.id])
    )
  end

  def mark_explained(id, resolution_id, actor_ref) when is_binary(actor_ref) do
    change_finding(id, &resolve(&1, resolution_id, actor_ref))
  end

  defp change_finding(id, transition) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> Repo.transaction(fn -> change_locked(id, transition) end)
      :error -> {:error, :finding_not_found}
    end
  end

  # An evidence writer locks the episode before appending a correction. Serialize
  # operator review with that writer, including its check for later evidence.
  defp lock_producing_episodes(ids) do
    ids
    |> Record.Query.by_ids()
    |> Record.Query.select_episode_ids()
    |> Repo.all()
    |> Episodes.Episode.Query.by_ids()
    |> Episodes.Episode.Query.ordered_by_id()
    |> Episodes.Episode.Query.lock_for_update()
    |> Episodes.Episode.Query.select_ids()
    |> Repo.all()

    :ok
  end

  defp change_locked(id, transition) do
    lock_producing_episodes([id])

    case Repo.fetch(Record.Query.lock_for_update(Record.Query.finding(id))) do
      {:ok, %Record{status: :open} = record} ->
        changed = transition.(record)

        if changed != record do
          Memories.Cases.refresh_after_finding_change(record.episode_id)
          Records.broadcast_record_updated(changed)
        end

        changed

      {:ok, _record} ->
        Repo.rollback(:finding_settled)

      {:error, :not_found} ->
        Repo.rollback(:finding_not_found)
    end
  end

  defp dismiss(record) do
    {1, [changed]} =
      record.id
      |> Record.Query.by_id()
      |> Record.Query.transition(:dismissed)
      |> Repo.update_all([])

    changed
  end

  defp restore(%Record{finding_timeline_at: %DateTime{}} = record, revision, actor) do
    validate_revision!(record, revision)

    record
    |> Record.Changeset.restore_finding(Repo.now!())
    |> Repo.update!()
    |> reviewed("restore", actor)
  end

  defp restore(_record, _revision, _actor), do: Repo.rollback(:finding_review_stale)

  defp unlink(%Record{related_finding_id: id} = record, revision, actor) when is_binary(id) do
    validate_revision!(record, revision)

    record
    |> Record.Changeset.unlink_finding(Repo.now!())
    |> Repo.update!()
    |> reviewed("ungroup", actor, id)
  end

  defp unlink(_record, _revision, _actor), do: Repo.rollback(:finding_review_stale)

  defp validate_revision!(record, revision) do
    if DateTime.to_iso8601(record.updated_at) != revision,
      do: Repo.rollback(:finding_review_stale)
  end

  defp reviewed(record, action, actor, target_id \\ nil) do
    Repo.insert!(%Records.FindingReview{
      finding_id: record.id,
      action: action,
      actor_ref: actor,
      target_id: target_id
    })

    record
  end

  defp file(%Record{finding_timeline_at: nil} = record, actor) do
    record
    |> Record.Changeset.file_finding(actor, Repo.now!())
    |> Repo.update!()
    |> reviewed("timeline", actor)
  end

  defp file(record, _actor), do: record

  defp resolve(
         %Record{finding_timeline_at: nil, payload: %{"status" => "unexplained"}} = record,
         resolution_id,
         actor
       ) do
    with {:ok, id} when id != record.id <- Ecto.UUID.cast(resolution_id),
         {:ok, target} <- fetch_supported_cause(record.episode_id, id),
         true <- lock_resolution_evidence(target),
         scopes <- producers([id, record.id]),
         true <- not is_nil(scopes[id]) and scopes[id] == scopes[record.id] do
      record |> Record.Changeset.resolve_finding(target.id, actor, Repo.now!()) |> Repo.update!()
    else
      _invalid -> Repo.rollback(:finding_resolution_required)
    end
  end

  defp resolve(_record, _resolution_id, _actor), do: Repo.rollback(:finding_not_unexplained)

  defp lock_resolution_evidence(target) do
    refs = Enum.uniq(target.payload["cause_evidence"])

    locked =
      target.episode_id
      |> Record.Query.current_evidence()
      |> Record.Query.by_refs(refs)
      |> Record.Query.ordered_by_id()
      |> Record.Query.lock_for_share()
      |> Repo.all()

    refs != [] and length(locked) == length(refs)
  end

  defp fetch_supported_cause(episode_id, id) do
    episode_id
    |> Record.Query.supported_explanations()
    |> Record.Query.by_id(id)
    |> Record.Query.lock_for_update()
    |> Repo.fetch()
  end
end
