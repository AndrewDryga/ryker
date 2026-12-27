defmodule Ryker.Operator.API.Conversation do
  @moduledoc """
  The separate content grant covers human-facing text only. Never substitute
  a proposed result, intermediate tool call or prompt for a delivered answer.
  """
  alias Ryker.Episodes
  alias Ryker.Ingress
  alias Ryker.InspectionRedactor
  alias Ryker.Operator.API.{Page, Query}
  alias Ryker.Repo
  alias Ryker.Work

  def read(id, page) do
    with {:ok, episode} <- Repo.fetch(Episodes.Episode.Query.by_id(id)) do
      secrets = InspectionRedactor.current_secrets()

      questions =
        Ingress.Inbox.Entry.Query.by_episode_id(id)
        |> Page.recent(
          page,
          ~w(id source_kind occurred_at event_kind decision_action content operational_pruned_at)a,
          :occurred_at
        )

      answers =
        Work.Turn.Query.by_episode_id(id)
        |> Page.recent(
          page,
          ~w(id status delivery_document delivered_at operational_pruned_at)a
        )

      routing =
        Ingress.Inbox.Entry.Query.by_episode_id(id)
        |> Query.responses()
        |> Page.recent(page, ~w(id input_id kind status delivered_at document)a)

      {:ok,
       %{
         episode_id: id,
         execution_mode: episode.execution_mode,
         questions: project(questions, secrets),
         answers: project(answers, secrets),
         routing_answers: project(routing, secrets)
       }}
    end
  end

  defp project(page, secrets) do
    %{
      page
      | items:
          Enum.map(page.items, fn row ->
            row
            |> Map.drop([:content, :delivery_document, :document])
            |> Map.merge(excerpt(row, secrets))
          end)
    }
  end

  defp excerpt(%{operational_pruned_at: time}, _secrets) when not is_nil(time),
    do: missing(:expired)

  defp excerpt(%{event_kind: :delete}, _secrets), do: missing(:deleted)

  defp excerpt(%{source_kind: kind, content: %{"text" => text}}, secrets)
       when kind in ~w(slack control_plane),
       do: text(text, secrets)

  defp excerpt(%{delivered_at: nil}, _secrets), do: missing(:not_delivered)
  defp excerpt(%{delivery_document: %{"message" => value}}, secrets), do: text(value, secrets)

  defp excerpt(%{kind: :message, document: %{"message" => value}}, secrets),
    do: text(value, secrets)

  defp excerpt(_row, _secrets), do: missing(:unavailable)

  defp text(value, secrets) when is_binary(value) do
    value
    |> InspectionRedactor.artifact(secrets: secrets, max_bytes: 1_024)
    |> Map.take([:state, :text, :redacted, :truncated])
  end

  defp text(_value, _secrets), do: missing(:unavailable)

  defp missing(state), do: %{state: state, text: nil, truncated: false}
end
