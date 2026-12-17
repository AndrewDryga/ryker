defmodule Ryker.ControlPlane.PagesTest do
  @moduledoc """
  The secondary pages the live shell renders from `Pages.page/3`: every bounded
  read-only operator view against the projection doubles, the links between
  them, and the answer for a missing or unavailable record.

  These assertions used to run against static GET routes the HTTP router kept
  for the same pages. Those routes were unreachable in production because the
  live routes won, so the page body prepared here is the whole contract now.
  """
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest, only: [render_component: 2]
  alias Ryker.ControlPlane.{HTML, Pages, RunningSystem}
  alias Ryker.Fixtures.ControlPlaneOptions

  @episode_one ControlPlaneOptions.episode_one_id()
  @episode_blocked ControlPlaneOptions.episode_blocked_id()
  @episode_incident ControlPlaneOptions.episode_incident_id()
  @admission ControlPlaneOptions.admission_input_id()

  test "operator actions are buttons while inspection remains navigation" do
    # Text links made recovery actions look like more inspection pages.
    for path <- [
          "/failures/delivery/one",
          "/working-copies",
          "/memory",
          "/schedules/one"
        ] do
      # A record's own controls may sit opposite its title, in the page action.
      page = page(path)
      document = LazyHTML.from_fragment(page.body <> Map.get(page, :action, ""))
      assert LazyHTML.query(document, "a[href^='/actions/']") |> LazyHTML.to_tree() == []

      buttons =
        LazyHTML.query(document, "form[method='get'][action^='/actions/'] button[type='submit']")

      assert LazyHTML.to_tree(buttons) != [], "#{path} must expose native action buttons"
      refute LazyHTML.text(buttons) =~ "…"
    end

    # A failure's row is the way into its own page, whose buttons are actions;
    # the row itself carries none (Andrew, 2026-09-28).
    names = body("/failures") |> LazyHTML.query("article .entity-name a[href^='/failures/']")
    assert Enum.count(names) == Enum.count(body("/failures") |> LazyHTML.query("article"))
    assert body("/failures") |> LazyHTML.query("form, .ui-button") |> Enum.empty?()
  end

  test "renders every bounded read-only operator view without external assets" do
    # The kind still leads, so a heading never reads as a bare reference — but
    # the reference stays visible, because a page of rows all titled
    # Unknown names use a kind label; the channel link keeps its exact identity.
    channel = page("/channels/T123/C456")
    assert channel.title == "Slack channel"
    document = HTML.page(channel.title, channel.description, channel.body)
    assert document =~ "<h1>Slack channel</h1>"
    refute document =~ "<h1>C456</h1>"

    for {path, marker} <- [
          {"/memory", "Needs review"},
          {"/memory/learned", "Deploys happen after 15:00 UTC on weekdays."},
          {"/memory/learning", "2 messages waiting"},
          {"/incident-rooms", "Slack channels Ryker opens to work on an incident"},
          {"/incident-rooms/one", "Timeline"},
          {"/schedules", "Tasks Ryker runs at a set time"},
          {"/schedules/one", "What it asks for"},
          {"/follow-ups", "Follow-ups"},
          {"/channels", "Slack channels Ryker is in"},
          {"/channels/T123/C456", "What Ryker knows"},
          {"/repositories", "Code Ryker can read and work in."},
          {"/working-copies", "Working copies"},
          {"/memory/findings", "Findings"}
        ] do
      page = page(path)
      assert page.status == 200, path
      rendered = HTML.page(page.title, page.description, page.body)
      assert rendered =~ marker, path
      refute rendered =~ "<script", path
    end

    # What is running is part of Settings › Advanced.
    evidence = render_component(&RunningSystem.card/1, options().projection.running_system.())

    assert evidence =~ "Running now"
    refute evidence =~ "<script"

    usage = page("/usage", %{"window" => "24h"})
    assert usage.title == "Usage & cost"
    assert usage.body =~ "Total tokens"
    assert usage.body =~ "opus/high"

    memory = page("/memory")
    assert memory.title == "Facts"
    assert memory.description =~ "don't give it permission to act"
    assert memory.body =~ "Across the workspace"
    refute memory.body =~ "slack:T123"
    assert memory.body =~ "Keep separate"
  end

  test "every sub-page leads back to the page it belongs to, from above its title" do
    # Andrew, 2026-09-27, of a learning batch's page: "especially back button
    # you can't even find clearly", and of the rest, "it should be
    # standartized across app too". A failure, a schedule, a room and a
    # channel had no way back at all but the sidebar.
    for {path, back} <- [
          {"/incident-rooms/one", {"All incident rooms", "/incident-rooms"}},
          {"/schedules/one", {"All schedules", "/schedules"}},
          {"/channels/T123/C456", {"All channels", "/channels"}},
          {"/failures/delivery/one", {"All failures", "/failures"}}
        ] do
      assert page(path).back == back, path
    end

    for path <-
          ~w(/incident-rooms /schedules /channels /failures /memory/learned /memory/learning) do
      refute Map.has_key?(page(path), :back), path
    end

    failure = page("/failures/delivery/one")

    header =
      HTML.page(failure.title, failure.description, failure.body, failure.back)
      |> LazyHTML.from_document()
      |> LazyHTML.query(".page-header")

    assert LazyHTML.query(header, "nav.kit-back:first-child a[href='/failures']")
           |> LazyHTML.text() == "All failures"

    assert LazyHTML.query(header, "nav.kit-back + .page-heading h1") |> LazyHTML.text() ==
             failure.title
  end

  test "incident rooms have one canonical page with their actual room-only scope" do
    page = page("/incident-rooms")
    assert page.title == "Incident rooms"

    assert page.description == "Slack channels Ryker opens to work on an incident with your team."

    assert page.body =~ "href=\"/incident-rooms/one\""
    refute page.body =~ "Incident rooms and local incidents"
    assert page("/incident-rooms/one").status == 200
    # The address that carried the room's reference, prefix and all, is gone, and an open page at
    # it listens to nothing rather than failing to mount.
    assert page("/incident-rooms/incident-room:one").status == 404
    assert page("/incident-rooms/incident-room%3Aone").status == 404
    assert Pages.subscriptions(["incident-rooms", "incident-room:one"], %{}) == []
    assert Pages.subscriptions(["schedules", "schedule:one"], %{}) == []
    assert page("/incident-rooms", %{"q" => "room", "status" => "blocked"}).status == 200

    for path <- ["/incidents", "/incidents/incident%3Aone", "/audit"] do
      assert page(path).status == 404, path
    end
  end

  # A database lock timeout sent the operator looking for a Slack refusal.
  test "a failed delivery lock points to Ryker's database" do
    options = options()
    lookup = options[:projection][:failure]

    options =
      put_in(options, [:projection, :failure], fn kind, ref ->
        {:ok, row} = lookup.(kind, ref)
        {:ok, %{row | summary: "store_failed"}}
      end)

    delivery = page("/failures/delivery/one", %{}, options)
    assert delivery.body =~ "database"
    refute delivery.body =~ "Slack refused the post"
    refute delivery.body =~ "store_failed"
  end

  test "failures names the work that needs attention" do
    failure_page = page("/failures")

    assert failure_page.title == "Failures"

    assert failure_page.description ==
             "Work Ryker couldn't finish by itself. Open one to see what happened and what you can do."
  end

  # The page found a failure by listing a hundred and searching them, so the
  # hundred-and-first could be listed nowhere and opened by no link.
  test "a failure opens by its reference, not by being among the listed hundred" do
    options = put_in(options(), [:projection, :failures], fn _params -> {:ok, []} end)
    delivery = page("/failures/delivery/one", %{}, options)
    assert delivery.status == 200
    assert delivery.title == "Posting a reply stopped"
    assert delivery.description =~ "The reply is written, but the person has not received it."
  end

  # Incident rooms were the last list outside the Kit (2026-09-24): a framed
  # table with a tinted header, the room's reference under its title and a
  # filled status pill, beside Channels and Schedules saying the same kinds of
  # things as rows. Andrew: "Look how different all those pages are." A list of
  # rooms is the same kind of thing as a list of channels, so it looks the same.
  test "incident rooms are Kit rows under the shared toolbar, in words and short times" do
    document = body("/incident-rooms")

    assert LazyHTML.query(document, ".incident-rooms-view > .kit-toolbar > form.filter-toolbar")
           |> Enum.count() == 1

    assert LazyHTML.query(document, ".kit-toolbar select[name=status] option[value=ready]")
           |> LazyHTML.text() == "Open"

    # The page leads with its numbers as Kit counts: how many rooms it lists,
    # and how many of them are open, which opens that view (2026-09-25).
    assert Enum.map(
             LazyHTML.query(document, ".incident-rooms-view > .kit-counts > .kit-count"),
             fn
               count ->
                 {count |> LazyHTML.text() |> String.split() |> Enum.join(" "),
                  count |> LazyHTML.attribute("href") |> List.first()}
             end
           ) == [{"1 room", nil}, {"1 open", "/incident-rooms?status=ready"}]

    assert LazyHTML.query(document, ".kit-toolbar-count") |> Enum.empty?()

    # A search narrows the list, so its size is what matches, never all rooms.
    searched = page("/incident-rooms", %{"q" => "latency"}).body |> LazyHTML.from_fragment()

    assert LazyHTML.query(searched, ".kit-counts > .kit-count")
           |> Enum.at(0)
           |> LazyHTML.text()
           |> String.split()
           |> Enum.join(" ") == "1 matching"

    [row] = LazyHTML.query(document, ".entity-list > article.entity-row") |> Enum.to_list()

    assert LazyHTML.query(row, ".entity-name a[href='/incident-rooms/one']")
           |> LazyHTML.text() == "Investigate latency"

    assert LazyHTML.query(row, ".entity-side .state-word[data-tone=on]") |> LazyHTML.text() ==
             "Open"

    assert LazyHTML.query(row, ".entity-meta a[href='/timeline/#{@episode_incident}']")
           |> LazyHTML.text() == "investigation"

    # When it opened is the row's edge, under the heading of its day.
    assert LazyHTML.query(row, ".entity-side time[datetime='2026-08-28T11:55:00Z']")
           |> LazyHTML.text() == "11:55"

    assert LazyHTML.query(row, ".entity-group") |> LazyHTML.text() != ""

    # No table, no filled pill, no raw reference or ISO stamp in the list.
    assert LazyHTML.query(document, "table, .ui-status, code") |> LazyHTML.to_tree() == []
    refute LazyHTML.text(document) =~ "incident-room:one"
    refute LazyHTML.text(document) =~ "2026-08-28T"

    # An empty page first says which it is: nothing matches, or nothing exists,
    # and what opens a room. How to ask Ryker for one is the page's help.
    none =
      put_in(options(), [:projection, :incidents], fn _params ->
        %{items: [], total: 0, page: 1, pages: 1, open: 0}
      end)

    empty = page("/incident-rooms", %{}, none).body |> LazyHTML.from_fragment()

    assert LazyHTML.query(empty, ".kit-empty .kit-empty-title") |> LazyHTML.text() ==
             "No incident rooms yet"

    assert LazyHTML.query(empty, ".kit-empty") |> LazyHTML.text() =~ "Create incident room"

    assert Enum.empty?(LazyHTML.query(empty, ".ask-hint, .kit-toolbar, .kit-counts"))

    assert page("/incident-rooms", %{"status" => "closed"}, none).body =~
             "No incident rooms match"
  end

  # 2026-09-25: the open count was counted over the rooms on screen, so the
  # Closed view said "0 open" while rooms were open, and a search's "1 open"
  # linked to every open room. Narrowed by a status, the page says only how
  # many match; narrowed by a search, "open" counts the matches and its link
  # keeps the search.
  test "an incident room count never claims more than the list it heads" do
    %{items: [open]} = options().projection.incidents.(%{})
    closed = %{open | ref: "incident:two", status: :closed, title: "Old outage"}

    rooms = fn items, open ->
      %{items: items, total: length(items), page: 1, pages: 1, open: open}
    end

    options =
      put_in(options(), [:projection, :incidents], fn
        %{"status" => "closed"} -> rooms.([closed], 0)
        _params -> rooms.([open, closed], 1)
      end)

    counts = fn params ->
      page("/incident-rooms", params, options).body
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(".incident-rooms-view > .kit-counts > .kit-count")
      |> Enum.map(fn count ->
        {count |> LazyHTML.text() |> String.split() |> Enum.join(" "),
         count |> LazyHTML.attribute("href") |> List.first()}
      end)
    end

    assert counts.(%{}) == [{"2 rooms", nil}, {"1 open", "/incident-rooms?status=ready"}]
    assert counts.(%{"status" => "closed"}) == [{"1 matching", nil}]

    assert counts.(%{"q" => "outage"}) ==
             [{"2 matching", nil}, {"1 open", "/incident-rooms?q=outage&status=ready"}]
  end

  test "record views are the Kit's facts, rows and states, never tables" do
    # A room's page: its state a dot and a word under the title, its facts as
    # label and value, what Ryker recorded, its code change and the room's
    # history as rows, and every time short with its exact value kept.
    incident = body("/incident-rooms/one")
    assert LazyHTML.query(incident, "table, .table-wrap, .ui-status") |> LazyHTML.to_tree() == []
    assert LazyHTML.query(incident, ".kit-status-line .state-word") |> LazyHTML.text() == "Open"

    # The channel is the status line's, and only there.
    assert LazyHTML.query(incident, "a[href='/channels/T123/CINCIDENT']")
           |> Enum.count() == 1

    assert LazyHTML.query(incident, "#incident-room-status a[href='/channels/T123/CINCIDENT']")
           |> Enum.count() == 1

    assert LazyHTML.query(incident, "#code-change .entity-row .state-word[data-tone=warn]")
           |> LazyHTML.text() == "Needs attention"

    assert LazyHTML.query(incident, "#now .kit-empty-title") |> LazyHTML.text() ==
             "No update yet"

    # A channel whose creation time the projection does not name keeps its
    # place after the request, without a time.
    assert LazyHTML.query(incident, "#timeline .entity-name")
           |> Enum.map(&String.trim(LazyHTML.text(&1))) == [
             "Room requested",
             "Channel created",
             "Ryker joined the channel"
           ]

    refute LazyHTML.text(incident) =~ ~r/\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z/
    assert LazyHTML.query(incident, "time[datetime]") |> LazyHTML.to_tree() != []
    # A room's references are on no page (Andrew, 2026-10-03: "details on bottom are useless").
    assert LazyHTML.query(incident, "#incident-room-details") |> Enum.empty?()
    refute LazyHTML.text(incident) =~ "incident-room:one"

    # A schedule's page is the Kit's rows, not a table: its state and each run's
    # are a dot and a word, and every time is short with its exact value kept.
    schedule = body("/schedules/one")
    assert LazyHTML.query(schedule, "table, .table-wrap, .ui-status") |> LazyHTML.to_tree() == []
    assert LazyHTML.query(schedule, ".kit-status-line .state-word") |> LazyHTML.text() == "On"
    assert LazyHTML.query(schedule, ".entity-row .state-word") |> LazyHTML.text() == "Completed"
    refute LazyHTML.text(schedule) =~ ~r/\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z/
    assert LazyHTML.query(schedule, "time[datetime]") |> LazyHTML.to_tree() != []

    # Facts are rows on the page, never a table: one fact and two reviews.
    memory = body("/memory")
    assert Enum.empty?(LazyHTML.query(memory, "table"))
    assert LazyHTML.query(memory, ".entity-list > article.entity-row") |> Enum.count() == 3
  end

  test "channel detail pagers reach the projection through the page's own query, bounded" do
    # The channel route never fetched its query string, so a `?summary_page=2`
    # link could only ever render page one.
    assert page("/channels/T123/C456", %{
             "summary_page" => "2",
             "episode_page" => "3",
             "q" => "x",
             "page" => "9"
           }).status == 200

    assert_received {:channel_params, params}
    assert params == %{"summary_page" => "2", "episode_page" => "3"}

    assert page("/channels/T123/C456", %{
             "usage_window" => "24h",
             "mode" => "live",
             "window" => "all"
           }).status == 200

    assert_received {:channel_params, %{"usage_window" => "24h", "mode" => "live"} = usage_params}
    refute Map.has_key?(usage_params, "window")

    assert page("/channels/T123/C456", %{"schedule_page" => "4", "unknown" => "1"}).status == 200
    assert_received {:channel_params, %{"schedule_page" => "4"} = snapshot_params}
    refute Map.has_key?(snapshot_params, "unknown")
  end

  # The failures page listed publication failures and linked each one, and the
  # router then answered 404 because its allowlist of failure kinds had never
  # learned about publications. Three real ones were unreachable in production.
  test "every failure kind the page links is a kind the page will open" do
    links =
      body("/failures")
      |> LazyHTML.query("a[href^='/failures/']")
      |> LazyHTML.attribute("href")
      |> Enum.uniq()

    assert Enum.any?(links, &String.starts_with?(&1, "/failures/publication/"))

    for href <- links do
      assert page(href).status == 200, "#{href} is linked but does not open"
    end
  end

  test "the failures page names each blocked custody, its cause and its exact recovery action" do
    failures = page("/failures")
    assert failures.status == 200
    assert failures.body =~ "/timeline/#{@episode_one}"
    assert failures.body =~ "/failures/admission/#{@admission}"
    assert failures.body =~ "3 attempts"
    # References and raw destinations belong to a failure's Technical details.
    refute failures.body =~ "delivery:one"
    refute failures.body =~ "slack:T123:C456"

    # The list says what to do next; each failure's own page, which its row
    # opens, offers the recovery as its primary button. One a retry cannot
    # help (an invite list with a person Slack will not add) offers the retry
    # beside the reason it will fail.
    refute failures.body =~ "/actions/"

    # Each is addressed by its id, or by the reference itself when its kind has no prefix.
    for {kind, id, action} <- [
          {"delivery", "one", "rearm"},
          {"admission", @admission, "rearm"},
          {"work", @episode_blocked, "retry"},
          {"emisar", "approval:one", "rearm"},
          {"slack_interaction", "interaction:one", "rearm"}
        ] do
      assert page("/failures/#{kind}/#{id}").body =~ "/actions/#{kind}/#{id}/#{action}"
    end

    incident = page("/failures/slack_incident/one")
    assert incident.body =~ "/actions/slack_incident/one/rearm"
    assert incident.body =~ "Will fail"

    # A failure's page says what happened in words; its references and the digest of its stored
    # diagnostic are on no page, and the diagnostic itself never was (Andrew, 2026-10-03).
    admission = page("/failures/admission/#{@admission}")
    assert admission.status == 200
    assert admission.body =~ "3 attempts"

    for reference <- [
          "github:github-main",
          "github-delivery-one",
          "stored diagnostic sha256:",
          "Frozen validation result was uncertain"
        ],
        do: refute(admission.body =~ reference, reference)

    delivery = page("/failures/delivery/one")
    assert delivery.status == 200
    refute delivery.body =~ "stored diagnostic sha256:"
    refute delivery.body =~ "Slack returned HTTP 503"
  end

  test "the working copies page offers recovery from the exact current cleanup state" do
    workspaces = page("/working-copies")
    assert workspaces.status == 200
    assert workspaces.body =~ "workspace:blocked"
    assert workspaces.body =~ "/actions/retention/workspace:blocked/rearm"
    assert workspaces.body =~ "/actions/retention/workspace:unmerged/discard"
    refute workspaces.body =~ "/actions/retention/workspace:dirty/discard\""
    assert workspaces.body =~ "/actions/retention/workspace:dirty/discard-changes"
  end

  test "failure collection errors remain unavailable instead of appearing empty" do
    unavailable =
      options()
      |> put_in([:projection, :failures], fn _params -> {:error, :database_unavailable} end)
      |> put_in([:projection, :failure], fn _kind, _ref -> {:error, :database_unavailable} end)

    assert page("/failures", %{}, unavailable).status == 503
    assert page("/failures/delivery/one", %{}, unavailable).status == 503
  end

  test "an unavailable record page is reported, never rendered as a page" do
    for {path, projection, unavailable} <- [
          {"/incident-rooms/one", :incident, fn _ref -> {:error, :database_unavailable} end},
          {"/schedules/one", :schedule, fn _ref -> {:error, :database_unavailable} end},
          {"/channels/T123/C456", :channel,
           fn _workspace, _channel, _params -> {:error, :database_unavailable} end}
        ] do
      options = put_in(options(), [:projection, projection], unavailable)
      assert %{status: 503, title: "Unavailable"} = page(path, %{}, options), path
    end
  end

  test "a missing page or record is one not-found body under the shell's title" do
    # Before 2026-09-13 a missing channel said "No durable records in this
    # view" under a heading that was just the word "Channel", and an unknown
    # URL said the same under "Page".
    for path <- [
          "/never-a-page",
          "/",
          "/activity",
          "/configuration",
          "/instructions",
          "/conversations",
          "/conversations/018f3ef7-1f62-7ee0-a83c-0c12f21d83e6",
          "/timeline/#{@episode_one}",
          "/timeline/#{@episode_one}/model-calls",
          "/card-lab",
          "/lab",
          "/lab/018f3ef7-1f62-7ee0-a83c-0c12f21d83e6",
          "/decisions",
          "/calibration",
          "/schedules/missing",
          "/incident-rooms/missing",
          "/channels/T999/C999",
          "/channels/T123",
          "/failures/delivery/missing",
          "/failures/unknown-kind/one",
          "/failures/delivery/%FF"
        ] do
      page = page(path)
      assert page.status == 404, path
      assert page.title == "Not found", path
      assert page.description == nil, path
      document = LazyHTML.from_fragment(page.body)

      assert LazyHTML.query(document, "section.document-unavailable p") |> LazyHTML.text() =~
               "does not exist or is no longer available"

      assert LazyHTML.query(document, "a.ui-button[href='/']") |> LazyHTML.text() ==
               "Back to activity"

      assert Enum.empty?(LazyHTML.query(document, "h1, h2")), path
    end

    assert page("/channels/T999/C999").body =~ "This channel does not exist"
    assert page("/schedules/missing").body =~ "This schedule does not exist"
    assert page("/never-a-page").body =~ "This page does not exist"
  end

  test "a page carries its projection's query untouched and takes only the keys it lists" do
    # Search and filter state is the URL; a page that dropped or invented a key
    # would render a list the address did not ask for.
    assert page("/schedules", %{"q" => "health", "status" => "paused", "page" => "2"}).status ==
             200

    assert page("/usage", %{"window" => "7d", "mode" => "shadow", "page" => "2"}).status == 200

    parent = self()

    memory =
      put_in(options(), [:projection, :memory], fn params ->
        send(parent, {:memory, params})
        %{memories: [], reviews: []}
      end)

    assert page("/memory", %{"kind" => "context", "q" => "deploy"}, memory).status == 200
    assert_received {:memory, params}
    assert params == %{"q" => "deploy"}
  end

  defp page(path, params \\ %{}, options \\ options()) do
    Pages.page(String.split(path, "/", trim: true), params, options)
  end

  defp body(path) do
    page = page(path)
    assert page.status == 200, "#{path} answered #{page.status}"
    LazyHTML.from_fragment(page.body)
  end

  defp options, do: ControlPlaneOptions.options(self())
end
