defmodule Ryker.ControlPlane.CasesProjection do
  @moduledoc """
  The Cases page: the cases Ryker kept of finished work, newest first
  (`Ryker.Memories.Cases`). A case outlives its request's history, and a later
  request about the same problem reads it as a worked example; this page is
  where a person reads one and forgets it. Nobody could delete a kept case
  before it (2026-10-04 review).
  """
  alias Ryker.ControlPlane.{PagedRelation, Paths, Search}
  alias Ryker.ConversationRef
  alias Ryker.Episodes
  alias Ryker.Memories
  alias Ryker.Repo
  alias Ryker.Slack

  @page_size 30

  @doc """
  One page of the cases Ryker still reads, newest first, narrowed by a search
  over each one's problem, cause and how it ended.
  """
  def list(params) do
    text = Search.term(params["q"]) || ""

    cases =
      if text == "",
        do: Memories.CaseRecord.Query.active(),
        else:
          Memories.CaseRecord.Query.active()
          |> Memories.CaseRecord.Query.mentioning(Search.contains(text))

    page =
      PagedRelation.read(cases, [desc: :closed_at, desc: :id], "page", params,
        page_size: @page_size
      )

    %{
      q: text,
      total: page.total,
      page: page.page,
      pages: page.pages,
      items: Enum.map(page.items, &item/1),
      review_progress:
        if(text == "" and page.total == 0,
          do: Repo.one!(Episodes.Episode.Query.case_review_progress())
        )
    }
  end

  @doc """
  One case for its own page and for the question Forget asks first, by the
  id of the work it was kept from; `:error` when there is no such case.
  """
  @spec fetch(String.t()) :: {:ok, map()} | :error
  def fetch(id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, record} <-
           Repo.fetch(
             Memories.CaseRecord.Query.by_case_ref("case:" <> id)
             |> Memories.CaseRecord.Query.current()
           ) do
      {:ok, item(record)}
    else
      _missing -> :error
    end
  end

  defp item(%Memories.CaseRecord{} = record) do
    if Memories.CaseRecord.contains_credentials?(record) do
      %{
        id: record.episode_id,
        ref: record.case_ref,
        problem: "Case content withheld",
        cause: nil,
        outcome: nil,
        checked: [],
        links: [],
        where: nil,
        repository: nil,
        shadow?: record.execution_mode == :shadow,
        forgotten?: record.status == :deleted,
        at: record.closed_at
      }
    else
      safe_item(record)
    end
  end

  defp safe_item(record) do
    %{
      id: record.episode_id,
      ref: record.case_ref,
      problem: record.problem,
      cause: Memories.CaseRecord.reviewed_cause(record),
      outcome: record.outcome,
      checked: record.attempted_actions,
      links: links(record),
      where: Slack.Names.destination(record.conversation_ref),
      repository: record.repository_ref,
      shadow?: record.execution_mode == :shadow,
      forgotten?: record.status == :deleted,
      at: record.closed_at
    }
  end

  # Where a person can open what a case was built from: its Chat conversation,
  # or each Slack message, when the work came from one place. A case keeps each
  # message's own reference (`Ryker.Memories.Cases`), which alone opens nothing:
  # the first Chat cases listed `control-plane-item:<id>` as links (2026-10-12).
  defp links(%Memories.CaseRecord{} = record) do
    case Enum.uniq([record.conversation_ref | record.conversation_refs]) do
      ["control-plane:lab:" <> conversation_id] ->
        [{"Open in Chat", Paths.conversation(conversation_id)}]

      ["slack:" <> _rest = conversation] ->
        slack_links(conversation, record.links)

      _several_or_elsewhere ->
        []
    end
  end

  defp slack_links(conversation, refs) do
    case ConversationRef.parse_slack(conversation) do
      {:ok, workspace, channel} ->
        for ref <- refs,
            url = Slack.archive_url(workspace, channel, ref),
            is_binary(url),
            uniq: true,
            do: {"Slack message", url}

      :error ->
        []
    end
  end
end
