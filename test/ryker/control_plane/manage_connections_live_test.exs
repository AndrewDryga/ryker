defmodule Ryker.ControlPlane.ManageConnectionsLiveTest do
  @moduledoc """
  The live shell around the Channels and Repositories lists: the one line
  that says whether Slack or GitHub is connected; Add repositories, a page of
  its own that lists what the GitHub App reaches when it opens and again on
  Refresh; and what a repository's row can do: retry its setup, finish an
  add that stopped half-way, have its RYKER.md written again, and remove it
  after a question over the list.
  Channel defaults and publishing settings live on the Slack and GitHub
  integration pages, not in a disclosure under these lists.
  """
  use Ryker.DataCase, async: false
  import Ryker.ConsoleSignIn, only: [actor: 0, signed_in_conn: 0]
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  alias Ryker.ControlPlane.{Actions, Endpoint, Projection, RepositoryImport}
  alias Ryker.{Credentials, Inspectors, IntegrationSetup, Settings}

  @endpoint Endpoint
  @actor "control-plane:local"

  setup do
    # What the GitHub App reaches, as Add repositories and Add it again ask
    # for it, with how many times they asked. A held answer waits until the
    # test that holds it gives one.
    github = start_supervised!({Agent, fn -> %{asked: 0, answer: {:ok, []}} end})

    actions =
      Map.put(Actions.callbacks(), :github_repositories, fn ->
        case Agent.get_and_update(github, &{&1.answer, %{&1 | asked: &1.asked + 1}}) do
          {:held, test} ->
            send(test, {:listing, self()})

            receive do
              {:answer, answer} -> answer
            end

          answer ->
            answer
        end
      end)

    start_supervised!(
      {Endpoint,
       server: false,
       secret_key_base: String.duplicate("s", 64),
       pubsub_server: Ryker.PubSub.Server,
       live_view: [signing_salt: "manage-connections-test"],
       check_origin: ["//localhost:4321"],
       url: [host: "localhost", port: 4321],
       control_plane: %{
         actions: actions,
         projection: Projection.callbacks(),
         observability: %{},
         csrf_secret: String.duplicate("s", 32)
       }}
    )

    {:ok, snapshot} = Settings.initialize(@actor)
    %{snapshot: snapshot, github: github}
  end

  test "the Channels page says whether Slack is connected, and its defaults live in Integrations" do
    {:ok, view, _html} = open("/channels")

    assert has_element?(view, "#slack-status strong", "Slack")
    assert has_element?(view, "#slack-status .state-word[data-tone=off]", "Not connected")
    assert has_element?(view, "#slack-status a[href='/integrations/slack']", "Connect Slack")
    refute has_element?(view, "#new-channels-default")
    refute has_element?(view, ".page-action")
    refute has_element?(view, "details.area-settings")
  end

  test "the Repositories page says whether GitHub is connected, and publishing lives in Integrations" do
    {:ok, view, _html} = open("/repositories")

    assert has_element?(view, "#github-status strong", "GitHub")
    assert has_element?(view, "#github-status .state-word[data-tone=off]", "Not connected")
    assert has_element?(view, "#github-status a[href='/integrations/github']", "Connect GitHub")

    # Adding repositories needs the App: until it works, the status line is
    # the one way forward, with no second prompt beside it.
    refute has_element?(view, "a[href='/repositories/new']")
    refute has_element?(view, "#add-repositories")
    refute has_element?(view, "details.area-settings")

    # The page of the form says the same, rather than an empty form, and asks
    # GitHub nothing.
    {:ok, view, _html} = open("/repositories/new")
    assert has_element?(view, "#github-status a[href='/integrations/github']", "Connect GitHub")
    refute has_element?(view, "#add-repositories")
    refute has_element?(view, "button[phx-click=refresh-github-repositories]")
  end

  # Andrew, 2026-09-27: "what is the point to show two add repositories
  # buttons here?" The header and the GitHub line each offered it, and the
  # page it opened listed nothing until Find repositories was pressed.
  test "the Repositories page offers Add repositories once, and it opens its own page" do
    connect_github!()
    {:ok, view, _html} = open("/repositories")

    main = view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("main")
    assert main |> LazyHTML.query("a[href='/repositories/new']") |> Enum.count() == 1

    # The GitHub line still says a repository is needed, and opens GitHub's
    # page rather than a second way to add one.
    assert has_element?(view, "#github-status", "Add a repository to start")
    assert has_element?(view, "#github-status a[href='/integrations/github']", "Manage")

    view |> element(".page-action a", "Add repositories") |> render_click()
    assert_patch(view, "/repositories/new")

    assert has_element?(view, "main h1", "Add repositories")
    assert has_element?(view, "nav.kit-back a[href='/repositories']", "All repositories")

    assert has_element?(
             view,
             "main .page-description",
             "Work uses one once you choose it in an environment."
           )

    refute has_element?(view, "[phx-click=discover-github-repositories]")
    refute has_element?(view, ".entity-list")
    refute has_element?(view, "#operator-search")
  end

  # Andrew, 2026-09-27: "add repositories can be separate page so it's not
  # below table and you can load list of repos on load and have button to
  # refresh the list when needed."
  test "Add repositories lists what the GitHub App reaches when it opens, and again on Refresh",
       %{github: github} do
    connect_github!()
    answer!(github, [repository("acme/api", 11), repository("acme/web", 12, true)])

    {:ok, view, _html} = open("/repositories/new")
    render_async(view)

    assert has_element?(view, "#repository-picker li[data-repository-name='acme/api']")

    assert has_element?(view, "#repository-picker li[data-repository-name='acme/api'] input")

    assert has_element?(
             view,
             "#repository-picker li[data-repository-name='acme/web']",
             "Already added"
           )

    refute has_element?(view, "#repository-picker li[data-repository-name='acme/web'] input")
    assert asked(github) == 1

    # Given access to another repository, the App lists it after a Refresh.
    answer!(github, [
      repository("acme/api", 11),
      repository("acme/docs", 13),
      repository("acme/web", 12, true)
    ])

    view |> element(".page-action button", "Refresh") |> render_click()
    render_async(view)

    assert has_element?(view, "#repository-picker li[data-repository-name='acme/docs']")
    assert asked(github) == 2
  end

  test "filtering and selecting visible rows preserves hidden selections across discovery", %{
    github: github
  } do
    connect_github!()

    answer!(github, [
      repository("acme/api", 11),
      repository("team/docs", 12),
      repository("team/added", 13, true)
    ])

    {:ok, view, _html} = open("/repositories/new")
    render_async(view)
    picker = "#repository-picker"

    view
    |> form(picker, %{"repository_ids" => %{"11" => "11"}})
    |> render_change(%{"_target" => ["repository_ids", "11"]})

    view
    |> form(picker, %{"repository_search" => "TEAM"})
    |> render_change(%{"_target" => ["repository_search"]})

    assert has_element?(view, "#{picker} li[hidden] input[value='11'][checked]")
    view |> element("#{picker} button", "Select all shown") |> render_click()
    assert has_element?(view, "#{picker} button[value=selected]", "Add 2 selected")
    view |> element("#{picker} button", "Select none") |> render_click()
    assert has_element?(view, "#{picker} button[value=selected]", "Add 1 selected")

    answer!(github, [repository("acme/api", 11), repository("team/docs", 12, true)])
    view |> element(".page-action button", "Refresh") |> render_click()
    render_async(view)
    assert has_element?(view, "#{picker} input[type=search][value=TEAM]")
    assert has_element?(view, "#{picker} li[hidden] input[value='11'][checked]")
    refute has_element?(view, "#{picker} input[value='12']")
    view |> element("#{picker} button", "Select all shown") |> render_click()
    assert has_element?(view, "#{picker} button[value=selected]", "Add 1 selected")
  end

  test "a stale search or submit cannot undo Select none or add its old choices", %{
    github: github
  } do
    connect_github!()
    answer!(github, [repository("acme/api", 11)])
    {:ok, view, _} = open("/repositories/new")
    render_async(view)
    view |> element("#repository-picker button", "Select all shown") |> render_click()
    view |> element("#repository-picker button", "Select none") |> render_click()

    stale = %{"repository_ids" => %{"11" => "11"}, "repository_search" => "acme"}

    view
    |> form("#repository-picker", stale)
    |> render_change(%{"_target" => ["repository_search"]})

    assert has_element?(
             view,
             "#repository-picker button[value=selected][disabled]",
             "Add 0 selected"
           )

    view |> form("#repository-picker", stale) |> render_submit(%{"import_mode" => "selected"})
    assert Settings.fetch!().repositories == []
  end

  test "reconnected form restores choices while GitHub rechecks access", %{github: github} do
    connect_github!()
    answer!(github, [repository("acme/api", 11), repository("team/docs", 12)])
    {:ok, first, _} = open("/repositories/new")
    render_async(first)
    test_pid = self()
    Agent.update(github, &%{&1 | answer: {:held, test_pid}})
    {:ok, next, _} = open("/repositories/new")
    assert_receive {:listing, listing}

    render_change(next, "recover-repository-picker", %{
      "repository_ids" => %{"11" => "11", "12" => "12"},
      "repository_search" => "team"
    })

    assert has_element?(
             next,
             "#repository-picker button[value=selected][disabled]",
             "Add 2 selected"
           )

    send(listing, {:answer, {:ok, [repository("team/docs", 12)]}})
    render_async(next)

    assert has_element?(
             next,
             "#repository-picker button[value=selected]:not([disabled])",
             "Add 1 selected"
           )

    assert has_element?(next, "#repository-picker input[value='12'][checked]")
  end

  test "automatic imports are a GitHub setting that a manual import leaves alone", %{
    github: github
  } do
    # The preference used to live in the picker, so saving it meant submitting
    # a manual import and an old picker could overwrite a newer setting.
    connect_github!()
    answer!(github, [repository("acme/api", 11)])

    {:ok, integration, _html} = open("/integrations/github")
    form_selector = "#settings-repository-imports-form"
    checkbox = "#{form_selector} input[type=checkbox][name=auto_add_repositories]"

    assert has_element?(integration, checkbox)
    refute has_element?(integration, "#{checkbox}[checked]")

    integration
    |> form(form_selector, %{
      "auto_add_repositories" => "true",
      "trusted_installation_ids" => "41, 52"
    })
    |> render_submit()

    assert Settings.fetch!().github.trusted_installation_ids == [41, 52]
    assert Settings.fetch!().github.auto_add_repositories
    assert Settings.fetch!().repositories == []

    {:ok, picker, _html} = open("/repositories/new")
    render_async(picker)
    refute has_element?(picker, "input[name=auto_add_repositories]")

    picker
    |> form("#repository-picker", %{"repository_ids" => %{"11" => "11"}})
    |> render_change(%{"_target" => ["repository_ids", "11"]})

    picker |> form("#repository-picker") |> render_submit(%{"import_mode" => "selected"})

    assert_patch(picker, "/repositories")
    assert Settings.fetch!().github.auto_add_repositories

    {:ok, integration, _html} = open("/integrations/github")
    assert has_element?(integration, "#{checkbox}[checked]")

    assert Settings.fetch!().github.trusted_installation_ids == [41, 52]

    integration
    |> form(form_selector, %{"auto_add_repositories" => "false"})
    |> render_submit()

    refute Settings.fetch!().github.auto_add_repositories
    assert has_element?(picker, "#repository-acme-api")
  end

  test "a return visit offers the previous verified choices while checking current access", %{
    github: github
  } do
    # Populated installations waited for every provider page again on a full navigation.
    connect_github!()
    answer!(github, [repository("acme/api", 11)])
    {:ok, first, _} = open("/repositories/new")
    render_async(first)
    test_pid = self()
    Agent.update(github, &%{&1 | answer: {:held, test_pid}})

    # A full return navigation used to wait for a second settings read and
    # websocket connection before showing even an already verified choice.
    response = get(signed_in_conn() |> Map.put(:host, "localhost"), "/repositories/new")
    html = html_response(response, 200)
    assert html =~ ~s(data-repository-name="acme/api")
    assert html =~ "Checking current GitHub access."
    assert asked(github) == 1

    {:ok, next, _} = live(response)
    assert_receive {:listing, listing}
    assert has_element?(next, "#repository-picker li[data-repository-name='acme/api']")
    send(listing, {:answer, {:ok, [repository("acme/new", 12)]}})
    render_async(next)
    refute has_element?(next, "#repository-picker li[data-repository-name='acme/api']")
    assert has_element?(next, "#repository-picker li[data-repository-name='acme/new']")
  end

  test "an App that lists nothing, or cannot be asked, says so on the Add page", %{github: github} do
    connect_github!()

    {:ok, view, _html} = open("/repositories/new")
    render_async(view)
    assert has_element?(view, "#repository-discovery-empty", "No repositories found")

    Agent.update(github, &%{&1 | answer: {:error, {:github_verification_failed, :installations}}})
    view |> element(".page-action button", "Refresh") |> render_click()
    render_async(view)

    assert has_element?(view, ".repository-discovery-error .form-feedback-error")
    refute has_element?(view, "#repository-picker")
  end

  # Leaving Add repositories while GitHub was still answering, then coming
  # back, started a second listing beside the first, which went on asking
  # GitHub for an answer nothing would read.
  test "coming back to Add repositories gives up the listing the last visit left under way",
       %{github: github} do
    connect_github!()
    test = self()
    Agent.update(github, &%{&1 | answer: {:held, test}})

    {:ok, view, _html} = open("/repositories/new")
    assert_receive {:listing, first}
    watch = Process.monitor(first)

    render_patch(view, "/repositories")
    render_patch(view, "/repositories/new")

    assert_receive {:DOWN, ^watch, :process, ^first, _given_up}
    assert_receive {:listing, second}

    send(second, {:answer, {:ok, [repository("acme/api", 11)]}})
    render_async(view)
    assert has_element?(view, "#repository-picker li[data-repository-name='acme/api']")
  end

  # A listing given up with no new one after it, because GitHub was
  # disconnected meanwhile, must not read as "Ryker could not list the
  # repositories": the page would then never list them once GitHub is back.
  test "a listing given up with none after it is not a failed listing", %{github: github} do
    connect_github!()
    test = self()
    Agent.update(github, &%{&1 | answer: {:held, test}})

    {:ok, view, _html} = open("/repositories/new")
    assert_receive {:listing, first}
    watch = Process.monitor(first)

    render_patch(view, "/repositories")
    {:ok, _disconnected} = IntegrationSetup.disconnect(:github, "control-plane:local")
    render_patch(view, "/repositories/new")
    assert_receive {:DOWN, ^watch, :process, ^first, _given_up}

    connect_github!()
    assert_receive {:listing, second}, 1_000

    send(second, {:answer, {:ok, [repository("acme/api", 11)]}})
    render_async(view)
    assert has_element?(view, "#repository-picker li[data-repository-name='acme/api']")
  end

  # Andrew, 2026-09-27, of every add form opened in place over a list: "it
  # blends into the content". An import that adds what was chosen returns to
  # the list, which says where the repositories went; one that adds nothing
  # stays on the page and says why.
  test "adding repositories goes back to the list, which says where they went", %{github: github} do
    connect_github!()
    answer!(github, [repository("acme/api", 11), repository("acme/docs", 13)])

    {:ok, view, _html} = open("/repositories/new")
    render_async(view)

    render_hook(view, "import-github-repositories", %{"import_mode" => "selected"})

    assert has_element?(
             view,
             ".kit-form-card #repository-import-notice[role=status]",
             "No repositories were selected."
           )

    view
    |> form("#repository-picker", %{"repository_ids" => %{"11" => "11"}})
    |> render_change(%{"_target" => ["repository_ids", "11"]})

    view |> form("#repository-picker") |> render_submit(%{"import_mode" => "selected"})

    assert_patch(view, "/repositories")

    assert has_element?(
             view,
             "#repository-notice.form-feedback-success",
             "Added 1 repository. Choose it in an environment so work can use it."
           )

    assert has_element?(view, "#repository-acme-api")
    refute has_element?(view, "#repository-acme-docs")
    refute has_element?(view, "#repository-import-notice")
  end

  test "an import's outcome is said inside the Add repositories form" do
    # Until 2026-09-24 the result of an import ("2 added · 0 already present
    # · 0 failed") was assigned and never rendered on this page: people
    # pressed Add and saw nothing happen, whether it had worked or not.
    for {tone, message, role} <- [
          {:error, "Connection could not be verified.", "alert"},
          {:info, "No repositories were selected.", "status"}
        ] do
      document =
        render_component(&RepositoryImport.repository_import/1,
          repositories: [],
          discovery: :complete,
          notice: {tone, message}
        )
        |> LazyHTML.from_fragment()

      assert document
             |> LazyHTML.query(
               "#add-repositories #repository-import-notice.form-feedback-#{tone}[role=#{role}]"
             )
             |> LazyHTML.text() =~ message
    end
  end

  # Andrew, 2026-09-26: 37 repositories started ticked, so choosing 5 meant
  # unticking 32, and "Add all 37" beside his 5 read as a wrong count.
  test "the repository picker groups search with selection and puts submission after the list" do
    picker =
      render_component(&RepositoryImport.repository_import/1,
        repositories: [
          repository("acme/api", 1),
          repository("acme/web", 2, true),
          repository("acme/docs", 3)
        ],
        discovery: :complete
      )
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("form#repository-picker")

    assert Enum.empty?(LazyHTML.query(picker, "input[type=checkbox][checked]"))

    toolbar = LazyHTML.query(picker, ".repository-import-toolbar")
    assert [_search] = LazyHTML.query(toolbar, "input[type=search]") |> Enum.to_list()

    assert LazyHTML.query(toolbar, "button[phx-value-selection=all]") |> LazyHTML.text() =~
             "Select all shown"

    assert LazyHTML.query(toolbar, "button[phx-value-selection=none]") |> LazyHTML.text() =~
             "Select none"

    # On the instance with 379 rows, reaching a footer by scrolling to the
    # last choice would be impractical. The footer follows the list and stays
    # in reach while scrolling through it.
    actions = LazyHTML.query(picker, "ul + .repository-import-actions")
    add_selected = LazyHTML.query(actions, "button[value=selected][disabled]")
    assert LazyHTML.text(add_selected) =~ "Add 0 selected"
    assert LazyHTML.query(actions, "button[value=all]") |> LazyHTML.text() =~ "Add all 2"
    assert LazyHTML.query(actions, "a[href='/repositories']") |> LazyHTML.text() == "Cancel"
  end

  # Andrew, 2026-11-20, of Add repositories listing hundreds of repositories: "can we show here
  # when last change was made to the repo? and maybe order them too?" The list came newest push
  # first already, and nothing on a row said so.
  test "each repository on the picker says when it last changed" do
    picker =
      render_component(&RepositoryImport.repository_import/1,
        repositories: [
          repository("acme/api", 1, false, "2026-11-18T09:00:00Z"),
          repository("acme/archive", 2, false, nil)
        ],
        discovery: :complete
      )
      |> LazyHTML.from_fragment()

    api = LazyHTML.query(picker, "li[data-repository-name='acme/api']")
    assert [time] = LazyHTML.query(api, ".repository-choice-name time") |> Enum.to_list()
    assert LazyHTML.attribute(time, "datetime") == ["2026-11-18T09:00:00Z"]
    assert LazyHTML.text(time) =~ "Changed "

    # GitHub reports no push for a repository nobody pushed to; its row says nothing of one.
    archive = LazyHTML.query(picker, "li[data-repository-name='acme/archive']")
    assert Enum.empty?(LazyHTML.query(archive, "time"))
  end

  test "a retry that cannot run says why at the top of the list" do
    {:ok, view, _html} = open("/repositories")
    render_hook(view, "retry-github-onboarding", %{"repository" => "no-such-repository"})

    assert has_element?(
             view,
             "#repository-notice.form-feedback-error[role=alert]",
             "That repository is no longer added."
           )

    refute has_element?(view, "#repository-import-notice")
  end

  # Andrew, 2026-09-27: "how do I remove repositories?!", and 2026-09-28:
  # "repos missing their own page where that buttons will move to". Remove
  # is the last card on the repository's page, and asks over it.
  test "a repository is removed from its page only after the question is answered" do
    connect_github!()

    {:ok, %{added: ["acme/api", "acme/web"]}} =
      IntegrationSetup.import_github_repositories(
        [
          repository("acme/api", 11),
          repository("acme/web", 12)
        ],
        "control-plane:local"
      )

    {:ok, _snapshot} =
      Settings.put_environment(
        %{
          ref: "default",
          display_name: "Default",
          is_default: true,
          repositories: ["acme-api", "acme-web"]
        },
        Settings.fetch!().installation.revision,
        @actor
      )

    {:ok, view, _html} = open("/repositories")
    refute has_element?(view, "#repository-acme-api button")

    {:ok, view, _html} = open("/repositories/acme-api")
    remove = "#remove-repository button[phx-value-action=remove-repository]"
    view |> element(remove, "Remove repository") |> render_click()

    question = "#confirm-remove-repository"
    assert has_element?(view, "#{question} .kit-modal-title", "Remove acme/api?")

    assert has_element?(
             view,
             "#{question} .kit-modal-text",
             "Work in Default can no longer use its code."
           )

    assert Enum.map(Settings.fetch!().repositories, & &1.ref) == ["acme-api", "acme-web"]

    # Cancel closes it and removes nothing.
    view |> element("#{question} button", "Cancel") |> render_click()
    refute has_element?(view, question)
    assert Enum.map(Settings.fetch!().repositories, & &1.ref) == ["acme-api", "acme-web"]

    view |> element(remove, "Remove repository") |> render_click()
    view |> element("#{question} button", "Remove repository") |> render_click()

    # Its page is gone, so the removal returns to the list, which says so.
    assert_patch(view, "/repositories")
    refute has_element?(view, question)

    assert has_element?(
             view,
             "#repository-notice.form-feedback-success",
             "Removed acme/api. Its past requests stay in Activity."
           )

    refute has_element?(view, "#repository-acme-api")
    assert Enum.map(Settings.fetch!().repositories, & &1.ref) == ["acme-web"]

    # A remove that was never asked about only asks.
    render_click(view, "remove-repository", %{"repository" => "acme-web"})
    assert has_element?(view, "#{question} .kit-modal-title", "Remove acme/web?")
    assert Enum.map(Settings.fetch!().repositories, & &1.ref) == ["acme-web"]
  end

  # The question read the repository from the whole list searched for its
  # ref, and the list stops at a hundred. A repository whose ref is part of
  # more than a hundred other refs fell off the end, so its Remove answered
  # "That repository is no longer added." about a repository that was. The
  # question reads the one repository it asks about.
  test "a repository's question finds it however many other refs contain its own" do
    connect_github!()

    {:ok, %{added: ["acme/api"]}} =
      IntegrationSetup.import_github_repositories(
        [repository("acme/api", 11)],
        "control-plane:local"
      )

    {:ok, _snapshot} =
      Settings.put_repository(%{ref: "acme-api", onboarding_state: :ready}, :current, @actor)

    now = DateTime.utc_now()

    Repo.insert_all(
      Settings.Repository,
      for(index <- 1..100, do: %{ref: "a-acme-api-#{index}", inserted_at: now, updated_at: now})
    )

    {:ok, view, _html} = open("/repositories/acme-api")

    view
    |> element("#remove-repository button[phx-value-action=remove-repository]")
    |> render_click()

    assert has_element?(view, "#confirm-remove-repository .kit-modal-title", "Remove acme/api?")
    refute has_element?(view, "#repository-notice")

    view |> element("#confirm-remove-repository button", "Cancel") |> render_click()

    view
    |> element("#repository-knowledge button[phx-value-action=refresh-knowledge]")
    |> render_click()

    assert has_element?(
             view,
             "#confirm-refresh-knowledge .kit-modal-title",
             "Refresh knowledge of acme/api?"
           )
  end

  # Andrew, 2026-09-27: RYKER.md was written once, at setup, and never
  # again. Refresh knowledge has a model read the repository again now, after
  # a question over the list that says what it does.
  test "Refresh knowledge asks first, then has RYKER.md written again" do
    connect_github!()

    {:ok, %{added: ["acme/api"]}} =
      IntegrationSetup.import_github_repositories(
        [repository("acme/api", 11)],
        "control-plane:local"
      )

    {:ok, _snapshot} =
      Settings.put_repository(%{ref: "acme-api", onboarding_state: :ready}, :current, @actor)

    {:ok, view, _html} = open("/repositories/acme-api")
    button = "#repository-knowledge button[phx-value-action=refresh-knowledge]"
    question = "#confirm-refresh-knowledge"

    view |> element(button, "Refresh knowledge") |> render_click()
    assert has_element?(view, "#{question} .kit-modal-title", "Refresh knowledge of acme/api?")

    assert has_element?(
             view,
             "#{question} .kit-modal-text",
             "A model reads the repository again now"
           )

    # Cancel closes it and asks for nothing.
    view |> element("#{question} button", "Cancel") |> render_click()
    refute has_element?(view, question)
    assert Inspectors.repository_knowledge("acme-api") == nil

    view |> element(button, "Refresh knowledge") |> render_click()
    view |> element("#{question} button", "Refresh knowledge") |> render_click()

    refute has_element?(view, question)

    assert has_element?(
             view,
             "#repository-notice.form-feedback-success",
             "Ryker is reading acme/api again to rewrite its knowledge."
           )

    entry = Inspectors.repository_knowledge("acme-api")
    assert {entry.phase, entry.requested_by} == {:write, actor()}

    # While it is written, the page says so and it cannot be asked again.
    assert has_element?(view, "#repository-knowledge", "being rewritten now")
    refute has_element?(view, button)

    # A refresh never asked about only asks.
    render_click(view, "refresh-knowledge", %{"repository" => "acme-api"})
    assert has_element?(view, "#{question} .kit-modal-title", "Refresh knowledge of acme/api?")
  end

  # Approving was granted wherever the App could write pull requests and could
  # not be turned off (2026-10-04 review). It is the repository's own choice,
  # made on its page after a question that says what an approval can do.
  test "PR approvals require confirmation to enable and show the saved outcome in the form" do
    connect_github!()

    {:ok, %{added: ["acme/api"]}} =
      IntegrationSetup.import_github_repositories(
        [repository("acme/api", 11)],
        "control-plane:local"
      )

    {:ok, view, _html} = open("/repositories/acme-api")
    question = "#confirm-approvals"
    approvals_allowed? = fn -> hd(Settings.fetch!().github_bindings).approvals_allowed end

    selector = "#repository-approvals form"
    assert has_element?(view, selector <> " button[disabled]", "Save changes")
    view |> form(selector, %{"enabled" => "true"}) |> render_submit()
    assert has_element?(view, question, "branch protection")
    view |> element("#{question} button", "Cancel") |> render_click()
    refute approvals_allowed?.()
    view |> form(selector, %{"enabled" => "true"}) |> render_submit()
    view |> element("#{question} button", "Allow PR approvals") |> render_click()
    assert approvals_allowed?.()
    assert has_element?(view, "#repository-approvals .form-feedback-success", "Saved")
    view |> form(selector, %{"enabled" => "false"}) |> render_submit()
    refute approvals_allowed?.()
    assert has_element?(view, "#repository-approvals .form-feedback-success", "Saved")

    view |> form(selector, %{"enabled" => "true"}) |> render_submit()
    assert has_element?(view, question)

    {:ok, _} =
      Settings.put_repository(%{ref: "acme-api", github_issue_triage: true}, :current, @actor)

    send(view.pid, :reload_page)
    refute has_element?(view, question)
    assert has_element?(view, "#repository-approvals .form-feedback-error")
    refute approvals_allowed?.()
  end

  test "a removal that would leave an environment nothing to change says why in its question" do
    connect_github!()

    {:ok, %{added: ["acme/api", "acme/docs"]}} =
      IntegrationSetup.import_github_repositories(
        [
          repository("acme/api", 11),
          repository("acme/docs", 13)
        ],
        "control-plane:local"
      )

    {:ok, _snapshot} =
      Settings.put_environment(
        %{
          ref: "default",
          display_name: "Default",
          is_default: true,
          repositories: ["acme-api", "acme-docs"],
          access: %{"acme-docs" => :read_only}
        },
        Settings.fetch!().installation.revision,
        @actor
      )

    {:ok, view, _html} = open("/repositories/acme-api")

    view
    |> element("#remove-repository button[phx-value-action=remove-repository]")
    |> render_click()

    view
    |> element("#confirm-remove-repository button", "Remove repository")
    |> render_click()

    assert has_element?(
             view,
             "#confirm-remove-repository .form-feedback-error",
             "Work in Default can change only this repository."
           )

    assert Enum.map(Settings.fetch!().repositories, & &1.ref) == ["acme-api", "acme-docs"]
  end

  # AndrewDryga/andrewdryga.github.com was saved without its GitHub binding
  # on 2026-09-26 and read "GitHub binding is missing" with a Retry that
  # stopped at the same place every time.
  test "a repository whose adding stopped half-way is finished with Add it again",
       %{github: github} do
    connect_github!()

    {:ok, _snapshot} =
      Settings.put_repository(
        %{
          ref: "acme-site",
          display_name: "acme/site",
          github_repository: "acme/site",
          onboarding_state: :blocked,
          onboarding_error: "GitHub binding is missing."
        },
        Settings.fetch!().installation.revision,
        @actor
      )

    answer!(github, [repository("acme/site", 31)])
    {:ok, view, _html} = open("/repositories")

    row = "#repository-acme-site"
    assert has_element?(view, "#{row} .state-word[data-tone=warn]", "Not fully added")
    assert has_element?(view, "#{row} .entity-text", "Add it again, or remove it.")

    {:ok, view, _html} = open("/repositories/acme-site")
    attention = "#repository-attention"
    assert has_element?(view, "#{attention} h2", "What to do")
    refute has_element?(view, "button[phx-click=retry-github-onboarding]")
    assert has_element?(view, "#remove-repository button", "Remove repository")

    view
    |> element("#{attention} button[phx-click=add-repository-again]", "Add it again")
    |> render_click()

    assert has_element?(
             view,
             "#repository-notice.form-feedback-success",
             "Added 1 repository. Choose it in an environment so work can use it."
           )

    # Finished, its setup starts over instead of reading as stopped.
    assert has_element?(view, "#repository-state .state-word", "Setting up")
    refute has_element?(view, attention)
    assert [%{repository_ref: "acme-site"}] = Settings.fetch!().github_bindings
  end

  describe "repository automation forms" do
    setup do
      connect_github!()

      {:ok, %{added: ["acme/api"]}} =
        IntegrationSetup.import_github_repositories([repository("acme/api", 11)], @actor)

      {:ok, _snapshot} =
        Settings.put_repository(
          %{
            ref: "acme-api",
            github_issue_actions: false,
            github_issue_triage: false,
            github_triage_labels: false,
            github_ci_repair: :off
          },
          :current,
          @actor
        )

      {:ok, view, _html} = open("/repositories/acme-api")
      %{view: view}
    end

    # Production, 2026-11-19: background announcements reset these checkboxes
    # before they could be saved, making controls appear impossible to use.
    test "unsaved choices survive background refreshes in every section", %{view: view} do
      for {section, params, selected} <- [
            {"issue-actions", %{enabled: "true"}, "input[name=enabled][checked]"},
            {"issue-triage", %{enabled: "true", labels: "true"}, "input[name=labels][checked]"},
            {"ci-repair", %{policy: "all"}, "input[name=policy][value=all][checked]"}
          ] do
        selector = "#repository-#{section} form"
        view |> form(selector, params) |> render_change()
        send(view.pid, :reload_page)
        assert has_element?(view, "#{selector} #{selected}")
      end

      assert Settings.fetch!().repositories
             |> hd()
             |> Map.take([
               :github_issue_actions,
               :github_issue_triage,
               :github_triage_labels,
               :github_ci_repair
             ]) ==
               %{
                 github_issue_actions: false,
                 github_issue_triage: false,
                 github_triage_labels: false,
                 github_ci_repair: :off
               }
    end

    # The original forms reported success above the entire page, out of view
    # of the form that was saved, and discarded drafts in neighbouring forms.
    test "saving reports its result inside the same form", %{view: view} do
      view |> form("#repository-issue-actions form", %{enabled: "true"}) |> render_submit()
      assert has_element?(view, "#repository-issue-actions form [role=status]", "Saved")
      refute has_element?(view, "#repository-notice")
      assert Settings.fetch!().repositories |> hd() |> Map.fetch!(:github_issue_actions) == true
    end

    test "saving one section keeps the other sections editable and unsaved", %{view: view} do
      triage = "#repository-issue-triage form"
      ci = "#repository-ci-repair form"
      view |> form(triage, %{enabled: "true", labels: "true"}) |> render_change()
      view |> form(ci, %{policy: "all"}) |> render_change()
      view |> form("#repository-issue-actions form", %{enabled: "true"}) |> render_submit()
      send(view.pid, :reload_page)

      assert has_element?(view, "#{triage}[data-dirty=true] input[name=enabled][checked]")
      assert has_element?(view, "#{ci}[data-dirty=true] input[value=all][checked]")
      refute has_element?(view, "#{triage} .form-feedback-success")

      view |> form(triage) |> render_submit()
      send(view.pid, :reload_page)
      view |> form(ci) |> render_submit()

      assert Settings.fetch!().repositories
             |> hd()
             |> Map.take([
               :github_issue_actions,
               :github_issue_triage,
               :github_triage_labels,
               :github_ci_repair
             ]) == %{
               github_issue_actions: true,
               github_issue_triage: true,
               github_triage_labels: true,
               github_ci_repair: :all
             }

      view |> form(triage, %{enabled: "false", labels: "false"}) |> render_change()
      view |> form(triage) |> render_submit()
      assert has_element?(view, "#{triage} .form-feedback-success", "Saved")
      refute has_element?(view, "#{triage} input[type=checkbox][checked]")
      assert Settings.fetch!().repositories |> hd() |> Map.fetch!(:github_issue_triage) == false
    end

    test "a conflicting save keeps choices and can reload just that section", %{view: view} do
      triage = "#repository-issue-triage form"
      view |> form(triage, %{enabled: "true", labels: "false"}) |> render_change()

      {:ok, _snapshot} =
        Settings.put_repository(
          %{ref: "acme-api", github_triage_labels: true},
          :current,
          @actor
        )

      send(view.pid, :reload_page)

      assert has_element?(view, "#{triage} [role=alert]", "Saved settings changed")
      assert has_element?(view, "#{triage} input[name=enabled][checked]")
      refute has_element?(view, "#{triage} input[name=labels][checked]")
      view |> form(triage) |> render_submit()
      assert Settings.fetch!().repositories |> hd() |> Map.fetch!(:github_issue_triage) == false

      view |> element("#{triage} button", "Use saved settings") |> render_click()
      refute has_element?(view, "#{triage} [role=alert]")
      refute has_element?(view, "#{triage} input[name=enabled][checked]")
      assert has_element?(view, "#{triage} input[name=labels][checked]")
      assert has_element?(view, "#{triage}[data-dirty=false]")
    end

    test "discarding changes affects only that section", %{view: view} do
      actions = "#repository-issue-actions form"
      triage = "#repository-issue-triage form"
      view |> form(actions, %{enabled: "true"}) |> render_change()
      view |> form(triage, %{enabled: "true", labels: "true"}) |> render_change()
      view |> element("#{actions} button", "Discard changes") |> render_click()

      refute has_element?(view, "#{actions} input[name=enabled][checked]")
      assert has_element?(view, "#{actions}[data-dirty=false]")
      assert has_element?(view, "#{triage}[data-dirty=true] input[name=enabled][checked]")
    end

    test "a refused value leaves the section editable and never becomes a silent false", %{
      view: view
    } do
      target = "#repository-issue-triage-acme-api"

      view
      |> with_target(target)
      |> render_hook("save", %{"enabled" => "invalid", "labels" => "true"})

      assert has_element?(view, "#{target} form [role=alert]", "Your choices are kept")
      assert has_element?(view, "#{target} input[name=labels][checked]")
      assert Settings.fetch!().repositories |> hd() |> Map.fetch!(:github_triage_labels) == false

      view |> form("#{target} form", %{enabled: "true", labels: "true"}) |> render_change()
      view |> form("#{target} form") |> render_submit()
      assert has_element?(view, "#{target} form .form-feedback-success", "Saved")
      refute has_element?(view, "#{target} form [role=alert]")
    end

    test "a recovered draft keeps its revision and cannot overwrite newer settings", %{view: view} do
      target = "#repository-issue-triage-acme-api"
      document = view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("#{target} form")

      kept = %{
        "revision" => document |> LazyHTML.attribute("data-revision") |> hd(),
        "baseline" => document |> LazyHTML.attribute("data-baseline") |> hd(),
        "form" => "enabled=true&labels=false"
      }

      {:ok, next_view, _html} = open("/repositories/acme-api")
      next_view |> with_target(target) |> render_hook("restore", kept)
      assert_reply(next_view, %{restored: true})
      assert has_element?(next_view, "#{target} input[name=enabled][checked]")

      {:ok, _snapshot} =
        Settings.put_repository(
          %{ref: "acme-api", github_triage_labels: true},
          :current,
          @actor
        )

      {:ok, changed_view, _html} = open("/repositories/acme-api")
      changed_view |> with_target(target) |> render_hook("restore", kept)
      assert_reply(changed_view, %{restored: true})
      assert has_element?(changed_view, "#{target} form [role=alert]", "Saved settings changed")
      changed_view |> form("#{target} form") |> render_submit()
      assert Settings.fetch!().repositories |> hd() |> Map.fetch!(:github_issue_triage) == false
    end

    test "the sign-in prerequisite is explained beside the saved issue action choice", %{
      view: view
    } do
      assert has_element?(
               view,
               "#repository-issue-actions .repository-setup-note",
               "GitHub sign-in is required"
             )

      assert has_element?(
               view,
               "#repository-issue-actions a[href='/integrations/github#github-action-sign-in']"
             )

      view |> form("#repository-issue-actions form", %{enabled: "true"}) |> render_submit()
      assert has_element?(view, "#repository-issue-actions input[name=enabled][checked]")
      assert has_element?(view, "#repository-issue-actions .repository-setup-note")
    end
  end

  defp open(path), do: live(signed_in_conn() |> Map.put(:host, "localhost"), path)

  defp answer!(github, repositories),
    do: Agent.update(github, &%{&1 | answer: {:ok, repositories}})

  defp asked(github), do: Agent.get(github, & &1.asked)

  defp repository(full_name, id, present \\ false, pushed_at \\ "2026-11-18T09:00:00Z") do
    %{
      already_present: present,
      default_branch: "main",
      full_name: full_name,
      installation_id: 41,
      permissions: %{"contents" => "write", "metadata" => "read", "pull_requests" => "write"},
      pushed_at: pushed_at,
      repository_id: id
    }
  end

  test "GitHub usage gives copyable requests for the installed App and explains its labels" do
    connect_github!()
    {:ok, view, _html} = open("/integrations/github")
    assert has_element?(view, "#github-usage pre", "@ryker-acme review this PR")
    assert has_element?(view, "#github-usage pre", "@ryker-acme add a regression test")

    assert has_element?(
             view,
             "#github-usage button[aria-label='Copy review request'][data-copy-block]"
           )

    assert has_element?(view, "#github-usage code", "ryker:review")
    assert has_element?(view, "#github-usage code", "ryker:working")
    assert has_element?(view, "#github-usage", "even when GitHub does not suggest the handle")
  end

  # A verified GitHub App as Connect leaves it before any repository is added.
  defp connect_github! do
    key = :public_key.generate_key({:rsa, 2_048, 65_537})
    pem = :public_key.pem_encode([:public_key.pem_entry_encode(:RSAPrivateKey, key)])
    snapshot = Settings.fetch!()

    {:ok, _snapshot} =
      Settings.save_github(
        %{app_id: 1_234, app_slug: "ryker-acme", bot_actor_id: 99, bot_login: "ryker-acme[bot]"},
        snapshot.installation.revision,
        @actor
      )

    {:ok, _} = Credentials.put(:github_private_key, "primary", pem, @actor)
    {:ok, _} = Credentials.verify(:github_private_key, "primary", :verified, @actor)

    {:ok, _} =
      Credentials.put(:github_webhook, "primary", "test-webhook-secret-long-enough", @actor)

    {:ok, _} = Credentials.verify(:github_webhook, "primary", :verified, @actor)
    :ok
  end
end
