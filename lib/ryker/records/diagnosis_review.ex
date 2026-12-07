defmodule Ryker.Records.DiagnosisReview do
  @moduledoc "A signed operator's selection of a reported diagnosis for this completed investigation."
  alias Ryker.{CanonicalJSON, InspectionRedactor, Memories, Records, Repo}
  alias Ryker.Records.{DiagnosticEvidence, FindingReview, Record}

  @confirm "confirm-diagnosis"
  @withdraw "withdraw-diagnosis"

  def preview(%Record{diagnosis_confirmed_by: actor} = finding, scope) when is_binary(actor),
    do: current_review(finding, scope)

  def preview(
        %Record{
          kind: "finding",
          directly_observed: false,
          status: :open,
          finding_timeline_at: nil,
          related_finding_id: nil,
          payload: %{"status" => "explained"}
        } = finding,
        scope
      ),
      do: current_review(finding, scope)

  def preview(_record, _scope), do: nil

  defp current_review(finding, :unlocked),
    do: review(finding, Memories.ReviewProof.fetch(%{id: finding.id, target: nil}, false), false)

  defp current_review(finding, {:locked, proof}), do: review(finding, proof, true)

  def change(id, action, revision, "control-plane:" <> _name = actor)
      when action in [@confirm, @withdraw] do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> Repo.transaction(fn -> change_locked(id, action, revision, actor) end)
      :error -> {:error, :finding_review_stale}
    end
  end

  defp change_locked(id, action, revision, actor) do
    # Proof locks the episode first, including when a citation no longer exists.
    proof = Memories.ReviewProof.fetch(%{id: id, target: nil}, true)
    record = Repo.peek(Record.Query.finding(id))

    case review(record, proof, true) do
      %{action: ^action, revision: ^revision} -> apply_review(record, action, actor, revision)
      _changed -> Repo.rollback(:finding_review_stale)
    end
  end

  defp review(%Record{diagnosis_confirmed_by: actor} = r, proof, _lock) when is_binary(actor) do
    source =
      case proof do
        {:ok, %{source: current}} ->
          current

        {:error, _unavailable} ->
          [r.payload_fingerprint, DateTime.to_iso8601(r.updated_at), "unavailable"]
      end

    signable(r, @withdraw, source)
  end

  defp review(
         %Record{
           status: :open,
           directly_observed: false,
           finding_timeline_at: nil,
           related_finding_id: nil,
           payload: %{"status" => "explained", "cause_evidence" => [_ | _] = refs}
         } = r,
         {:ok, %{source: source}},
         lock
       ) do
    with false <- Repo.exists?(Record.Query.confirmed_diagnoses(r.episode_id)),
         {:ok, evidence} <- scoped_observations(r, refs),
         closure when is_binary(closure) <-
           Memories.Cases.diagnosis_review_source(r.episode_id, r, lock),
         false <- InspectionRedactor.contains_credentials?(r.payload) do
      signable(r, @confirm, [source, evidence, closure])
    else
      _ineligible -> nil
    end
  end

  defp review(_record, _proof, _lock), do: nil

  defp scoped_observations(r, refs) do
    evidence = DiagnosticEvidence.cited(r.episode_id, refs)
    ids = [r.id | Enum.map(evidence, & &1.id)]
    producers = ids |> Record.Query.finding_producers() |> Repo.all()
    scopes = Enum.uniq_by(producers, &elem(&1, 1))

    if length(evidence) == length(refs) and length(producers) == length(ids) and
         length(scopes) == 1 and
         Enum.all?(evidence, &reviewable_observation?/1),
       do: {:ok, Enum.map(evidence, & &1.id)},
       else: :error
  end

  defp reviewable_observation?(evidence) do
    is_binary(evidence.payload["observation"]) and evidence.payload["observation"] != "" and
      evidence.payload["relation"] != "contradicts" and
      not InspectionRedactor.contains_credentials?(evidence.payload)
  end

  defp signable(record, action, pins) do
    last = Repo.peek(Record.Query.latest_diagnosis_review(record.episode_id))
    %{action: action, revision: CanonicalJSON.digest([action, record.id, pins, last])}
  end

  defp apply_review(record, action, actor, revision) do
    {selected, label} =
      if action == @confirm, do: {actor, "confirm_diagnosis"}, else: {nil, "withdraw_diagnosis"}

    changed = record |> Record.Changeset.review_diagnosis(selected, Repo.now!()) |> Repo.update!()

    Repo.insert!(%FindingReview{
      finding_id: record.id,
      action: label,
      actor_ref: actor,
      source_revision: revision
    })

    Memories.Cases.refresh_after_finding_change(record.episode_id)
    Records.broadcast_record_updated(changed)
    changed
  end
end
