defmodule Ryker.ControlPlane.RouterTest do
  use ExUnit.Case, async: true
  import Plug.Conn
  import Plug.Test
  import Phoenix.LiveViewTest
  alias Ryker.ControlPlane.{Actor, CSRF, EpisodePage, FailureExplanation, FailuresPage, HTML}
  alias Ryker.ControlPlane.{LabControls, LabPage, Pages, Paths, Router, UsagePage}
  alias Ryker.ControlPlane.WorkingCopiesPage
  alias Ryker.Fixtures.ControlPlaneOptions

  @secret ControlPlaneOptions.secret()
  # The recorded requests' ids: a request's pages and actions are addressed by it.
  @episode_one ControlPlaneOptions.episode_one_id()
  @episode_blocked ControlPlaneOptions.episode_blocked_id()
  @admission ControlPlaneOptions.admission_input_id()

  # The file the Data retention page offers: every kept example a line at a
  # time, saved rather than shown, and never the whole set held at once.
  test "routing examples download as a JSON Lines file sent a line at a time" do
    response = request(:get, "/settings/retention/routing-examples.jsonl")

    assert response.status == 200
    assert response.state == :chunked
    assert get_resp_header(response, "content-type") == ["application/jsonl; charset=utf-8"]

    assert [disposition] = get_resp_header(response, "content-disposition")

    assert disposition =~
             ~r/\Aattachment; filename="ryker-routing-examples-\d{4}-\d{2}-\d{2}\.jsonl"\z/

    assert response.resp_body ==
             ~s({"messages":[{"role":"user","content":"one"}]}\n) <>
               ~s({"messages":[{"role":"user","content":"two"}]}\n)
  end

  # Work examples are kept and downloaded apart from routing examples: they
  # carry a customer's code and command output (Andrew, 2026-10-02).
  test "work examples download as their own JSON Lines file" do
    response = request(:get, "/settings/retention/work-examples.jsonl")

    assert response.status == 200
    assert response.state == :chunked
    assert [disposition] = get_resp_header(response, "content-disposition")

    assert disposition =~
             ~r/\Aattachment; filename="ryker-work-examples-\d{4}-\d{2}-\d{2}\.jsonl"\z/

    assert response.resp_body ==
             ~s({"messages":[{"role":"user","content":"brief"}],"trajectory":[]}\n)

    assert request(:get, "/settings/retention/other-examples.jsonl").status == 404
  end

  # With keeping turned off the file still downloaded from its address until
  # retention deleted the examples (2026-10-04 review).
  test "routing examples that are no longer kept answer 404" do
    not_kept = fn _acc, _fun -> {:error, :examples_not_kept} end

    response =
      request_with_options(
        :get,
        "/settings/retention/routing-examples.jsonl",
        nil,
        routing_examples(not_kept)
      )

    assert response.status == 404
    assert response.resp_body == "Routing examples are not kept\n"
    assert get_resp_header(response, "content-disposition") == []
  end

  # The download sent its 200 before it read a row. A database that could not
  # answer handed the browser an empty file, as if no example were kept, and
  # one that failed part-way could end the file cleanly after the lines it
  # had: a truncated training set that read as complete.
  test "routing examples that cannot be read answer 503, and a download that stops part-way is left unfinished" do
    path = "/settings/retention/routing-examples.jsonl"

    unreadable = fn _acc, _fun ->
      raise DBConnection.ConnectionError, "password=sensitive-example"
    end

    {response, log} =
      ExUnit.CaptureLog.with_log(fn ->
        request_with_options(:get, path, nil, routing_examples(unreadable))
      end)

    assert response.status == 503
    assert response.resp_body == "Routing examples unavailable\n"
    assert get_resp_header(response, "content-disposition") == []
    assert log =~ "Routing examples download unavailable category=DBConnection.ConnectionError"
    refute log =~ "sensitive-example"

    part_way = fn acc, fun ->
      {:cont, _sent} = fun.(~s({"messages":[{"role":"user","content":"one"}]}\n), acc)
      raise DBConnection.ConnectionError, "password=sensitive-example"
    end

    # Raised on, the server closes the connection before the file ends, so
    # the browser reports a failed download instead of keeping one line. What
    # is raised says only that: raising the original error again handed the
    # server's log whatever data it carried (2026-10-04 review).
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        error =
          assert_raise RuntimeError, fn ->
            request_with_options(:get, path, nil, routing_examples(part_way))
          end

        assert Exception.message(error) == "Routing examples download stopped part-way"
      end)

    assert log =~
             "Routing examples download stopped part-way category=DBConnection.ConnectionError"

    refute log =~ "sensitive-example"

    # Nothing kept is an empty file, not a failure.
    empty =
      request_with_options(:get, path, nil, routing_examples(fn acc, _fun -> {:ok, acc} end))

    assert empty.status == 200
    assert empty.resp_body == ""
    assert [_attachment] = get_resp_header(empty, "content-disposition")
  end

  # "Drop this learning batch?" ends "You can't undo this." yet was asked with
  # the primary button: the danger tone came from a list of action names kept
  # apart from the questions, and "drop" was never added to it. Each question
  # now says its own tone.
  test "a question that removes, deletes, drops or forgets something is asked in the danger tone" do
    options = options()
    batch = "5b0c6f1e-6a55-4f47-9c7e-7b1d2c3a4e5f"

    expected = [
      {"/actions/learning/#{batch}/drop", :danger},
      {"/actions/memory/one/forget", :danger},
      {"/actions/knowledge/knowledge-one/forget", :danger},
      {"/actions/memory-review/memory-review:one/merge", :danger},
      {"/actions/memory-review/memory-review:one/forget", :danger},
      {"/actions/behavior/one/deleted", :danger},
      {"/actions/schedule/one/deleted", :danger},
      {"/actions/retention/workspace:unmerged/discard", :danger},
      {"/actions/memory-review/memory-review:one/keep", :primary},
      {"/actions/behavior/one/disabled", :primary},
      {"/actions/schedule/one/paused", :primary},
      {"/actions/schedule/one/run-now", :primary},
      {"/actions/episode/#{@episode_one}/resolve", :primary},
      {"/actions/episode/#{@episode_one}/rate-good", :primary},
      {"/actions/episode/#{@episode_one}/rate-needs-work", :primary},
      {"/actions/work/#{@episode_blocked}/retry", :primary},
      {"/actions/admission/#{@admission}/rearm", :primary},
      {"/actions/slack_incident/one/close", :primary}
    ]

    asked =
      for {path, _tone} <- expected do
        assert {:ok, %{tone: tone}} = Router.question(path, options), path
        {path, tone}
      end

    assert asked == expected
  end

  # Andrew, 2026-10-03: "why I can't do shit to incident rooms, how about at least closing them?"
  # Close asks first, says what it does in Slack, and returns to the room, which reads Closing.
  test "an incident room closes from its own confirmed question and comes back to the room" do
    path = "/actions/slack_incident/one/close"
    question = request(:get, path)
    assert question.status == 200
    assert question.resp_body =~ "Close Investigate latency?"
    assert question.resp_body =~ "Ryker stops investigating, posts a closing note in"
    assert question.resp_body =~ "archive it there when you no longer need it"
    assert question.resp_body =~ ~s(href="/incident-rooms/one")

    [_, token] = Regex.run(~r/name="_token" value="([^"]+)"/, question.resp_body)
    refute_received {:closed_incident_room, _ref}

    closed = request(:post, path, URI.encode_query(%{"_token" => token}))
    assert closed.status == 303
    assert get_resp_header(closed, "location") == ["/incident-rooms/one"]
    assert_received {:closed_incident_room, "incident-room:one"}

    # A room already closing, or closed, has nothing left to ask.
    for {room, status} <- [
          {%{closing: false}, 200},
          {%{closing: true}, 404},
          {%{status: :closed}, 404}
        ] do
      options =
        update_in(options(), [:projection, :incident], fn incident ->
          fn ref ->
            with {:ok, snapshot} <- incident.(ref),
                 do: {:ok, update_in(snapshot.room, &Map.merge(&1, room))}
          end
        end)

      assert request_with_options(:get, path, nil, options).status == status, inspect(room)
    end
  end

  test "removed admission pages are not redirects or compatibility aliases" do
    id = Ecto.UUID.generate()
    options = options()

    options = %{
      options
      | projection:
          Map.put(options.projection, :admission_request, fn ^id, _ ->
            {:ok, %{episode_ref: "existing:conversation"}}
          end)
    }

    response = request_with_options(:get, "/admission/#{id}", nil, options)
    assert response.status == 404
    assert get_resp_header(response, "location") == []
    response = request_with_options(:get, "/admission/#{id}?generation=2", nil, options)
    assert response.status == 404
    assert get_resp_header(response, "location") == []
  end

  test "retired Card Lab and Test journeys routes answer like any other unknown page" do
    # The runtime Slack Card Lab and the static Test journeys checklist were
    # retired on 2026-09-13 as a clean cut. A stale bookmark or an old link in a
    # Slack thread must get the ordinary unknown-page answer: no redirect, no
    # compatibility alias, and no path left that could queue a specimen post or
    # record feedback on a catalog that no longer exists.
    unknown_page = request(:get, "/never-a-page")
    assert unknown_page.status == 404

    for path <- [
          "/card-lab",
          "/card-lab/task-card/working",
          "/card-lab/behavior-offer/preference",
          "/card-lab/incident-room/provisioning/slack/#{Ecto.UUID.generate()}/retry",
          "/manual-tests"
        ] do
      removed = request(:get, path)
      assert removed.status == unknown_page.status, path
      assert get_resp_header(removed, "location") == []
      refute removed.resp_body =~ "specimen"
      refute removed.resp_body =~ "journey"
      assert Pages.page(String.split(path, "/", trim: true), %{}, options()).status == 404
    end

    unknown_post = request(:post, "/never-a-page", "_token=stale")

    for path <- [
          "/card-lab/task-card/working/transitions/wait-input",
          "/card-lab/task-card/working/feedback",
          "/card-lab/incident-room/provisioning/slack/preview",
          "/card-lab/incident-room/provisioning/slack/post",
          "/card-lab/incident-room/provisioning/slack/#{Ecto.UUID.generate()}/update"
        ] do
      removed = request(:post, path, "_token=stale&verdict=good&note=late")
      assert removed.status == unknown_post.status, path
      assert get_resp_header(removed, "location") == []
    end
  end

  test "the retired /lab route family answers like any other unknown page and sends nothing" do
    # The surface was renamed to Conversations on 2026-09-13 as a clean cut.
    # /lab links live in old Slack threads, bookmarks and browser history; a
    # compatibility route would keep two URL families alive for one identity,
    # and a stale composer posting to /lab/:id/messages must not be accepted
    # as a message on the renamed route without the operator resubmitting it.
    id = "018f3ef7-1f62-7ee0-a83c-0c12f21d83e6"
    unknown_page = request(:get, "/never-a-page")
    unknown_post = request(:post, "/never-a-page", "_token=stale")

    for path <- [
          "/lab",
          "/lab/new",
          "/lab/#{id}",
          "/lab/#{id}/records/record%3Atask_offer%3Aconfirmed/timeline",
          "/lab/#{id}/turns/018f3ef7-1f62-7ee0-a83c-0c12f21d83e9/artifacts/artifact_chart"
        ] do
      removed = request(:get, path)
      assert removed.status == unknown_page.status, path
      assert get_resp_header(removed, "location") == []
      assert Pages.page(String.split(path, "/", trim: true), %{}, options()).status == 404
    end

    token = CSRF.token(@secret, "conversation_lab:send", id)

    for path <- [
          "/lab/#{id}/messages",
          "/lab/#{id}/messages/018f3ef7-1f62-7ee0-a83c-0c12f21d83e7/edit",
          "/lab/#{id}/messages/018f3ef7-1f62-7ee0-a83c-0c12f21d83e7/delete",
          "/lab/#{id}/replies/control-plane-message%3Alab-reply/reactions",
          "/lab/#{id}/records/record%3Atask_offer%3Alab/confirm-task"
        ] do
      removed = request(:post, path, URI.encode_query(%{"_token" => token, "message" => "Hello"}))
      assert removed.status == unknown_post.status, path
      assert get_resp_header(removed, "location") == []
    end

    refute_received {:lab_message, _conversation, _message}
    refute_received {:lab_message_edit, _conversation, _item, _message}
    refute_received {:lab_message_delete, _conversation, _item}
    refute_received {:lab_reaction, _conversation, _message, _action, _emoji}
    refute_received {:lab_record_action, _conversation, _record, _action, _choice}
  end

  test "a new conversation is an unsaved identity until its first message" do
    # The index at /conversations is the new-conversation draft, so the old
    # /conversations/new redirect is gone as a clean cut: it answers like any
    # unknown conversation, without a location header. A fresh identity page
    # still writes nothing until the operator sends, and an invalid identity
    # is a 404, not a fresh chat. The page itself is live only: the HTTP
    # router serves the conversation's actions and downloads, never a copy.
    retired = request(:get, "/conversations/new")
    assert retired.status == 404
    assert get_resp_header(retired, "location") == []
    refute_received {:lab_message, _conversation, _message}

    unsent = Ecto.UUID.generate()
    assert request(:get, "/conversations/#{unsent}").status == 404
    {:ok, snapshot, _token} = LabControls.snapshot(unsent, options())
    assert snapshot.messages == []
    assert conversation_html(unsent) =~ "action=\"/conversations/#{unsent}/messages\""
    refute_received {:lab_message, _conversation, _message}

    assert request(:get, "/conversations/not-a-uuid").status == 404
    assert request(:get, "/conversations/new/extra").status == 404
    refute conversation_html(unsent) =~ "/conversations/new"
  end

  test "a confirmed-action page renders in the static shell with hard browser boundaries" do
    conn = request(:get, "/actions/memory/one/forget")

    assert conn.status == 200

    assert get_resp_header(conn, "content-security-policy") == [
             "default-src 'none'; style-src 'self'; script-src 'self'; connect-src 'self'; img-src 'self'; font-src 'self'; form-action 'self'; base-uri 'none'; frame-ancestors 'none'"
           ]

    assert get_resp_header(conn, "cache-control") == ["no-store"]
    assert get_resp_header(conn, "x-ryker-version") == ["0.1.0-dev"]

    assert conn.resp_body =~
             ~r/<a [^>]*class="app-brand"[^>]*aria-label="Ryker"|<a [^>]*aria-label="Ryker"[^>]*class="app-brand"/

    assert conn.resp_body =~ "<title>Forget checkout-api? · Ryker</title>"
    refute conn.resp_body =~ "https://"
    refute conn.resp_body =~ "<script"

    # The root of the workspace is a live page; the HTTP router does not keep
    # a static overview behind it.
    assert request(:get, "/").status == 404
  end

  # Chat's composer posts here, so a message is sent as the person Tailscale Serve named on the
  # request, and only while that request runs: one connection can carry someone else's next.
  # Sent through Serve, Andrew's "Hi" was recorded as the local console's and Chat called him
  # "You" (2026-10-04: "now when we have tailscale auth why not to properly track user
  # everywhere?").
  test "a Chat message posted through Serve is sent as its tailnet user, and only that request is" do
    id = "018f3ef7-1f62-7ee0-a83c-0c12f21d83e6"
    token = CSRF.token(@secret, "conversation_lab:send", id)
    parent = self()

    options =
      options()
      |> Map.put(:public_host, "ryker.tailnet-example.ts.net")
      |> put_in([:actions, :send_lab_message], fn _id, _message, _attachments, viewer ->
        send(parent, {:sent_as, Actor.chat_ref(viewer), Actor.of(viewer)})
        {:ok, %{status: :recorded}}
      end)

    post = fn host ->
      conn(
        :post,
        "/conversations/#{id}/messages",
        URI.encode_query(%{"_token" => token, "message" => "Hi"})
      )
      |> Map.put(:host, host)
      |> Map.put(:remote_ip, {127, 0, 0, 1})
      |> put_req_header("content-type", "application/x-www-form-urlencoded")
      |> put_req_header("tailscale-user-login", "andrew@example.com")
      |> put_req_header("tailscale-user-name", "Andrew Example")
      |> Router.call(Router.init(options))
    end

    assert post.("ryker.tailnet-example.ts.net").status == 303

    assert_received {:sent_as, "tailscale:andrew@example.com",
                     "control-plane:tailscale:andrew@example.com"}

    # The same headers sent to a loopback name never passed through Serve.
    assert post.("localhost").status == 303
    assert_received {:sent_as, "local-operator", "control-plane:local"}
  end

  # Chat named the author of every message "You", whoever sent it (Andrew, 2026-10-04). Each
  # person's message carries the name Tailscale gave them and their initials; only the person
  # viewing may edit or delete their own, and only their own reactions are pressed for them.
  test "each Chat message names its person, and only the person viewing edits their own" do
    id = "018f3ef7-1f62-7ee0-a83c-0c12f21d83e6"
    base = options()
    {:ok, snapshot} = base.projection.lab_conversation.(id)

    messages =
      Enum.flat_map(snapshot.messages, fn
        %{actor: :operator} = message ->
          [
            Map.merge(message, %{
              author_ref: "tailscale:andrew@example.com",
              author: "Andrew Example"
            }),
            Map.merge(message, %{
              author_ref: "tailscale:zoe@example.com",
              author: "Zoë Smith",
              item_id: "018f3ef7-1f62-7ee0-a83c-0c12f21d83f1",
              ref: "lab:event:zoe",
              text: "Zoë asks too"
            })
          ]

        message ->
          [message]
      end)

    options =
      base
      |> put_in([:projection, :lab_conversation], fn ^id ->
        {:ok, %{snapshot | messages: messages}}
      end)
      |> Map.put(:viewer, %{login: "andrew@example.com", name: "Andrew Example", via: :tailscale})

    page = id |> conversation_html(options) |> LazyHTML.from_fragment()
    andrew = LazyHTML.query(page, "article[id='lab-message-lab:event:one']")
    zoe = LazyHTML.query(page, "article[id='lab-message-lab:event:zoe']")

    assert andrew |> LazyHTML.query(".lab-message-byline strong") |> LazyHTML.text() ==
             "Andrew Example"

    assert andrew |> LazyHTML.query(".lab-avatar") |> LazyHTML.text() |> String.trim() == "AE"
    assert andrew |> LazyHTML.query(".lab-message-actions") |> Enum.count() == 1

    assert zoe |> LazyHTML.query(".lab-message-byline strong") |> LazyHTML.text() == "Zoë Smith"
    assert zoe |> LazyHTML.query(".lab-avatar") |> LazyHTML.text() |> String.trim() == "ZS"
    assert zoe |> LazyHTML.query(".lab-message-actions") |> Enum.empty?()

    # The reply's heart is the local console's, not Andrew's.
    assert page
           |> LazyHTML.query(".lab-reaction-pill [aria-pressed]")
           |> LazyHTML.attribute("aria-pressed") ==
             ["false"]
  end

  test "a conversation sends through a CSRF-protected durable action and refreshes locally" do
    # The page is the live LabPage, rendered here from the same decorated
    # snapshot the shell loads, so every control it carries is posted to the
    # exact route and token the HTTP router validates.
    conversation = %{resp_body: conversation_html("018f3ef7-1f62-7ee0-a83c-0c12f21d83e6")}
    assert conversation.resp_body =~ "/conversations/018f3ef7-1f62-7ee0-a83c-0c12f21d83e6\""
    # The fixture message text says "Lab flow"; retained content keeps its words.
    refute conversation.resp_body =~ "Conversation Lab"
    refute conversation.resp_body =~ "this Lab"
    assert conversation.resp_body =~ "actor-integration"
    assert conversation.resp_body =~ "<strong>Integration</strong>"
    assert conversation.resp_body =~ "Webhook universal · manual.unknown · revision 1"
    assert conversation.resp_body =~ "Explain &lt;unsafe&gt; state"
    assert conversation.resp_body =~ "The durable answer is ready."
    assert conversation.resp_body =~ ":eyes:"
    assert conversation.resp_body =~ "status.yaml"
    assert conversation.resp_body =~ "application/yaml"
    assert conversation.resp_body =~ "generated-chart.png"
    assert conversation.resp_body =~ "<img"
    assert conversation.resp_body =~ "Engineering task"
    assert conversation.resp_body =~ "Repair &lt;unsafe&gt; Lab flow"
    assert conversation.resp_body =~ "Repository"

    assert conversation.resp_body =~
             "/conversations/018f3ef7-1f62-7ee0-a83c-0c12f21d83e6/records/record:task_offer:lab/confirm-task"

    assert conversation.resp_body =~ ">Start task<"

    assert conversation.resp_body =~
             "/conversations/018f3ef7-1f62-7ee0-a83c-0c12f21d83e6/records/record:task_offer:incident/open-incident"

    # The reply names the button the card has (Slack's word too), not "Open local
    # incident" (2026-10-09).
    assert conversation.resp_body =~ ">Investigate<"

    assert conversation.resp_body =~
             "/conversations/018f3ef7-1f62-7ee0-a83c-0c12f21d83e6/records/record:task_offer:confirmed/diff"

    assert conversation.resp_body =~ ">View diff<"
    assert conversation.resp_body =~ ">Timeline<"
    assert conversation.resp_body =~ ">Evidence<"
    assert conversation.resp_body =~ ">Handoff<"
    assert conversation.resp_body =~ "data-max-bytes=\"20000\""
    assert conversation.resp_body =~ "enctype=\"multipart/form-data\""
    assert conversation.resp_body =~ "name=\"attachments[]\""
    assert conversation.resp_body =~ ">Edit<"
    assert conversation.resp_body =~ ">Delete<"
    # The fixture reply carries one recorded heart from the local operator: a
    # pressed pill that removes, and a picker whose custom form is aligned.
    refute conversation.resp_body =~ "React to this reply"
    refute conversation.resp_body =~ "Custom emoji</summary>"
    assert conversation.resp_body =~ "class=\"lab-reaction-form lab-reaction-pill\""
    assert conversation.resp_body =~ "aria-pressed=\"true\""
    assert conversation.resp_body =~ "name=\"action\" value=\"remove\""
    assert conversation.resp_body =~ "class=\"lab-reaction-picker\""
    assert conversation.resp_body =~ "aria-label=\"Add reaction\""

    refute conversation.resp_body =~ "/messages/018f3ef7-1f62-7ee0-a83c-0c12f21d83e7/edit"
    refute conversation.resp_body =~ "/messages/018f3ef7-1f62-7ee0-a83c-0c12f21d83e7/delete"

    refute conversation.resp_body =~ "<script"
    assert length(Regex.scan(~r/>Staging</, conversation.resp_body)) == 1
    assert length(Regex.scan(~r/>Production</, conversation.resp_body)) == 1
    refute conversation.resp_body =~ "<unsafe>"
    refute conversation.resp_body =~ "Repair <unsafe> Lab flow"

    artifact_path =
      "/conversations/018f3ef7-1f62-7ee0-a83c-0c12f21d83e6/turns/018f3ef7-1f62-7ee0-a83c-0c12f21d83e9/artifacts/artifact_chart"

    artifact = request(:get, artifact_path)
    assert artifact.status == 200
    assert artifact.resp_body == <<137, 80, 78, 71, 13, 10, 26, 10, "chart">>
    assert get_resp_header(artifact, "content-type") == ["image/png"]

    assert get_resp_header(artifact, "content-disposition") == [
             "inline; filename*=UTF-8''generated-chart.png"
           ]

    assert request(:get, String.replace(artifact_path, "artifact_chart", "missing")).status == 404

    [_, token] =
      Regex.run(
        ~r/action="\/conversations\/018f3ef7-1f62-7ee0-a83c-0c12f21d83e6\/messages".*?name="_token" value="([^"]+)"/s,
        conversation.resp_body
      )

    rejected =
      request(
        :post,
        "/conversations/018f3ef7-1f62-7ee0-a83c-0c12f21d83e6/messages",
        URI.encode_query(%{"_token" => "wrong", "message" => "Follow up"})
      )

    assert rejected.status == 403
    refute_received {:lab_message, _id, _message}

    accepted =
      request(
        :post,
        "/conversations/018f3ef7-1f62-7ee0-a83c-0c12f21d83e6/messages",
        URI.encode_query(%{"_token" => token, "message" => "Follow up"})
      )

    assert accepted.status == 303

    assert get_resp_header(accepted, "location") == [
             "/conversations/018f3ef7-1f62-7ee0-a83c-0c12f21d83e6"
           ]

    assert_received {:lab_message, "018f3ef7-1f62-7ee0-a83c-0c12f21d83e6", "Follow up"}

    receipt =
      conn(
        :post,
        "/conversations/018f3ef7-1f62-7ee0-a83c-0c12f21d83e6/messages",
        URI.encode_query(%{"_token" => token, "message" => "Live draft receipt"})
      )
      |> Map.put(:host, "localhost")
      |> Map.put(:remote_ip, {127, 0, 0, 1})
      |> put_req_header("content-type", "application/x-www-form-urlencoded")
      |> put_req_header("accept", "application/json")
      |> Router.call(Router.init(options()))

    assert receipt.status == 202
    assert Jason.decode!(receipt.resp_body) == %{"accepted" => true}
    assert_received {:lab_message, "018f3ef7-1f62-7ee0-a83c-0c12f21d83e6", "Live draft receipt"}

    attachment = "service: emisar\nstatus: healthy\n"

    uploaded =
      multipart_request(
        "/conversations/018f3ef7-1f62-7ee0-a83c-0c12f21d83e6/messages",
        token,
        "Read the attached status.",
        "status.yaml",
        "application/yaml",
        attachment
      )

    assert uploaded.status == 303

    assert_received {:lab_message, "018f3ef7-1f62-7ee0-a83c-0c12f21d83e6",
                     "Read the attached status.",
                     [
                       %{
                         data: ^attachment,
                         media_type: "application/yaml",
                         name: "status.yaml"
                       }
                     ]}

    # Edit, delete and reaction mutations are LiveView-only. The retired HTTP
    # endpoints fail like any unknown path so there is one authoritative
    # mutation transport and no stale browser fallback.
    for path <- [
          "/conversations/018f3ef7-1f62-7ee0-a83c-0c12f21d83e6/messages/018f3ef7-1f62-7ee0-a83c-0c12f21d83e7/edit",
          "/conversations/018f3ef7-1f62-7ee0-a83c-0c12f21d83e6/messages/018f3ef7-1f62-7ee0-a83c-0c12f21d83e7/delete",
          "/conversations/018f3ef7-1f62-7ee0-a83c-0c12f21d83e6/replies/control-plane-message:lab-reply/reactions"
        ] do
      assert request(:post, path, "_token=stale").status == 405
    end

    refute_received {:lab_message_edit, _conversation, _item, _message}
    refute_received {:lab_message_delete, _conversation, _item}
    refute_received {:lab_reaction, _conversation, _message, _action, _emoji}

    [_, task_token] =
      Regex.run(
        ~r/action="\/conversations\/018f3ef7-1f62-7ee0-a83c-0c12f21d83e6\/records\/record:task_offer:lab\/confirm-task".*?name="_token" value="([^"]+)"/s,
        conversation.resp_body
      )

    expected_task_token =
      CSRF.token(
        @secret,
        "conversation_lab:record",
        "018f3ef7-1f62-7ee0-a83c-0c12f21d83e6:record:task_offer:lab:confirm_task:none"
      )

    assert task_token == expected_task_token

    refused_task =
      request(
        :post,
        "/conversations/018f3ef7-1f62-7ee0-a83c-0c12f21d83e6/records/record:task_offer:lab/confirm-task",
        URI.encode_query(%{"_token" => "wrong"})
      )

    assert refused_task.status == 403
    refute_received {:lab_record_action, _conversation, _record, _action, _choice}

    accepted_task =
      request(
        :post,
        "/conversations/018f3ef7-1f62-7ee0-a83c-0c12f21d83e6/records/record:task_offer:lab/confirm-task",
        URI.encode_query(%{"_token" => task_token})
      )

    assert accepted_task.status == 303

    assert get_resp_header(accepted_task, "location") == [
             "/conversations/018f3ef7-1f62-7ee0-a83c-0c12f21d83e6"
           ]

    assert_received {:lab_record_action, "018f3ef7-1f62-7ee0-a83c-0c12f21d83e6",
                     "record:task_offer:lab", :confirm_task, nil}

    [_, choice_token] =
      Regex.run(
        ~r/action="\/conversations\/018f3ef7-1f62-7ee0-a83c-0c12f21d83e6\/records\/record:input_request:lab\/answer"><input type="hidden" name="_token" value="([^"]+)"><input type="hidden" name="choice_index" value="1">/,
        conversation.resp_body
      )

    crossed_choice =
      request(
        :post,
        "/conversations/018f3ef7-1f62-7ee0-a83c-0c12f21d83e6/records/record:input_request:lab/answer",
        URI.encode_query(%{"_token" => choice_token, "choice_index" => "0"})
      )

    assert crossed_choice.status == 403

    accepted_choice =
      request(
        :post,
        "/conversations/018f3ef7-1f62-7ee0-a83c-0c12f21d83e6/records/record:input_request:lab/answer",
        URI.encode_query(%{"_token" => choice_token, "choice_index" => "1"})
      )

    assert accepted_choice.status == 303

    assert_received {:lab_record_action, "018f3ef7-1f62-7ee0-a83c-0c12f21d83e6",
                     "record:input_request:lab", :answer_input, 1}

    [_, stop_token] =
      Regex.run(
        ~r/action="\/conversations\/018f3ef7-1f62-7ee0-a83c-0c12f21d83e6\/records\/record:task_offer:confirmed\/stop-task".*?name="_token" value="([^"]+)"/s,
        conversation.resp_body
      )

    stopped =
      request(
        :post,
        "/conversations/018f3ef7-1f62-7ee0-a83c-0c12f21d83e6/records/record:task_offer:confirmed/stop-task",
        URI.encode_query(%{"_token" => stop_token})
      )

    assert stopped.status == 303

    assert_received {:lab_record_action, "018f3ef7-1f62-7ee0-a83c-0c12f21d83e6",
                     "record:task_offer:confirmed", :stop_task, nil}

    task_view =
      request(
        :get,
        "/conversations/018f3ef7-1f62-7ee0-a83c-0c12f21d83e6/records/record:task_offer:confirmed/timeline"
      )

    assert task_view.status == 200
    assert task_view.resp_body =~ "Durable timeline"
    assert task_view.resp_body =~ "Message added"

    assert_received {:lab_task_view, "018f3ef7-1f62-7ee0-a83c-0c12f21d83e6",
                     "record:task_offer:confirmed", :timeline, %{}}

    for {view_name, view} <- [
          {"evidence", :evidence},
          {"handoff", :handoff},
          {"postmortem", :postmortem}
        ] do
      rendered =
        request(
          :get,
          "/conversations/018f3ef7-1f62-7ee0-a83c-0c12f21d83e6/records/record:task_offer:confirmed/#{view_name}"
        )

      assert rendered.status == 200

      assert_received {:lab_task_view, "018f3ef7-1f62-7ee0-a83c-0c12f21d83e6",
                       "record:task_offer:confirmed", ^view, %{}}
    end

    assert request(
             :get,
             "/conversations/018f3ef7-1f62-7ee0-a83c-0c12f21d83e6/records/record:task_offer:confirmed/unknown"
           ).status == 404

    assert request(
             :get,
             "/conversations/018f3ef7-1f62-7ee0-a83c-0c12f21d83e6/records/record:task_offer:confirmed/timeline?unexpected=true"
           ).status == 400

    assert request(
             :get,
             "/conversations/018f3ef7-1f62-7ee0-a83c-0c12f21d83e6/records/record:task_offer:confirmed/diff?offset=2400"
           ).status == 400

    refute_received {:lab_task_view, _conversation, _record, :diff, _params}

    digest = String.duplicate("a", 64)

    diff_view =
      request(
        :get,
        "/conversations/018f3ef7-1f62-7ee0-a83c-0c12f21d83e6/records/record:task_offer:confirmed/diff"
      )

    assert diff_view.status == 200
    assert diff_view.resp_body =~ "Task changes"
    assert diff_view.resp_body =~ "Patch page"

    assert diff_view.resp_body =~
             "diff?offset=2400&amp;snapshot=#{digest}"

    assert_received {:lab_task_view, "018f3ef7-1f62-7ee0-a83c-0c12f21d83e6",
                     "record:task_offer:confirmed", :diff, %{offset: 0, snapshot_digest: nil}}

    next_diff =
      request(
        :get,
        "/conversations/018f3ef7-1f62-7ee0-a83c-0c12f21d83e6/records/record:task_offer:confirmed/diff?offset=2400&snapshot=#{digest}"
      )

    assert next_diff.status == 200

    assert_received {:lab_task_view, "018f3ef7-1f62-7ee0-a83c-0c12f21d83e6",
                     "record:task_offer:confirmed", :diff,
                     %{offset: 2400, snapshot_digest: ^digest}}

    assert request(
             :post,
             "/conversations/018f3ef7-1f62-7ee0-a83c-0c12f21d83e6/messages",
             URI.encode_query(%{"_token" => token, "message" => String.duplicate("x", 20_001)})
           ).status == 422
  end

  test "a Chat readiness race returns a specific unavailable response" do
    id = Ecto.UUID.generate()
    token = CSRF.token(@secret, "conversation_lab:send", id)

    options =
      put_in(options(), [:actions, :send_lab_message], fn _id, _message, _files, _viewer ->
        {:error, :conversation_lab_not_configured}
      end)

    response =
      request_with_options(
        :post,
        "/conversations/#{id}/messages",
        URI.encode_query(%{"_token" => token, "message" => "Hello"}),
        options
      )

    assert response.status == 503
    assert response.resp_body == "Chat is not ready. The bundled worker is still starting."
  end

  # Plug 1.21 counts form fields and uploads separately. Sharing one limit
  # lets the message use the entire file allowance or cuts off a valid upload.
  test "the chat form keeps its own byte limit alongside a full-size attachment" do
    id = Ecto.UUID.generate()
    token = CSRF.token(@secret, "conversation_lab:send", id)
    path = "/conversations/#{id}/messages"
    too_long = :binary.copy("x", 65_537)
    file = :binary.copy("x", Ryker.Artifacts.maximum_bytes())

    assert multipart_request(path, token, too_long, "test.log", "text/plain", "log").status ==
             400

    assert multipart_request(path, token, "Read", "test.log", "text/plain", file).status == 303
    assert_received {:lab_message, ^id, "Read", [%{data: ^file}]}
  end

  # Manual testing, 2026-09-26: Chat's own example asks Ryker to "Summarize the
  # attached log", but a browser labels a .log file application/octet-stream,
  # so every log was refused with a bare "Invalid message" and the composer
  # could only say "check message and file limits".
  test "a text file the browser cannot name is read as text, and an unreadable file is refused by name" do
    id = Ecto.UUID.generate()
    token = CSRF.token(@secret, "conversation_lab:send", id)
    log = "12:00:01 ERROR checkout timed out after 30s\n"

    read =
      multipart_request(
        "/conversations/#{id}/messages",
        token,
        "Summarize the attached log.",
        "probe.log",
        "application/octet-stream",
        log
      )

    assert read.status == 303

    assert_received {:lab_message, ^id, "Summarize the attached log.",
                     [%{data: ^log, media_type: "text/plain", name: "probe.log"}]}

    refused =
      multipart_request(
        "/conversations/#{id}/messages",
        token,
        "Read this core dump.",
        "core.bin",
        "application/octet-stream",
        <<0, 159, 146, 150>>
      )

    assert refused.status == 422
    assert refused.resp_body =~ "Ryker can't read core.bin."
    refute_received {:lab_message, ^id, "Read this core dump.", _files}
  end

  # Andrew, 2026-09-27: a voice message was ignored as a file Ryker could not
  # read, and Chat refused a recording outright. A browser labels an .m4a
  # audio/x-m4a; its bytes are the recording Ryker keeps, and one Ryker will
  # not transcribe is refused with the reason, in words.
  test "a voice message is sent as a recording, and one too long to transcribe is refused by name" do
    id = Ecto.UUID.generate()
    token = CSRF.token(@secret, "conversation_lab:send", id)
    audio = Ryker.TestTranscriber.recording("Please audit the checkout service")

    sent =
      multipart_request(
        "/conversations/#{id}/messages",
        token,
        "",
        "voice.m4a",
        "audio/x-m4a",
        audio
      )

    assert sent.status == 303

    assert_received {:lab_message, ^id, "",
                     [%{data: ^audio, media_type: "audio/mp4", name: "voice.m4a"}]}

    refusing =
      put_in(options(), [:actions, :send_lab_message], fn _id,
                                                          _message,
                                                          [%{name: name}],
                                                          _viewer ->
        {:error,
         {:recording_refused, name,
          "a voice message longer than 5 minutes, the most Ryker transcribes"}}
      end)

    refused =
      multipart_request_with_options(
        "/conversations/#{id}/messages",
        token,
        "",
        "standup.m4a",
        "audio/mp4",
        audio,
        refusing
      )

    assert refused.status == 422

    assert refused.resp_body ==
             "standup.m4a is a voice message longer than 5 minutes, the most Ryker transcribes."
  end

  # Manual testing, 2026-09-26: the Chat message sent after a refused upload
  # failed with a bare 400 and a connection reset. The refusal went out
  # through the conn from before the upload was read, so Bandit drained the
  # "unread" upload a second time, from the next request's bytes. Every
  # listener that reads a body answered its refusals the same way.
  test "the message sent after a refused upload is read intact" do
    id = Ecto.UUID.generate()
    token = CSRF.token(@secret, "conversation_lab:send", id)

    server =
      start_supervised!(
        {Bandit, plug: {Router, options()}, ip: :loopback, port: 0, startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
    core = :binary.copy(<<0, 159, 146, 150>>, 16_384)

    assert {:ok, refusal} =
             socket_upload(socket, id, token, "Read this core dump.", "core.bin", core)

    assert refusal =~ "HTTP/1.1 422"

    # A browser reuses the connection unless the server said it closes it.
    socket =
      if refusal =~ ~r/\r\nconnection: close/i do
        :gen_tcp.close(socket)
        {:ok, fresh} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
        fresh
      else
        socket
      end

    log = String.duplicate("12:00:01 ERROR checkout timed out after 30s\n", 1_500)

    assert {:ok, accepted} =
             socket_upload(socket, id, token, "Summarize the attached log.", "probe.log", log)

    assert accepted =~ "HTTP/1.1 303"
    assert_received {:lab_message, ^id, "Summarize the attached log.", [%{name: "probe.log"}]}
  end

  test "new and malformed Lab routes fail closed without creating hidden authority" do
    empty_id = "018f3ef7-1f62-7ee0-a83c-0c12f21d83ff"

    assert {:ok, %{conversation_id: ^empty_id, messages: []}, _token} =
             LabControls.snapshot(empty_id, options())

    assert conversation_html(empty_id) =~ empty_id
    assert request(:get, "/conversations/not-a-uuid").status == 404

    invalid_path =
      request(
        :post,
        "/conversations/not-a-uuid/messages",
        URI.encode_query(%{"_token" => "none", "message" => "Do not persist me"})
      )

    assert invalid_path.status == 404

    unsupported =
      :post
      |> conn("/conversations/#{empty_id}/messages", ~s({"message":"no"}))
      |> put_req_header("content-type", "application/json")
      |> Map.put(:host, "localhost")
      |> Map.put(:remote_ip, {127, 0, 0, 1})
      |> Router.call(Router.init(options()))

    assert unsupported.status == 400

    unavailable_projection =
      options()
      |> put_in([:projection, :lab_conversation], fn _id ->
        {:error, :database_unavailable}
      end)
      |> then(&LabControls.snapshot(empty_id, &1))

    assert unavailable_projection == {:error, :projection_unavailable}
    assert LabControls.snapshot("not-a-uuid", options()) == {:error, :path_ref}

    message_token = CSRF.token(@secret, "conversation_lab:send", empty_id)

    unavailable_message =
      options()
      |> put_in([:actions, :send_lab_message], fn _id, _message, _attachments, _viewer ->
        {:error, :admission_unavailable}
      end)
      |> then(fn opts ->
        request_with_options(
          :post,
          "/conversations/#{empty_id}/messages",
          URI.encode_query(%{"_token" => message_token, "message" => "Keep me durable"}),
          opts
        )
      end)

    assert unavailable_message.status == 409

    record_ref = "record:memory_offer:unavailable"
    resource = "#{empty_id}:#{record_ref}:confirm_memory:none"
    record_token = CSRF.token(@secret, "conversation_lab:record", resource)

    unavailable_record =
      options()
      |> put_in([:actions, :act_on_lab_record], fn _id, _ref, _action, _choice, _viewer ->
        {:error, :record_stale}
      end)
      |> then(fn opts ->
        request_with_options(
          :post,
          "/conversations/#{empty_id}/records/#{record_ref}/confirm-memory",
          URI.encode_query(%{"_token" => record_token}),
          opts
        )
      end)

    assert unavailable_record.status == 409
  end

  # QA, 2026-09-25: a confirmation that did not go through answered with a
  # bare "Record action is no longer available" page. It says, in words, that
  # nothing was scheduled or saved, why, and the way back to the conversation.
  test "a confirmation that does not go through says what happened in words" do
    conversation_id = Ecto.UUID.generate()

    for {record_ref, action_name, action, reason, title, words} <- [
          {"record:schedule_offer:late", "confirm-schedule", :confirm_schedule,
           :schedule_not_future, "Couldn't schedule this", "would stop before its first run"},
          {"record:memory_offer:stale", "confirm-memory", :confirm_memory, :memory_offer_stale,
           "Couldn't save this to memory", "no longer current"},
          {"record:schedule_offer:broken", "confirm-schedule", :confirm_schedule,
           {:schedule_persistence_failed, []}, "Couldn't schedule this", "Try again"}
        ] do
      resource = "#{conversation_id}:#{record_ref}:#{action}:none"
      token = CSRF.token(@secret, "conversation_lab:record", resource)

      options =
        put_in(options(), [:actions, :act_on_lab_record], fn _id,
                                                             _ref,
                                                             _action,
                                                             _choice,
                                                             _viewer ->
          {:error, reason}
        end)

      response =
        request_with_options(
          :post,
          "/conversations/#{conversation_id}/records/#{record_ref}/#{action_name}",
          URI.encode_query(%{"_token" => token}),
          options
        )

      assert response.status == 409
      page = LazyHTML.from_document(response.resp_body)
      text = LazyHTML.text(page)
      assert text =~ title
      assert text =~ "Nothing changed. "
      assert text =~ words

      assert LazyHTML.query(page, ".document-unavailable a") |> LazyHTML.attribute("href") == [
               "/conversations/#{conversation_id}"
             ]

      refute text =~ "Record action is no longer available"
      refute text =~ inspect(reason)
    end
  end

  test "the superseded task readiness action has no route or handler" do
    conversation_id = "018f3ef7-1f62-7ee0-a83c-0c12f21d83e6"
    record_ref = "record:task_offer:confirmed"
    path = "/conversations/#{conversation_id}/records/#{record_ref}/task-readiness"

    assert request(:post, path, URI.encode_query(%{"_token" => "obsolete"})).status == 404
    refute conversation_html(conversation_id) =~ "task-readiness"
    refute_received {:lab_record_action, _, _, :request_task_readiness, _}
  end

  test "a reply's cited records read as their cards, never as a list of raw references" do
    # Andrew, 2026-09-19, of "Linked record identities
    # record:memory_offer:98007fbd…" under a reply: every record the reply
    # cited already renders as its card, so the list only repeated them as
    # identifiers nobody can act on. The transcript no longer carries them.
    html = conversation_html("018f3ef7-1f62-7ee0-a83c-0c12f21d83e6")
    assert html =~ "Memory proposal"
    assert html =~ "Primary repository"
    refute html =~ "Linked record identities"
  end

  test "every native Lab card action round-trips one exact CSRF-bound control" do
    conversation_id = "018f3ef7-1f62-7ee0-a83c-0c12f21d83e6"

    actions = [
      {"record:task_offer:incident", "open-incident", :open_incident},
      {"record:memory_offer:lab", "confirm-memory", :confirm_memory},
      {"record:guidance_offer:lab", "confirm-behavior", :confirm_behavior},
      {"record:schedule_offer:lab", "confirm-schedule", :confirm_schedule},
      {"record:automation_change_offer:lab", "confirm-automation", :confirm_automation},
      {"record:slack_post_offer:lab", "confirm-post", :confirm_post},
      {"record:publication_offer:lab", "review-publication", :review_publication},
      {"record:publication_review:lab", "publish-draft", :approve_publication},
      {"record:task_offer:confirmed", "close-task", :close_task}
    ]

    conversation = %{resp_body: conversation_html(conversation_id)}

    for {record_ref, action_name, action} <- actions do
      path = Paths.conversation_record(conversation_id, record_ref, action_name)
      assert conversation.resp_body =~ path

      resource = "#{conversation_id}:#{record_ref}:#{action}:none"
      token = CSRF.token(@secret, "conversation_lab:record", resource)
      accepted = request(:post, path, URI.encode_query(%{"_token" => token}))

      assert accepted.status == 303
      assert_received {:lab_record_action, ^conversation_id, ^record_ref, ^action, nil}
    end

    for {action_name, action, field, value} <- [
          {"task-publish", :approve_task_publication, "publication_ref",
           "publication:confirmed-task"}
        ] do
      record_ref = "record:task_offer:confirmed"
      path = Paths.conversation_record(conversation_id, record_ref, action_name)
      assert conversation.resp_body =~ path

      resource = "#{conversation_id}:#{record_ref}:#{action}:#{value}"
      token = CSRF.token(@secret, "conversation_lab:record", resource)
      accepted = request(:post, path, URI.encode_query(%{"_token" => token, field => value}))

      assert accepted.status == 303

      assert_received {:lab_record_action, ^conversation_id, ^record_ref, ^action,
                       %{publication_ref: ^value}}
    end

    for {action_name, action} <- [
          {"task-retry", :retry_task_publication},
          {"task-update", :update_task_publication},
          {"task-discard", :discard_task_publication}
        ] do
      record_ref = "record:task_offer:confirmed"
      path = Paths.conversation_record(conversation_id, record_ref, action_name)
      assert conversation.resp_body =~ path

      publication_ref = "publication:confirmed-task"
      resource = "#{conversation_id}:#{record_ref}:#{action}:4:#{publication_ref}"
      token = CSRF.token(@secret, "conversation_lab:record", resource)

      accepted =
        request(
          :post,
          path,
          URI.encode_query(%{
            "_token" => token,
            "choice_index" => "4",
            "publication_ref" => publication_ref
          })
        )

      assert accepted.status == 303

      assert_received {:lab_record_action, ^conversation_id, ^record_ref, ^action,
                       %{generation: 4, publication_ref: ^publication_ref}}
    end

    invalid = request(:post, "/conversations/#{conversation_id}/records/record:one/unknown", "")
    assert invalid.status == 404
  end

  test "the native episode renders recovery and confirmed action controls without exposing extra fields" do
    {:ok, detail} = options().projection.episode.("episode:one", %{})

    trace =
      Map.merge(detail.trace, %{
        case_file: %{
          title: "Episode one",
          repository: nil,
          conversation: [],
          awaiting_reply: false
        },
        received_at: detail.episode.created_at,
        history: %{truncated: false},
        steps: Enum.map(hd(detail.trace.chapters).steps, &Map.put(&1, :band, :input))
      })

    html =
      render_component(&EpisodePage.render/1,
        snapshot: %{detail | trace: trace},
        requests: nil,
        params: %{}
      )

    assert html =~ "Execution timeline"
    assert html =~ "Message added"
    assert html =~ "Work needs operator recovery"
    assert html =~ "3 answers checked"
    assert html =~ "/failures/work/#{@episode_one}"
    assert html =~ "Open in Slack"
    assert html =~ "https://slack.com/archives/C456/p1787832000001000"
    assert html =~ "/actions/episode/#{@episode_one}/resolve"
    assert html =~ "/actions/episode/#{@episode_one}/rate-good"
    assert html =~ "/actions/episode/#{@episode_one}/rate-needs-work"
    refute html =~ "raw-secret-value"
    document = LazyHTML.from_document(html)
    assert LazyHTML.query(document, "a[href^='/actions/']") |> LazyHTML.to_tree() == []

    # Close in the header; Went well and Needs work where the timeline ends.
    assert LazyHTML.query(
             document,
             "form[method='get'][action^='/actions/'] button[type='submit']"
           )
           |> Enum.map(&LazyHTML.text/1) == [
             "Close as no longer needed",
             "Went well",
             "Needs work"
           ]
  end

  # Three long investigations exceeded the gateway timeout loading history to confirm a close.
  test "closing a blocked request can be confirmed without reconstructing its timeline" do
    config = options()

    projection =
      config.projection
      |> Map.put(:episode, fn _, _ -> flunk("closing rebuilt the request timeline") end)
      |> Map.put(:episode_resolvable?, &(&1 == "episode:one"))

    assert {:ok, %{title: "Close this request as no longer needed?"}} =
             Router.question("/actions/episode/#{@episode_one}/resolve", %{
               config
               | projection: projection
             })
  end

  test "episode resolution and rating use exact confirmed local actions" do
    for {action, title, received} <- [
          {"resolve", "Close this request as no longer needed?",
           {:resolved_episode, "episode:one"}},
          {"rate-good", "Did this request go well?", {:rated_episode, "episode:one", :good}},
          {"rate-needs-work", "Does this request need work?",
           {:rated_episode, "episode:one", :needs_work}}
        ] do
      path = "/actions/episode/#{@episode_one}/#{action}"
      confirmation = request(:get, path)
      assert confirmation.status == 200
      assert confirmation.resp_body =~ title
      assert confirmation.resp_body =~ "href=\"/timeline/#{@episode_one}\""
      [_, token] = Regex.run(~r/name="_token" value="([^"]+)"/, confirmation.resp_body)

      accepted = request(:post, path, URI.encode_query(%{"_token" => token}))
      assert accepted.status == 303
      assert get_resp_header(accepted, "location") == ["/timeline/#{@episode_one}"]
      assert_received ^received
    end
  end

  test "closing, rating and discarding are confirmed in words, and say whether they can be undone" do
    # QA 2026-09-25 read "Ryker will cancel the exact blocked or waiting owner"
    # and "the local operator read this exact terminal semantic version" on the
    # pages that ask a person to confirm. A person confirms what they understand.
    for {path, undo} <- [
          {"/actions/episode/#{@episode_one}/resolve", "You can't reopen it"},
          {"/actions/episode/#{@episode_one}/rate-good",
           "You can't change the rating afterwards."},
          {"/actions/episode/#{@episode_one}/rate-needs-work", "you can't change the rating"},
          {"/actions/retention/workspace:unmerged/discard", "This can't be undone."},
          {"/actions/retention/workspace:dirty/discard-changes", "This can't be undone."}
        ] do
      page = request(:get, path)
      assert page.status == 200, path
      document = LazyHTML.from_document(page.resp_body)
      title = document |> LazyHTML.query("h1") |> LazyHTML.text()
      body = document |> LazyHTML.query("section.confirm p") |> LazyHTML.text()

      assert body =~ undo, path

      for word <- ~w(episode owner semantic terminal operator plan exact) do
        refute String.downcase(title <> " " <> body) =~ word, "#{path} says #{word}"
      end
    end
  end

  test "memory mutations require a local two-step confirmation and exact CSRF token" do
    confirm = request(:get, "/actions/memory/one/forget")
    assert confirm.status == 200
    assert confirm.resp_body =~ "Forget checkout-api?"
    assert confirm.resp_body =~ "Ryker stops using this fact and erases what it saved."
    # What learning kept from the same message goes with it, named before it
    # is confirmed (QA re-test, 2026-09-26: Learned kept it after the fact
    # was forgotten).
    assert confirm.resp_body =~
             "Learned only from the same messages, and forgotten with it: Staging account."

    refute confirm.resp_body =~ "redacted"
    assert confirm.resp_body =~ ~s(href="/memory")
    [_, token] = Regex.run(~r/name="_token" value="([^"]+)"/, confirm.resp_body)

    refused =
      request(
        :post,
        "/actions/memory/one/forget",
        URI.encode_query(%{"_token" => "wrong"})
      )

    assert refused.status == 403
    refute_received {:forgot_memory, _ref}

    accepted =
      request(
        :post,
        "/actions/memory/one/forget",
        URI.encode_query(%{"_token" => token})
      )

    assert accepted.status == 303
    assert get_resp_header(accepted, "location") == ["/memory"]
    assert_received {:forgot_memory, "memory:one"}
  end

  test "a learned topic is forgotten after a confirmation that names what goes with it" do
    # QA re-test, 2026-09-26: a learned topic had no way to be forgotten.
    path = "/actions/knowledge/knowledge-checkout/forget"
    confirm = request(:get, path)
    assert confirm.status == 200
    assert confirm.resp_body =~ "Forget Checkout readiness?"

    assert confirm.resp_body =~
             "Ryker stops using this topic, erases what it learned, and never learns from the messages it came from again."

    assert confirm.resp_body =~
             "Learned only from the same messages, and forgotten with it: Deploy timing."

    assert confirm.resp_body =~
             "Also learned from them, and not used until you relearn it from its other messages: Incident timeline."

    assert confirm.resp_body =~ ~s(<a href="/memory/learned">Cancel</a>)
    [_, token] = Regex.run(~r/name="_token" value="([^"]+)"/, confirm.resp_body)

    accepted = request(:post, path, URI.encode_query(%{"_token" => token}))
    assert accepted.status == 303
    assert get_resp_header(accepted, "location") == ["/memory/learned"]
    assert_received {:forgot_knowledge, "knowledge-checkout"}

    # A topic that is gone or already forgotten has nothing to confirm.
    assert request(:get, "/actions/knowledge/knowledge-missing/forget").status == 404
  end

  test "memory reviews support confirmed keep merge forget and an explicit edit form" do
    # Each confirmation says what the action does in plain words; until
    # 2026-09-24 all three read "applies … through the audited memory-review
    # lifecycle".
    for {action, title, effect} <- [
          {"keep", "Keep these facts separate?",
           "keeps checkout-api, payments-api as separate facts"},
          {"merge", "Merge these facts?", "forgets the other copies"},
          {"forget", "Forget checkout-api, payments-api?", "erases what it saved"}
        ] do
      path = "/actions/memory-review/memory-review:one/#{action}"
      confirm = request(:get, path)
      assert confirm.status == 200
      assert confirm.resp_body =~ title
      assert confirm.resp_body =~ effect
      refute confirm.resp_body =~ "lifecycle"
      [_, token] = Regex.run(~r/name="_token" value="([^"]+)"/, confirm.resp_body)
      accepted = request(:post, path, URI.encode_query(%{"_token" => token}))
      assert accepted.status == 303
      assert_received {:memory_review, "memory-review:one", resolved, nil}
      assert Atom.to_string(resolved) == action
    end

    edit_path = "/actions/memory-review/memory-review:two/edit"
    edit = request(:get, edit_path)
    assert edit.status == 200
    assert edit.resp_body =~ "<title>Edit this fact · Ryker</title>"
    assert edit.resp_body =~ "What to remember"
    assert edit.resp_body =~ ~s(href="/memory#review")
    [_, token] = Regex.run(~r/name="_token" value="([^"]+)"/, edit.resp_body)

    accepted =
      request(
        :post,
        edit_path,
        URI.encode_query(%{
          "_token" => token,
          "subject" => "primary_codebase",
          "value" => "ryker-elixir"
        })
      )

    assert accepted.status == 303

    assert_received {:memory_review, "memory-review:two", :edit,
                     %{"subject" => "primary_codebase", "value" => "ryker-elixir"}}

    assert get_resp_header(accepted, "location") == ["/memory#review"]

    # No page offers to dismiss a review, so there is no dismissal to confirm.
    dismiss = "/actions/memory-review/memory-review:one/dismiss"
    assert request(:get, dismiss).status == 404
    assert Router.question(dismiss, options()) == {:error, :not_found}
  end

  # A kind with no return path of its own fell back to /memory, the page that
  # once listed facts, instructions and schedules together. A fact review then
  # landed at the top of Facts, above the reviews it was taken from, and an
  # action no page offers was refused with a way back to Facts.
  test "an action on a fact or a fact review returns to where it was taken from" do
    for {path, action, refusal, back} <- [
          {"/actions/memory/one/forget", :forget_memory,
           fn _ref, _fingerprint -> {:error, :stale} end, "/memory"},
          {"/actions/memory-review/memory-review:one/keep", :resolve_memory_review,
           fn _ref, _action, _replacement, _viewer -> {:error, :stale} end, "/memory#review"},
          {"/actions/memory-review/memory-review:one/merge", :resolve_memory_review,
           fn _ref, _action, _replacement, _viewer -> {:error, :stale} end, "/memory#review"},
          {"/actions/memory-review/memory-review:one/forget", :resolve_memory_review,
           fn _ref, _action, _replacement, _viewer -> {:error, :stale} end, "/memory#review"}
        ] do
      confirmation = request(:get, path)
      assert {path, links(confirmation, "section.confirm a")} == {path, [back]}
      [_, token] = Regex.run(~r/name="_token" value="([^"]+)"/, confirmation.resp_body)
      form = URI.encode_query(%{"_token" => token})

      accepted = request(:post, path, form)
      assert {path, get_resp_header(accepted, "location")} == {path, [back]}

      refused =
        request_with_options(:post, path, form, put_in(options(), [:actions, action], refusal))

      assert {path, refused.status} == {path, 409}
      assert {path, links(refused, ".document-unavailable a")} == {path, [back]}
    end

    edit = "/actions/memory-review/memory-review:two/edit"
    [_, token] = Regex.run(~r/name="_token" value="([^"]+)"/, request(:get, edit).resp_body)

    form =
      URI.encode_query(%{"_token" => token, "subject" => "primary_codebase", "value" => "ryker"})

    assert get_resp_header(request(:post, edit, form), "location") == ["/memory#review"]

    refusing =
      put_in(options(), [:actions, :resolve_memory_review], fn _ref,
                                                               _action,
                                                               _replacement,
                                                               _viewer ->
        {:error, :stale}
      end)

    # A refused correction kept nothing: the page that said why replaced the
    # form. The form comes back with the words as typed and why beside them.
    refused = request_with_options(:post, edit, form, refusing)
    assert refused.status == 409
    document = LazyHTML.from_document(refused.resp_body)

    assert LazyHTML.query(document, "#memory-edit-subject") |> LazyHTML.attribute("value") ==
             ["primary_codebase"]

    assert LazyHTML.query(document, "#memory-edit-value") |> LazyHTML.text() == "ryker"

    assert LazyHTML.query(document, "form.memory-edit #memory-edit-error") |> LazyHTML.text() !=
             ""

    assert links(refused, ".memory-edit-actions a") == ["/memory#review"]
  end

  test "an action no page offers is refused with the way home" do
    refused = request(:post, "/actions/unknown/ref/delete", URI.encode_query(%{"_token" => "x"}))
    assert refused.status == 409
    assert links(refused, ".document-unavailable a") == ["/"]
  end

  test "resuming a learning session's cleanup returns to the Learning page, where it is listed" do
    # Learning worker sessions moved from Working copies to Learning on
    # 2026-09-24; landing on a page that no longer lists the session would
    # hide whether the cleanup resumed.
    options =
      options()
      |> put_in([:projection, :workspace], fn
        "learning:one" ->
          {:ok,
           %{action: :rearm, status: :blocked, execution_kind: :learning, ref: "learning:one"}}

        _other ->
          :not_found
      end)
      |> put_in([:projection, :failure], fn
        "retention", "learning:one" ->
          {:ok,
           %{
             action: :rearm,
             cleanup_phase: :close_pending,
             execution_kind: :learning,
             kind: "retention",
             ref: "learning:one",
             status: :blocked,
             summary: "coop_protocol_error"
           }}

        _kind, _ref ->
          :not_found
      end)

    path = "/actions/retention/learning:one/rearm"
    confirm = request_with_options(:get, path, nil, options)
    assert confirm.status == 200
    assert confirm.resp_body =~ ~s(href="/memory/learning")
    [_, token] = Regex.run(~r/name="_token" value="([^"]+)"/, confirm.resp_body)

    accepted =
      request_with_options(:post, path, URI.encode_query(%{"_token" => token}), options)

    assert accepted.status == 303
    assert get_resp_header(accepted, "location") == ["/memory/learning"]
    assert_received {:rearmed_retention, "learning:one"}
  end

  # Confirming an old screen must never silence a different failure.
  test "leaving a failure only confirms the displayed cause" do
    path = "/actions/delivery/one/leave"
    confirm = request(:get, path)
    assert confirm.status == 200
    [_, token] = Regex.run(~r/name="_token" value="([^"]+)"/, confirm.resp_body)
    form = URI.encode_query(%{"_token" => token})

    options = options()
    read = options.projection.failure

    changed =
      put_in(options.projection.failure, fn kind, ref ->
        {:ok, row} = read.(kind, ref)
        {:ok, %{row | summary: "other_reason"}}
      end)

    assert request_with_options(:post, path, form, changed).status == 409
    refute_received {:left_failure, _, _}
    assert request(:post, path, form).status == 303
    assert_received {:left_failure, "delivery", "delivery:one"}
  end

  test "a blocked delivery can be rearmed only from its exact confirmed intent" do
    confirm = request(:get, "/actions/delivery/one/rearm")
    assert confirm.status == 200
    assert confirm.resp_body =~ "Post this reply again?"
    assert confirm.resp_body =~ "href=\"/failures\""
    document = LazyHTML.from_document(confirm.resp_body)
    assert LazyHTML.query(document, "h2") |> LazyHTML.to_tree() == []
    assert LazyHTML.query(document, "a.button") |> LazyHTML.to_tree() == []

    assert LazyHTML.query(document, "button.ui-button[type='submit']") |> LazyHTML.text() ==
             "Confirm"

    refute_received {:rearmed_delivery, "delivery:one"}
    [_, token] = Regex.run(~r/name="_token" value="([^"]+)"/, confirm.resp_body)

    accepted =
      request(
        :post,
        "/actions/delivery/one/rearm",
        URI.encode_query(%{"_token" => token})
      )

    assert accepted.status == 303
    assert get_resp_header(accepted, "location") == ["/failures"]
    assert_received {:rearmed_delivery, "delivery:one"}

    stale = request(:get, "/actions/delivery/stale/rearm")
    assert stale.status == 404

    # The address that carried the reference's prefix is gone, not an alias.
    assert request(:get, "/actions/delivery/delivery:one/rearm").status == 404
  end

  test "a completed-result confirmation cannot authorize a different stopped turn" do
    # An old recovery tab must never turn a save-only action into fresh model work.
    path = "/actions/work/#{@episode_blocked}/retry"
    initial = options()
    {:ok, row} = initial.projection.failure.("work", "episode:blocked")

    recovery = %{
      kind: :completion,
      fingerprint: String.duplicate("a", 64),
      retry_effect: "Save only"
    }

    initial =
      put_in(initial, [:projection, :failure], fn "work", _ref ->
        {:ok, Map.put(row, :work_recovery, recovery)}
      end)

    confirmation = request_with_options(:get, path, nil, initial)
    assert confirmation.status == 200
    [_, token] = Regex.run(~r/name="_token" value="([^"]+)"/, confirmation.resp_body)
    changed = %{recovery | kind: :execution, fingerprint: String.duplicate("b", 64)}

    current =
      put_in(initial, [:projection, :failure], fn "work", _ref ->
        {:ok, Map.put(row, :work_recovery, changed)}
      end)

    response = request_with_options(:post, path, URI.encode_query(%{"_token" => token}), current)
    assert response.status == 409
    assert response.resp_body =~ "changed after you opened the page"
    refute_received {:retried_work, _}
  end

  test "a retry opened from a request's page returns there, on Cancel and after confirming" do
    # QA re-test, 2026-09-26: Cancel on "Run this task again?" led to
    # Failures even when the person had opened it from the request's
    # timeline, dropping them on a list they never came from.
    path = "/actions/work/#{@episode_blocked}/retry"

    for back <- [
          "/timeline/#{@episode_blocked}",
          "/conversations/c-1"
        ] do
      query = "?" <> Paths.encode_query(%{"back" => back})
      confirmation = request(:get, path <> query)
      assert confirmation.status == 200
      assert confirmation.resp_body =~ ~s(<a href="#{back}">Cancel</a>)
      [_, token] = Regex.run(~r/name="_token" value="([^"]+)"/, confirmation.resp_body)
      [_, action] = Regex.run(~r/<form[^>]* action="([^"]+)"/, confirmation.resp_body)
      assert action == path <> query

      confirmed = request(:post, action, URI.encode_query(%{"_token" => token}))
      assert confirmed.status == 303
      assert get_resp_header(confirmed, "location") == [back]
    end

    # Opened from Failures it returns to Failures, and a page elsewhere is
    # never a place to return to.
    for back <- [
          nil,
          "https://example.com/",
          "//example.com/x",
          "/settings",
          "/timeline/a/../b",
          "/timeline/.."
        ] do
      query = if back, do: "?" <> URI.encode_query(%{"back" => back}), else: ""
      assert request(:get, path <> query).resp_body =~ ~s(<a href="/failures">Cancel</a>)
    end
  end

  test "a resumable blocked task says where its saved work is going" do
    # The confirmation is the last thing an operator reads before pressing, so
    # it has to name the resume rather than a fresh retry that would restart
    # from the repository with the saved working copy left behind.
    path = "/actions/work/#{@episode_blocked}/retry"
    initial = options()
    {:ok, row} = initial.projection.failure.("work", "episode:blocked")

    recovery = %{
      fingerprint: String.duplicate("a", 64),
      kind: :execution,
      resume: %{byte_size: 4_096, checkpoint_ref: "checkpoint:one", repository_ref: "ryker"},
      retry_effect: "Restores the saved working copy of ryker (4096 bytes)."
    }

    resumable =
      put_in(initial, [:projection, :failure], fn "work", _ref ->
        {:ok, Map.put(row, :work_recovery, recovery)}
      end)

    confirmation = request_with_options(:get, path, nil, resumable)
    assert confirmation.status == 200
    assert confirmation.resp_body =~ "Continue this task on another worker?"
    assert confirmation.resp_body =~ "Restores the saved working copy of ryker"

    plain =
      put_in(initial, [:projection, :failure], fn "work", _ref ->
        {:ok, Map.put(row, :work_recovery, %{recovery | resume: nil})}
      end)

    assert request_with_options(:get, path, nil, plain).resp_body =~ "Run this task again?"
  end

  test "each recoverable blocked custody has a typed confirmed action" do
    for {kind, ref, action, title, received} <- [
          {"admission", "ingress-input:" <> @admission, "rearm", "Read this message again?",
           {:rearmed_admission, "ingress-input:" <> @admission}},
          {"work", "episode:blocked", "retry", "Run this task again?",
           {:retried_work, "episode:blocked"}},
          {"emisar", "approval:one", "rearm", "Start watching this approval again?",
           {:rearmed_emisar, "approval:one"}},
          {"slack_interaction", "interaction:one", "rearm", "Update this Slack message again?",
           {:rearmed_slack_interaction, "interaction:one"}},
          {"slack_incident", "incident-room:one", "rearm",
           "Continue setting up this incident room?",
           {:rearmed_slack_incident, "incident-room:one"}},
          {"slack_task_card", "task-card:one", "rearm", "Update this task's card again?",
           {:rearmed_slack_task_card, "task-card:one"}},
          {"slack_thread_status", "0d0c5c7e-1c3d-4a4a-9a8f-2d0d0a1b2c3d", "rearm",
           "Write this thread status again?",
           {:rearmed_slack_thread_status, "0d0c5c7e-1c3d-4a4a-9a8f-2d0d0a1b2c3d"}}
        ] do
      # A request's work is addressed by the request's id, everything else by its own reference.
      path = Paths.action(kind, if(kind == "work", do: @episode_blocked, else: ref), action)

      confirmation = request(:get, path)
      assert confirmation.status == 200
      assert confirmation.resp_body =~ IO.iodata_to_binary(Plug.HTML.html_escape(title))
      [_, token] = Regex.run(~r/name="_token" value="([^"]+)"/, confirmation.resp_body)

      accepted = request(:post, path, URI.encode_query(%{"_token" => token}))
      assert accepted.status == 303
      assert get_resp_header(accepted, "location") == ["/failures"]
      assert_received ^received
    end
  end

  # Andrew pressed nothing on 2026-09-24 because nothing told him what
  # "Resume cleanup" did or whether it would work. The confirmation is the
  # last thing read before pressing, so it says both, in the words the
  # Failures page and the failure's own page use.
  test "a confirmation says what the step does and whether it should work, in the page's words" do
    {:ok, rows} = options().projection.failures.(%{})

    for %{action: action} = row <- rows, action in [:rearm, :retry] do
      explanation = FailureExplanation.explain(row)

      retry =
        Enum.find(
          explanation.options,
          &(is_binary(&1[:path]) and String.starts_with?(&1.path, "/actions/#{row.kind}/") and
              String.ends_with?(&1.path, "/#{action}"))
        )

      confirmation = request(:get, retry.path)
      assert confirmation.status == 200, retry.path

      body =
        confirmation.resp_body
        |> LazyHTML.from_document()
        |> LazyHTML.query("section.confirm p")
        |> LazyHTML.text()

      assert body =~ retry.effect, row.kind
      assert body =~ retry.note, row.kind
    end
  end

  # A routing session's cleanup was listed on Failures with a button whose
  # confirmation read the Working copies projection, which never lists
  # routing or chat sessions: the button answered "Not found". Those cleanups
  # return to Failures, the one page that lists them.
  test "a cleanup the Failures page offers can be confirmed even when no other page lists it" do
    unlisted = %{
      action: :rearm,
      cleanup_phase: :close_pending,
      kind: "retention",
      status: :blocked,
      summary: "coop_protocol_error"
    }

    options =
      options()
      |> put_in([:projection, :failure], fn
        "retention", "admission:one" ->
          {:ok, Map.merge(unlisted, %{ref: "admission:one", execution_kind: :admission})}

        "retention", "chat:one" ->
          {:ok,
           Map.merge(unlisted, %{ref: "chat:one", execution_kind: :work, source: "no repository"})}

        _kind, _ref ->
          :not_found
      end)
      |> put_in([:projection, :workspace], fn
        "chat:one" ->
          {:ok, %{action: :rearm, execution_kind: :work, repository: nil, status: :blocked}}

        _ref ->
          :not_found
      end)

    for ref <- ["admission:one", "chat:one"] do
      path = "/actions/retention/#{ref}/rearm"
      confirmation = request_with_options(:get, path, nil, options)
      assert confirmation.status == 200, ref
      assert confirmation.resp_body =~ ~s(href="/failures"), ref
      [_, token] = Regex.run(~r/name="_token" value="([^"]+)"/, confirmation.resp_body)

      accepted =
        request_with_options(:post, path, URI.encode_query(%{"_token" => token}), options)

      assert accepted.status == 303
      assert get_resp_header(accepted, "location") == ["/failures"]
      assert_received {:rearmed_retention, ^ref}
    end
  end

  test "retention recovery is confirmed from the exact current working copy state" do
    rearm = request(:get, "/actions/retention/workspace:blocked/rearm")
    assert rearm.status == 200
    assert rearm.resp_body =~ "Try cleaning up this working copy again?"
    assert rearm.resp_body =~ "for this working copy only"
    [_, rearm_token] = Regex.run(~r/name="_token" value="([^"]+)"/, rearm.resp_body)

    accepted_rearm =
      request(
        :post,
        "/actions/retention/workspace:blocked/rearm",
        URI.encode_query(%{"_token" => rearm_token})
      )

    assert accepted_rearm.status == 303
    assert get_resp_header(accepted_rearm, "location") == ["/working-copies"]
    assert_received {:rearmed_retention, "workspace:blocked"}

    changes = request(:get, "/actions/retention/workspace:dirty/discard-changes")
    assert changes.status == 200
    assert changes.resp_body =~ "Delete this working copy and its uncommitted changes?"

    discard = request(:get, "/actions/retention/workspace:unmerged/discard")
    assert discard.status == 200
    assert discard.resp_body =~ "Delete this working copy and its unmerged commits?"
    assert discard.resp_body =~ "keeps it if it has uncommitted changes"
    [_, discard_token] = Regex.run(~r/name="_token" value="([^"]+)"/, discard.resp_body)

    accepted_discard =
      request(
        :post,
        "/actions/retention/workspace:unmerged/discard",
        URI.encode_query(%{"_token" => discard_token})
      )

    assert accepted_discard.status == 303
    assert_received {:discarded_retention, "workspace:unmerged"}

    assert request(:get, "/actions/retention/workspace:dirty/discard").status == 404
  end

  test "rejects DNS-rebinding hosts and non-loopback peers before routing anything" do
    assert request(:get, "/", "evil.example", {127, 0, 0, 1}).status == 421
    assert request(:get, "/", "localhost", {10, 0, 0, 2}).status == 403
    assert request(:get, "/healthz", "localhost", {10, 0, 0, 1}).status == 403
    assert request(:get, "/healthz?probe=1", "example.com", {127, 0, 0, 1}).status == 421
    assert request(:get, "/healthz", "::1", {0, 0, 0, 0, 0, 0, 0, 1}).status == 200
  end

  test "serves no assets of its own and names missing routes" do
    # Stylesheets and scripts come from the /assets allowlist alone; the
    # router's own /static copies went with the static pages that linked them.
    for path <- ["/static/app.css", "/static/lab.js", "/missing"] do
      assert request(:get, path).status == 404, path
    end
  end

  test "serves payload-free health readiness and Prometheus metrics on loopback" do
    health = request(:get, "/healthz")
    assert health.status == 200
    assert health.resp_body == "ok\n"

    ready = request(:get, "/readyz")
    assert ready.status == 200
    assert ready.resp_body == "ready\n"

    metrics = request(:get, "/metrics")
    assert metrics.status == 200
    assert get_resp_header(metrics, "content-type") |> hd() =~ "text/plain"
    assert metrics.resp_body =~ "ryker_queue_claimable"
    refute metrics.resp_body =~ "raw-secret"

    unavailable =
      options()
      |> put_in([:observability, :ready], fn -> {:error, :stalled} end)
      |> then(&request_with_options(:get, "/readyz", nil, &1))

    assert unavailable.status == 503
    assert unavailable.resp_body == "not ready: readiness check failed\n"

    # From 2026-09-13 to 2026-09-18 production answered a bare "not ready"
    # for four and a half days while its only Coop worker was gone; the words
    # that said why were in the readiness map and never left the process. The
    # body names the fixed reasons, never an identifier, a message or a term.
    fleet_down =
      options()
      |> put_in([:observability, :ready], fn ->
        {:error,
         %{
           fleet_issues: [:no_eligible_workers, :no_session_capacity],
           missing_runtimes: [:slack],
           settings: %{failure: nil, unconfigured: []},
           stale_progress_lanes: [:retention],
           stalled_active_leases: [],
           stalled_queues: [:work]
         }}
      end)
      |> then(&request_with_options(:get, "/readyz", nil, &1))

    assert fleet_down.status == 503

    assert fleet_down.resp_body ==
             "not ready: runtime not running: slack; no_eligible_workers; no_session_capacity; " <>
               "lane not cycling: retention; queue not draining: work\n"

    health_unavailable =
      options()
      |> put_in([:observability, :health], fn -> {:error, :database_unavailable} end)
      |> then(&request_with_options(:get, "/healthz", nil, &1))

    assert health_unavailable.status == 503
    assert health_unavailable.resp_body == "unavailable\n"

    metrics_unavailable =
      options()
      |> put_in([:observability, :metrics], fn -> {:error, :database_unavailable} end)
      |> then(&request_with_options(:get, "/metrics", nil, &1))

    assert metrics_unavailable.status == 503
    assert metrics_unavailable.resp_body == "metrics unavailable\n"

    assert request(:get, "/metrics", "evil.example", {127, 0, 0, 1}).status == 421
  end

  test "the removed audit page cannot be opened through HTTP or as a live page" do
    assert request(:get, "/audit").status == 404
    assert Pages.page(["audit"], %{}, options()).status == 404
  end

  test "the superseded incidents routes are removed without redirects" do
    for path <- ["/incidents", "/incidents/incident%3Aone"] do
      removed = request(:get, path)
      assert removed.status == 404
      assert get_resp_header(removed, "location") == []
    end
  end

  test "superseded decisions and calibration pages are removed without redirects" do
    for path <- ["/decisions", "/calibration"] do
      conn = request(:get, path)
      assert conn.status == 404
      assert get_resp_header(conn, "location") == []
    end
  end

  test "behavior and schedule changes require their own current typed confirmation" do
    # A schedule change returns to the schedule it changed, so the new state
    # and the run it started are the next thing on screen; a deleted schedule
    # returns to the list, because its page offers nothing more to do.
    for {kind, ref, action, expected, return_path} <- [
          {"behavior", "behavior:one", "disabled", {:behavior_status, :disabled}, "/rules/one"},
          {"behavior", "behavior:one", "deleted", {:behavior_status, :deleted}, "/rules/one"},
          {"schedule", "schedule:one", "paused", {:schedule_status, :paused}, "/schedules/one"},
          {"schedule", "schedule:one", "active", {:schedule_status, :active}, "/schedules/one"},
          {"schedule", "schedule:one", "deleted", {:schedule_status, :deleted}, "/schedules"},
          {"schedule", "schedule:one", "run-now", :schedule_run_now, "/schedules/one"}
        ] do
      path = Paths.action(kind, ref, action)
      confirmation = request(:get, path)
      assert confirmation.status == 200
      [_, token] = Regex.run(~r/name="_token" value="([^"]+)"/, confirmation.resp_body)

      accepted = request(:post, path, URI.encode_query(%{"_token" => token}))
      assert accepted.status == 303
      assert get_resp_header(accepted, "location") == [return_path]
      assert_received {^expected, ^ref}
    end

    assert request(:get, "/actions/behavior/missing/active").status == 404
    assert request(:get, "/actions/schedule/missing/paused").status == 404
    assert request(:get, "/actions/unknown/ref/delete").status == 404
  end

  # Manual testing, 2026-09-26: every refused confirmed action ended on a bare
  # text page reading "Action is no longer available", with no reason and no
  # way back, even for a schedule whose previous run was still going.
  test "a refused action says why in words and offers the way back" do
    path = "/actions/schedule/one/run-now"
    confirmation = request(:get, path)
    [_, token] = Regex.run(~r/name="_token" value="([^"]+)"/, confirmation.resp_body)

    for {reason, words} <- [
          {:schedule_occurrence_active, "A run of this schedule is still going."},
          {:schedule_policy_unavailable, "no worker is set up to run it"},
          {:unexpected, "The page may be out of date"}
        ] do
      options =
        put_in(options(), [:actions, :run_schedule], fn _ref, _revision, _viewer ->
          {:error, reason}
        end)

      refused =
        request_with_options(:post, path, URI.encode_query(%{"_token" => token}), options)

      assert refused.status == 409
      assert refused.resp_body =~ words
      assert refused.resp_body =~ ~s(href="/schedules/one")
      refute refused.resp_body =~ "Action is no longer available"
    end
  end

  # A confirmation is bound to the revision it was asked about. Once the schedule changed, the old
  # token no longer matched and the person got a bare "Invalid confirmation token" 403, never the
  # worded page saying what happened (2026-10-04 review).
  test "confirming something that changed since the page opened says it changed" do
    path = "/actions/schedule/one/run-now"
    confirmation = request(:get, path)
    [_, token] = Regex.run(~r/name="_token" value="([^"]+)"/, confirmation.resp_body)

    {:ok, detail} = options().projection.schedule.("schedule:one")
    changed = %{detail | schedule: %{detail.schedule | revision: detail.schedule.revision + 1}}
    options = put_in(options(), [:projection, :schedule], fn _ref -> {:ok, changed} end)

    stale = request_with_options(:post, path, URI.encode_query(%{"_token" => token}), options)
    assert stale.status == 409
    assert stale.resp_body =~ "changed after you opened the page"
    assert stale.resp_body =~ ~s(href="/schedules/one")
    refute_received {:schedule_run_now, _ref}

    forged =
      request_with_options(:post, path, URI.encode_query(%{"_token" => "x" <> token}), options)

    assert forged.status == 403
  end

  test "a schedule confirmation says what the change will do, never the raw lifecycle action" do
    # Until 2026-09-24 Pause asked "Change Daily health?" over "The schedule
    # lifecycle will change to paused.": the action's own enum, and nothing
    # about what would stop, what would keep running, or what stays kept.
    for {action, title, effect} <- [
          {"paused", "Pause Daily health?", "Ryker stops starting new runs until you resume it."},
          {"active", "Resume Daily health?", "Ryker runs it again on its regular schedule."},
          {"deleted", "Delete Daily health?", "Its past runs stay listed."},
          {"run-now", "Run Daily health now?", "The regular schedule does not change."}
        ] do
      body = request(:get, "/actions/schedule/one/#{action}").resp_body
      document = LazyHTML.from_document(body)

      assert LazyHTML.query(document, "main h1") |> LazyHTML.text() == title
      assert LazyHTML.query(document, "section.confirm p") |> LazyHTML.text() =~ effect
      refute body =~ "lifecycle"
      refute body =~ "change to #{action}"
    end
  end

  test "a lifecycle action against a stale, foreign or unknown target is refused before it runs" do
    # Delete moved behind an overflow control on 2026-09-13. A control that
    # is harder to see is easier to leave open across a refresh, so the
    # confirmation it opens must still be bound to the exact row and state:
    # a rule deleted meanwhile answers 404 to its own confirmation and 409 to
    # a stale POST, a token minted for another row or another action is 403,
    # and none of these reach set_behavior_status.
    options = options()

    options = %{
      options
      | projection:
          Map.put(options.projection, :behavior, fn
            "behavior:one" ->
              {:ok,
               %{
                 kind: :standing_assignment,
                 ref: "behavior:one",
                 revision: 1,
                 status: "active",
                 payload: %{"title" => "Triage deployment alerts"}
               }}

            "behavior:gone" ->
              {:ok,
               %{
                 kind: :standing_assignment,
                 ref: "behavior:gone",
                 status: "deleted",
                 payload: %{"title" => "Retired rule"}
               }}

            _ ->
              :not_found
          end)
    }

    live = "/actions/behavior/one/disabled"
    confirmation = request_with_options(:get, live, nil, options)
    assert confirmation.status == 200
    [_, token] = Regex.run(~r/name="_token" value="([^"]+)"/, confirmation.resp_body)

    # The row was deleted after the menu was opened: no confirmation, no action.
    for action <- ["active", "disabled", "deleted"] do
      stale = "/actions/behavior/gone/#{action}"
      assert request_with_options(:get, stale, nil, options).status == 404

      rejected =
        request_with_options(:post, stale, URI.encode_query(%{"_token" => token}), options)

      assert rejected.status == 409
    end

    # A token for Pause cannot delete, and a token for one row cannot touch another.
    crossed = "/actions/behavior/one/deleted"

    assert request_with_options(:post, crossed, URI.encode_query(%{"_token" => token}), options).status ==
             403

    foreign =
      CSRF.token(@secret, "behavior:disabled", "behavior:two")

    assert request_with_options(:post, live, URI.encode_query(%{"_token" => foreign}), options).status ==
             403

    assert request_with_options(:get, "/actions/behavior/one/expired", nil, options).status ==
             404

    refute_received {{:behavior_status, _}, _}

    accepted = request_with_options(:post, live, URI.encode_query(%{"_token" => token}), options)
    assert accepted.status == 303
    assert_received {{:behavior_status, :disabled}, "behavior:one"}
  end

  test "a confirmed change to a saved preference or guidance returns to the list it is on" do
    # /preferences and /guidance were removed on 2026-09-24, when both moved
    # under "Saved from conversations" on /instructions. A return path still
    # aimed at the old pages would land every Pause, Resume and Delete, and
    # every Cancel, on a page that no longer exists.
    for {kind, name} <- [
          {:preference, "Pause Reply length: Concise?"},
          {:guidance, "Pause Review style?"}
        ] do
      options = options()

      options = %{
        options
        | projection:
            Map.put(options.projection, :behavior, fn
              "behavior:saved" ->
                {:ok,
                 %{
                   kind: kind,
                   ref: "behavior:saved",
                   revision: 1,
                   status: "active",
                   payload: %{
                     "key" => "response_detail",
                     "value" => "concise",
                     "subject" => "Review style"
                   }
                 }}

              _ ->
                :not_found
            end)
      }

      path = "/actions/behavior/saved/disabled"
      confirmation = request_with_options(:get, path, nil, options)
      assert confirmation.status == 200
      assert confirmation.resp_body =~ name
      assert confirmation.resp_body =~ ~s(href="/instructions#saved")
      [_, token] = Regex.run(~r/name="_token" value="([^"]+)"/, confirmation.resp_body)

      accepted =
        request_with_options(:post, path, URI.encode_query(%{"_token" => token}), options)

      assert accepted.status == 303
      assert get_resp_header(accepted, "location") == ["/instructions#saved"]
      assert_received {{:behavior_status, :disabled}, "behavior:saved"}
    end
  end

  test "a schedule's page offers run, pause or resume, and delete only while it can still change" do
    # Moving schedules to their own page must not remove the only run, pause,
    # resume and delete controls from the console. Run now and Pause or
    # Resume sit opposite the title; Delete is the page's last card, as
    # removing is on every item's page; history that can no longer change
    # offers none.
    {:ok, detail} = options().projection.schedule.("schedule:one")

    for {status, label, action} <- [{:active, "Pause", "paused"}, {:paused, "Resume", "active"}] do
      page = schedule_page(detail, status)
      actions = LazyHTML.from_fragment(page.action)

      assert actions
             |> LazyHTML.query("form[action='/actions/schedule/one/#{action}'] button")
             |> LazyHTML.text() == label

      assert actions
             |> LazyHTML.query("form[action='/actions/schedule/one/run-now'] button")
             |> LazyHTML.text() == "Run now"

      refute page.action =~ "/deleted"

      assert page.body
             |> IO.iodata_to_binary()
             |> LazyHTML.from_fragment()
             |> LazyHTML.query(
               "#delete-schedule form[action='/actions/schedule/one/deleted'] button.danger"
             )
             |> LazyHTML.text() == "Delete schedule"
    end

    completed = schedule_page(detail, :completed)
    assert completed.action =~ "/actions/schedule/one/run-now"
    refute completed.action =~ "/deleted"
    refute IO.iodata_to_binary(completed.body) =~ "/deleted"

    for status <- [:deleted, :expired] do
      page = schedule_page(detail, status)
      refute Map.has_key?(page, :action)
      refute page.body =~ "/actions/schedule/"
    end
  end

  defp schedule_page(detail, status) do
    snapshot = %{detail | schedule: %{detail.schedule | status: status}}
    options = put_in(options(), [:projection, :schedule], fn _ref -> {:ok, snapshot} end)
    Pages.page(["schedules", "one"], %{}, options)
  end

  test "malformed, stale, and unsupported mutations fail closed" do
    confirmation = request(:get, "/actions/memory/one/forget")
    [_, token] = Regex.run(~r/name="_token" value="([^"]+)"/, confirmation.resp_body)

    missing_content_type =
      conn(:post, "/actions/memory/one/forget", URI.encode_query(%{"_token" => token}))
      |> Map.put(:host, "localhost")
      |> Map.put(:remote_ip, {127, 0, 0, 1})
      |> then(&Router.call(&1, Router.init(options())))

    assert missing_content_type.status == 400

    extra_form =
      request(
        :post,
        "/actions/memory/one/forget",
        URI.encode_query(%{"_token" => token, "extra" => "no"})
      )

    assert extra_form.status == 400

    too_large = String.duplicate("x", 4_097)
    assert request(:post, "/actions/memory/one/forget", too_large).status == 400

    unavailable =
      options()
      |> put_in([:actions, :forget_memory], fn _ref, _fingerprint -> {:error, :stale} end)
      |> then(fn opts ->
        request_with_options(
          :post,
          "/actions/memory/one/forget",
          URI.encode_query(%{"_token" => token}),
          opts
        )
      end)

    assert unavailable.status == 409
    assert request(:put, "/").status == 405
    assert request(:put, "/healthz").status == 405
  end

  # A form body the query parser cannot read raised, and the person got a 500 where every other
  # broken form gets a 400 (2026-10-04 review).
  test "a form body the parser cannot read is a bad request, never a crash" do
    for {path, body} <- [
          {"/actions/memory/one/forget", "_token=%E0%A4%A"},
          {"/actions/memory/one/forget", "_token[a]=1&_token[b]=%ZZ"},
          {"/actions/learning/#{Ecto.UUID.generate()}/retry", "_token=%E0%A4%A&budget_version=1"}
        ] do
      assert request(:post, path, body).status == 400, "#{path} with #{body}"
    end
  end

  test "native pages have no parallel static routes or secondary bodies" do
    for path <- [
          "/activity",
          "/timeline/#{@episode_one}",
          "/timeline/#{@episode_one}/model-calls"
        ] do
      response = request(:get, path)
      assert response.status == 404
      assert get_resp_header(response, "location") == []
      assert Pages.page(String.split(path, "/", trim: true), %{}, options()).status == 404
    end
  end

  test "the HTTP router serves nothing the live router already answers" do
    # Until 2026-09-13 the HTTP router kept a full static GET clause for every
    # secondary page, each unreachable in production because the live route
    # matched first, and each still tested as if it were the page. With every
    # projection here answering, a surviving clause would answer 200; the
    # fallback answers the one not-found body. The reverse holds too: every
    # GET contract the HTTP router keeps is forwarded to it, not shadowed.
    live_paths =
      for %{plug: Phoenix.LiveView.Plug, verb: :get, path: path} <-
            Phoenix.Router.routes(Ryker.ControlPlane.WebRouter),
          do: path

    assert length(live_paths) > 20

    for path <- live_paths do
      sample =
        path
        |> String.split("/", trim: true)
        |> Enum.map_join("/", &sample_segment/1)

      response = request(:get, "/" <> sample)
      assert response.status == 404, "#{path} is answered by both routers (/#{sample})"
      assert response.resp_body =~ "This page does not exist"
    end

    for path <- [
          "/healthz",
          "/readyz",
          "/metrics",
          "/conversations/018f3ef7-1f62-7ee0-a83c-0c12f21d83e6/records/record:task_offer:confirmed/timeline",
          "/conversations/018f3ef7-1f62-7ee0-a83c-0c12f21d83e6/turns/018f3ef7-1f62-7ee0-a83c-0c12f21d83e9/artifacts/artifact_chart",
          "/actions/memory/one/forget",
          "/actions/memory-review/memory-review:two/edit"
        ] do
      assert request(:get, path).status == 200, path

      assert %{plug: Ryker.ControlPlane.HttpPlug} =
               Phoenix.Router.route_info(Ryker.ControlPlane.WebRouter, "GET", path, "localhost"),
             "#{path} is not forwarded to the HTTP router"
    end
  end

  defp sample_segment(":id"), do: "018f3ef7-1f62-7ee0-a83c-0c12f21d83e6"
  defp sample_segment(":ref"), do: "episode:one"
  defp sample_segment(":slug"), do: "incident-one"
  defp sample_segment(":workspace"), do: "T123"
  defp sample_segment(":channel"), do: "C456"
  defp sample_segment(":kind"), do: "delivery"
  defp sample_segment(":item"), do: "item-one"
  defp sample_segment(":" <> name), do: flunk("no sample value for :#{name}")
  defp sample_segment(segment), do: segment

  test "usage rendering distinguishes missing prices measurements and destination ownership" do
    snapshot = %{
      channels: [
        %{
          attempts: 2,
          conversation_ref: "channel/with spaces",
          cost_usd: Decimal.new("0.25"),
          costed: 1,
          measured: 1,
          tokens: 1_000,
          transport: "github"
        }
      ],
      days: [%{attempts: 2, date: ~D[2026-08-29], measured: 1, tokens: 1_000}],
      repositories: [
        %{
          attempts: 1,
          cost_usd: Decimal.new("0"),
          costed: 0,
          measured: 0,
          repository_ref: nil,
          tokens: 0
        },
        %{
          attempts: 1,
          cost_usd: Decimal.new("0.25"),
          costed: 1,
          measured: 1,
          repository_ref: "ryker",
          tokens: 1_000
        }
      ],
      targets: [
        %{
          attempts: 1,
          cost_usd: Decimal.new("0.25"),
          costed: 1,
          effort: "high",
          measured: 1,
          model: "opus",
          provider: "claude",
          target: "claude:opus/high@work",
          tokens: 1_000
        },
        %{
          attempts: 1,
          cost_usd: Decimal.new("0"),
          costed: 0,
          effort: nil,
          measured: 0,
          model: nil,
          provider: nil,
          target: nil,
          tokens: 0
        }
      ],
      totals: %{
        attempts: 2,
        average_host_ms: nil,
        average_provider_ms: 5_000,
        average_queued_ms: 1_000,
        cache_hit_rate: nil,
        cached_input_tokens: 0,
        cost_usd: Decimal.new("0.25"),
        costed: 1,
        input_tokens: 800,
        measurement_errors: 1,
        output_tokens: 200,
        reasoning_tokens: 0,
        timed: 1,
        usage_measured: 1
      },
      window: "24h"
    }

    html = snapshot |> UsagePage.render() |> IO.iodata_to_binary()
    assert html =~ "github:channel/with spaces"
    assert html =~ "opus/high"
    assert html =~ "No repository"
    assert html =~ "Not measured"
    refute html =~ "no token report"
    assert html =~ "$0.25"
    assert html =~ "Daily measured token trend"
    # Hover-only SVG titles left the shipped chart as unexplained green bars.
    assert html =~ "data-date=\"2026-08-29\""
    assert html =~ "aria-label=\"29 Aug: 1,000 tokens\""
    assert html =~ "<strong>1,000</strong>"

    # Changing the date previously silently reset a shadow audit to live traffic.
    shadow = snapshot |> Map.put(:mode, "shadow") |> UsagePage.render() |> IO.iodata_to_binary()
    assert shadow =~ "mode=shadow&amp;window=7d"
    refute shadow =~ "<h2>Measurement coverage"
    assert shadow =~ "Where the time went"
    refute shadow =~ "Token pricing"
    refute shadow =~ "Rates used for estimates"
    refute shadow =~ "Evaluation runs: replies and reactions are suppressed."
    # Scope defines every total, so it belongs above the figures, not inside
    # a footnote below two panels (and below both panels on narrow screens).
    {scope_at, _} = :binary.match(shadow, "Execution scope")
    {metrics_at, _} = :binary.match(shadow, "class=\"usage-summary\"")
    assert scope_at < metrics_at

    assert [] |> FailuresPage.list() |> IO.iodata_to_binary() =~ "Nothing needs you"

    assert WorkingCopiesPage.html(%{
             copies: %{
               current: %{key: "page", items: [], total: 0, page: 1, pages: 1},
               removed: %{key: "page", items: [], total: 0, page: 1, pages: 1}
             },
             storage: %{budget: %{}, preview: [], workers: []},
             now: nil
           }) =~ "No working copies right now"

    assert HTML.not_found("Unknown") |> IO.iodata_to_binary() =~ "This unknown does not exist"
  end

  defp request(method, path, body \\ nil) do
    request(method, path, body, "localhost", {127, 0, 0, 1})
  end

  defp request(method, path, host, remote_ip) when is_binary(host) and is_tuple(remote_ip) do
    request(method, path, nil, host, remote_ip)
  end

  defp request(method, path, body, host, remote_ip) do
    request_with_options(method, path, body, options(), host, remote_ip)
  end

  defp request_with_options(
         method,
         path,
         body,
         options,
         host \\ "localhost",
         remote_ip \\ {127, 0, 0, 1}
       ) do
    conn =
      method
      |> conn(path, body || "")
      |> Map.put(:host, host)
      |> Map.put(:remote_ip, remote_ip)

    conn =
      if method == :post,
        do: put_req_header(conn, "content-type", "application/x-www-form-urlencoded"),
        else: conn

    Router.call(conn, Router.init(options))
  end

  defp options, do: ControlPlaneOptions.options(self())

  defp links(response, selector) do
    response.resp_body
    |> LazyHTML.from_document()
    |> LazyHTML.query(selector)
    |> LazyHTML.attribute("href")
  end

  defp routing_examples(export) do
    options = options()
    %{options | projection: Map.put(options.projection, :routing_examples, export)}
  end

  # The live conversation page as the shell renders it: the snapshot decorated
  # with the exact edit, reaction and record controls the HTTP router accepts.
  defp conversation_html(conversation_id, options \\ options()) do
    {:ok, snapshot, token} = LabControls.snapshot(conversation_id, options)

    render_component(&LabPage.render/1,
      snapshot: snapshot,
      token: token,
      items: options.projection.lab_index.(),
      messages: Enum.map(snapshot.messages, &{"lab-message-#{&1.ref}", &1}),
      history: %{before: nil, exhausted: true, failed: false, page_size: 50},
      announcement: "",
      now: ~U[2026-08-28 12:30:00Z]
    )
  end

  defp multipart_request(path, token, message, filename, media_type, data) do
    multipart_request_with_options(path, token, message, filename, media_type, data, options())
  end

  defp multipart_request_with_options(path, token, message, filename, media_type, data, options) do
    boundary = "ryker-lab-boundary"

    body =
      IO.iodata_to_binary([
        multipart_field(boundary, "_token", token),
        multipart_field(boundary, "message", message),
        "--#{boundary}\r\n",
        "content-disposition: form-data; name=\"attachments[]\"; filename=\"#{filename}\"\r\n",
        "content-type: #{media_type}\r\n\r\n",
        data,
        "\r\n--#{boundary}--\r\n"
      ])

    :post
    |> conn(path, body)
    |> put_req_header("content-type", "multipart/form-data; boundary=#{boundary}")
    |> Map.put(:host, "localhost")
    |> Map.put(:remote_ip, {127, 0, 0, 1})
    |> Router.call(Router.init(options))
  end

  defp socket_upload(socket, conversation_id, token, message, filename, data) do
    boundary = "ryker-socket-boundary"

    body =
      IO.iodata_to_binary([
        multipart_field(boundary, "_token", token),
        multipart_field(boundary, "message", message),
        "--#{boundary}\r\n",
        "content-disposition: form-data; name=\"attachments[]\"; filename=\"#{filename}\"\r\n",
        "content-type: application/octet-stream\r\n\r\n",
        data,
        "\r\n--#{boundary}--\r\n"
      ])

    head =
      "POST /conversations/#{conversation_id}/messages HTTP/1.1\r\nhost: localhost\r\n" <>
        "content-type: multipart/form-data; boundary=#{boundary}\r\n" <>
        "content-length: #{byte_size(body)}\r\n\r\n"

    # A browser writes a large body after its headers, so the server has read
    # only the headers when the router starts reading the upload.
    :ok = :gen_tcp.send(socket, head)
    # credo:disable-for-next-line Ryker.Checks.TestNoProcessSleep
    Process.sleep(50)
    :ok = :gen_tcp.send(socket, body)
    socket_response(socket, "")
  end

  defp socket_response(socket, received) do
    with [head, body] <- :binary.split(received, "\r\n\r\n"),
         length = socket_content_length(head),
         true <- byte_size(body) >= length do
      {:ok, head}
    else
      _incomplete ->
        # A reply returns at once; the wait only bounds a failing test. Five
        # seconds timed out under the gate's async burst (2026-10-14).
        case :gen_tcp.recv(socket, 0, 30_000) do
          {:ok, data} -> socket_response(socket, received <> data)
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp socket_content_length(head) do
    case Regex.run(~r/\r\ncontent-length: (\d+)/i, head) do
      [_line, length] -> String.to_integer(length)
      nil -> 0
    end
  end

  defp multipart_field(boundary, name, value) do
    [
      "--#{boundary}\r\n",
      "content-disposition: form-data; name=\"#{name}\"\r\n\r\n",
      value,
      "\r\n"
    ]
  end
end
