defmodule Ryker.ControlPlane.RelearnPanel do
  @moduledoc """
  The way to relearn a topic Ryker stopped using, on the topic's own page:
  the messages that still exist, searchable and paged, to choose from, and
  the one bound form that relearns the topic from the chosen ones.

  It is a section of the page, never a collapsed disclosure: relearning is
  what a topic Ryker no longer uses needs, and a form under a collapsed
  summary was a primary input hidden behind a click (Andrew's rules,
  2026-09-25).
  """
  use Phoenix.LiveComponent

  import Ryker.ControlPlane.Components,
    only: [filter_toolbar: 1, form_feedback: 1, pager: 1, timestamp: 1]

  alias Ryker.CanonicalJSON
  alias Ryker.ControlPlane.{ConversationMemory, CSRF, Kit, LearningActivity, Paths, SlackMarkdown}
  alias Ryker.ControlPlane.{GitHubNames, OutboundLink, RelearnForm, SourceText}
  alias Ryker.GitHub
  alias Ryker.InspectionRedactor
  alias Ryker.Slack

  @limit 16

  @doc "Prepares only the display fields and the action-bound token retained by LiveView."
  def prepare(preview, secret) do
    submission = submission(preview)

    %{
      scope: submission.action <> ":" <> submission.resource,
      token: CSRF.token(secret, submission.action, submission.resource),
      submission: submission,
      sources: sources(preview),
      preview:
        Map.take(preview, [
          :existing_batch,
          :eligible?,
          :reason,
          :topic_id,
          :q,
          :page,
          :pages,
          :total
        ])
        |> Map.update!(:existing_batch, fn batch -> batch && Map.take(batch, [:id]) end)
    }
  end

  @impl true
  def update(%{panel: panel} = assigns, socket) do
    socket =
      socket
      |> assign(assigns)
      |> assign(:visible, Map.new(panel.sources, &{&1.id, &1.value}))
      |> assign_new(:items, fn -> [] end)
      |> assign_new(:storage, fn -> :waiting end)
      |> assign_new(:stale, fn -> false end)

    {:ok, reconcile(socket, socket.assigns.items)}
  end

  @impl true
  def handle_event("restore-selection", %{"available" => true, "saved" => raw}, socket) do
    items = saved_items(raw, socket.assigns.id)
    {:noreply, socket |> assign(:storage, :available) |> reconcile(items)}
  end

  def handle_event("storage-unavailable", _, socket) do
    {:noreply, socket |> assign(:storage, :unavailable) |> reconcile(socket.assigns.items)}
  end

  def handle_event("select-source", %{"id" => id, "tuple" => value, "checked" => checked}, socket)
      when is_boolean(checked) do
    %{items: items, visible: visible} = socket.assigns

    items =
      cond do
        visible[id] != value or not is_binary(value) -> items
        not checked -> Enum.reject(items, &(&1["id"] == id))
        Enum.any?(items, &(&1["id"] == id)) -> items
        length(items) < @limit -> items ++ [%{"id" => id, "value" => value}]
        true -> items
      end

    {:noreply, assign(socket, items: items, stale: false)}
  end

  def handle_event("clear-selection", _, socket),
    do: {:noreply, assign(socket, items: [], stale: false)}

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  # A tab can remember only bounded, canonical tuples. The submission still checks each
  # one against the current database revision, conversation and execution mode.
  defp saved_items(raw, scope) when is_binary(raw) and byte_size(raw) <= 10_000 do
    with {:ok, %{"scope" => ^scope, "items" => items} = saved} when map_size(saved) == 2 <-
           Jason.decode(raw),
         true <- is_list(items) and length(items) <= @limit,
         true <- Enum.all?(items, &valid_item?/1),
         true <- Enum.uniq_by(items, & &1["id"]) == items do
      items
    else
      _invalid -> []
    end
  end

  defp saved_items(_raw, _scope), do: []

  defp valid_item?(%{"id" => id, "value" => value} = item) when map_size(item) == 2,
    do: match?(%{"source_input_id" => ^id}, RelearnForm.decode_source(value))

  defp valid_item?(_), do: false

  defp reconcile(socket, items) do
    %{visible: visible, storage: storage, stale: stale} = socket.assigns

    {changed, kept} =
      Enum.split_with(items, fn %{"id" => id, "value" => value} ->
        Map.has_key?(visible, id) and visible[id] != value
      end)

    kept =
      if storage == :unavailable,
        do: Enum.filter(kept, &Map.has_key?(visible, &1["id"])),
        else: kept

    assign(socket, items: kept, stale: stale or changed != [])
  end

  @doc """
  The panel for one topic's `preview`. `error` is why the last submission
  was refused, shown beside the form the person chose sources in.
  """
  @impl true
  def render(assigns) do
    assigns =
      assigns
      |> assign_new(:error, fn -> nil end)
      |> assign_new(:myself, fn -> nil end)
      |> assign_new(:items, fn -> [] end)
      |> assign_new(:storage, fn -> :waiting end)
      |> assign_new(:stale, fn -> false end)
      |> assign(assigns.panel)

    visible = MapSet.new(assigns.sources, & &1.id)

    assigns =
      assign(assigns,
        limit: @limit,
        selected: Map.new(assigns.items, &{&1["id"], &1["value"]}),
        off_page: Enum.reject(assigns.items, &MapSet.member?(visible, &1["id"]))
      )

    ~H"""
    <section class="knowledge-rebuild" id="relearn" aria-label="Relearn this topic">
      <Kit.section_head
        title="Relearn this topic"
        lede="A message Ryker learned this from changed, was removed or expired, so Ryker stopped using it. Choose messages that still exist: Ryker relearns the topic from them alone, keeps its update history and posts nothing to the conversation."
      />
      <p :if={@preview.existing_batch} class="relearn-existing">
        A relearning request already exists ·
        <a href={LearningActivity.path(@preview.existing_batch.id)}>Inspect its progress and attempts →</a>
      </p>
      <p :if={!@preview.eligible?} class="memory-note">{reason(@preview.reason)}</p>
      <div :if={@preview.eligible?}>
        <.filter_toolbar
          id="relearn-search"
          path="/memory/learned#relearn"
          label="Find current source messages"
          name="rebuild_q"
          placeholder="Search messages in this conversation"
          query={Map.get(@preview, :q, "")}
          hidden={[{"item", @preview.topic_id}]}
        />
        <Kit.empty
          :if={@sources == []}
          variant={:hint}
          icon={:search}
          title="No current messages match"
          text="Try another search, or wait for new messages in this conversation."
        />
        <form
          method="post"
          action={@submission.path}
          phx-submit="relearn-sources"
          id={"relearn-selection-" <> @scope}
          data-relearn-scope={@scope}
          data-relearn-limit={@limit}
        >
          <input
            type="hidden"
            name="_token"
            value={@token}
          />
          <input type="hidden" name="kind" value={@submission.kind} />
          <input type="hidden" name="target" value={@submission.id} />
          <input :for={{name, value} <- @submission.fields} type="hidden" name={name} value={value} />
          <div
            id={"relearn-tab-" <> @scope}
            phx-hook={@myself && "RelearnSelection"}
            phx-target={@myself}
            data-relearn-saved={
              if @storage == :available, do: Jason.encode!(%{scope: @scope, items: @items})
            }
            data-relearn-hidden
            hidden
          >
            <input
              :for={item <- @off_page}
              type="hidden"
              name="sources[]"
              value={item["value"]}
              data-relearn-id={item["id"]}
            />
          </div>
          <fieldset>
            <legend>Choose up to {@limit} messages about this topic</legend>
            <p class="relearn-hint">
              Nothing is selected automatically. Suggested messages are connected to earlier sources;
              check that they still describe this topic. Choose messages from one execution mode.
            </p>
            <p class="relearn-hint" data-relearn-help>
              <span :if={@stale}>A selected message changed and was removed. Review it before selecting again.</span>
              <%= case @storage do %>
                <% :available -> %>
                  Selections stay in this tab across source searches and pages. Choose messages from one execution mode.
                <% :unavailable -> %>
                  Browser storage is unavailable. Selections stay on the current page only. Search before selecting messages.
                <% :waiting -> %>
                  Without JavaScript and browser storage, selections stay on the current page only. Search before selecting messages.
              <% end %>
            </p>
            <div class="relearn-selection-tools">
              <span data-relearn-count role="status" aria-live="polite" hidden={@storage == :waiting}>
                {length(@items)} of {@limit} selected<span :if={@off_page != []}> · {length(@off_page)} on other pages</span>
              </span>
              <button
                type="button"
                class="ui-button secondary"
                data-relearn-clear
                hidden={@storage == :waiting}
                disabled={@items == []}
              >
                Clear selection
              </button>
            </div>
            <ul class="relearn-sources">
              <li :for={source <- @sources}>
                <label for={"relearn-source-#{source.id}"}>
                  <input
                    id={"relearn-source-#{source.id}"}
                    type="checkbox"
                    name="sources[]"
                    value={source.value}
                    data-relearn-source={source.id}
                    checked={@selected[source.id] == source.value}
                    disabled={length(@items) >= @limit and !Map.has_key?(@selected, source.id)}
                  />
                  <span>
                    <span class="relearn-source-meta">
                      <time datetime={DateTime.to_iso8601(source.at)}>{timestamp(source.at)}</time>
                      <%= if source.person do %>
                        <Kit.person person={source.person} />
                      <% else %>
                        <span>{source.actor}</span>
                      <% end %>
                      <span :if={source.mode}>{source.mode}</span>
                      <span :if={source.suggested}>Connected to earlier sources</span>
                    </span>
                  </span>
                </label>
                <div class={[
                  "relearn-excerpt markdown-preview",
                  source.expanded && "relearn-excerpt-clipped"
                ]}>
                  {source.html}
                </div>
                <details :if={source.expanded}>
                  <summary>Read full message</summary>
                  <div class="relearn-full-message markdown-preview">
                    {source.html}
                  </div>
                </details>
                <a
                  :if={source.url}
                  class="relearn-original"
                  href={source.url}
                  {OutboundLink.attributes(source.url, nil, rel: "noopener noreferrer")}
                >Open original message →</a>
                <p :if={source.truncated} class="relearn-hint">
                  This message exceeds the inspection display limit.
                </p>
              </li>
            </ul>
          </fieldset>
          <p :if={@preview.existing_batch} class="relearn-hint">
            Selecting again keeps this request and its past attempts. It grants one additional model start;
            it does not reset the amount already spent.
          </p>
          <.form_feedback :if={@error} id="relearn-error" message={@error} tone={:error} />
          <button
            type="submit"
            class="ui-button primary"
            disabled={@storage != :waiting and @items == []}
            phx-disable-with="Starting…"
          >{@submission.label}</button>
        </form>
        <.pager
          page={@preview.page}
          pages={@preview.pages}
          path={&path(@preview, &1)}
          label="Relearning source pages"
          earlier="← Previous messages"
          later="Next messages →"
          summary={"#{@preview.total} messages"}
        />
      </div>
    </section>
    """
  end

  def resource(id, version, generation), do: "#{id}:#{version}:#{generation}"

  def reselect_resource(id, budget, version, generation),
    do: "#{id}:#{budget}:#{version}:#{generation}"

  def source_value(entry) do
    %{
      "source_input_id" => entry.input_id,
      "revision" => entry.revision,
      "fingerprint" => entry.fingerprint
    }
    |> CanonicalJSON.encode!()
    |> Base.url_encode64(padding: false)
  end

  def reason(:learning_disabled),
    do: "Learning is disabled. Enable the learning worker before requesting relearning."

  def reason(:knowledge_available),
    do: "This topic is available for recall; normal learning can update it."

  def reason(:knowledge_changed), do: "This topic changed. Reload it before choosing sources."

  def reason(:learning_remote_unresolved) do
    "An earlier model execution has not stopped. Relearning must wait for its stop confirmation."
  end

  def reason(:learning_batch_busy),
    do: "This request is still in progress. Inspect its activity before choosing new sources."

  def reason(:knowledge_not_found), do: "This topic no longer exists."

  def reason(:learning_configuration_invalid) do
    "Learning cannot start with its current configuration. Check Learning and Models in Settings before relearning this topic."
  end

  def reason(:knowledge_rebuild_conflict) do
    "This topic or its source access changed. Reload the topic and choose current messages again."
  end

  def reason(:learning_source_stale) do
    "The selected sources are no longer eligible. Choose current messages from this conversation."
  end

  def reason(:learning_mixed_execution_modes) do
    "Choose messages from the same execution mode: either live or shadow. Clear the mixed selection and select again."
  end

  def reason(:token),
    do: "This topic changed since the page was drawn. Reload it and choose current messages."

  def reason(:invalid_learning_rebuild), do: reason(:form)
  def reason(:form), do: "Choose 1 to 16 current messages using the source selector."
  def reason(reason), do: LearningActivity.error(reason)

  defp submission(%{existing_batch: %{id: id, budget_version: budget}} = preview) do
    %{
      kind: "reselect",
      id: id,
      path: "/actions/learning/#{id}/reselect",
      action: "learning:reselect",
      resource: reselect_resource(id, budget, preview.version, preview.generation),
      fields: [
        {"budget_version", budget},
        {"version", preview.version},
        {"generation", preview.generation}
      ],
      label: "Use these messages and grant one more start"
    }
  end

  defp submission(preview) do
    %{
      kind: "relearn",
      id: preview.topic_id,
      path: "/actions/knowledge/#{preview.topic_id}/relearn",
      action: "knowledge:relearn",
      resource: resource(preview.topic_id, preview.version, preview.generation),
      fields: [{"version", preview.version}, {"generation", preview.generation}],
      label: "Relearn from selected messages"
    }
  end

  defp sources(preview) do
    secrets = InspectionRedactor.configured_secrets()
    workspace = Slack.destination_workspace(Map.get(preview, :conversation_ref))

    Enum.map(preview.entries, fn entry ->
      artifact = InspectionRedactor.artifact(entry.content, secrets: secrets, max_bytes: 65_536)

      text =
        case Jason.decode(artifact.text || "{}") do
          {:ok, %{} = content} -> SourceText.from_content(content) || artifact.text
          _ -> artifact.text || "Message text is unavailable."
        end

      %{
        id: entry.input_id,
        value: source_value(entry),
        at: entry.occurred_at,
        url:
          ConversationMemory.source_message(%{
            transport: Map.get(preview, :transport),
            conversation_ref: Map.get(preview, :conversation_ref),
            source_message_ref: entry.source_message_ref
          }),
        # A Slack person reads as every person does; the name cache redacts
        # their name as it keeps it.
        person:
          if(Slack.person_ref?(entry.actor_ref), do: Slack.person(workspace, entry.actor_ref)),
        actor:
          InspectionRedactor.artifact(actor(workspace, entry.actor_ref, entry.content),
            secrets: secrets
          ).text,
        mode: mode(Map.get(entry, :execution_mode)),
        suggested: entry.suggested?,
        html: SlackMarkdown.html(text, workspace),
        expanded: String.length(text) > 240,
        truncated: artifact.truncated
      }
    end)
  end

  defp actor(_workspace, "github-user:" <> _id = ref, content),
    do: GitHubNames.label(ref, GitHub.sender_login(content, ref))

  defp actor(workspace, ref, _content) when is_binary(workspace) and is_binary(ref) do
    ref = ref |> String.replace_prefix("slack:user:", "") |> String.replace_prefix("bot:", "")
    Slack.name(workspace, ref)
  end

  defp actor(_workspace, ref, _content), do: ref

  defp mode(mode) when mode in [:shadow, "shadow"], do: "Shadow mode"
  defp mode(mode) when mode in [:live, "live"], do: "Live mode"
  defp mode(_mode), do: nil

  defp path(preview, page) do
    "/memory/learned?" <>
      Paths.encode_query(%{
        "item" => preview.topic_id,
        "rebuild_q" => Map.get(preview, :q, ""),
        "rebuild_page" => page
      }) <> "#relearn"
  end
end
