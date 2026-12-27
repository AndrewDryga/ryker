defmodule Ryker.Operator.API.Page do
  @moduledoc "All lists in one response advance together. A missing next page ends that list."
  alias Ryker.Operator.API.Query
  alias Ryker.Repo

  @size 5
  def size, do: @size

  def read(query, number, project \\ &Function.identity/1) do
    query |> Query.page(number, @size) |> Repo.all() |> from_list(number, project)
  end

  def recent(query, number, fields, clock \\ :inserted_at) do
    query |> Query.recent(fields, clock) |> read(number)
  end

  def from_list(rows, number, project, has_older \\ false) do
    {items, remaining} = Enum.split(rows, @size)
    more = has_older or remaining != []

    %{
      page: number,
      items: Enum.map(items, project),
      next_page: if(more and number < 1_000, do: number + 1),
      truncated: more and number == 1_000
    }
  end
end
