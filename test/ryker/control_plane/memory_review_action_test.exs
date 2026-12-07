defmodule Ryker.ControlPlane.MemoryReviewActionTest do
  use Ryker.ConcurrencyCase, async: false
  alias Ecto.Adapters.SQL.Sandbox
  alias Ryker.{ConsoleAccess, Episodes, Knowledge, Records, Repo}
  alias Ryker.ConsoleAccess.{Link, Session}
  alias Ryker.ControlPlane.{Actions, Endpoint, Projection}
  alias Ryker.Episodes.{Episode, Event}
  alias Ryker.Fixtures.Episodes, as: EpisodeFixtures
  alias Ryker.Fixtures.Knowledge, as: KnowledgeFixtures
  alias Ryker.Fixtures.WorkSessions
  alias Ryker.Knowledge.ConversationKnowledge
  alias Ryker.Learning.ConversationObservation
  alias Ryker.Memories.ReviewReceipt
  alias Ryker.Records.{FindingReview, Findings, Record}
  alias Ryker.Work

  setup_all do
    start_supervised!(
      {Endpoint,
       server: false,
       secret_key_base: String.duplicate("s", 64),
       pubsub_server: Ryker.PubSub.Server,
       live_view: [signing_salt: "memory-review-test"],
       control_plane: %{
         actions: Actions.callbacks(),
         projection: Projection.callbacks(),
         observability: %{},
         csrf_secret: String.duplicate("s", 32)
       }}
    )

    :ok
  end

  test "signed-in preview and actor-bound confirmation produce one committed receipt across racing retries" do
    Sandbox.unboxed_run(Repo, fn ->
      session = session!("one")
      other_session = session!("two")
      shell = request(:get, "/operator/memory/reviews", session)
      assert shell.status == 200

      [asset_path] =
        shell.resp_body
        |> LazyHTML.from_document()
        |> LazyHTML.query("script[type=module][src$='operator-reviewed-memory.mjs']")
        |> LazyHTML.attribute("src")

      asset = request(:get, asset_path, session)
      assert asset.status == 200
      assert ["text/javascript" <> _] = Plug.Conn.get_resp_header(asset, "content-type")
      assert request(:get, "/operator/memory/reviews", nil).status == 303
      claim = claim!()

      Repo.insert!(%Episodes.CorrelationClaim{
        episode_id: claim.episode.id,
        input_ref: "input:" <> claim.episode.id,
        scope_ref: "fixture:health",
        namespace: "monitor",
        occurrence_ref: "sample",
        status: :retired,
        lifecycle_state: :terminal,
        established_at: Repo.now!()
      })

      {source, _evidence} = finding!(claim, "Service returned to normal")
      path = path("finding_to_timeline", source)
      assert request(:get, path, nil).status == 303
      assert request(:post, path, nil).status == 403
      assert request(:get, path, "expired-session").status == 303

      assert %{"source" => pins, "target" => nil, "digest" => digest, "token" => token} =
               page = json!(request(:get, path, session))

      assert pins["occurrences"] == 1 and is_binary(pins["occurrence_at"])
      assert {:ok, _, 0} = DateTime.from_iso8601(pins["occurrence_at"])
      refute inspect(page) =~ source.payload["what"]
      assert pins["id"] == source.id
      assert pins["fp"] == source.payload_fingerprint
      assert [citation] = pins["citations"]
      assert byte_size(citation) == 64
      receipt_path = "/operator/memory/reviews/receipts/#{digest}"
      assert request(:get, receipt_path, session).status == 404

      assert request(:post, path, session, %{"digest" => digest, "_token" => "invalid"}).status ==
               403

      assert request(:post, path, other_session, form(page)).status == 403
      assert request(:post, path, session, %{"_token" => token}).status == 400
      tasks = for _ <- 1..2, do: unboxed_task(fn -> request(:post, path, session, form(page)) end)
      responses = Enum.map(tasks, &(Task.await(&1) |> json!()))

      assert [
               %{"state" => "applied", "digest" => ^digest},
               %{"state" => "applied", "digest" => ^digest}
             ] = responses

      assert Repo.aggregate(from(r in FindingReview, where: r.finding_id == ^source.id), :count) ==
               1

      applied_receipt = Repo.get!(ReviewReceipt, digest)
      assert is_nil(applied_receipt.undo_digest)

      assert %{"matches" => true, "state" => "applied", "token" => undo_token} =
               json!(request(:get, receipt_path, session))

      assert %{"state" => "undone"} =
               json!(request(:post, receipt_path <> "/undo", session, %{"_token" => undo_token}))

      assert %{"state" => "undone"} =
               json!(request(:post, receipt_path <> "/undo", session, %{"_token" => undo_token}))

      assert %{"matches" => true, "state" => "undone"} =
               json!(request(:get, receipt_path, session))

      assert %{"state" => "undone"} = json!(request(:post, path, session, form(page)))
      undone_receipt = Repo.get!(ReviewReceipt, digest)
      assert undone_receipt.after_digest == applied_receipt.after_digest

      assert is_binary(undone_receipt.undo_digest) and
               undone_receipt.undo_digest != applied_receipt.after_digest

      restored = Repo.get!(Record, source.id)
      assert is_nil(restored.finding_timeline_at) and restored.payload == source.payload

      assert Repo.aggregate(from(r in FindingReview, where: r.finding_id == ^source.id), :count) ==
               2
    end)
  end

  test "a changed target, different occurrence or corrected citation refuses the original signed operation" do
    Sandbox.unboxed_run(Repo, fn ->
      session = session!("group")
      claim = claim!()
      {source, evidence} = finding!(claim, "Repeated observation")
      {canonical, _} = finding!(claim, "Canonical observation", evidence)
      {third, _} = finding!(claim, "Another observation", evidence)
      {outside, _} = finding!(claim!(), "Different thread")
      path = path("review_occurrence", source, canonical)
      page = json!(request(:get, path, session))

      assert request(:post, path("review_occurrence", source, third), session, form(page)).status ==
               403

      assert request(:get, path("review_occurrence", source, outside), session).status == 409
      assert {:ok, _} = Findings.file_on_timeline(canonical.id, "operator")
      assert request(:post, path, session, form(page)).status == 409
      refute Repo.get!(Record, source.id).related_finding_id

      assert request(:get, "/operator/memory/reviews/receipts/" <> page["digest"], session).status ==
               404

      alternate = path("review_occurrence", source, third)
      accepted = json!(request(:get, alternate, session))
      assert %{"state" => "applied"} = json!(request(:post, alternate, session, form(accepted)))
      assert Repo.get!(Record, source.id).related_finding_id == third.id
      receipt = "/operator/memory/reviews/receipts/" <> accepted["digest"]
      assert %{"matches" => true, "token" => inverse} = json!(request(:get, receipt, session))

      assert %{"state" => "undone"} =
               json!(request(:post, receipt <> "/undo", session, %{"_token" => inverse}))

      refute Repo.get!(Record, source.id).related_finding_id

      timeline = path("finding_to_timeline", source)
      before = json!(request(:get, timeline, session))

      assert {:ok, _} =
               Records.create(
                 Records.token(claim.turn),
                 "correction",
                 "evidence",
                 Map.merge(evidence.payload, %{
                   "supersedes" => [evidence.ref],
                   "observation" => "The original sample belonged to another run."
                 })
               )

      assert request(:post, timeline, session, form(before)).status == 409
      assert request(:get, timeline, session).status == 409
    end)
  end

  test "topic history pins immutable revisions, surviving sources and intervening decision changes" do
    Sandbox.unboxed_run(Repo, fn ->
      session = session!("topic")
      key = Ecto.UUID.generate()
      {entry, _} = KnowledgeFixtures.learn!(claim!().episode, nil, key)
      head = Repo.get_by!(ConversationKnowledge, topic_key: key)

      identity = Repo.get_by!(ConversationObservation, source_input_id: entry.id).identity_key

      clean_up_on_exit(fn ->
        Repo.delete_all(from(t in ConversationKnowledge, where: t.id == ^head.id))
        Repo.delete_all(from(o in ConversationObservation, where: o.identity_key == ^identity))
      end)

      path = path("topic_to_history", head)
      page = json!(request(:get, path, session))
      assert page["source"]["version"] == head.version
      assert is_binary(page["source"]["rev_fp"])
      assert %{"state" => "applied"} = json!(request(:post, path, session, form(page)))
      receipt = "/operator/memory/reviews/receipts/" <> page["digest"]
      after_apply = json!(request(:get, receipt, session))
      assert after_apply["matches"]
      assert Knowledge.restore_to_briefings(head.id, head.version) == :ok
      assert Knowledge.keep_as_history(head.id, head.version) == :ok
      refute json!(request(:get, receipt, session))["matches"]

      assert request(:post, receipt <> "/undo", session, %{"_token" => after_apply["token"]}).status ==
               409

      assert Knowledge.restore_to_briefings(head.id, head.version) == :ok
      before = json!(request(:get, path, session))
      KnowledgeFixtures.revoke!(entry)
      assert request(:post, path, session, form(before)).status == 409
    end)
  end

  defp json!(conn) do
    assert conn.status == 200, conn.resp_body
    Jason.decode!(conn.resp_body)
  end

  defp form(page), do: %{"_token" => page["token"], "digest" => page["digest"]}
  defp path(action, source), do: "/operator/memory/reviews/#{action}/#{source.id}"
  defp path(action, source, target), do: path(action, source) <> "/" <> target.id

  defp request(method, path, token, fields \\ %{}) do
    Plug.Test.conn(method, path, URI.encode_query(fields))
    |> Map.put(:host, "127.0.0.1")
    |> Plug.Test.init_test_session(%{"console_session" => token})
    |> Plug.Conn.put_req_header("content-type", "application/x-www-form-urlencoded")
    |> Endpoint.call(Endpoint.init([]))
  end

  defp session!(name) do
    id = Ecto.UUID.generate()
    {:ok, url} = ConsoleAccess.slack_link("TREVIEW", "U" <> String.replace(id, "-", ""), name)
    "/sign-in/" <> code = URI.parse(url).path
    {:ok, token, session, link} = ConsoleAccess.sign_in(code)

    clean_up_on_exit(fn ->
      Repo.delete_all(from(s in Session, where: s.id == ^session.id))
      Repo.delete_all(from(l in Link, where: l.id == ^link.id))
    end)

    token
  end

  defp claim! do
    id = Ecto.UUID.generate()

    clean_up_on_exit(fn ->
      Repo.delete_all(from(r in Record, where: r.episode_id == ^id))
      Repo.delete_all(from(t in Work.Turn, where: t.episode_id == ^id))
      Repo.delete_all(from(s in Work.Session, where: s.episode_id == ^id))
      Repo.delete_all(from(e in Event, where: e.episode_id == ^id))
      Repo.delete_all(from(e in Episode, where: e.id == ^id))
    end)

    {:ok, _} =
      Episodes.apply(
        EpisodeFixtures.admit_input(%{
          episode_id: id,
          episode_key: "review:#{id}",
          native_input_id: id,
          turn_ref: "turn:#{id}",
          execution_mode: :shadow,
          destination: %{
            transport: "slack",
            conversation_ref: EpisodeFixtures.conversation_ref(),
            thread_ref: "thread:#{id}"
          }
        })
      )

    {:ok, _} =
      WorkSessions.pin_episode(id, "review", String.duplicate("a", 64),
        repository_ref: "fixture",
        environment_ref: "lab"
      )

    {:ok, claim} = Work.Custody.claim_next("worker:#{id}", 60)
    assert claim.episode.id == id
    claim
  end

  defp finding!(claim, title, evidence \\ nil) do
    token = Records.token(claim.turn)

    evidence =
      evidence ||
        elem(
          Records.create(token, "sample", "evidence", %{
            "claim_id" => "worker-health",
            "source_name" => "Monitor",
            "source_type" => "monitoring",
            "target" => "worker",
            "observation" => "The service answered."
          }),
          1
        )

    {:ok, r} =
      Records.create(token, Ecto.UUID.generate(), "finding", %{
        "status" => "explained",
        "what" => title,
        "reason" => "The service health probe answered successfully.",
        "cause_evidence" => [evidence.ref]
      })

    {r, evidence}
  end
end
