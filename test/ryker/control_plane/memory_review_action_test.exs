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

  test "applied and undone review forms leave the connection ready for the next receipt" do
    Sandbox.unboxed_run(Repo, fn ->
      session = session!("keepalive")
      {finding, _evidence} = finding!(claim!(), "Service recovered")
      action = path("finding_to_timeline", finding)
      page = json!(request(:get, action, session))
      receipt = "/operator/memory/reviews/receipts/" <> page["digest"]

      applied = request(:post, action, session, form(page))
      assert %{"state" => "applied"} = json!(applied)
      assert_body_consumed(applied)
      assert %{"matches" => true, "token" => token} = json!(request(:get, receipt, session))

      undone = request(:post, receipt <> "/undo", session, %{"_token" => token})
      assert %{"state" => "undone"} = json!(undone)
      assert_body_consumed(undone)
      assert %{"state" => "undone", "matches" => true} = json!(request(:get, receipt, session))

      rejected = request(:post, action, session, %{"digest" => page["digest"]})
      assert rejected.status == 400
      assert_body_consumed(rejected)
    end)
  end

  defp assert_body_consumed(conn) do
    # Bandit uses the returned adapter state to finish a persistent HTTP connection.
    assert {:ok, unread, _conn} = Plug.Conn.read_body(conn)
    assert byte_size(unread) == 0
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

  test "a signed operator can confirm one reported diagnosis and withdraw it from future cases" do
    Sandbox.unboxed_run(Repo, fn ->
      session = session!("reviewer")
      stranger = session!("other")
      claim = claim!()

      {first, evidence} =
        finding!(claim, "The service restarted after its worker failed.", nil, "explained")

      {second, _} = finding!(claim, "The worker pool was full.", evidence, "explained")
      p1 = diagnosis_path(first, "confirm-diagnosis")
      p2 = diagnosis_path(second, "confirm-diagnosis")
      assert request(:get, p1, session).status == 404
      complete!(claim)

      for r <- [first, second] do
        assert request(:get, diagnosis_path(r, "confirm-diagnosis"), session).status == 404

        assert {:ok, _} =
                 Findings.restore_to_findings(r.id, DateTime.to_iso8601(r.updated_at), "fixture")
      end

      refute current_case(claim)
      detail = request(:get, "/memory/findings?finding=#{first.id}", session)
      assert detail.status == 200
      assert detail.resp_body =~ "Confirm diagnosis"
      assert request(:get, p1, nil).status == 303
      assert request(:post, p1, nil).status == 403
      question = request(:get, p1, session)
      assert question.resp_body =~ evidence.payload["observation"]
      assert question.resp_body =~ "Reported source"
      form1 = confirmation!(p1, session)
      form2 = confirmation!(p2, session)
      assert request(:post, p1, stranger, form1).status == 403

      assert request(:post, p1, session, Map.put(form1, "actor", "control-plane:owner:synthetic")).status ==
               400

      assert request(:post, p2, session, form1).status == 403
      assert request(:post, p1, session, %{"_token" => "forged"}).status == 403

      responses =
        [{p1, form1}, {p2, form2}]
        |> Enum.map(fn {p, form} ->
          unboxed_task(fn -> request(:post, p, session, form).status end)
        end)
        |> Enum.map(&Task.await/1)

      assert Enum.sort(responses) == [303, 409]
      selected = if hd(responses) == 303, do: first, else: second
      evidence_after = Repo.get!(Record, evidence.id)
      assert evidence_after.payload == evidence.payload
      refute evidence_after.directly_observed

      assert finding_badges(selected, session) == [
               "Operator-confirmed diagnosis",
               "Operator-confirmed diagnosis"
             ]

      kept = current_case(claim)
      assert kept.cause =~ selected.payload["what"]
      assert kept.attempted_actions == []
      original = Repo.get!(Record, selected.id)
      assert original.payload == selected.payload
      assert String.starts_with?(original.diagnosis_confirmed_by, "control-plane:slack_operator:")

      [receipt] =
        Repo.all(
          from(r in FindingReview,
            where: r.finding_id == ^selected.id and r.action == "confirm_diagnosis"
          )
        )

      assert receipt.actor_ref == original.diagnosis_confirmed_by
      assert byte_size(receipt.source_revision) == 64

      inverse = diagnosis_path(selected, "withdraw-diagnosis")
      old_inverse = confirmation!(inverse, session)
      # A retained citation can be withdrawn while a confirmation page is open.
      Repo.update_all(Record.Query.by_id(evidence.id), set: [status: :dismissed])
      assert finding_badges(selected, session) == ["Evidence changed", "Evidence changed"]
      changed_detail = request(:get, "/memory/findings?finding=#{selected.id}", session)
      assert changed_detail.resp_body =~ "This finding can no longer support a reusable case."
      assert changed_detail.resp_body =~ "Withdraw confirmation"
      assert request(:post, inverse, session, old_inverse).status == 409
      assert request(:post, inverse, session, confirmation!(inverse, session)).status == 303
      refute current_case(claim)
      assert is_nil(Repo.get!(Record, selected.id).diagnosis_confirmed_by)
      assert request(:get, diagnosis_path(selected, "confirm-diagnosis"), session).status == 404

      assert Repo.exists?(
               from(r in FindingReview,
                 where: r.finding_id == ^selected.id and r.action == "withdraw_diagnosis"
               )
             )
    end)
  end

  test "a deleted case, a forgotten finding, and a changed citation each invalidate a signed diagnosis" do
    Sandbox.unboxed_run(Repo, fn ->
      session = session!("retained")
      claim = claim!()
      {finding, evidence} = finding!(claim, "Workers were constrained.", nil, "explained")
      complete!(claim)

      {:ok, _} =
        Findings.restore_to_findings(
          finding.id,
          DateTime.to_iso8601(finding.updated_at),
          "fixture"
        )

      path = diagnosis_path(finding, "confirm-diagnosis")
      form = confirmation!(path, session)
      Repo.update_all(Record.Query.by_id(evidence.id), set: [updated_at: Repo.now!()])
      assert request(:post, path, session, form).status == 409
      assert request(:post, path, session, confirmation!(path, session)).status == 303
      inverse = diagnosis_path(finding, "withdraw-diagnosis")
      assert request(:post, inverse, session, confirmation!(inverse, session)).status == 303
      assert finding_badges(finding, session) == ["Reported explanation", "Reported explanation"]
      refute current_case(claim)
      fresh = confirmation!(path, session)
      assert request(:post, path, session, form).status == 409
      assert {:ok, _} = Ryker.Memories.Cases.delete("case:" <> claim.episode.id)
      assert request(:post, path, session, fresh).status == 409
      refute current_case(claim)
      assert {:ok, _} = Findings.forget(finding.id)
      assert request(:get, path, session).status == 404
    end)
  end

  test "reported evidence needs a complete retained request and its current source when confirmed" do
    Sandbox.unboxed_run(Repo, fn ->
      session = session!("history")
      claim = claim!()
      {finding, evidence} = finding!(claim, "A dependency timed out.", nil, "explained")

      {:ok, _} =
        Findings.restore_to_findings(
          finding.id,
          DateTime.to_iso8601(finding.updated_at),
          "fixture"
        )

      path = diagnosis_path(finding, "confirm-diagnosis")
      assert request(:get, path, session).status == 404
      complete!(claim)
      form = confirmation!(path, session)

      Repo.update_all(Episode.Query.by_id(claim.episode.id),
        set: [history_pruned_at: Repo.now!()]
      )

      assert request(:post, path, session, form).status == 409
      refute current_case(claim)

      # An independent later investigation has its own review and evidence.
      next = claim!()
      {independent, _} = finding!(next, "A different operation stalled.", nil, "explained")

      {:ok, _} =
        Findings.restore_to_findings(
          independent.id,
          DateTime.to_iso8601(independent.updated_at),
          "fixture"
        )

      complete!(next)
      inverse_scope = diagnosis_path(independent, "confirm-diagnosis")
      assert request(:post, inverse_scope, session, form).status == 403

      assert request(:post, inverse_scope, session, confirmation!(inverse_scope, session)).status ==
               303

      assert current_case(next).cause =~ independent.payload["what"]
      assert {:ok, _} = Findings.forget(independent.id)
      refute current_case(next)
      refute Repo.get!(Record, evidence.id).directly_observed
    end)
  end

  defp finding_badges(record, session) do
    for {path, selector} <- [
          {"/memory/findings", "#finding-#{record.id} .state-word"},
          {"/memory/findings?finding=#{record.id}", "#finding-status .state-word"}
        ] do
      page = request(:get, path, session)
      assert page.status == 200
      page.resp_body |> LazyHTML.from_document() |> LazyHTML.query(selector) |> LazyHTML.text()
    end
  end

  defp diagnosis_path(record, action), do: "/actions/finding/#{record.id}/#{action}"

  defp current_case(claim) do
    "case:#{claim.episode.id}"
    |> Ryker.Memories.CaseRecord.Query.by_case_ref()
    |> Ryker.Memories.CaseRecord.Query.active()
    |> Repo.one()
  end

  defp confirmation!(path, session) do
    page = request(:get, path, session)
    assert page.status == 200, page.resp_body

    [token] =
      page.resp_body
      |> LazyHTML.from_document()
      |> LazyHTML.query("input[name=_token]")
      |> LazyHTML.attribute("value")

    %{"_token" => token}
  end

  defp complete!(claim) do
    id = claim.episode.id

    {:ok, _} =
      Episodes.apply(%Episodes.Command.AcceptResult{
        decision_reason: "Service recovered",
        delivery: :none,
        episode_key: claim.episode.key,
        expected_turn_ref: claim.episode.owner_ref,
        occurred_at: Repo.now!(),
        result_ref: "result:#{id}",
        next_turn_ref: nil,
        delivery_ref: nil
      })

    # The accepted outcome records recovery. It makes no claim about its cause.
    Ryker.Fixtures.Cases.record_answer!(id, "turn:review:#{id}", %{
      "message" => "Service recovered.",
      "outcome" => %{"record_refs" => []}
    })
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
      Repo.delete_all(from(c in Ryker.Memories.CaseRecord, where: c.episode_id == ^id))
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

  defp finding!(claim, title, evidence \\ nil, classification \\ "expected") do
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
        "status" => classification,
        "what" => title,
        "reason" => "The service health probe answered successfully.",
        "cause_evidence" => [evidence.ref]
      })

    {r, evidence}
  end
end
