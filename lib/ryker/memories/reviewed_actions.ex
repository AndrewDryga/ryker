defmodule Ryker.Memories.ReviewedActions do
  @moduledoc "Preview exactly one reversible operator action and settle its receipt under the same locks as the change."
  alias Ryker.{AdvisoryLock, CanonicalJSON, Crypto, Knowledge, Repo}
  alias Ryker.Memories.{ReviewProof, ReviewReceipt}
  alias Ryker.Records

  def operation(action, id, nil) when action in ["finding_to_timeline", "topic_to_history"] do
    with {:ok, id} <- Ecto.UUID.cast(id), do: {:ok, %{action: action, id: id, target: nil}}
  end

  def operation("review_occurrence", id, target) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, target} when target != id <- Ecto.UUID.cast(target),
         do: {:ok, %{action: "review_occurrence", id: id, target: target}},
         else: (_ -> :error)
  end

  def operation(_, _, _), do: :error

  def preview(op) do
    read(fn ->
      proof = ReviewProof.capture!(op, false)
      if not ReviewProof.ready?(op, proof), do: Repo.rollback(:stale)
      Map.put(proof, :digest, digest(op, proof))
    end)
  end

  def apply_review(op, digest, actor) do
    transaction(fn ->
      serialize!(digest)

      case Repo.peek(ReviewReceipt.Query.by_digest(digest)) do
        nil -> apply_new!(op, digest, actor)
        receipt -> same_operation!(op, receipt)
      end
    end)
  end

  def receipt(digest) do
    read(fn ->
      receipt = receipt!(digest)
      op = operation!(receipt)

      matches =
        case ReviewProof.fetch(op, false) do
          {:ok, proof} -> digest(op, proof) == (receipt.undo_digest || receipt.after_digest)
          {:error, _unavailable} -> false
        end

      Map.put(ReviewReceipt.document(receipt), "matches", matches)
    end)
  end

  def undo(digest, actor) do
    transaction(fn ->
      serialize!(digest)
      receipt = receipt!(digest)

      undo_receipt!(receipt, actor)
    end)
  end

  defp undo_receipt!(%ReviewReceipt{undone_by: actor} = receipt, _) when is_binary(actor),
    do: ReviewReceipt.document(receipt)

  defp undo_receipt!(receipt, actor) do
    operation = operation!(receipt)
    proof = ReviewProof.capture!(operation, true)
    if digest(operation, proof) != receipt.after_digest, do: Repo.rollback(:stale)
    inverse!(operation, proof.source, actor)

    receipt
    |> ReviewReceipt.Changeset.undo(actor, current_digest(operation, true))
    |> Repo.update!()
    |> ReviewReceipt.document()
  end

  defp read(fun) do
    transaction(fn ->
      Repo.query!("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY")
      fun.()
    end)
  end

  defp transaction(fun) do
    Repo.transaction(fun)
  rescue
    error in Postgrex.Error ->
      if Repo.conflict?(error), do: {:error, :stale}, else: reraise(error, __STACKTRACE__)
  end

  defp serialize!(digest) do
    if not Crypto.sha256_hex?(digest), do: Repo.rollback(:invalid)
    AdvisoryLock.hold!("reviewed-memory-action:" <> digest)
  end

  defp receipt!(digest) do
    if not Crypto.sha256_hex?(digest), do: Repo.rollback(:not_found)
    Repo.peek(ReviewReceipt.Query.by_digest(digest)) || Repo.rollback(:not_found)
  end

  defp apply_new!(op, expected, actor) do
    proof = ReviewProof.capture!(op, true)

    if not ReviewProof.ready?(op, proof) or digest(op, proof) != expected,
      do: Repo.rollback(:stale)

    perform!(op, proof.source, actor)
    {finding, topic} = if op.action == "topic_to_history", do: {nil, op.id}, else: {op.id, nil}

    Repo.insert!(%ReviewReceipt{
      digest: expected,
      action: op.action,
      finding_id: finding,
      topic_id: topic,
      target_id: op.target,
      actor_ref: actor,
      after_digest: current_digest(op, true)
    })
    |> ReviewReceipt.document()
  end

  defp same_operation!(op, receipt) do
    if op != operation!(receipt), do: Repo.rollback(:stale)
    ReviewReceipt.document(receipt)
  end

  defp operation!(receipt),
    do: %{action: receipt.action, id: ReviewReceipt.source_id(receipt), target: receipt.target_id}

  defp digest(op, p), do: CanonicalJSON.digest([op.action, op.id, op.target, p.source, p.target])
  defp current_digest(op, lock), do: digest(op, ReviewProof.capture!(op, lock))

  defp perform!(%{action: "finding_to_timeline", id: id}, _, actor),
    do: ok!(Records.Findings.file_on_timeline(id, actor))

  defp perform!(%{action: "review_occurrence", id: id, target: target}, _, actor),
    do: ok!(Records.Findings.link_related(id, target, actor))

  defp perform!(%{action: "topic_to_history", id: id}, p, _),
    do: ok!(Knowledge.keep_as_history(id, p["version"]))

  defp inverse!(%{action: "finding_to_timeline", id: id}, p, actor),
    do: ok!(Records.Findings.restore_to_findings(id, p["updated"], actor))

  defp inverse!(%{action: "review_occurrence", id: id}, p, actor),
    do: ok!(Records.Findings.unlink_related(id, p["updated"], actor))

  defp inverse!(%{action: "topic_to_history", id: id}, p, _),
    do: ok!(Knowledge.restore_to_briefings(id, p["version"]))

  defp ok!(:ok), do: :ok
  defp ok!({:ok, _}), do: :ok
  defp ok!({:error, _}), do: Repo.rollback(:stale)
end
