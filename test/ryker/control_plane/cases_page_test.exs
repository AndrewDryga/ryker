defmodule Ryker.ControlPlane.CasesPageTest do
  use Ryker.DataCase, async: false
  import Ryker.ConsoleSignIn, only: [signed_in_conn: 0]
  import Phoenix.ConnTest, only: [get: 2]
  import Phoenix.LiveViewTest
  alias Ryker.ControlPlane.{Actions, CasesPage, CasesProjection, Endpoint, Projection, Router}
  alias Ryker.Episodes
  alias Ryker.Fixtures.Episodes, as: EpisodeFixtures
  alias Ryker.Memories.CaseRecord

  @endpoint Ryker.ControlPlane.Endpoint

  @now ~U[2026-10-01 12:00:00.000000Z]

  # Nobody could delete a case Ryker kept: a case outlives its request's
  # history, and no page showed one (2026-10-04 review). Cases lists them, and
  # a case's own page forgets it, asking first.
  test "a kept case is listed, opens its own page and is forgotten only after asking first" do
    kept =
      case!("Checkout returns 502 after the deploy",
        cause: "The new pods failed their readiness probe.",
        checked: ["kubectl describe pod checkout-7f9"]
      )

    other = case!("The build runner's disk filled up")

    rows = cases()
    assert counts(rows) == ["2 cases"]

    links = rows |> LazyHTML.query("#case-#{kept.episode_id} a") |> LazyHTML.attribute("href")
    assert Enum.uniq(links) == [CasesPage.path(kept.episode_id)]

    assert {:ok, item} = CasesProjection.fetch(kept.episode_id)
    page = item |> CasesPage.case_html() |> IO.iodata_to_binary()
    assert page =~ "The new pods failed their readiness probe."
    assert page =~ "kubectl describe pod checkout-7f9"
    assert page =~ "Forget case"

    forgotten = confirm("/actions/case/#{kept.episode_id}/forget")
    assert forgotten.status == 303

    assert Plug.Conn.get_resp_header(forgotten, "location") == [
             "/memory/cases?case=#{kept.episode_id}"
           ]

    # The words are gone and later requests no longer read it; that it was
    # kept stays, marked forgotten, and it cannot be forgotten twice.
    assert %CaseRecord{status: :deleted, cause: nil, attempted_actions: []} =
             Repo.one(CaseRecord.Query.by_case_ref(kept.case_ref))

    assert counts(cases()) == ["1 case"]
    assert {:ok, %{forgotten?: true} = gone} = CasesProjection.fetch(kept.episode_id)
    refute gone |> CasesPage.case_html() |> IO.iodata_to_binary() =~ "Forget case"
    assert confirmation("/actions/case/#{kept.episode_id}/forget").status == 404
    assert {:ok, %{forgotten?: false}} = CasesProjection.fetch(other.episode_id)
  end

  # Manual test, 2026-10-12: the first cases retention kept on this install,
  # all from Chat, listed each link as `control-plane-item:<id>`, an internal
  # reference shown to people and a link to nowhere; a Slack case's links were
  # bare message timestamps. A case links to where its messages can be opened.
  test "a saved case with a source link has one complete clickable title" do
    # An embedded Slack link ended the outer title anchor early. The rest of
    # the incident title became an unwrapped text node on 320px screens.
    case!("Run notification for <https://example.com/project|Example project> · Run Planning")
    title = cases() |> LazyHTML.query(".entity-name")
    assert [link] = Enum.to_list(LazyHTML.query(title, "a"))
    assert LazyHTML.text(link) =~ "Run notification for Example project · Run Planning"
  end

  test "a case links to where its messages can be opened, never to an internal reference" do
    start_supervised!(
      {Ryker.Slack.Names,
       workspace: "TCASES",
       workspace_url: "https://example-team.slack.com",
       fetch: fn _ -> {:error, :unavailable} end}
    )

    chat_id = Ecto.UUID.generate()

    from_chat =
      case!("Wait for 30 seconds, then reply WAIT VALIDATION FIRED.",
        conversation_ref: "control-plane:lab:" <> chat_id,
        transport: "control_plane",
        links: [
          "control-plane-item:" <> Ecto.UUID.generate(),
          "control-plane-item:" <> Ecto.UUID.generate()
        ]
      )

    from_slack = case!("Checkout returns 502 after the deploy", links: ["1787832001.000200"])

    chat_page = case_page(from_chat)
    assert case_links(chat_page) == [{"Open in Chat", "/conversations/" <> chat_id}]
    refute chat_page =~ "control-plane-item:"

    assert case_links(case_page(from_slack)) == [
             {"Slack message ↗",
              "https://example-team.slack.com/archives/CALERTS/p1787832001000200"}
           ]
  end

  test "two cases with the same request show their saved outcomes in the list" do
    first = case!("Check the rollout", outcome: "Rolled back")
    second = case!("Check the rollout", outcome: "Fixed the probe")
    list = cases()

    assert list |> LazyHTML.query("#case-#{first.episode_id} .entity-name") |> LazyHTML.text() =~
             "Rolled back"

    assert list |> LazyHTML.query("#case-#{second.episode_id} .entity-name") |> LazyHTML.text() =~
             "Fixed the probe"

    refute case_page(first) =~ "memory-topic-text"
  end

  test "cases are searched by their problem, cause and how they ended" do
    case!("Checkout returns 502 after the deploy", outcome: "Rolled back to the previous image.")
    case!("The build runner's disk filled up", cause: "Old Docker layers were never pruned.")

    assert counts(cases(%{"q" => "rolled back"})) == ["1 matching"]
    assert counts(cases(%{"q" => "docker layers"})) == ["1 matching"]
    assert cases(%{"q" => "nothing like this"}) |> LazyHTML.text() =~ "No cases match"
  end

  test "empty Cases shows review progress only for completed requests with retained history" do
    nothing = cases()
    assert LazyHTML.text(nothing) =~ "No completed requests with retained history"

    assert LazyHTML.attribute(LazyHTML.query(nothing, "a[href='/memory/findings']"), "href") == [
             "/memory/findings"
           ]

    checked = request!(:complete, true)
    waiting = request!(:complete, false)
    request!(:complete, false, @now)
    request!(:cancelled, false)
    request!(:working, false)

    assert %{reviewed: 1, waiting: 1} = CasesProjection.list(%{}).review_progress
    page = cases()
    assert LazyHTML.text(page) =~ "Ryker has reviewed 1 of 2 completed requests"
    assert LazyHTML.text(page) =~ "1 request is waiting"

    assert LazyHTML.attribute(LazyHTML.query(page, "a[href='/memory/cases']"), "href") == [
             "/memory/cases"
           ]

    assert Ryker.Memories.Cases.capture(waiting.id) == {:ok, :skipped}
    assert Repo.get!(Episodes.Episode, checked.id).case_reviewed
    ready = cases()
    assert LazyHTML.text(ready) =~ "Ryker has finished reviewing 2 completed requests"
    assert LazyHTML.text(ready) =~ "No verified case is available"
    refute LazyHTML.text(ready) =~ "Refresh"

    case!("A retained case")
    assert CasesProjection.list(%{}).review_progress == nil
    filtered = CasesProjection.list(%{"q" => "different", "page" => "3"})
    assert filtered.total == 0 and is_nil(filtered.review_progress)
    assert cases(%{"q" => "different"}) |> LazyHTML.text() =~ "No cases match"
  end

  test "a case's own page connects, titled with its problem" do
    kept = case!("**Checkout** returns 502 after the deploy")

    start_supervised!(
      {Endpoint,
       server: false,
       secret_key_base: String.duplicate("s", 64),
       pubsub_server: Ryker.PubSub.Server,
       live_view: [signing_salt: "cases-page-test"],
       check_origin: ["//localhost:4321"],
       url: [host: "localhost", port: 4321],
       control_plane: %{
         actions: Actions.callbacks(),
         projection: Projection.callbacks(),
         observability: %{},
         csrf_secret: String.duplicate("s", 32)
       }}
    )

    conn = signed_in_conn() |> Map.put(:host, "localhost")
    {:ok, view, _html} = live(conn, "/memory/cases?case=#{kept.episode_id}")

    assert page_title(view) == "Checkout returns 502 after the deploy · Ryker"
    assert has_element?(view, ".memory-topic-text strong", "Checkout")
    assert has_element?(view, "#forget-case")

    {:ok, list, _html} = live(conn, "/memory/cases")
    assert has_element?(list, "#case-#{kept.episode_id}")
  end

  defp request!(state, reviewed, pruned \\ nil) do
    id = Ecto.UUID.generate()

    {:ok, transition} =
      Episodes.apply(
        EpisodeFixtures.admit_input(%{
          episode_id: id,
          episode_key: "case-progress:" <> id,
          native_input_id: id,
          turn_ref: id
        })
      )

    if state != :working do
      Repo.update_all(Episodes.Episode.Query.by_id(id),
        set: [
          state: state,
          owner_kind: nil,
          owner_ref: nil,
          owner_deadline_at: nil,
          active_input_refs: [],
          case_reviewed: reviewed,
          history_pruned_at: pruned
        ]
      )
    end

    transition.episode
  end

  defp case!(problem, options \\ []) do
    episode_id = Ecto.UUID.generate()

    Repo.insert!(%CaseRecord{
      id: Ecto.UUID.generate(),
      case_ref: "case:" <> episode_id,
      episode_id: episode_id,
      episode_key: "cases-page:" <> episode_id,
      execution_mode: :live,
      transport: Keyword.get(options, :transport, "slack"),
      conversation_ref: Keyword.get(options, :conversation_ref, "slack:TCASES:CALERTS"),
      links: Keyword.get(options, :links, []),
      workspace_ref: "slack:TCASES",
      problem: problem,
      cause: options[:cause],
      outcome: options[:outcome],
      attempted_actions: Keyword.get(options, :checked, []),
      search_text: problem,
      status: :active,
      closed_at: @now,
      content_fingerprint: String.duplicate("c", 64),
      inserted_at: @now,
      updated_at: @now
    })
  end

  defp case_page(record) do
    assert {:ok, item} = CasesProjection.fetch(record.episode_id)
    item |> CasesPage.case_html() |> IO.iodata_to_binary()
  end

  defp case_links(html) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#case-links a")
    |> Enum.map(&{LazyHTML.text(&1), &1 |> LazyHTML.attribute("href") |> List.first()})
  end

  defp cases(params \\ %{}) do
    render_component(&CasesPage.render/1, view: CasesProjection.list(params))
    |> LazyHTML.from_fragment()
  end

  defp counts(document) do
    document
    |> LazyHTML.query(".kit-counts .kit-count")
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.split() |> Enum.join(" ")))
  end

  defp confirmation(path) do
    Plug.Test.conn(:get, path)
    |> Map.put(:host, "localhost")
    |> Router.call(router())
  end

  defp confirm(path) do
    page = confirmation(path)
    assert page.status == 200, page.resp_body
    [_, token] = Regex.run(~r/name="_token" value="([^"]+)"/, page.resp_body)

    Plug.Test.conn(:post, path, URI.encode_query(%{"_token" => token}))
    |> Map.put(:host, "localhost")
    |> Plug.Conn.put_req_header("content-type", "application/x-www-form-urlencoded")
    |> Router.call(router())
  end

  defp router do
    Router.init(%{
      csrf_secret: String.duplicate("s", 32),
      actions: Actions.callbacks(),
      observability: %{},
      projection: Projection.callbacks()
    })
  end
end
