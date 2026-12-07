defmodule Ryker.ControlPlane.FindingsProjection do
  @moduledoc """
  The Findings page: every recorded finding, newest first, with the evidence
  it cites, a link to the exact record on its episode's timeline when that
  record is still within the timeline's window, and whether a person forgot
  it or marked it explained (`Ryker.Records.Findings`).
  """
  alias Ryker.ControlPlane.{Findings, PagedRelation, Paths, Search}
  alias Ryker.InspectionRedactor
  alias Ryker.Records
  alias Ryker.Repo

  # The timeline shows an episode's newest records up to this bound, so a
  # finding older than that links to the episode rather than to an anchor the
  # page does not render.
  @timeline_record_limit 500
  @page_size 30

  @views ~w(unexplained explained expected out_of_scope forgotten filed)

  @doc "The views the Findings toggle offers, in its order."
  def views, do: @views

  @doc """
  One page of findings, newest first, narrowed by a search over what each
  concluded, why and its scope, and by one view (`?view=unexplained`): how
  many each view holds, and how many of the listed findings are not
  explained yet.
  """
  def list(params) do
    text = Search.term(params["q"]) || ""
    view = if params["view"] in @views, do: params["view"]

    findings = search(Findings.Query.findings(), text)

    filed = search(Findings.Query.filed(), text)
    selected = if view == "filed", do: filed, else: in_view(findings, view)

    page =
      PagedRelation.read(
        selected,
        [desc: :inserted_at, desc: :id],
        "page",
        params,
        page_size: @page_size
      )

    current_ids = current_explanation_ids(page.items)
    view_counts = Map.put(view_counts(findings), "filed", Repo.aggregate(filed, :count))
    secrets = InspectionRedactor.configured_secrets()

    %{
      q: text,
      view: view,
      views: view_counts,
      total: page.total,
      # A finding a person forgot or marked explained is no longer an open
      # question.
      unexplained: Map.get(view_counts, "unexplained", 0),
      page: page.page,
      pages: page.pages,
      items: Enum.map(page.items, &row(&1, secrets, current_ids))
    }
  end

  @doc """
  One finding for its own page and for the question its Forget or Mark
  explained asks first: what it concluded, how Ryker classified it, whether a
  person settled it, why, its scope and the evidence it cites. `:error` when
  there is no such finding.
  """
  @spec fetch(String.t()) :: {:ok, map()} | :error
  def fetch(id), do: fetch(id, :unlocked)

  defp fetch(id, proof) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, {%Records.Record{kind: "finding"} = record, episode_id}} <-
           Repo.fetch(Findings.Query.by_id_with_request(id)) do
      refs = List.wrap(record.payload["cause_evidence"])

      evidence =
        record.episode_id
        |> Findings.Query.evidence(refs)
        |> Repo.all()
        |> Map.new(fn {row, current?} -> {row.ref, {row, current?}} end)

      visible = visible_episode_records([record.episode_id])
      secrets = InspectionRedactor.configured_secrets()
      {:ok, finding_item({record, episode_id}, evidence, visible, secrets, proof)}
    else
      _missing -> :error
    end
  end

  @doc "What the operator confirms, including the evidence displayed on the same form."
  def diagnosis_confirmation(id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, result} <-
           Repo.transaction(fn ->
             proof = Ryker.Memories.ReviewProof.fetch(%{id: id, target: nil}, true)
             fetch(id, {:locked, proof})
           end) do
      result
    else
      _unavailable -> :error
    end
  end

  defp in_view(query, nil), do: query
  defp in_view(query, view), do: Findings.Query.in_view(query, view)

  defp view_counts(query) do
    query
    |> Findings.Query.counts()
    |> Repo.all()
    |> Enum.reduce(%{}, fn {status, classification, count}, views ->
      Map.update(views, view_of(status, classification), count, &(&1 + count))
    end)
    |> Map.delete(nil)
  end

  defp view_of(:dismissed, _classification), do: "forgotten"
  defp view_of(:answered, _classification), do: "explained"
  defp view_of(:open, classification), do: classification
  defp view_of(_superseded, _classification), do: nil

  defp current_explanation_ids(items) do
    ids = for {%{id: id, payload: %{"status" => "explained"}}, _episode_id} <- items, do: id
    if ids == [], do: [], else: Repo.all(Records.Record.Query.supported_finding_ids(ids))
  end

  # A row of the list: the conclusion, how it stands, its scope and when.
  defp row({record, _episode_id}, secrets, current_ids) do
    payload = InspectionRedactor.document(record.payload, secrets)

    %{
      id: record.id,
      at: record.inserted_at,
      what: payload["what"] || "Finding content is unavailable",
      confirmed_diagnosis: not is_nil(record.diagnosis_confirmed_by),
      evidence_current: if(payload["status"] == "explained", do: record.id in current_ids),
      directly_observed: record.directly_observed,
      classification: payload["status"],
      status: record.status,
      timeline_only: record.finding_timeline_at != nil or payload["status"] == "checkpoint",
      scope: payload["scope"]
    }
  end

  defp search(query, ""), do: query

  defp search(query, text), do: Findings.Query.matching(query, Search.contains(text))

  defp visible_episode_records(episode_ids) do
    episode_ids
    |> Findings.Query.shown_on_timeline(@timeline_record_limit)
    |> Repo.all()
    |> MapSet.new()
  end

  defp finding_record_path(path, record_id, visible_records) do
    if MapSet.member?(visible_records, record_id),
      do: path <> "#event-record-" <> record_id,
      else: path
  end

  defp finding_item({record, episode_id}, evidence, visible_records, secrets, proof) do
    payload = InspectionRedactor.document(record.payload, secrets)
    path = Paths.request(episode_id)
    refs = List.wrap(record.payload["cause_evidence"])

    explanations = explanations(record, secrets)

    %{
      id: record.id,
      at: record.inserted_at,
      what: payload["what"] || "Finding content is unavailable",
      classification: payload["status"],
      confirmed_diagnosis: not is_nil(record.diagnosis_confirmed_by),
      directly_observed: record.directly_observed,
      status: record.status,
      filed: not is_nil(record.finding_timeline_at),
      revision: DateTime.to_iso8601(record.updated_at),
      timeline_only: record.finding_timeline_at != nil or payload["status"] == "checkpoint",
      resolutions: if(record.status == :open, do: explanations, else: []),
      diagnosis_review: Records.DiagnosisReview.preview(record, proof),
      resolution_recorded: not is_nil(record.resolution_finding_id),
      resolution: Enum.find(explanations, &(&1.id == record.resolution_finding_id)),
      related_to: record.related_finding_id,
      occurrences:
        record.id
        |> Records.Record.Query.related_to()
        |> Records.Record.Query.reusable_finding()
        |> Records.Record.Query.open()
        |> Records.Record.Query.ordered_by_oldest()
        |> Records.Record.Query.limit_to(100)
        |> Repo.all()
        |> Enum.map(&related_item(&1, secrets)),
      reason: payload["reason"],
      scope: payload["scope"],
      path: finding_record_path(path, record.id, visible_records),
      evidence_current: Enum.all?(refs, &match?({_record, true}, Map.get(evidence, &1))),
      evidence:
        Enum.map(refs, fn ref ->
          case Map.get(evidence, ref) do
            nil ->
              %{text: "Supporting evidence is no longer available.", path: nil, label: nil}

            {item, false} ->
              %{
                text: "A later observation corrected this evidence.",
                path: finding_record_path(path, item.id, visible_records),
                label: "See original observation"
              }

            {item, true} ->
              current_evidence(item, path, visible_records, secrets)
          end
        end)
    }
  end

  defp current_evidence(item, path, visible_records, secrets) do
    source = InspectionRedactor.document(item.payload, secrets)

    %{
      source: source["source_name"],
      basis: if(item.directly_observed, do: "Inspected source", else: "Reported source"),
      text:
        source["observation"] ||
          "Evidence content is unavailable.",
      path: finding_record_path(path, item.id, visible_records),
      label:
        if(MapSet.member?(visible_records, item.id),
          do: "Show on the timeline",
          else: "Open investigation"
        )
    }
  end

  defp explanations(%{payload: %{"status" => "unexplained"}} = record, secrets) do
    record |> Records.Findings.explanations() |> Enum.map(&related_item(&1, secrets))
  end

  defp explanations(_record, _secrets), do: []

  defp related_item(record, secrets) do
    %{id: record.id, what: InspectionRedactor.document(record.payload, secrets)["what"]}
  end
end
