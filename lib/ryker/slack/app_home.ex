defmodule Ryker.Slack.AppHome do
  @moduledoc """
  Publishes one bounded, host-rendered Slack App Home view.

  Operational detail is restricted to configured operators. Other authorized workspace
  members and guests receive a small availability page, so opening Home cannot disclose
  private incident, task, memory, or schedule state.

  The dashboard sections are a capped digest. `publish_collection/4` opens the
  complete authorized list of one collection in the same Home tab, one bounded
  page at a time, which is what a channel card means when it says an operator
  can open Home for the complete list.
  """
  alias Ryker.Slack.{Collections, ControlValue, HomeEvent, Operators, Permalink, SavedEntity}
  alias Ryker.Slack.Renderer.Blocks
  alias Ryker.Text
  alias Ryker.Wording

  @maximum_attention 8
  @maximum_work 8
  @maximum_incidents 5
  @maximum_behaviors 5
  @maximum_memories 5
  @maximum_memory_reviews 2
  @maximum_schedules 5
  @maximum_collection_rows 10
  @maximum_text 240
  @action_instance_separator "__i"

  @spec handle(HomeEvent.t(), map()) :: {:ok, map()} | {:error, term()}
  def handle(%HomeEvent{} = event, %{} = options) do
    with {:ok, true} <- allowed?(event, options),
         {:ok, access, view} <- view(event, options),
         :ok <- publish(event, with_console(view, access, event, options), options) do
      {:ok, %{access: access, outcome: :published}}
    else
      {:ok, false} -> {:ok, %{access: :denied, outcome: :ignored}}
      {:error, reason} -> {:error, reason}
    end
  end

  def handle(_event, _options), do: {:error, {:invalid_app_home, :request}}

  @doc """
  Publishes one bounded page of a collection's complete authorized list.

  The page is read again on every click, so it carries the reader's current
  channel access rather than the access they had when the button was rendered.
  """
  @spec publish_collection(HomeEvent.t(), Collections.kind(), non_neg_integer(), map()) ::
          {:ok, map()} | {:error, term()}
  def publish_collection(%HomeEvent{} = event, kind, offset, %{} = options) do
    with {:ok, true} <- allowed?(event, options),
         {:ok, access, view} <- collection_page(event, kind, offset, options),
         :ok <- publish(event, view, options) do
      {:ok, %{access: access, outcome: :published}}
    else
      {:ok, false} -> {:ok, %{access: :denied, outcome: :ignored}}
      {:error, reason} -> {:error, reason}
    end
  end

  def publish_collection(_event, _kind, _offset, _options),
    do: {:error, {:invalid_app_home, :request}}

  # An operator's Home opens the console with a link made as Home is drawn, the way
  # `/ryker sign-in` makes one (Andrew, 2026-10-13). Home is drawn again each time it is opened,
  # so the link is new each time; one that cannot be made leaves Home without the button.
  defp with_console(%{"blocks" => [first | rest]} = view, :operator, event, options) do
    with link when is_function(link, 2) <- Map.get(options, :console_link),
         {:ok, url} <- link.(event.workspace_ref, event.actor_ref) do
      button = button("ryker_home_console", "Open the console", "console", nil, url)
      %{view | "blocks" => [first, actions([button]) | rest]}
    else
      _unavailable -> view
    end
  end

  defp with_console(view, _access, _event, _options), do: view

  defp allowed?(event, options) do
    with directory when is_atom(directory) <- Map.get(options, :directory),
         client <- Map.get(options, :client),
         true <- function_exported?(directory, :user_allowed, 3) do
      case directory.user_allowed(client, event.actor_ref, event.workspace_ref) do
        {:ok, allowed} when is_boolean(allowed) -> {:ok, allowed}
        {:error, reason} -> {:error, reason}
        _invalid -> {:error, {:invalid_app_home, :directory}}
      end
    else
      _invalid -> {:error, {:invalid_app_home, :directory}}
    end
  end

  defp view(event, options) do
    authorized_view(event, options, fn shared_conversations ->
      with projection when is_function(projection, 3) <- Map.get(options, :projection),
           %{} = snapshot <-
             projection.(event.workspace_ref, event.actor_ref, shared_conversations) do
        {:ok, operator_view(snapshot)}
      else
        {:error, reason} -> {:error, reason}
        _invalid -> {:error, {:invalid_app_home, :projection}}
      end
    end)
  end

  defp collection_page(event, kind, offset, options) do
    authorized_view(event, options, fn shared_conversations ->
      with projection when is_function(projection, 4) <- Map.get(options, :collection),
           %{} = collection <-
             projection.(kind, event.workspace_ref, shared_conversations, offset) do
        {:ok, collection_view(collection)}
      else
        {:error, reason} -> {:error, reason}
        _invalid -> {:error, {:invalid_app_home, :collection}}
      end
    end)
  end

  # One place decides who sees operational detail, so the dashboard and the
  # complete lists cannot drift apart on who is an operator.
  defp authorized_view(event, options, build) do
    operators = Map.get(options, :operators)

    cond do
      not match?(%Operators{}, operators) ->
        {:error, {:invalid_app_home, :operators}}

      not Operators.operator?(operators, event.actor_ref) ->
        {:ok, :restricted, restricted_view()}

      true ->
        with {:ok, shared_conversations} <- shared_conversations(event, options),
             {:ok, view} <- build.(shared_conversations) do
          {:ok, :operator, view}
        end
    end
  end

  defp shared_conversations(event, options) do
    case Map.get(options, :shared_conversations) do
      callback when is_function(callback, 3) ->
        case callback.(Map.get(options, :client), event.actor_ref, event.workspace_ref) do
          {:ok, %MapSet{} = conversations} -> {:ok, conversations}
          {:error, reason} -> {:error, reason}
          _invalid -> {:error, {:invalid_app_home, :shared_conversations}}
        end

      _missing ->
        {:error, {:invalid_app_home, :shared_conversations}}
    end
  end

  defp publish(event, view, options) do
    with api when is_atom(api) <- Map.get(options, :api),
         client <- Map.get(options, :client),
         true <- function_exported?(api, :publish_home, 3) do
      api.publish_home(client, event.actor_ref, view)
    else
      _invalid -> {:error, {:invalid_app_home, :publisher}}
    end
  end

  # A dashboard the host could not read is not a dashboard with nothing on it.
  # Rendering the ordinary empty view for it was the most convincing wrong
  # answer this surface could give: the reader concluded they had no schedules,
  # no rules and no work.
  defp operator_view(%{readable: false}) do
    %{
      "blocks" => [
        header("Ryker"),
        section(
          "I couldn't read your dashboard just now, so this is not a list of everything you have. Try again shortly."
        )
      ],
      "type" => "home"
    }
  end

  defp operator_view(snapshot) do
    needs_attention = bounded_list(snapshot, :needs_attention, @maximum_attention)
    attention_refs = MapSet.new(needs_attention, &Map.get(&1, :ref))

    work =
      snapshot
      |> bounded_list(:work, @maximum_work)
      |> Enum.reject(&MapSet.member?(attention_refs, Map.get(&1, :ref)))

    incidents = bounded_list(snapshot, :incidents, @maximum_incidents)
    behaviors = bounded_list(snapshot, :behaviors, @maximum_behaviors)
    memories = bounded_list(snapshot, :memories, @maximum_memories)
    memory_reviews = bounded_list(snapshot, :memory_reviews, @maximum_memory_reviews)

    memory_review_count =
      bounded_count(Map.get(snapshot, :memory_review_count), length(memory_reviews))

    schedules = bounded_list(snapshot, :schedules, @maximum_schedules)

    blocks =
      [header("Needs your attention")]
      |> append_rows(
        needs_attention,
        &attention_blocks/1,
        "Nothing needs your attention right now."
      )
      |> append_section("In flight", work, &work_block/1)
      |> append_section("Incident rooms", incidents, &incident_block/1)
      |> append_control_section("Memory review", memory_reviews, &memory_review_blocks/1)
      |> append_memory_review_overflow(memory_review_count, length(memory_reviews))
      |> append_control_section("Saved knowledge", memories, &memory_blocks/1)
      |> append_control_section("Rules and preferences", behaviors, &behavior_blocks/1)
      |> append_control_section("Schedules", schedules, &schedule_blocks/1)
      |> Kernel.++([collection_controls()])
      |> unique_action_ids()

    %{"blocks" => blocks, "type" => "home"}
  end

  # The sections above are a capped digest of what is active. These open the
  # complete authorized list a channel card points an operator at.
  defp collection_controls do
    actions(
      Enum.map(
        [
          {:schedules, "All schedules"},
          {:standing_rules, "All standing rules"},
          {:knowledge, "All saved knowledge"}
        ],
        fn {kind, text} ->
          button("ryker_home_show_collection", text, collection_value(kind, 0))
        end
      )
    )
  end

  defp collection_value(kind, offset), do: "home-collection:#{kind}:#{offset}"

  defp collection_view(collection) do
    kind = Map.get(collection, :kind)
    rows = collection |> Map.get(:rows, []) |> List.wrap()

    blocks =
      [header(collection_title(kind)), collection_summary_block(collection)] ++
        Enum.map(rows, &collection_row/1) ++
        [actions(collection_page_controls(collection))]

    %{"blocks" => unique_action_ids(blocks), "type" => "home"}
  end

  # A count belongs in the quiet line above a list; "this could not be loaded"
  # is the answer itself and is read as body text.
  defp collection_summary_block(%{outcome: outcome} = collection)
       when outcome in [:empty, :unavailable],
       do: section(collection_summary(collection))

  defp collection_summary_block(collection), do: context(collection_summary(collection))

  defp collection_row(row) do
    title = bounded(Map.get(row, :title) || Map.get(row, :ref, "Saved item"))
    detail = bounded_part(Map.get(row, :detail) || "Saved", 60)
    section("#{title} · #{detail}", open_button(row))
  end

  defp collection_page_controls(collection) do
    kind = Map.get(collection, :kind)
    offset = Map.get(collection, :offset, 0)
    page_size = collection_page_size(collection)
    total = Map.get(collection, :total, 0)

    [
      if(offset > 0) do
        button(
          "ryker_home_show_collection",
          "Previous",
          collection_value(kind, max(offset - page_size, 0))
        )
      end,
      if(offset + page_size < total) do
        button(
          "ryker_home_show_collection",
          "Next",
          collection_value(kind, offset + page_size)
        )
      end,
      button("ryker_home_show_dashboard", "Back to Home", "home-collection:dashboard")
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp collection_summary(%{outcome: :unavailable} = collection) do
    "I couldn't load your #{collection_label(Map.get(collection, :kind))} right now. " <>
      "Try again in a moment."
  end

  defp collection_summary(%{outcome: :empty} = collection),
    do: collection_empty(Map.get(collection, :kind))

  defp collection_summary(collection) do
    total = Map.get(collection, :total, 0)
    kind = Map.get(collection, :kind)
    label = collection_count_label(kind, total)
    page_size = collection_page_size(collection)
    pages = max(ceil(total / page_size), 1)
    page = div(Map.get(collection, :offset, 0), page_size) + 1
    counted = "#{total} #{label} in the channels we share"

    if pages > 1, do: "#{counted} · page #{page} of #{pages}", else: "#{counted}."
  end

  defp collection_page_size(collection) do
    case Map.get(collection, :page_size) do
      size when is_integer(size) and size > 0 -> size
      _unknown -> @maximum_collection_rows
    end
  end

  defp collection_title(:schedules), do: "All schedules"
  defp collection_title(:standing_rules), do: "All standing rules"
  defp collection_title(:knowledge), do: "All saved knowledge"
  defp collection_title(_kind), do: "Saved items"

  defp collection_label(:schedules), do: "schedules"
  defp collection_label(:standing_rules), do: "standing rules"
  defp collection_label(:knowledge), do: "saved knowledge items"
  defp collection_label(_kind), do: "saved items"

  defp collection_count_label(:schedules, count),
    do: Wording.word(count, "schedule", "schedules")

  defp collection_count_label(:standing_rules, count),
    do: Wording.word(count, "standing rule", "standing rules")

  defp collection_count_label(:knowledge, count),
    do: Wording.word(count, "saved knowledge item", "saved knowledge items")

  defp collection_count_label(_kind, count), do: Wording.word(count, "saved item", "saved items")

  defp collection_empty(:schedules),
    do: "No schedules are set up in the channels we share."

  defp collection_empty(:standing_rules),
    do: "No standing rules are set up in the channels we share."

  defp collection_empty(:knowledge),
    do: "I haven't saved any preferences, guidance or memories in the channels we share."

  defp collection_empty(_kind), do: "Nothing is saved in the channels we share."

  defp restricted_view do
    %{
      "blocks" => [
        header("Ryker"),
        section("Ryker is available in configured channels."),
        context("Private operational details are limited to configured operators.")
      ],
      "type" => "home"
    }
  end

  defp append_rows(blocks, [], _renderer, empty), do: blocks ++ [section(empty)]

  defp append_rows(blocks, rows, renderer, _empty),
    do: blocks ++ Enum.flat_map(rows, &(renderer.(&1) |> List.wrap()))

  defp append_section(blocks, _title, [], _renderer), do: blocks

  defp append_section(blocks, title, rows, renderer) do
    blocks ++ [divider(), header(title)] ++ Enum.map(rows, renderer)
  end

  defp append_control_section(blocks, _title, [], _renderer), do: blocks

  defp append_control_section(blocks, title, rows, renderer) do
    blocks ++ [divider(), header(title)] ++ Enum.flat_map(rows, renderer)
  end

  defp append_memory_review_overflow(blocks, count, shown) when count > shown do
    blocks ++
      [
        context(
          "#{count - shown} more memory #{Wording.word(count - shown, "review is", "reviews are")} available in the Ryker control plane."
        )
      ]
  end

  defp append_memory_review_overflow(blocks, _count, _shown), do: blocks

  defp attention_blocks(row) do
    detail = Map.get(row, :detail) || attention_label(Map.get(row, :kind))

    [work_summary(row, detail)]
    |> append_attention_controls(row)
  end

  # Why a row needs the reader, in words: it said "operator input", "publish
  # pending" and "retained workspace" (Slack as Andrew, 2026-10-09).
  defp attention_label(:operator_input), do: "Waiting for your answer"

  defp attention_label(:blocked_work),
    do: "Ryker couldn't finish this request. Review the thread for the saved error."

  defp attention_label(:blocked_incident), do: "Incident room needs you"
  defp attention_label(:retained_workspace), do: "Kept, never published"
  defp attention_label(:published), do: "Pull request changed outside Ryker"
  defp attention_label(status) when status in [:reviewed, :blocked], do: "Not published yet"
  defp attention_label(_publication), do: "Pull request on its way"

  # What the work is and where it stands, in words. The row said
  # `ingress-input:01a11f07-… · waiting for event; next: external event`
  # (Slack as Andrew, 2026-10-09).
  defp work_block(row) do
    work_summary(row, work_status(row))
  end

  # The trusted source link is the title, so rows do not repeat an Open
  # button. Native text nodes keep source text literal, including Markdown
  # and mention-like text; only a separately validated URL becomes a link.
  defp work_summary(row, detail) do
    title = bounded(Map.get(row, :title) || "Request details unavailable")
    title = String.replace(title, ~r/\s+/u, " ")

    title_element =
      case open_button(row) do
        %{"url" => url} ->
          %{"type" => "link", "url" => url, "text" => title, "style" => %{"bold" => true}}

        _unavailable ->
          %{"type" => "text", "text" => title, "style" => %{"bold" => true}}
      end

    %{
      "type" => "rich_text",
      "elements" => [
        %{
          "type" => "rich_text_section",
          "elements" => [
            title_element,
            %{"type" => "text", "text" => "\n" <> bounded_part(detail, 900)}
          ]
        }
      ]
    }
  end

  defp work_status(%{next_action: "operator_input"}), do: "Waiting for your answer"
  defp work_status(%{next_action: "external_event"}), do: "Waiting for an update"
  defp work_status(%{next_action: "deliver_result"}), do: "Sending the answer"
  defp work_status(%{next_action: "operator_recovery"}), do: "Ryker needs help to continue"
  defp work_status(%{next_action: "reconcile_stop"}), do: "Stopping"
  defp work_status(%{next_action: "start_work"}), do: "Starting"
  defp work_status(_row), do: "Working"

  defp incident_block(row) do
    work_summary(row, incident_status(Map.get(row, :status)))
  end

  defp incident_status(:requested), do: "Creating the room"
  defp incident_status(:blocked), do: "Needs you"
  defp incident_status(_open), do: "Incident room open"

  defp memory_blocks(%{ref: ref, revision: fingerprint} = row) do
    value = ControlValue.encode("memory", ref, fingerprint)
    subject = bounded(Map.get(row, :subject, Map.get(row, :ref, "Memory")))
    kind = row |> Map.get(:kind, :memory) |> SavedEntity.memory_kind()

    [
      section("#{subject} · #{kind}", open_button(row)),
      actions([
        button(
          "ryker_home_forget_memory",
          "Forget",
          value,
          destructive_confirm(
            "Forget this memory?",
            "I'll stop recalling it and forget what I learned from the same message."
          )
        )
      ])
    ]
  end

  defp memory_review_blocks(row) do
    kind = row |> Map.get("kind", "review") |> label()
    review_ref = Map.get(row, "review_ref")
    entries = Map.get(row, "entries", [])
    entry_count = length(entries)
    keep_label = if Map.get(row, "kind") == "duplicate", do: "Keep separate", else: "Keep"

    review_actions = [
      button("ryker_home_keep_memory_review", keep_label, review_ref),
      if(editable_memory_review?(row),
        do: button("ryker_home_edit_memory_review", "Edit…", review_ref),
        else: nil
      ),
      if Map.get(row, "kind") == "duplicate" do
        button(
          "ryker_home_merge_memory_review",
          "Merge (#{entry_count})",
          review_ref,
          destructive_confirm(
            "Merge #{entry_count} entries?",
            "The newest entry will remain; #{max(entry_count - 1, 0)} duplicate values will be redacted.",
            "Merge",
            "Cancel"
          )
        )
      else
        nil
      end,
      button(
        "ryker_home_forget_memory_review",
        "Forget all (#{entry_count})",
        review_ref,
        destructive_confirm(
          "Forget all #{entry_count} entries?",
          "Every displayed stored value in this review will be redacted."
        )
      )
    ]

    summary =
      section(
        "#{kind} · #{Wording.count(entry_count, "affected entry", "affected entries")}\n#{Map.get(row, "reason", "Review this memory.")}"
      )

    entry_blocks =
      entries
      |> Enum.with_index(1)
      |> Enum.map(fn {entry, index} ->
        section(memory_review_entry(entry, index, entry_count), open_button(entry))
      end)

    [summary | entry_blocks] ++ [actions(Enum.reject(review_actions, &is_nil/1))]
  end

  # Each entry in words, saying who it is for and, only when that differs, who
  # sees it: entries read "scope: workspace (slack:T123); visibility:
  # workspace; value: …" (2026-10-10).
  defp memory_review_entry(entry, index, count) do
    subject = bounded_part(Map.get(entry, "subject", "Memory"), 40)
    value = bounded_part(Map.get(entry, "value") || "(redacted)", 72)
    applies = audience_words(Map.get(entry, "scope"))
    seen = audience_words(Map.get(entry, "visibility"))
    audience = if seen == applies, do: applies, else: "#{applies}, seen by #{seen}"

    "#{index}/#{count} #{subject}: #{value} · #{audience}"
  end

  defp audience_words("workspace"), do: "the whole workspace"
  defp audience_words("global"), do: "everyone"
  defp audience_words("conversation"), do: "one conversation"
  defp audience_words("repository"), do: "one repository"
  defp audience_words(audience) when audience in ["operator", "private"], do: "one person"
  defp audience_words(_audience), do: "unknown"

  defp editable_memory_review?(%{
         "kind" => "stale",
         "entries" => [%{"subject" => subject, "value" => value}]
       }) do
    bounded_input?(subject, 120) and bounded_input?(value, 4_000)
  end

  defp editable_memory_review?(_review), do: false

  defp bounded_input?(value, maximum) when is_binary(value) do
    length = value |> String.trim() |> String.length()
    length in 1..maximum
  end

  defp bounded_input?(_value, _maximum), do: false

  defp bounded_count(value, _fallback) when is_integer(value) and value >= 0, do: value
  defp bounded_count(_value, fallback), do: fallback

  defp behavior_blocks(row) do
    subject = bounded(Map.get(row, :subject, Map.get(row, :ref, "Behavior")))
    kind = row |> Map.get(:kind, :behavior) |> behavior_kind()
    status = Map.get(row, :status, :active)

    status_button =
      case status do
        :disabled ->
          button("ryker_home_enable_behavior", "Enable", versioned_control(:behavior, row))

        _active ->
          button("ryker_home_disable_behavior", "Disable", versioned_control(:behavior, row))
      end

    [
      section("#{subject} · #{kind} · #{behavior_status(status)}", open_button(row)),
      actions([
        status_button,
        button(
          "ryker_home_delete_behavior",
          "Delete",
          versioned_control(:behavior, row),
          destructive_confirm("Delete this behavior?", "This cannot be re-enabled.")
        )
      ])
    ]
  end

  defp schedule_blocks(row) do
    title = bounded(Map.get(row, :title, Map.get(row, :ref, "Schedule")))
    status = Map.get(row, :status, :active)

    status_button =
      case status do
        :paused ->
          button("ryker_home_resume_schedule", "Resume", versioned_control(:schedule, row))

        :active ->
          button("ryker_home_pause_schedule", "Pause", versioned_control(:schedule, row))

        _terminal ->
          nil
      end

    delete_button =
      if status in [:active, :paused] do
        button(
          "ryker_home_delete_schedule",
          "Delete",
          versioned_control(:schedule, row),
          destructive_confirm("Delete this schedule?", "Future occurrences will stop.")
        )
      end

    buttons =
      [
        button("ryker_home_run_schedule", "Run now", versioned_control(:schedule, row)),
        status_button,
        open_button(row, "Change in chat"),
        delete_button
      ]
      |> Enum.reject(&is_nil/1)

    [schedule_section(title, status, Map.get(row, :next_occurrence_at)), actions(buttons)]
  end

  # In words, with the next run as the moment itself, which Slack shows in each
  # reader's own time: the row read "active; 2026-10-12T07:00:00.000000Z"
  # (Slack as Andrew, 2026-10-10).
  defp schedule_section(title, :active, %DateTime{} = at) do
    next = Blocks.slack_date(DateTime.to_iso8601(at))

    %{
      "text" => %{
        "text" => "#{Blocks.escape(title)} · Active · next run #{next}",
        "type" => "mrkdwn"
      },
      "type" => "section"
    }
  end

  defp schedule_section(title, status, _next), do: section("#{title} · #{Wording.label(status)}")

  defp behavior_kind(:standing_assignment), do: "Standing rule"
  defp behavior_kind(kind), do: Wording.label(kind)

  defp behavior_status(:disabled), do: "Paused"
  defp behavior_status(status), do: Wording.label(status)

  defp append_attention_controls(blocks, %{controls: controls} = row) when is_list(controls) do
    buttons =
      controls
      |> Enum.map(&attention_control(&1, row))
      |> Enum.reject(&is_nil/1)

    if buttons == [], do: blocks, else: blocks ++ [actions(buttons)]
  end

  defp append_attention_controls(blocks, _row), do: blocks

  defp attention_control("retry", row),
    do: publication_button(row, "ryker_home_retry_publication", "Retry publication")

  defp attention_control("update", row),
    do: publication_button(row, "ryker_home_update_publication", "Review latest state")

  defp attention_control("discard", row) do
    publication_button(
      row,
      "ryker_home_discard_publication",
      "Discard candidate",
      destructive_confirm(
        "Discard this publication candidate?",
        "The reviewed publication custody will become terminal."
      )
    )
  end

  defp attention_control("discard_workspace", row) do
    with ref when is_binary(ref) <- Map.get(row, :ref),
         fingerprint when is_binary(fingerprint) <- Map.get(row, :discard_plan_fingerprint) do
      button(
        "ryker_home_discard_workspace",
        "Discard retained work",
        "ryker-work-control:#{ref}:#{fingerprint}",
        destructive_confirm(
          "Discard this retained workspace?",
          "Ryker asks the worker for a new plan first. Uncommitted changes stay safe."
        )
      )
    else
      _invalid -> nil
    end
  end

  defp attention_control(_control, _row), do: nil

  defp publication_button(row, action_id, text, confirm \\ nil) do
    with ref when is_binary(ref) <- Map.get(row, :ref),
         generation when is_integer(generation) and generation > 0 <-
           Map.get(row, :recovery_generation),
         "publication:" <> id <- ref do
      button(action_id, text, "publication-recovery:#{id}:#{generation}", confirm)
    else
      _invalid -> nil
    end
  end

  defp open_button(row, text \\ "Open") do
    url = Map.get(row, :url, Map.get(row, "url"))
    ref = Map.get(row, :ref, Map.get(row, "memory_ref"))

    case {url, ref} do
      {url, ref} when is_binary(url) and is_binary(ref) ->
        if String.starts_with?(url, "https://slack.com/app_redirect?") or
             Permalink.archive_url?(url),
           do: button("ryker_home_open", text, ref, nil, url)

      _missing ->
        nil
    end
  end

  defp bounded_list(snapshot, key, maximum) do
    case Map.get(snapshot, key, []) do
      rows when is_list(rows) -> Enum.take(rows, maximum)
      _invalid -> []
    end
  end

  defp label(value) when is_atom(value), do: value |> Atom.to_string() |> label()

  defp label(value) when is_binary(value) do
    value
    |> Wording.words()
    |> bounded()
  end

  defp label(_value), do: "unknown"

  defp bounded(value) when is_binary(value) do
    value
    |> String.replace(~r/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]/u, " ")
    |> String.slice(0, @maximum_text)
  end

  defp bounded(_value), do: "Unknown"

  defp bounded_part(value, maximum) when is_binary(value) do
    value
    |> String.replace(~r/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]/u, " ")
    |> Text.shorten(maximum)
  end

  defp bounded_part(_value, _maximum), do: "unknown"

  defp header(text), do: %{"text" => plain(text), "type" => "header"}
  defp section(text), do: section(text, nil)

  defp section(text, accessory) do
    block = %{"text" => plain(text), "type" => "section"}
    if is_map(accessory), do: Map.put(block, "accessory", accessory), else: block
  end

  defp context(text), do: %{"elements" => [plain(text)], "type" => "context"}
  defp actions(elements), do: %{"elements" => elements, "type" => "actions"}
  defp divider, do: %{"type" => "divider"}

  defp button(action_id, text, value, confirm \\ nil, url \\ nil) do
    button = %{
      "action_id" => action_id,
      "text" => plain(text),
      "type" => "button",
      "value" => bounded_part(value, 256)
    }

    button = if confirm, do: Map.put(button, "confirm", confirm), else: button
    if url, do: Map.put(button, "url", url), else: button
  end

  defp destructive_confirm(title, text, confirm \\ "Delete", deny \\ "Keep") do
    %{
      "confirm" => plain(confirm),
      "deny" => plain(deny),
      "style" => "danger",
      "text" => plain(text),
      "title" => plain(title)
    }
  end

  defp unique_action_ids(blocks) do
    {blocks, _occurrences} = Enum.map_reduce(blocks, %{}, &unique_block_action_ids/2)
    blocks
  end

  defp unique_block_action_ids(block, occurrences) do
    {block, occurrences} = unique_accessory_action_id(block, occurrences)
    unique_element_action_ids(block, occurrences)
  end

  defp unique_accessory_action_id(%{"accessory" => accessory} = block, occurrences) do
    {accessory, occurrences} = unique_action_id(accessory, occurrences)
    {Map.put(block, "accessory", accessory), occurrences}
  end

  defp unique_accessory_action_id(block, occurrences), do: {block, occurrences}

  defp unique_element_action_ids(%{"elements" => elements} = block, occurrences)
       when is_list(elements) do
    {elements, occurrences} = Enum.map_reduce(elements, occurrences, &unique_action_id/2)
    {Map.put(block, "elements", elements), occurrences}
  end

  defp unique_element_action_ids(block, occurrences), do: {block, occurrences}

  defp unique_action_id(%{"action_id" => action_id} = element, occurrences)
       when is_binary(action_id) do
    instance = Map.get(occurrences, action_id, 0) + 1
    occurrences = Map.put(occurrences, action_id, instance)

    if instance == 1,
      do: {element, occurrences},
      else:
        {Map.put(element, "action_id", "#{action_id}#{@action_instance_separator}#{instance}"),
         occurrences}
  end

  defp unique_action_id(element, occurrences), do: {element, occurrences}

  defp versioned_control(kind, row) do
    case {Map.get(row, :ref), Map.get(row, :revision)} do
      {ref, revision} when is_binary(ref) and is_integer(revision) and revision > 0 ->
        ControlValue.encode(kind, ref, revision)

      _invalid ->
        nil
    end
  end

  defp plain(text), do: %{"emoji" => true, "text" => bounded(text), "type" => "plain_text"}
end
