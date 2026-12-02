defmodule Ryker.ControlPlane.SlackPeopleLiveTest do
  @moduledoc """
  How a Slack person reads in the control plane: their name, linked to their
  Slack profile, never a raw ID, and the name arrives without a reload.

  On 2026-09-26, right after Andrew chose himself on Integrations › Slack,
  "Who can manage Ryker" read "Slack user U0BHTNFCW6S"; only a later reload
  read "@Andrew". The page asked the name cache while it was drawn, the cache
  had not asked Slack yet, and nothing drew the page again once it had.
  """
  use Ryker.DataCase, async: false
  import Ryker.ConsoleSignIn, only: [signed_in_conn: 0]
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import Ryker.TestHelpers, only: [eventually: 1, eventually: 2]
  import Ecto.Query
  alias Ryker.CanonicalJSON
  alias Ryker.ControlPlane.{Actions, Endpoint, Projection}
  alias Ryker.Credentials
  alias Ryker.Episodes
  alias Ryker.Fixtures.Episodes, as: EpisodeFixtures
  alias Ryker.Fixtures.WorkSessions
  alias Ryker.Ingress.Inbox
  alias Ryker.Ingress.Inbox.Entry
  alias Ryker.Settings
  alias Ryker.Slack.{Input, Names}
  alias Ryker.Work.{Custody, Submission}

  @endpoint Endpoint
  @actor "control-plane:local"
  @workspace "T0123456789"
  @andrew "U0BHTNFCW6S"
  @profile "https://acme.slack.com/team/U0BHTNFCW6S"
  @managers "section[aria-label='Who can manage Ryker']"
  @chosen "#{@managers} #slack-managers"
  @switch "#{@managers} input[type=checkbox][name=workspace_admins_manage]"

  setup do
    people = start_supervised!({Agent, fn -> %{people: [], hold: false, calls: 0} end})

    start_supervised!({Endpoint,
     server: false,
     secret_key_base: String.duplicate("s", 64),
     pubsub_server: Ryker.PubSub.Server,
     live_view: [signing_salt: "slack-people-test"],
     check_origin: ["//localhost:4321"],
     url: [host: "localhost", port: 4321],
     control_plane: %{
       actions: Actions.callbacks(),
       projection: Projection.callbacks(),
       observability: %{},
       csrf_secret: String.duplicate("s", 32),
       # Who Slack lists as the workspace's people, instead of asking Slack.
       slack_members: fn -> list_people(people) end
     }})

    {:ok, _snapshot} = Settings.initialize(@actor)
    %{people: people}
  end

  test "who can manage Ryker names each person, linked to Slack, and the name arrives without a reload" do
    directory = names!(%{})
    slack_on!([@andrew])

    {:ok, view, _html} = open("/integrations/slack")

    # Before Slack has answered: a person, linked, never the raw ID.
    assert has_element?(view, "#{@managers} a[href='#{@profile}']", "Slack user")
    refute managers_text(view) =~ @andrew

    # Slack answers in the background, one name at a time, and the open page
    # shows the name.
    knows!(directory, @andrew, "Andrew")

    assert eventually(fn ->
             :ok = GenServer.call(Names, :refresh)
             has_element?(view, "#{@managers} a[href='#{@profile}']", "@Andrew")
           end)

    refute managers_text(view) =~ @andrew
  end

  # Andrew, 2026-09-26: under "Who can manage Ryker" the chosen person read
  # like the heading of the admins checkbox below it, and admins were said
  # twice, as a list row and as the checkbox. Each group is said once now:
  # the people under their own label, the admins as the switch.
  test "who can manage Ryker says each group once: chosen people by name, admins as the switch" do
    names!(%{@andrew => "Andrew"})
    slack_on!([@andrew])
    Names.name(@workspace, @andrew)
    :ok = GenServer.call(Names, :refresh)

    {:ok, view, _html} = open("/integrations/slack")

    assert has_element?(view, "#{@chosen} dt", "Chosen people")
    assert has_element?(view, "#{@chosen} dd a[href='#{@profile}']", "@Andrew")
    assert has_element?(view, "#{@switch}[checked]")
    refute has_element?(view, "#{@managers} [role=listitem]")
    assert managers_text(view) |> String.split("Workspace admins and owners") |> length() == 2
  end

  test "the switch turns off workspace admins and owners, and the chosen people stay" do
    names!(%{@andrew => "Andrew"})
    slack_on!([@andrew])
    Names.name(@workspace, @andrew)
    :ok = GenServer.call(Names, :refresh)

    {:ok, view, _html} = open("/integrations/slack")

    # One switch, saved as it changes (Andrew, 2026-09-27).
    view
    |> form("#{@managers} form#settings-slack-admins-form", %{
      "workspace_admins_manage" => "false"
    })
    |> render_change()

    refute Settings.fetch!().slack.workspace_admins_manage
    assert eventually(fn -> not has_element?(view, "#{@switch}[checked]") end)
    assert has_element?(view, "#{@chosen} dd a[href='#{@profile}']", "@Andrew")
  end

  # Andrew, 2026-10-01, setting up the tenant workspace: "layout broken and not all people shown
  # here, need paging and a search too? some orgs have hundreds of people". Choose people drew
  # every member at once, with the admins switch under its Save and Cancel, and had no way to
  # find one person among hundreds.
  test "choosing who can manage Ryker finds anyone in a large workspace and keeps the choice",
       %{people: listed} do
    names!(%{})
    slack_on!([])

    people =
      [%{id: "U0ADA", name: "Ada Lovelace"}] ++
        for n <- 1..120,
            do: %{
              id: "U0#{1000 + n}",
              name: "Person #{n |> to_string() |> String.pad_leading(3, "0")}"
            }

    Agent.update(listed, &%{&1 | people: people})
    {:ok, view, _html} = open("/integrations/slack")
    view |> element("#{@managers} button", "Choose people") |> render_click()
    render_async(view)

    # The switch saves as it changes, so it comes first; the people follow with their own Save.
    html = view |> element(@managers) |> render()

    assert position(html, ~s(name="workspace_admins_manage")) <
             position(html, ~s(id="slack-people"))

    assert has_element?(view, "#slack-people label", "Search 121 people")
    assert length(rows(view)) == 50
    assert has_element?(view, "#slack-people button", "Show 50 more")

    # A search finds anyone, and a choice outlives the search that found it.
    view |> form("#slack-people", %{"query" => "ada"}) |> render_change()
    assert rows(view) == ["Ada Lovelace"]

    view
    |> form("#slack-people", %{"query" => "ada", "operators" => ["U0ADA"]})
    |> render_change()

    view |> form("#slack-people", %{"query" => ""}) |> render_change()
    assert has_element?(view, "#slack-people input[value=U0ADA][checked]")
    assert has_element?(view, "#slack-people", "1 chosen: Ada Lovelace")

    view |> element("#slack-people button", "Show 50 more") |> render_click()
    assert length(rows(view)) == 100

    view |> form("#slack-people") |> render_submit()
    assert Settings.fetch!().slack.operators == ["U0ADA"]
  end

  # Andrew, 2026-10-01, of Choose people on the tenant workspace: "I wait for ages without any
  # progress indication, loader or button not even blocked making me click it 5 times". Reading
  # every page of a large workspace takes a while; the page says so, and more clicks start nothing.
  test "choosing people says it is loading and starts one load however often it is clicked",
       %{people: listed} do
    names!(%{})
    slack_on!([])
    Agent.update(listed, &%{&1 | people: [%{id: "U0ADA", name: "Ada Lovelace"}], hold: true})
    {:ok, view, _html} = open("/integrations/slack")

    view |> element("#{@managers} button", "Choose people") |> render_click()
    assert has_element?(view, @managers, "Loading people from Slack")
    assert has_element?(view, "#{@managers} button[disabled]", "Loading people")
    render_click(view, "load-slack-members", %{})

    Agent.update(listed, &%{&1 | hold: false})
    render_async(view)
    assert rows(view) == ["Ada Lovelace"]
    assert Agent.get(listed, & &1.calls) == 1
  end

  test "choosing a guest grants and revokes member access independently of operators",
       %{people: listed} do
    names!(%{})
    slack_on!([@andrew])
    guest = %{id: "UGUEST", name: "Ada Guest", guest_workspace: @workspace}
    other = %{id: "UOTHER", name: "Other Guest", guest_workspace: "TOTHER"}
    member = %{id: @andrew, name: "Workspace member"}
    Agent.update(listed, &%{&1 | people: [guest, other, member]})

    {:ok, view, _html} = open("/integrations/slack")
    view |> element("button", "Choose guests") |> render_click()
    render_async(view)
    assert rows(view) == ["Ada Guest"]

    view |> form("#slack-people", %{"allowed_guests" => [guest.id]}) |> render_submit()
    slack = Settings.fetch!().slack
    assert slack.allowed_guests == [guest.id]
    assert slack.operators == [@andrew]

    view |> element("button", "Choose guests") |> render_click()
    render_async(view)
    assert has_element?(view, "#slack-people input[value=UGUEST][checked]")
    view |> form("#slack-people", %{"allowed_guests" => []}) |> render_submit()
    assert Settings.fetch!().slack.allowed_guests == []
  end

  test "an older picker cannot restore another operator's revoked guest grant", %{people: listed} do
    names!(%{})
    slack_on!([])
    guest = %{id: "UGUEST", name: "Ada Guest", guest_workspace: @workspace}
    Agent.update(listed, &%{&1 | people: [guest]})
    revision = Settings.fetch!().installation.revision
    {:ok, granted} = Settings.save_slack(%{allowed_guests: [guest.id]}, revision, @actor)

    {:ok, view, _html} = open("/integrations/slack")
    view |> element("button", "Choose guests") |> render_click()
    render_async(view)
    assert has_element?(view, "#slack-people input[value=UGUEST][checked]")

    {:ok, _revoked} =
      Settings.save_slack(%{allowed_guests: []}, granted.installation.revision, @actor)

    view |> form("#slack-people") |> render_submit()
    assert Settings.fetch!().slack.allowed_guests == []
    assert render(view) =~ "The settings changed in the meantime."
  end

  test "with nobody chosen, workspace admins and owners are who can manage Ryker" do
    names!(%{})
    slack_on!([])

    {:ok, view, _html} = open("/integrations/slack")

    assert has_element?(view, "#{@switch}[checked]")
    refute has_element?(view, @chosen)
    refute managers_text(view) =~ "Nobody can manage Ryker yet"
  end

  # A message that mentioned someone Slack had not named yet kept reading
  # "Slack user" on its Timeline card until a reload, though the name arrived
  # seconds later: the card was drawn from data that had not changed.
  test "a person mentioned in a Timeline message is named once Slack says, without a reload" do
    directory = names!(%{"U0SENDER1" => "Sam"})
    Names.name(@workspace, "U0SENDER1")
    :ok = GenServer.call(Names, :refresh)
    entry = slack_message!("U0SENDER1", "Can <@#{@andrew}> look at the deploy?")

    {:ok, view, _html} = open("/timeline/#{entry.id}")
    body = "#story-message-#{entry.id} .ui-message-body"

    assert has_element?(view, "#{body} a[href='#{@profile}']", "Slack user")
    knows!(directory, @andrew, "Andrew")

    # A Timeline renders in a second under gate load (1006 ms on 2026-10-07),
    # and two seconds missed the redraw once.
    assert eventually(
             fn ->
               :ok = GenServer.call(Names, :refresh)
               has_element?(view, "#{body} a[href='#{@profile}']", "@Andrew")
             end,
             5_000
           )
  end

  # The briefing a request was sent is drawn from the retained request, which
  # never changes, so a sender Slack named after the page opened stayed
  # "Slack user" in it until a reload.
  test "a sender in a request's briefing is named once Slack says, without a reload" do
    directory = names!(%{})
    episode = work_request!(@andrew, "Is the deploy healthy?")

    {:ok, view, _html} = open("/timeline/" <> episode.id)
    sender = ".prompt-assembly .ui-message-header a[href='#{@profile}']"

    assert has_element?(view, sender, "Slack user")
    knows!(directory, @andrew, "Andrew")

    # As above: a Timeline's redraw under gate load takes a second.
    assert eventually(
             fn ->
               :ok = GenServer.call(Names, :refresh)
               has_element?(view, sender, "@Andrew")
             end,
             5_000
           )
  end

  # The name cache is handed the workspace, its address and a lookup; here the
  # lookup is the directory a test names.
  # The people Slack can name, which a test adds to once it has seen a page
  # before Slack named someone. Three tests named them up front and looked for
  # the page's "Slack user" first: a slow first render (6.7 s under load,
  # 2026-10-06) let the name cache's own tick name them before the page was
  # looked at.
  defp names!(directory) do
    known = start_supervised!(Supervisor.child_spec({Agent, fn -> directory end}, id: :directory))

    # Slack is asked only when a test refreshes the cache. Its own tick, every
    # 1.6 s, looked a person up before the test's directory knew them once a
    # Timeline took a second to render under gate load, and the miss stayed
    # cached (2026-10-07).
    start_supervised!(
      {Names,
       workspace: @workspace,
       workspace_url: "https://acme.slack.com",
       interval: :timer.hours(1),
       fetch: fn ref -> {:ok, Agent.get(known, &Map.get(&1, ref))} end}
    )

    known
  end

  defp knows!(directory, ref, name), do: Agent.update(directory, &Map.put(&1, ref, name))

  defp slack_on!(operators) do
    {:ok, _snapshot} =
      Settings.save_slack(
        %{
          enabled: true,
          workspace_ref: @workspace,
          workspace_url: "https://acme.slack.com",
          workspace_name: "Acme",
          bot_ref: "A0123456789",
          bot_user_ref: "U0123456789",
          bot_name: "ryker",
          operators: operators
        },
        Settings.fetch!().installation.revision,
        @actor
      )

    for kind <- [:slack_app, :slack_bot] do
      {:ok, _} = Credentials.put(kind, "primary", "xoxb-test-token-long-enough", @actor)
      {:ok, _} = Credentials.verify(kind, "primary", :verified, @actor)
    end
  end

  # One Slack message, received and routed to a reply, the way the Timeline
  # shows a request.
  defp slack_message!(sender, text) do
    now = ~U[2026-09-26 12:00:00.000000Z]

    {:ok, input} =
      Input.new(%{
        actor: %{kind: :user, ref: sender},
        channel_ref: "C0123456789",
        content: %{"text" => text},
        event_kind: :message,
        event_ref: "Ev-people-#{Ecto.UUID.generate()}",
        message_ref: "1788562304.000100",
        occurred_at: now,
        revision: 1,
        thread_ref: nil,
        workspace_ref: @workspace
      })

    {:ok, %{entry: entry}} = Inbox.record(input, [])

    {:ok, %{episode: episode}} =
      Episodes.apply(
        EpisodeFixtures.admit_input(%{
          actor_ref: "slack:user:#{sender}",
          destination: %{
            conversation_ref: "slack:#{@workspace}:C0123456789",
            thread_ref: "1788562304.000100",
            transport: "slack"
          },
          episode_id: entry.id,
          episode_key: "ingress-input:#{entry.id}",
          native_input_id: entry.native_input_id,
          occurred_at: now,
          payload: Ryker.Ingress.Input.document(input),
          turn_ref: "ingress-turn:#{entry.id}"
        })
      )

    decision = %{
      "action" => "reply",
      "reason" => "A direct reply.",
      "repository_source" => nil,
      "work_class" => "conversational"
    }

    Repo.update_all(from(saved in Entry, where: saved.id == ^entry.id),
      set: [
        decision_action: :reply,
        decision_document: decision,
        decision_fingerprint: CanonicalJSON.digest(decision),
        decision_ref: "decision:#{entry.id}",
        episode_id: episode.id,
        inserted_at: now,
        status: :decided
      ]
    )

    entry
  end

  # A Work request whose briefing holds one Slack message from this person.
  defp work_request!(sender, text) do
    episode_id = Ecto.UUID.generate()

    {:ok, _transition} =
      Episodes.apply(
        EpisodeFixtures.admit_input(%{
          episode_id: episode_id,
          episode_key: "people:#{episode_id}",
          native_input_id: "source:people:#{episode_id}",
          turn_ref: "turn:people:#{episode_id}"
        })
      )

    {:ok, _session} = WorkSessions.pin_episode(episode_id, "people", String.duplicate("a", 64))
    {:ok, claim} = Custody.claim_next("people:#{episode_id}", 120, :work)

    context = %{
      "mode" => "full",
      "inputs" => %{
        "items" => [
          %{
            "current" => true,
            "source" => %{"kind" => "slack", "ref" => @workspace},
            "actor" => %{"kind" => "user", "ref" => sender},
            "content" => %{"text" => text}
          }
        ],
        "omitted_count" => 0
      },
      "records" => []
    }

    {:ok, submission} =
      Submission.new(
        %{"work" => context},
        Jason.encode!(%{"instructions" => "Investigate", "work" => context}),
        %{"type" => "object"},
        "work-final-live-v3"
      )

    {:ok, _turn} =
      Custody.freeze_submission(episode_id, claim.turn.turn_ref, claim.lease_ref, submission)

    claim.episode
  end

  # Who Slack lists, counted, and held back while a test looks at the page in between.
  defp list_people(agent) do
    Agent.update(agent, &Map.update!(&1, :calls, fn calls -> calls + 1 end))
    _released = eventually(fn -> not Agent.get(agent, & &1.hold) end, 5_000)
    {:ok, Agent.get(agent, & &1.people)}
  end

  defp rows(view) do
    view
    |> render()
    |> LazyHTML.from_document()
    |> LazyHTML.query("#slack-people .settings-option strong")
    |> Enum.map(&LazyHTML.text/1)
  end

  defp position(html, fragment) do
    case :binary.match(html, fragment) do
      {index, _length} -> index
      :nomatch -> flunk("#{fragment} is not in #{html}")
    end
  end

  defp managers_text(view) do
    view
    |> render()
    |> LazyHTML.from_document()
    |> LazyHTML.query(@managers)
    |> LazyHTML.text()
  end

  defp open(path), do: live(signed_in_conn() |> Map.put(:host, "localhost"), path)
end
