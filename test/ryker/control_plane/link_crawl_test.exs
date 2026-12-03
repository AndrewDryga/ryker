defmodule Ryker.ControlPlane.LinkCrawlTest do
  @moduledoc """
  Every internal link the workspace renders opens.

  On 2026-09-13 a crawl of the running release found three "Not found" pages
  behind links the Failures page itself rendered: the router's allowlist of
  failure kinds had never learned about publications. Reading the code did
  not find it; following the links did. This test follows every `href` and
  GET form action from the shell's pages against the deterministic fixture,
  so a page that offers a destination the routes refuse fails here first.
  """
  use Ryker.DataCase, async: false
  import Ryker.ConsoleSignIn, only: [signed_in_conn: 0]
  import Ecto.Query, only: [from: 2]
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  alias Ryker.ControlPlane.{Actions, Actor, Endpoint, EpisodeProjection, FailureProjection}
  alias Ryker.ControlPlane.{InstructionSettings, ModelRequests, PageHelp, Projection}
  alias Ryker.Episodes
  alias Ryker.Fixtures.ControlPlaneOptions
  alias Ryker.Fixtures.Episodes, as: EpisodeFixtures
  alias Ryker.Fixtures.WorkSessions
  alias Ryker.Work.{Custody, Turn}

  @endpoint Endpoint

  # The pages the route map serves directly; everything else is discovered.
  @seeds ~w(/ /activity /conversations /incident-rooms /schedules /follow-ups /environments
            /channels /repositories /failures /working-copies /memory /memory/learned /memory/findings
            /memory/learning /rules
            /instructions /usage /setup /integrations /integrations/slack /integrations/github
            /integrations/emisar /integrations/webhooks /settings /settings/models
            /settings/retention /settings/prices /settings/advanced)

  @live_routes [
    ~r{^/$},
    ~r{^/(conversations|activity|incident-rooms|schedules|follow-ups|environments|channels|repositories|failures|working-copies|memory|rules|instructions|usage|setup|integrations|settings)$},
    ~r{^/memory/(learned|findings|learning)$},
    ~r{^/integrations/(slack|github|emisar|webhooks)$},
    ~r{^/settings/(models|retention|prices|advanced)$},
    ~r{^/(environments|repositories)/new$},
    ~r{^/environments/[^/]+/edit$},
    ~r{^/settings/prices/(new|[^/]+/edit)$},
    ~r{^/integrations/emisar/(new|[^/]+/edit)$},
    ~r{^/integrations/webhooks/(credentials/new|sources/new|sources/[^/]+/edit)$},
    ~r{^/conversations/[^/]+$},
    ~r{^/timeline/[^/]+$},
    ~r{^/incident-rooms/[^/]+$},
    ~r{^/schedules/[^/]+$},
    ~r{^/channels/[^/]+/[^/]+$},
    ~r{^/failures/[^/]+/[^/]+$}
  ]

  setup do
    fixture = ControlPlaneOptions.options(self())

    # The fixture's pages link stand-in episode refs ("episode:one") that no
    # database holds, and its conversation doubles describe a transcript the
    # live page cannot page. One real admitted episode stands behind every
    # episode link, and the real projections read an empty transcript. Its
    # work stopped, so its page offers every step a request can take, and the
    # crawl opens each one's question: a stopped request's Leave it closes it.
    {:ok, %{episode: episode}} = Episodes.apply(EpisodeFixtures.admit_input())

    {:ok, _session} =
      WorkSessions.pin_episode(episode.id, "policy:crawl", String.duplicate("a", 64))

    {:ok, claim} = Custody.claim_next("crawl", 60, :work)

    Repo.update_all(from(turn in Turn, where: turn.id == ^claim.turn.id),
      set: [
        status: :blocked,
        lease_ref: nil,
        lease_owner: nil,
        lease_expires_at: nil,
        next_attempt_at: nil
      ]
    )

    # One environment behind the Environments page, so its rows and the
    # editor each row's name opens are crawled too.
    {:ok, settings} = Ryker.Settings.initialize("control-plane:local")

    {:ok, settings} =
      Ryker.Settings.put_environment(
        %{ref: "production", display_name: "Production", repositories: [], is_default: true},
        settings.installation.revision,
        "control-plane:local"
      )

    {:ok, _settings} =
      Ryker.Settings.put_emisar_connection(
        %{
          ref: "production",
          display_name: "Production approvals",
          rpc_url: "https://emisar.example/api/mcp/rpc",
          account_ref: "account-production",
          account_label: "Production",
          enabled_for_new_work: true,
          monitoring_enabled: true,
          verified_at: ~U[2026-09-19 12:00:00.000000Z]
        },
        settings.installation.revision,
        "control-plane:local"
      )

    projection =
      Projection.callbacks()
      |> Map.merge(Map.drop(fixture.projection, [:lab_conversation, :lab_index, :lab_artifact]))
      |> Map.merge(%{
        episode_resolvable?: fn _ref -> EpisodeProjection.resolvable?(episode.key) end,
        episode: fn _ref, params -> EpisodeProjection.fetch(episode.key, params) end,
        model_timeline: fn _ref, params -> ModelRequests.timeline(episode.key, params) end,
        # A request link names the fixture's stand-in ids or the real episode's id.
        request_key: fn id ->
          with :not_found <- fixture.projection.request_key.(id),
               do: EpisodeProjection.request_key(id)
        end,
        request_id: fn key ->
          fixture.projection.request_id.(key) || EpisodeProjection.key_id(key)
        end,
        # The stopped request behind every request link is a real failure.
        failure: fn kind, ref ->
          with :not_found <- fixture.projection.failure.(kind, ref),
               do: FailureProjection.fetch(kind, ref)
        end
      })

    # With settings in place the settings pages render their editors, which
    # read the real settings commands; the fixture's doubles still answer
    # every record action the crawl could reach.
    options = %{
      fixture
      | projection: projection,
        actions:
          Actions.callbacks()
          |> Map.merge(fixture.actions)
          |> Map.put(:save_instructions, &InstructionSettings.save(&1, &2, &3, Actor.of(&4)))
    }

    start_supervised!(
      {Endpoint,
       [
         server: false,
         secret_key_base: String.duplicate("s", 64),
         pubsub_server: Ryker.PubSub.Server,
         live_view: [signing_salt: "control-plane-test"],
         check_origin: ["//localhost:4321"],
         url: [host: "localhost", port: 4321],
         control_plane: options
       ]}
    )

    :ok
  end

  test "every internal link and GET form on every page opens" do
    {visited, dead} = crawl(@seeds, MapSet.new(), [])

    assert dead == [],
           "#{length(dead)} of #{MapSet.size(visited)} links do not open:\n" <>
             Enum.map_join(dead, "\n", fn {href, from, reason} ->
               "  #{href} (from #{from}): #{reason}"
             end)

    # The crawl reached the record views, not only the indexes it started from.
    for prefix <- [
          "/incident-rooms/",
          "/schedules/",
          "/channels/",
          "/failures/",
          "/actions/",
          "/environments/"
        ] do
      assert Enum.any?(visited, &String.starts_with?(&1, prefix)),
             "nothing crawled under #{prefix}"
    end

    # Andrew, 2026-09-25: every page explains itself in "How this page works"
    # instead of a line of small print under a few lists. The crawl opens
    # every kind of page, lists and records alike, so each one it opened must
    # carry the shell's one help panel, headed by that page's own help, and
    # the one button that shows or hides it (2026-09-26: "they should not be
    # collapsible like that").
    off_center =
      for {href, buttons} <- button_labels_seen(%{}), button <- buttons, do: "#{href}: #{button}"

    assert off_center == [],
           "button labels pushed off centre by a line break after their screen-reader words:\n" <>
             Enum.join(off_center, "\n")

    panels = help_panels_seen(%{})
    assert map_size(panels) >= length(@seeds)

    for {href, {labels, collapsible, toggles, beside}} <- panels do
      path = href |> String.split(["?", "#"], parts: 2) |> hd()
      assert labels == [PageHelp.for_path(path).title], "#{href} renders #{inspect(labels)}"
      refute collapsible, "#{href} renders its help as a collapsible"
      assert toggles == 1, "#{href} renders #{toggles} help buttons"

      # From 1280px the open help is a sticky column in the first grid row
      # beside the page. A page drawn as two siblings of it would start its
      # second part under the column and pin the column to the first part.
      assert beside == 1, "#{href} lays out #{beside} elements beside its help"
    end
  end

  # Words for screen readers sit outside the layout, so a line break after
  # them is laid out as one more item, and the button's gap moves its label
  # 9px off centre. Andrew, 2026-09-27, of Environments: "why text in edit
  # button is not centered?"; Emisar accounts and Prices had the same Edit.
  defp off_center_buttons(html) do
    html
    |> LazyHTML.from_document()
    |> LazyHTML.query(".ui-button")
    |> Enum.map(&LazyHTML.to_html/1)
    |> Enum.filter(&Regex.match?(~r{class="sr-only"[^>]*>[^<]*</span>\s}, &1))
  end

  defp button_labels_seen(seen) do
    receive do
      {:button_labels, href, buttons} -> button_labels_seen(Map.put(seen, href, buttons))
    after
      0 -> seen
    end
  end

  defp help_panels_seen(seen) do
    receive do
      {:help_panel, href, panel} -> help_panels_seen(Map.put(seen, href, panel))
    after
      0 -> seen
    end
  end

  defp crawl([], visited, dead), do: {visited, Enum.reverse(dead)}

  defp crawl([{href, from} | queue], visited, dead) do
    if MapSet.member?(visited, href) do
      crawl(queue, visited, dead)
    else
      visited = MapSet.put(visited, href)

      case open(href) do
        {:ok, links} ->
          crawl(queue ++ Enum.map(links, &{&1, href}), visited, dead)

        {:error, reason} ->
          crawl(queue, visited, [{href, from, reason} | dead])
      end
    end
  end

  defp crawl(seeds, visited, dead) when is_list(seeds),
    do: crawl(Enum.map(seeds, &{&1, "seed"}), visited, dead)

  defp open(href) do
    path = href |> String.split("#", parts: 2) |> hd() |> String.split("?", parts: 2) |> hd()

    if Enum.any?(@live_routes, &Regex.match?(&1, path)),
      do: open_live(href),
      else: open_http(href)
  end

  defp open_live(href) do
    conn = get(signed_in_conn() |> Map.put(:host, "localhost"), href)

    # The page as it is sent: the test client's rendering drops whitespace a
    # browser lays out.
    if conn.status == 200,
      do: send(self(), {:button_labels, href, off_center_buttons(conn.resp_body)})

    case live(conn) do
      {:ok, _view, html} ->
        document = LazyHTML.from_document(html)
        panels = LazyHTML.query(document, "main > aside.page-help")

        send(
          self(),
          {:help_panel, href,
           {LazyHTML.attribute(panels, "aria-label"),
            not Enum.empty?(LazyHTML.query(panels, "details, summary")),
            document
            |> LazyHTML.query("main > button#page-help-toggle[aria-controls=page-help]")
            |> Enum.count(),
            document
            |> LazyHTML.query("main > :not(aside.page-help, #page-help-toggle)")
            |> Enum.count()}}
        )

        title = LazyHTML.query(document, "title") |> LazyHTML.text()

        cond do
          title =~ "Not found" -> {:error, "not found"}
          html =~ "This view is temporarily unavailable" -> {:error, "unavailable"}
          html =~ "This record is unavailable" -> {:error, "unavailable"}
          true -> {:ok, links(document)}
        end

      {:error, {kind, %{to: to}}} when kind in [:live_redirect, :redirect] ->
        {:ok, [to]}

      other ->
        {:error, inspect(other)}
    end
  end

  defp open_http(href) do
    conn = get(signed_in_conn() |> Map.put(:host, "localhost"), href)

    case conn.status do
      200 -> {:ok, conn.resp_body |> LazyHTML.from_document() |> links()}
      302 -> {:ok, Plug.Conn.get_resp_header(conn, "location")}
      status -> {:error, "answered #{status}"}
    end
  end

  # Internal destinations only: page links, GET confirmation forms and the
  # pager/filter links, minus the packaged assets and the mailto/external ones.
  defp links(document) do
    hrefs = LazyHTML.query(document, "a[href]") |> LazyHTML.attribute("href")

    actions =
      LazyHTML.query(document, "form[method='get'][action], form[method='GET'][action]")
      |> LazyHTML.attribute("action")

    (hrefs ++ actions)
    |> Enum.filter(&String.starts_with?(&1, "/"))
    |> Enum.reject(&String.starts_with?(&1, "/assets/"))
    |> Enum.map(&(&1 |> String.split("#", parts: 2) |> hd()))
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end
end
