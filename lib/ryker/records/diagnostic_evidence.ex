defmodule Ryker.Records.DiagnosticEvidence do
  @moduledoc "Separates a person's report from independently inspected evidence, before a conclusion is saved."
  alias Ryker.Records.Record
  alias Ryker.Repo
  alias Ryker.StateTools

  @actor "ryker:source-attribution"

  # A conclusion drawn entirely from the current author's message belongs in the
  # reply. The host, not the citation arguments, supplied that message and its identity.
  def authorize_record(turn, "finding", %{"status" => "explained", "cause_evidence" => refs}) do
    originals =
      for %{
            "current" => true,
            "source_ref" => source,
            "content" => %{"actor" => %{"kind" => "user"}}
          } <-
            get_in(turn.submission || %{}, ["context", "inputs", "items"]) || [],
          is_binary(source),
          into: MapSet.new(),
          do: source

    if input_only?(originals, turn.episode_id, refs),
      do: {:error, :finding_reported_input},
      else: :ok
  end

  def authorize_record(_turn, _kind, _payload), do: :ok

  defp input_only?(originals, episode, refs) do
    rows = if MapSet.size(originals) > 0, do: cited(episode, refs), else: []

    rows != [] and
      Enum.all?(
        rows,
        &(not &1.directly_observed and MapSet.member?(originals, &1.payload["source_id"]))
      )
  end

  def classify(changeset, "evidence", _episode, turn, payload) do
    Ecto.Changeset.put_change(
      changeset,
      :directly_observed,
      StateTools.DiagnosticSources.observed?(turn, payload)
    )
  end

  def classify(changeset, "finding", episode, _turn, %{"status" => "explained"} = payload) do
    refs = List.wrap(payload["cause_evidence"])
    rows = cited(episode, refs)

    if length(rows) == length(Enum.uniq(refs)) and supported?(rows) do
      Ecto.Changeset.put_change(changeset, :directly_observed, true)
    else
      Record.Changeset.file_finding(changeset, @actor, Repo.now!())
    end
  end

  def classify(
        changeset,
        "alert_assessment",
        episode,
        _turn,
        %{"cause_status" => "identified"} = payload
      ) do
    rows = cited(episode, payload["evidence_refs"])

    Ecto.Changeset.put_change(
      changeset,
      :directly_observed,
      supported?(causal_rows(rows, payload))
    )
  end

  def classify(changeset, _kind, _episode, _turn, _payload), do: changeset

  def cited(episode_id, refs) do
    episode_id
    |> Record.Query.current_evidence()
    |> Record.Query.by_refs(List.wrap(refs))
    |> Record.Query.ordered_by_oldest()
    |> Repo.all()
  end

  def causal_rows(rows, %{"cause_claim_ids" => [_ | _] = ids}) do
    cited = Enum.filter(rows, &(&1.payload["claim_id"] in ids))

    if Enum.all?(ids, fn id -> Enum.any?(cited, &(&1.payload["claim_id"] == id)) end),
      do: cited,
      else: []
  end

  def causal_rows(_rows, _assessment), do: []

  def supported?(rows), do: rows != [] and Enum.all?(rows, &observed?/1)

  def observed?(%Record{directly_observed: true, payload: payload}),
    do: payload["relation"] != "contradicts"

  def observed?(_reported), do: false
end
