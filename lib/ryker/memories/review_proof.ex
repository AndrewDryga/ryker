defmodule Ryker.Memories.ReviewProof do
  @moduledoc "What exactly was reviewed, including custody and evidence that can change without changing the finding."
  alias Ryker.{CanonicalJSON, Crypto, Episodes, Repo}
  alias Ryker.Knowledge
  alias Ryker.Learning
  alias Ryker.Memories.ReviewProof.Query
  alias Ryker.Records

  def fetch(operation, lock) do
    {:ok, capture(operation, lock)}
  catch
    {__MODULE__, reason} -> {:error, reason}
  end

  def capture!(operation, lock) do
    case fetch(operation, lock) do
      {:ok, proof} -> proof
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp capture(%{action: "topic_to_history", id: id}, lock) do
    {head, xid} = one!(Query.topic(id), lock, :update)
    {rev, rx, native} = one!(Query.revision(id), lock, :share)

    require_proof!(
      is_nil(head.forgotten_at) and head.version == rev.version and head.state == rev.state and
        head.source_generation == rev.source_generation and
        head.source_dependencies == rev.source_dependencies
    )

    members = Query.sources(id, head.source_generation) |> maybe_lock(lock, :share) |> Repo.all()

    valid =
      Learning.LearningSources.retention_seconds()
      |> Knowledge.ConversationKnowledge.Query.valid()
      |> Knowledge.ConversationKnowledge.Query.by_id(id)

    require_proof!(members != [] and Repo.exists?(valid))

    scope = [
      head.scope_key,
      head.topic_key,
      head.transport,
      head.workspace_ref,
      head.conversation_ref,
      head.repository_ref,
      head.environment_ref,
      head.environment_known,
      to_string(head.visibility)
    ]

    source = %{
      "id" => id,
      "xid" => xid,
      "version" => rev.version,
      "rev_xid" => rx,
      "rev_fp" => native,
      "latest_at" => iso(rev.inserted_at),
      "title_sha" => hash(rev.state["title"]),
      "summary_sha" => hash(rev.state["summary"]),
      "history_only" => head.history_only,
      "scope" => CanonicalJSON.digest(scope),
      "proof" =>
        CanonicalJSON.digest([
          rev.state,
          rev.source_dependencies,
          rev.source_generation,
          rev.source_input_id,
          rev.source_result_ref,
          Enum.map(members, &Tuple.to_list/1)
        ])
    }

    %{source: source, target: nil}
  end

  defp capture(%{id: id, target: target}, lock) do
    ids = Enum.reject([id, target], &is_nil/1)
    if lock, do: lock_findings(ids)
    {record, source} = finding!(id, lock)
    {other, canonical} = if target, do: finding!(target, lock), else: {nil, nil}
    if other, do: require_proof!(Records.Findings.verified_occurrence?(record, other))

    %{
      source: Map.put(source, "has_children", Repo.exists?(Records.Record.Query.related_to(id))),
      target: canonical
    }
  end

  def ready?(%{action: "topic_to_history"}, %{source: source}),
    do: source["history_only"] == false

  def ready?(_operation, %{source: source, target: target}) do
    available?(source) and not source["has_children"] and (is_nil(target) or available?(target))
  end

  defp available?(source) do
    source["state"] == "open" and not source["filed"] and is_nil(source["related_id"]) and
      is_nil(source["resolution_id"]) and source["class"] != "checkpoint"
  end

  defp lock_findings(ids) do
    records = Records.Record.Query.by_ids(ids)

    records
    |> Records.Record.Query.select_episode_ids()
    |> Repo.all()
    |> Episodes.Episode.Query.by_ids()
    |> Episodes.Episode.Query.ordered_by_id()
    |> Episodes.Episode.Query.lock_for_update()
    |> Episodes.Episode.Query.select_ids()
    |> Repo.all()

    records
    |> Records.Record.Query.ordered_by_id()
    |> Records.Record.Query.lock_for_update()
    |> Repo.all()

    :ok
  end

  defp finding!(id, lock) do
    {r, xid, env, scope} = one!(Query.finding(id), lock, :share)
    refs = List.wrap(r.payload["cause_evidence"])
    require_proof!(authentic?(r))
    evidence = Query.evidence(r.episode_id, refs) |> maybe_lock(lock, :share) |> Repo.all()

    require_proof!(
      length(evidence) == length(refs) and Enum.all?(evidence, fn {e, _} -> authentic?(e) end)
    )

    claims = Query.occurrences(r.episode_id) |> maybe_lock(lock, :share) |> Repo.all()
    claim_ids = claims |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
    proof = Enum.map(evidence, fn {e, x} -> [e.id, x, e.payload_fingerprint] end)

    {r,
     %{
       "id" => r.id,
       "xid" => xid,
       "fp" => r.payload_fingerprint,
       "scope" => scope,
       "turn" => r.turn_id,
       "class" => r.payload["status"],
       "title_sha" => hash(r.payload["what"]),
       "state" => to_string(r.status),
       "filed" => not is_nil(r.finding_timeline_at),
       "related_id" => r.related_finding_id,
       "resolution_id" => r.resolution_finding_id,
       "updated" => iso(r.updated_at),
       "has_environment" => env,
       "citations" => Enum.map(evidence, fn {e, _} -> hash(e.ref) end),
       "latest_support" =>
         latest(
           Enum.map(evidence, fn {e, _} -> Enum.max([e.updated_at, e.inserted_at], DateTime) end)
         ),
       "occurrence" => List.first(claim_ids),
       "occurrences" => length(claim_ids),
       "occurrence_at" => latest(Enum.map(claims, &elem(&1, 1))),
       "proof" =>
         CanonicalJSON.digest([
           proof,
           Enum.map(claims, fn {claim, at, x} -> [claim, iso(at), x] end)
         ])
     }}
  end

  defp authentic?(record) do
    record.payload_fingerprint ==
      CanonicalJSON.digest(%{
        "continuation" => record.continuation,
        "payload" => record.payload
      })
  end

  defp one!(queryable, lock, mode),
    do: queryable |> maybe_lock(lock, mode) |> Repo.one() || throw({__MODULE__, :not_found})

  defp maybe_lock(query, false, _), do: query
  defp maybe_lock(query, true, :update), do: Query.for_update(query)
  defp maybe_lock(query, true, :share), do: Query.for_share(query)
  defp require_proof!(true), do: :ok
  defp require_proof!(false), do: throw({__MODULE__, :stale})
  defp latest([]), do: nil
  defp latest(values), do: values |> Enum.max(DateTime) |> iso()
  defp iso(value), do: DateTime.to_iso8601(value)
  defp hash(value) when is_binary(value), do: Crypto.sha256_hex(value)
  defp hash(_), do: nil
end
