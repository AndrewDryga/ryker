defmodule Ryker.GitHub.Client.PushReplyDiscussion do
  @moduledoc "The current, attributable reply and the discussion between it and Ryker's push question."
  alias Ryker.GitHub.Client.Transport
  alias Ryker.Text

  @page_size 100
  @maximum_pages 10

  def read(client, repository, offer, reply) do
    since = offer.offered_at |> DateTime.add(-1, :second) |> DateTime.to_iso8601()
    query = URI.encode_query(%{"since" => since, "per_page" => @page_size})
    root = "/repos/#{repository}"
    state = %{offer: offer, reply: reply, found: false, recent: [], omitted: false}

    # A normal reply from Ryker is a native review. Inline review threads have
    # their own endpoint, too. A bare assent can refer to any of these questions.
    with {:ok, %{found: true} = state} <-
           pages(client, "#{root}/issues/#{reply.number}/comments?#{query}", :comment, state),
         {:ok, state} <-
           pages(
             client,
             "#{root}/pulls/#{reply.number}/reviews?per_page=#{@page_size}",
             :review,
             state
           ),
         {:ok, state} <-
           pages(client, "#{root}/pulls/#{reply.number}/comments?#{query}", :inline, state) do
      comments = Enum.map(state.recent, &elem(&1, 1))

      {:ok,
       if(state.omitted, do: [%{"earlier_comments_omitted" => true} | comments], else: comments)}
    else
      {:error, reason} -> {:error, reason}
      _absent -> {:error, :reply_changed}
    end
  end

  # Read past the reply to detect a subsequent withdrawal by its author.
  defp pages(client, path, kind, state, index \\ 1) do
    with {:ok, response} <- Transport.request(client, :get, path <> "&page=#{index}", nil),
         {:ok, items} <- item_list(response),
         {:ok, next} <- Enum.reduce_while(items, {:ok, state}, &inspect_item(&1, kind, &2)) do
      case {length(items), index} do
        {@page_size, @maximum_pages} -> {:error, :reply_changed}
        {@page_size, _} -> pages(client, path, kind, next, index + 1)
        _ -> {:ok, next}
      end
    end
  end

  defp inspect_item(%{"id" => id} = row, :comment, {:ok, %{reply: %{id: id} = reply} = state}) do
    if current?(row, reply),
      do: {:cont, {:ok, %{state | found: true}}},
      else: {:halt, {:error, :reply_changed}}
  end

  defp inspect_item(%{"id" => id} = row, :comment, {:ok, state}) when is_integer(id) do
    cond do
      id > state.reply.id and same_author?(row, state) -> {:halt, {:error, :reply_changed}}
      id > state.offer.comment_id and id < state.reply.id -> record(row, :comment, state)
      true -> {:cont, {:ok, state}}
    end
  end

  defp inspect_item(%{"submitted_at" => nil}, :review, acc), do: {:cont, acc}

  defp inspect_item(row, kind, {:ok, state}) when kind in [:review, :inline] do
    field = if kind == :review, do: "submitted_at", else: "created_at"

    case timestamp(row[field]) do
      {:ok, at} -> native_item(row, kind, at, state)
      _unknown -> {:halt, {:error, :reply_changed}}
    end
  end

  defp inspect_item(_malformed, _kind, _state), do: {:halt, {:error, :reply_changed}}

  defp native_item(row, kind, at, state) do
    first = DateTime.to_unix(state.offer.offered_at)
    last = DateTime.to_unix(state.reply.at)

    cond do
      at >= last and same_author?(row, state) -> {:halt, {:error, :reply_changed}}
      at < first or at > last -> {:cont, {:ok, state}}
      true -> record(row, kind, state, at, at in [first, last])
    end
  end

  defp same_author?(row, state), do: get_in(row, ["user", "id"]) == state.reply.actor.id

  defp current?(
         %{
           "body" => text,
           "created_at" => at,
           "updated_at" => at,
           "user" => %{"type" => "User", "id" => id}
         },
         reply
       ),
       do: text == reply.text and at == reply.created and id == reply.actor.id

  defp current?(_changed, _reply), do: false

  defp record(row, kind, state) do
    case timestamp(row["created_at"]) do
      {:ok, at} -> record(row, kind, state, at, false)
      _missing -> {:halt, {:error, :reply_changed}}
    end
  end

  defp record(
         %{"id" => id, "user" => %{"login" => login}, "body" => text} = row,
         kind,
         state,
         at,
         uncertain
       )
       when is_integer(id) and is_binary(login) and is_binary(text) do
    body = Text.cut(text, 320)
    item = %{"author" => login, "body" => body, "kind" => Atom.to_string(kind)}
    item = if text == body, do: item, else: Map.put(item, "truncated", true)
    item = if uncertain, do: Map.put(item, "ordering_uncertain", true), else: item

    # A GitHub edit after the human responded means the original wording is
    # unavailable. Ask for explicit intent if this changes what "yes" refers to.
    item =
      case timestamp(row["updated_at"]) do
        {:ok, updated} when updated > at -> Map.put(item, "edited", true)
        _other -> item
      end

    recent = Enum.sort_by([{{at, kind, id}, item} | state.recent], &elem(&1, 0))

    {:cont,
     {:ok, %{state | recent: Enum.take(recent, -4), omitted: state.omitted or length(recent) > 4}}}
  end

  defp record(_malformed, _kind, _state, _at, _uncertain), do: {:halt, {:error, :reply_changed}}

  defp timestamp(value) when is_binary(value) do
    with {:ok, at, 0} <- DateTime.from_iso8601(value), do: {:ok, DateTime.to_unix(at)}
  end

  defp timestamp(_value), do: :unknown

  defp item_list(%{status: 200, body: items}) when is_list(items), do: {:ok, items}
  defp item_list(response), do: Transport.error(response)
end
