defmodule Ryker.ControlPlane.RepositoryImport do
  @moduledoc """
  Adding repositories the connected GitHub App can reach, on a page of its
  own (`/repositories/new`, Andrew, 2026-09-27: an add form opened in place
  "blends into the content"): pick them, add them. The page shows the form
  only while the GitHub App works; otherwise its status line says how to fix
  that.

  The list loads when the page opens, without holding the page while GitHub
  answers, and the page's Refresh loads it again (Andrew, 2026-09-27: "you
  can load list of repos on load and have button to refresh the list when
  needed"); nothing has to be pressed before anything is listed.

  An import that adds everything chosen returns to the list, which says what
  was added; one that adds nothing, or not everything, stays here and says
  why. An added repository joins no environment: work uses it once an
  environment chooses it, and the page's description says so (Andrew,
  2026-10-03: "envs should not include all repos by default").
  """
  use Phoenix.Component
  alias Ryker.ControlPlane.{Components, Kit, ShortTime}

  attr(:repositories, :list, required: true)

  attr(:discovery, :any,
    default: :idle,
    doc: ":idle before it starts, :loading, :complete, or {:error, message}"
  )

  attr(:notice, :any, default: nil, doc: "{tone, message} from the last import, or nil")

  attr(:selected, :any, default: MapSet.new())
  attr(:search, :string, default: "")

  def repository_import(assigns) do
    assigns =
      assign(assigns,
        query: normalized(assigns.search),
        loading: assigns.discovery in [:idle, :loading],
        addable: Enum.count(assigns.repositories, &(!&1.already_present))
      )

    ~H"""
    <div id="add-repositories" class="repository-import">
      <div class="repository-import-body">
        <Components.form_feedback
          :if={@notice}
          id="repository-import-notice"
          message={elem(@notice, 1)}
          tone={elem(@notice, 0)}
        />
        <Kit.empty
          :if={@loading and @repositories == []}
          id="repository-discovery-loading"
          variant={:hint}
          icon={:repository}
          title="Loading repositories from GitHub…"
          text="Ryker asks the GitHub App which repositories it can reach."
        />
        <Kit.empty
          :if={@discovery == :complete and @repositories == []}
          id="repository-discovery-empty"
          variant={:hint}
          icon={:repository}
          title="No repositories found"
          text="Give the GitHub App access to at least one repository on GitHub, then refresh."
        />
        <div :if={match?({:error, _}, @discovery)} class="repository-discovery-error">
          <Components.form_feedback message={elem(@discovery, 1)} tone={:error} />
          <.link navigate="/integrations/github" class="ui-button secondary">
            Review GitHub connection
          </.link>
        </div>
        <%!-- Nothing starts ticked, and the add button counts the choice: 37
        ticked rows meant unticking 32 to choose 5 (Andrew, 2026-09-26). --%>
        <form
          :if={@repositories != [] or @loading}
          hidden={@repositories == []}
          id="repository-picker"
          phx-submit="import-github-repositories"
          phx-change="change-repository-picker"
          phx-auto-recover="recover-repository-picker"
        >
          <p :if={@loading} role="status">
            Checking current GitHub access. You can select repositories while it loads.
          </p>
          <div class="repository-import-toolbar">
            <label class="repository-search">
              <span>Search {length(@repositories)} repositories</span><input
                id="repository-search"
                type="search"
                placeholder="Owner or repository name"
                name="repository_search"
                value={@search}
              />
            </label>
            <div class="repository-select-all">
              <button
                type="button"
                class="ui-button quiet"
                phx-click="select-shown-repositories"
                phx-value-selection="all"
              >
                Select all shown
              </button>
              <button
                type="button"
                class="ui-button quiet"
                phx-click="select-shown-repositories"
                phx-value-selection="none"
              >
                Select none
              </button>
            </div>
          </div>
          <%!-- Newest push first, as GitHub reports it, and each row says when that was
          (Andrew, 2026-11-20: "can we show here when last change was made to the repo?"):
          hundreds of repositories read as one list in no order. --%>
          <ul>
            <li
              :for={repository <- @repositories}
              data-repository-name={repository.full_name}
              hidden={!shown?(repository, @query)}
            >
              <.dynamic_tag
                tag_name={if repository.already_present, do: "div", else: "label"}
                class="repository-choice"
              >
                <input
                  :if={!repository.already_present}
                  type="checkbox"
                  name={"repository_ids[#{repository.repository_id}]"}
                  value={repository.repository_id}
                  checked={MapSet.member?(@selected, to_string(repository.repository_id))}
                />
                <span class="repository-choice-name">
                  <strong>{repository.full_name}</strong>
                  <small :if={repository[:installation_id]}>Installation {repository.installation_id}</small>
                  <ShortTime.time
                    :if={repository.pushed_at}
                    at={repository.pushed_at}
                    prefix="Changed "
                  />
                </span>
                <span class="repository-choice-detail">{if repository.already_present,
                  do: "Already added",
                  else: repository.default_branch}</span>
              </.dynamic_tag>
            </li>
          </ul>
          <div class="repository-import-actions">
            <button
              class="ui-button primary"
              type="submit"
              name="import_mode"
              value="selected"
              phx-disable-with="Adding…"
              disabled={@loading or MapSet.size(@selected) == 0}
            >
              Add {MapSet.size(@selected)} selected
            </button>
            <button
              :if={@addable > 0}
              class="ui-button secondary"
              type="submit"
              name="import_mode"
              value="all"
              disabled={@loading}
              phx-disable-with="Adding…"
            >Add all {@addable} available</button>
            <.link patch="/repositories" class="ui-button secondary">Cancel</.link>
          </div>
        </form>
      </div>
    </div>
    """
  end

  @doc "IDs the operator can select from the current listing and search."
  def available_ids(repositories, search) do
    query = normalized(search)

    for repository <- repositories,
        !repository.already_present and shown?(repository, query),
        into: MapSet.new(),
        do: to_string(repository.repository_id)
  end

  defp normalized(search), do: search |> String.trim() |> String.downcase()

  defp shown?(repository, query),
    do: String.contains?(String.downcase(repository.full_name), query)
end
