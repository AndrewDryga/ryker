defmodule Ryker.Memories.Cases.Diagnosis do
  @moduledoc "Selects a supported conclusion from the finished investigation and its accepted answer."
  alias Ryker.Records
  alias Ryker.Repo

  # A finding a person selected to resolve an unexplained finding takes precedence.
  # Otherwise use the request's final assessment, or the explained finding the final
  # answer actually used. Several competing conclusions never become one guessed cause.
  def read(episode_id, turn_id, answer) do
    records = Records.Record.Query.by_episode_id(episode_id)
    refs = get_in(answer, ["outcome", "record_refs"]) || []

    # A different, still valid conclusion cannot launder a forgotten one back into
    # recall through the verbatim accepted answer.
    if Repo.exists?(
         Records.Record.Query.retired_case_findings(records, refs, answer["message"] || "")
       ), do: :skip, else: select(episode_id, records, turn_id, answer)
  end

  defp select(episode_id, records, turn_id, answer) do
    evidence =
      Records.Record.Query.current_evidence(episode_id)

    explained = Records.Record.Query.supported_explanations(episode_id)

    linked =
      explained
      |> Records.Record.Query.case_resolutions()
      |> Repo.all()

    assessment =
      records
      |> Records.Record.Query.case_assessments(
        turn_id,
        get_in(answer, ["outcome", "record_refs"]) || []
      )
      |> Records.Record.Query.ordered_by_sequence_desc()
      |> Records.Record.Query.limit_to(1)
      |> Repo.peek()

    cond do
      selected = Enum.find(linked, & &1.diagnosis_confirmed_by) ->
        conclusion([selected], :operator)

      linked != [] ->
        conclusion(linked, :operator)

      assessment ->
        assessment(assessment.payload, evidence)

      true ->
        final_findings(explained, answer)
    end
  end

  defp assessment(
         %{"verdict" => "confirmed_issue", "cause_status" => "identified", "cause" => cause} =
           payload,
         evidence
       )
       when is_binary(cause) and cause != "" do
    refs = payload["evidence_refs"] || []
    cited = evidence |> Records.Record.Query.by_refs(refs) |> Repo.all()
    claims = MapSet.new(cited, & &1.payload["claim_id"])

    direct = Records.DiagnosticEvidence.causal_rows(cited, payload)

    if all_cited?(refs, MapSet.new(cited, & &1.ref)) and
         all_cited?(payload["cause_claim_ids"], claims) and
         Records.DiagnosticEvidence.supported?(direct),
       do: {:kept, cause, direct},
       else: :skip
  end

  defp assessment(_payload, _evidence), do: :skip

  defp final_findings(records, %{"message" => message} = answer)
       when is_binary(message) do
    refs = get_in(answer, ["outcome", "record_refs"]) || []

    records
    |> Records.Record.Query.case_final_findings(refs, message)
    |> Repo.all()
    |> conclusion(:automatic)
  end

  defp final_findings(_records, _answer), do: :skip

  defp all_cited?([_ | _] = refs, retained), do: Enum.all?(refs, &MapSet.member?(retained, &1))
  defp all_cited?(_refs, _retained), do: false

  defp conclusion([], _basis), do: :skip

  defp conclusion(records, basis) do
    evidence =
      Enum.map(
        records,
        &Records.DiagnosticEvidence.cited(&1.episode_id, &1.payload["cause_evidence"])
      )

    if basis == :operator or Enum.all?(evidence, &Records.DiagnosticEvidence.supported?/1) do
      checked =
        evidence
        |> List.flatten()
        |> Enum.filter(&Records.DiagnosticEvidence.observed?/1)
        |> Enum.uniq_by(& &1.id)

      {:kept, cause(records), checked}
    else
      :skip
    end
  end

  defp cause([record]),
    do: Enum.join(Enum.reject([record.payload["what"], record.payload["reason"]], &is_nil/1), " ")

  defp cause(_several), do: nil
end
