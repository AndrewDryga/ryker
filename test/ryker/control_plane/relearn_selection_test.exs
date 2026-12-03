defmodule Ryker.ControlPlane.RelearnSelectionTest do
  use ExUnit.Case, async: false
  alias Phoenix.HTML.Safe
  alias Ryker.ControlPlane.{Assets, RelearnPanel}
  alias Ryker.Slack.Names

  test "every local control-plane module import has a served JavaScript asset" do
    # One missing helper makes the browser reject the whole entry module,
    # breaking the existing composer as well as source selection.
    entry =
      Assets.call(
        Plug.Test.conn(
          :get,
          String.replace_prefix(Assets.path("control-plane.js"), "/assets", "")
        ),
        []
      )

    assert entry.status == 200

    imports = Regex.scan(~r/from "\.\/([^"\s]+)"/, entry.resp_body)
    assert imports != []

    for [_, path] <- imports do
      response =
        Assets.call(
          Plug.Test.conn(:get, String.replace_prefix(Assets.path(path), "/assets", "")),
          []
        )

      assert response.status == 200, "missing imported asset #{path}"

      assert Plug.Conn.get_resp_header(response, "content-type") == [
               "text/javascript; charset=utf-8"
             ]
    end
  end

  test "an empty search page keeps the exact scoped form for off-page explicit selections" do
    # A correction and its original decision can live on different source pages.
    # Hiding the form on an empty search made that explicit set impossible to send.
    preview = preview()
    html = render(%{preview | entries: []})

    assert html =~ "No current messages match"
    assert html =~ ~s(data-relearn-scope="knowledge:relearn:#{preview.topic_id}:3:2")
    assert html =~ "data-relearn-hidden"
    assert html =~ "data-relearn-count"
    assert html =~ "data-relearn-clear"
    assert html =~ "current page only"
    assert html =~ ~s(method="post")
  end

  test "retry selection is scoped to both the target head and lifetime budget" do
    preview = preview()
    batch = %{id: Ecto.UUID.generate(), budget_version: 4}
    html = render(%{preview | existing_batch: batch})

    assert html =~ ~s(data-relearn-scope="learning:reselect:#{batch.id}:4:3:2")
    assert html =~ "one additional model start"
    refute html =~ ~r/<input[^>]*type="checkbox"[^>]*checked/
  end

  test "each exact source tuple exposes its identity and execution mode without preselection" do
    preview = preview()
    source = hd(preview.entries)
    html = render(preview)

    assert html =~ ~s(data-relearn-source="#{source.input_id}")
    assert html =~ RelearnPanel.source_value(source)
    assert html =~ "Shadow mode"
    assert html =~ "one execution mode"
    refute html =~ "Search or change pages before making your selection"
    refute html =~ ~r/<input[^>]*type="checkbox"[^>]*checked/
  end

  test "source authors use the workspace name cache and remain redacted" do
    start_supervised!(
      {Names,
       workspace: "TPICKER", fetch: fn _ -> {:ok, "Andrew <admin> password=do-not-display"} end}
    )

    Names.name("TPICKER", "UAUTHOR")
    GenServer.call(Names, :refresh)
    html = render(preview())

    assert html =~ "Andrew &lt;admin&gt;"
    assert html =~ "[redacted]"
    refute html =~ "do-not-display"
    refute html =~ "<span>UAUTHOR</span>"

    # The author is a person, linked to their Slack profile like every other
    # person Ryker shows (Andrew, 2026-09-26).
    assert html =~ ~s(href="https://slack.com/app_redirect?team=TPICKER&amp;channel=UAUTHOR")
  end

  test "rendered source Markdown does not preserve template indentation" do
    # Full message text is already rendered Markdown; pre-wrap on its container
    # added HEEx whitespace and broke the compact source picker on small screens.
    html = render(preview())
    assert html =~ ~s(class="relearn-excerpt markdown-preview)
    assert html =~ ~s(class="relearn-full-message markdown-preview")

    css =
      Assets.call(
        Plug.Test.conn(:get, String.replace_prefix(Assets.path("workspace.css"), "/assets", "")),
        []
      ).resp_body

    refute css =~ ~r/\.relearn-(?:excerpt|full-message)\s*\{[^}]*white-space:pre-wrap/
    assert css =~ ".ryker-app .relearn-selection-tools [hidden] { display:none; }"
  end

  test "a mixed-mode selection explains the correction without claiming an attempt exists" do
    message = RelearnPanel.reason(:learning_mixed_execution_modes)
    assert message =~ "live"
    assert message =~ "shadow"
    assert message =~ "same execution mode"
    refute message =~ "frozen attempt"
  end

  test "the limit and the submitted tuples include choices on other pages, even on an empty search" do
    initial = preview()
    entries = for _ <- 1..17, do: %{hd(initial.entries) | input_id: Ecto.UUID.generate()}
    first = %{initial | entries: Enum.take(entries, 16)}
    socket = picker(first) |> restore(nil)
    socket = Enum.reduce(first.entries, socket, &toggle/2)
    assert length(socket.assigns.items) == 16

    last = %{initial | page: 2, entries: [List.last(entries)]}
    socket = picker(last, socket)
    html = panel_html(socket)
    assert html =~ "16 on other pages"

    assert html
           |> LazyHTML.from_fragment()
           |> LazyHTML.query("input[type=hidden][name='sources[]']")
           |> Enum.count() == 16

    assert html =~ ~r/<input[^>]*type="checkbox"[^>]*disabled/
    assert toggle(hd(last.entries), socket).assigns.items == socket.assigns.items

    empty = picker(%{last | entries: [], q: "no results"}, socket)
    assert panel_html(empty) =~ "16 on other pages"
    assert {:noreply, cleared} = RelearnPanel.handle_event("clear-selection", %{}, empty)
    assert cleared.assigns.items == []
    assert all_unchecked?(picker(first, cleared))
  end

  test "restoring the tab checks scope, canonical tuple identity and revision before use" do
    initial = preview()
    entry = hd(initial.entries)
    socket = picker(initial)
    item = %{"id" => entry.input_id, "value" => RelearnPanel.source_value(entry)}
    saved = &Jason.encode!(%{scope: socket.assigns.id, items: &1})
    restored = restore(socket, saved.([item]))
    assert restored.assigns.items == [item]
    refute all_unchecked?(restored)
    changed = picker(%{initial | entries: [%{entry | revision: entry.revision + 1}]}, restored)
    assert changed.assigns.items == []
    assert panel_html(changed) =~ "A selected message changed"
    assert all_unchecked?(changed)

    for raw <- [
          saved.([Map.put(item, "id", Ecto.UUID.generate())]),
          saved.([Map.put(item, "value", "bad")]),
          saved.([Map.put(item, "text", "never kept")]),
          saved.([item, item]),
          saved.(List.duplicate(item, 17)),
          Jason.encode!(%{scope: "different budget", items: [item]}),
          Jason.encode!(%{scope: socket.assigns.id, items: [item], extra: 1}),
          "{bad",
          String.duplicate("a", 10_001)
        ] do
      assert restore(socket, raw).assigns.items == []
    end
  end

  test "losing browser storage keeps current page choices usable and drops off-page choices" do
    initial = preview()
    [entry] = initial.entries
    other = %{entry | input_id: Ecto.UUID.generate()}
    socket = picker(%{initial | entries: [entry, other]}) |> restore(nil)
    socket = picker(initial, toggle(entry, toggle(other, socket)))
    assert {:noreply, local} = RelearnPanel.handle_event("storage-unavailable", %{}, socket)
    assert [%{"id" => kept}] = local.assigns.items
    assert kept == entry.input_id
    assert panel_html(local) =~ "Browser storage is unavailable"
    assert picker(%{initial | entries: [other]}, local).assigns.items == []
  end

  defp picker(preview, socket \\ %Phoenix.LiveView.Socket{}) do
    panel = RelearnPanel.prepare(preview, String.duplicate("s", 32))
    {:ok, socket} = RelearnPanel.update(%{id: panel.scope, panel: panel}, socket)

    socket
  end

  defp restore(socket, raw) do
    {:noreply, socket} =
      RelearnPanel.handle_event(
        "restore-selection",
        %{"available" => true, "saved" => raw},
        socket
      )

    socket
  end

  defp toggle(entry, socket) do
    {:noreply, socket} =
      RelearnPanel.handle_event(
        "select-source",
        %{"id" => entry.input_id, "tuple" => RelearnPanel.source_value(entry), "checked" => true},
        socket
      )

    socket
  end

  defp panel_html(socket) do
    socket.assigns |> RelearnPanel.render() |> Safe.to_iodata() |> IO.iodata_to_binary()
  end

  defp all_unchecked?(socket),
    do: not (panel_html(socket) =~ ~r/<input[^>]*type="checkbox"[^>]*checked/)

  defp preview do
    input =
      "testdata/learning/retained-haproxy-lifecycle.json"
      |> File.read!()
      |> Jason.decode!()
      |> Map.fetch!("inputs")
      |> hd()

    {:ok, at, _} = DateTime.from_iso8601(input["occurred_at"] <> "Z")

    %{
      topic_id: Ecto.UUID.generate(),
      version: 3,
      generation: 2,
      eligible?: true,
      reason: nil,
      existing_batch: nil,
      transport: "slack",
      conversation_ref: "slack:TPICKER:CPICKER",
      entries: [
        %{
          input_id: Ecto.UUID.generate(),
          revision: input["revision"],
          fingerprint: input["event_fingerprint"],
          occurred_at: at,
          actor_ref: "UAUTHOR",
          execution_mode: :shadow,
          content: input["content"],
          source_message_ref: input["source_item_ref"],
          suggested?: true
        }
      ],
      page: 1,
      pages: 2,
      total: 21,
      q: ""
    }
  end

  defp render(preview) do
    RelearnPanel.render(%{
      __changed__: nil,
      panel: RelearnPanel.prepare(preview, String.duplicate("s", 32))
    })
    |> Safe.to_iodata()
    |> IO.iodata_to_binary()
  end
end
