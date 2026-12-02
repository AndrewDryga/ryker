defmodule Ryker.ControlPlane.SubscriptionsPage do
  @moduledoc """
  Automations › Follow-ups: work Ryker paused and will pick up again at a set
  time or when something happens.

  Each row follows the Kit: what the follow-up waits for and its state, the
  request it continues, then when and where in words. Ryker creates and ends
  these itself, so the page is read-only. An open list redraws when a
  follow-up or what it waits on changes (`subscriptions/0`).
  """
  use Phoenix.Component
  alias Phoenix.HTML.Safe
  alias Ryker.ControlPlane.{Components, Kit, OutboundLink, Paths}
  alias Ryker.ControlPlane.SubscriptionPresentation, as: Presentation
  alias Ryker.Records
  alias Ryker.UTCDateTime
  alias Ryker.Waits

  @list_limit 100

  @doc """
  The topics an open Follow-ups list listens to, as the context functions
  that subscribe to them (`Ryker.ControlPlane.WorkbenchLive`): the follow-ups,
  and the waits and questions they belong to.
  """
  def subscriptions do
    [
      {Waits.EventSubscriptions, :subscribe_follow_ups, []},
      {Records, :subscribe_records, []}
    ]
  end

  @doc "The one sentence under the page title."
  @spec description() :: String.t()
  def description,
    do: "Work Ryker paused and will pick up again at a set time or when something happens."

  @doc "The Follow-ups list: the toolbar, the rows, and how follow-ups come to exist."
  @spec list([map()], map(), DateTime.t(), tuple() | nil) :: iodata()
  def list(items, params, now \\ DateTime.utc_now(), link_origin \\ nil) do
    %{
      __changed__: nil,
      items: items,
      link_origin: link_origin,
      query: params["q"] || "",
      view: params["view"] || "current",
      now: now
    }
    |> render()
    |> Safe.to_iodata()
  end

  # The list body for `items`, the search `query`, the `view` and the clock `now`.
  defp render(assigns) do
    assigns =
      assigns
      |> assign_new(:query, fn -> "" end)
      |> assign_new(:view, fn -> "current" end)
      |> assign_new(:now, &DateTime.utc_now/0)
      |> assign(:full, length(assigns.items) > @list_limit)
      |> assign(:items, Enum.take(assigns.items, @list_limit))

    ~H"""
    <div class="follow-ups-view">
      <Kit.toolbar>
        <Components.filter_toolbar
          id="operator-search"
          path="/follow-ups"
          label="Search follow-ups"
          placeholder="Search follow-ups"
          query={@query}
          filtered={@query != ""}
          hidden={if @view == "past", do: [{"view", "past"}], else: []}
          clear={view_path("", @view)}
        />
        <Kit.segmented label="Which follow-ups" options={segments(@query, @view)} />
      </Kit.toolbar>
      <Kit.entity_list :if={@items != []} label="Follow-ups">
        <Kit.entity_row
          :for={item <- @items}
          id={"follow-up-" <> item.ref}
          icon={:bell}
          name={item.episode_title || item.title}
          href={item.episode_href}
          link_row
          state={Presentation.status(item)}
          text={if item.episode_title, do: item.title}
          meta={facts(item, @now, @link_origin)}
        />
      </Kit.entity_list>
      <p :if={@full} class="follow-up-note">Showing the first 100 follow-ups.</p>
      <.list_empty :if={@items == []} query={@query} view={@view} />
    </div>
    """
  end

  attr(:query, :string, required: true)
  attr(:view, :string, required: true)

  defp list_empty(%{query: query} = assigns) when query != "" do
    ~H"""
    <Kit.empty
      icon={:search}
      title={"No follow-ups match \"#{@query}\""}
      text={"Try other words, or look under #{if @view == "past", do: "Current", else: "Past"}."}
    />
    """
  end

  defp list_empty(%{view: "past"} = assigns) do
    ~H"""
    <Kit.empty
      icon={:bell}
      title="No past follow-ups"
      text="Follow-ups move here once the work continues, the deadline passes or they are cancelled."
    />
    """
  end

  defp list_empty(assigns) do
    ~H"""
    <Kit.empty
      icon={:bell}
      title="Nothing is waiting"
      text="When Ryker has to pause a request until a set time or an update, it shows here."
    />
    """
  end

  defp facts(item, now, link_origin) do
    Enum.map(Presentation.timing(item, now), &moment/1) ++
      [place(item[:place]), repository(item[:repository]), target(item, link_origin)]
  end

  defp place(nil), do: nil
  defp place(:direct), do: "in a direct conversation"
  defp place(name), do: Kit.labelled("in ", name)

  defp repository(nil), do: nil
  defp repository(name), do: Kit.labelled("repository ", name)

  defp target(%{target_url: url} = item, link_origin) when is_binary(url) do
    assigns = %{url: url, title: item.title, link_origin: link_origin}

    ~H"""
    <a
      href={@url}
      {OutboundLink.attributes(@url, @link_origin, rel: "noreferrer")}
      aria-label={"Open target for " <> @title}
    >Open target ↗</a>
    """
  end

  defp target(_item, _origin), do: nil

  defp moment({text, nil}), do: text

  defp moment({text, %DateTime{} = at}) do
    assigns = %{text: text, at: at}

    ~H"""
    <time datetime={DateTime.to_iso8601(@at)} title={UTCDateTime.readable(@at)}>{@text}</time>
    """
  end

  defp segments(query, view) do
    [
      {"Current", view_path(query, "current"), view == "current"},
      {"Past", view_path(query, "past"), view == "past"}
    ]
  end

  defp view_path(query, view) do
    [{"q", query}, {"view", if(view == "past", do: "past")}]
    |> Enum.reject(fn {_key, value} -> value in [nil, ""] end)
    |> case do
      [] -> "/follow-ups"
      params -> Paths.query("/follow-ups", params)
    end
  end
end
