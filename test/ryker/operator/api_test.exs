defmodule Ryker.Operator.APITest do
  use Ryker.DataCase, async: false
  import Plug.Conn
  import Plug.Test
  alias Ryker.{Admission, Config}
  alias Ryker.ControlPlane.{Actions, Endpoint, Projection}
  alias Ryker.CoopFleet.ControlPlane.Placements
  alias Ryker.CoopFleet.Worker
  alias Ryker.Episodes
  alias Ryker.Fixtures.{Cases, ModelAccess, SavedEntities}
  alias Ryker.Flywheel
  alias Ryker.Ingress.{Inbox, WorkProfile}
  alias Ryker.Memories.MemoryReviewItem
  alias Ryker.{Secret, Settings}
  alias Ryker.Slack.Input, as: SlackInput

  @read String.duplicate("1", 64)
  @write String.duplicate("2", 64)
  @review String.duplicate("3", 64)
  @content String.duplicate("4", 64)
  @actor "control-plane:local"
  @settings [
    read: Secret.new(@read),
    content: Secret.new(@content),
    write: Secret.new(@write),
    review: Secret.new(@review),
    operator: "U123"
  ]
  @occurred_at ~U[2026-09-04 08:00:00Z]

  setup_all do
    start_supervised!(
      {Endpoint,
       server: false,
       secret_key_base: String.duplicate("s", 64),
       pubsub_server: Ryker.PubSub.Server,
       live_view: [signing_salt: "operator-api-test"],
       control_plane: %{
         actions: Actions.callbacks(),
         projection: Projection.callbacks(),
         observability: %{},
         csrf_secret: String.duplicate("s", 32)
       }}
    )

    :ok
  end

  setup do
    Config.put_override(:operator_api, @settings)
    {:ok, saved} = Settings.initialize(@actor)

    {:ok, saved} =
      Settings.save_slack(
        %{workspace_ref: "T123", bot_ref: "A123", bot_user_ref: "U999", operators: ["U123"]},
        saved.installation.revision,
        @actor
      )

    {:ok, _saved} =
      Settings.save_work(%{workspace_ref: "model-pool"}, saved.installation.revision, @actor)

    :ok
  end

  test "no browser authority, shared role credential or unconfigured operator gains access" do
    assert {401, _} = post("status", %{}, "")
    assert {403, _} = post("shadow_replay", %{}, @read)
    assert {403, _} = post("flywheel_start", %{}, @write)
    assert {403, _} = post("retry", %{}, @review)
    assert {403, _} = post("conversation", %{}, @read)
    assert {403, _} = post("workers", %{}, @content)
    assert {404, _} = post("shell", %{})
    assert {400, _} = post("status", %{operator: "U123"})
    assert {400, _} = post("workers", %{page: 1_001})
    assert {400, _} = post("workers", %Jason.OrderedObject{values: [{"page", 1}, {"page", 2}]})
    assert {400, _} = post("thread", %{channel: "C456", thread_ts: "x"})
    assert {400, _} = post("retry", %{actor_ref: "U123"}, @write)
    bad = request("status", %{}, @read) |> put_req_header("origin", "https://localhost") |> call()
    assert bad.status == 400
    Config.put_override(:operator_api, Keyword.put(@settings, :operator, "U777"))
    assert {403, _} = post("pause_admission", %{worker_id: "worker", action_ref: "stop"}, @write)
    Config.put_override(:operator_api, Keyword.put(@settings, :write, Secret.new(@read)))
    assert {401, _} = post("status", %{})
    Config.put_override(:operator_api, [])
    assert {401, _} = post("status", %{})
  end

  test "readiness, accounts, requests, usage, learning and placement are linked without exporting capabilities to act" do
    %{session: session, placement: placement} = ModelAccess.create!()
    id = session.id
    episode = session.episode_id
    assert {200, %{"ready" => ready, "queues" => queues}} = post("status", %{})
    assert is_boolean(ready)
    assert is_list(queues)
    assert {200, %{"accounts" => %{"items" => _}}} = post("models", %{})
    assert {200, %{"workers" => %{"items" => [%{"id" => "model-worker"}]}}} = post("workers", %{})

    assert {200, %{"placements" => %{"items" => [%{"session_id" => ^id}]}}} =
             post("worker", %{worker_id: "model-worker"})

    assert {200, %{"sessions" => %{"items" => [%{"id" => ^id}]}} = trace} =
             post("trace", %{episode_id: episode})

    refute inspect(trace) =~ "submission"
    assert {200, %{"answers" => _}} = post("conversation", %{episode_id: episode}, @content)
    assert {200, %{"executions" => _}} = post("usage", %{episode_id: episode})
    assert {200, %{"feedback" => _, "diagnoses" => _}} = post("learning", %{episode_id: episode})
    assert {404, _} = post("trace", %{episode_id: Ecto.UUID.generate()})

    worker = Repo.get!(Worker, "model-worker")

    storage = %{
      "allocation" => "refused",
      "refusal_reason" => "reserve_exhausted",
      "reserve_bytes" => 2000,
      "free_bytes" => 500,
      "measured_at" => DateTime.to_iso8601(Repo.now!())
    }

    worker |> Worker.Changeset.heartbeat(%{storage: storage}) |> Repo.update!()

    assert {200, result} = post("explain_placement", %{session_id: id})
    assert [recorded] = result["recorded"]["placements"]["items"]
    assert recorded["generation"] == placement.generation
    assert recorded["worker_id"] == "model-worker"

    assert [%{"blocker" => "storage_refused", "storage" => %{"free_bytes" => 500}}] =
             result["current_preflight"]["candidates"]["items"]

    now = Repo.now!()
    worker = %{worker | last_seen_at: DateTime.add(now, -60_500_000, :microsecond)}
    refute Placements.heartbeat_current?(worker, now)
    refute inspect(result) =~ placement.lease_ref
    refute inspect(result) =~ "controller-only-provider-key-canary"
  end

  test "pausing new placements is audited and a stale resume cannot release a newer hold" do
    ModelAccess.create!()
    pause = %{worker_id: "model-worker", action_ref: "stop-one"}

    assert {200, %{"outcome" => %{"stopped_at" => time}, "status" => "recorded"}} =
             post("pause_admission", pause, @write)

    assert {200, %{"status" => "duplicate"}} = post("pause_admission", pause, @write)
    resume = %{worker_id: "model-worker", action_ref: "resume-one", stopped_at: time}

    assert {409, _} =
             post("resume_admission", %{resume | stopped_at: "2024-01-01T00:00:00Z"}, @write)

    assert Repo.get!(Worker, "model-worker").admission_stopped_at

    assert {200, %{"outcome" => %{"status" => "admission_started"}}} =
             post("resume_admission", resume, @write)

    refute Repo.get!(Worker, "model-worker").admission_stopped_at
    assert {200, %{"status" => "duplicate"}} = post("pause_admission", pause, @write)
    refute Repo.get!(Worker, "model-worker").admission_stopped_at
  end

  @tag isolation: "REPEATABLE READ"
  test "a Slack input that never reached a worker remains visible and typed retries and replay keep custody" do
    assert {:ok, input} = slack_input("Ev-operator-retry", "1788512400.000100")
    assert {:ok, %{entry: entry}} = Inbox.record(input, work_profile: work_profile!())
    ref = Inbox.ref(entry)
    assert {:ok, %{lease_ref: lease}} = Inbox.claim_next("operator-api", DateTime.utc_now(), 60)
    assert {:ok, _blocked} = Inbox.block(ref, lease, "model_contract", "private failure text")
    assert {200, result} = post("thread", %{channel: "C456", thread_ts: "1788512390.000100"})
    assert [%{"input_ref" => ^ref, "status" => "blocked"}] = result["inputs"]["items"]
    refute inspect(result) =~ "Investigate checkout latency"
    assert {200, failures} = post("failures", %{})
    assert [%{"kind" => "admission", "ref" => ^ref}] = failures["failures"]["items"]
    refute inspect(failures) =~ "private failure text"
    retry = %{kind: "admission", ref: ref, action_ref: "retry-input"}
    assert {200, %{"status" => "recorded"}} = post("retry", retry, @write)
    assert {200, %{"status" => "duplicate"}} = post("retry", retry, @write)
    replay = %{input_ref: ref, action_ref: "shadow-input"}

    assert {200, %{"outcome" => %{"replay_input_ref" => replay_ref}}} =
             post("shadow_replay", replay, @write)

    assert {200, %{"execution_mode" => "shadow", "episode_id" => nil, "outcome" => nil}} =
             post("replay_status", %{input_ref: replay_ref})

    episode_id = accept_input(replay_ref)

    assert {200, %{"episode_id" => ^episode_id, "outcome" => outcome}} =
             post("replay_status", %{input_ref: replay_ref})

    assert outcome == %{"delivery" => "none", "status" => "accepted"}
    assert {200, _} = post("trace", %{episode_id: episode_id})
  end

  test "a period review never discloses leases, accepts a stale page or selects work" do
    assert {200, %{"local" => sources}} = post("flywheel_catalog", %{})
    assert "episodes" in sources

    request = %{
      request_ref: "review-test",
      from: "2026-10-01T00:00:00Z",
      until: "2026-10-02T00:00:00Z",
      source: "episodes"
    }

    assert {200, %{"run_id" => id, "mode" => "suggest"} = started} =
             post("flywheel_start", request, @review)

    refute inspect(started) =~ "lease"
    assert {200, %{"run_id" => ^id}} = post("flywheel_start", request, @review)
    assert {200, %{"run_id" => ^id}} = post("flywheel_resume", %{run_id: id}, @review)
    assert {409, _} = post("flywheel_finish", %{run_id: id}, @review)

    assert {200, %{"digest" => digest, "last_page" => true} = page} =
             post("flywheel_collect", %{run_id: id}, @review)

    refute inspect(page) =~ "lease"
    review = %{run_id: id, digest: digest, findings: []}

    assert {409, _} =
             post("flywheel_review", %{review | digest: String.duplicate("a", 64)}, @review)

    assert {200, _} = post("flywheel_review", review, @review)
    assert {404, _} = post("flywheel_decide", %{run_id: id}, @review)
    assert {200, _} = post("flywheel_finish", %{run_id: id}, @review)
    assert {200, report} = post("flywheel_report", %{})
    refute inspect(report) =~ "lease"
    refute inspect(report) =~ "operator_api"
  end

  test "even a known id cannot be used to take over a local pass" do
    assert {:ok, run} =
             Flywheel.execute(%{
               "action" => "start",
               "mode" => "suggest",
               "request_ref" => "local",
               "from" => "2026-10-01T00:00:00Z",
               "until" => "2026-10-02T00:00:00Z",
               "sources" => ["episodes"],
               "policy" => %{
                 "max_tasks" => 1,
                 "max_cost_usd" => "5.00",
                 "allowed_kinds" => ["tools"]
               }
             })

    for action <- ~w(flywheel_resume flywheel_collect flywheel_finish) do
      assert {404, _} = post(action, %{run_id: run["id"]}, @review)
    end
  end

  @tag isolation: "REPEATABLE READ"
  test "a quick reply has routing delivery evidence without an episode" do
    assert {:ok, input} = slack_input("Ev-api-quick", "1788512400.000301")
    assert {:ok, %{entry: entry}} = Inbox.record(input, work_profile: work_profile!())
    _admitted = decide(Inbox.ref(entry), "quick_reply", ["Private reply"], nil)
    assert {200, result} = post("thread", %{channel: "C456", thread_ts: "1788512390.000100"})

    assert [%{"episode_id" => nil, "decision_action" => "quick_reply"}] =
             result["inputs"]["items"]

    assert [%{"input_id" => id, "status" => "pending"}] = result["routing_delivery"]["items"]
    assert entry.id == id
    refute inspect(result) =~ "Private reply"
  end

  @tag isolation: "REPEATABLE READ"
  test "a delivery excerpt shows only the retained reply and redacts installation grants" do
    assert {:ok, input} = slack_input("Ev-api-conversation", "1788512400.000201")
    assert {:ok, %{entry: entry}} = Inbox.record(input, work_profile: work_profile!())

    id = accept_input(Inbox.ref(entry))

    Cases.record_answer!(id, "turn:api:#{id}", %{
      "message" => "Recovered. " <> @read,
      "outcome" => %{"record_refs" => []}
    })

    assert {200, trace} = post("trace", %{episode_id: id})
    refute inspect(trace) =~ "Recovered."
    assert {200, conversation} = post("conversation", %{episode_id: id}, @content)
    assert [%{"text" => "Investigate checkout latency"}] = conversation["questions"]["items"]
    assert [%{"text" => text, "redacted" => true}] = conversation["answers"]["items"]
    assert text =~ "Recovered."
    refute inspect(conversation) =~ @read
    refute inspect(conversation) =~ "Private internal explanation"
  end

  test "one reportable proposal cites the collected source version and a gap keeps coverage partial" do
    %{session: session} = ModelAccess.create!()
    now = Repo.now!()

    request = %{
      request_ref: "proposal-test",
      source: "episodes",
      from: DateTime.add(now, -1, :hour) |> DateTime.to_iso8601(),
      until: DateTime.to_iso8601(now)
    }

    assert {200, %{"run_id" => id}} = post("flywheel_start", request, @review)

    assert {200, %{"digest" => digest, "records" => [record]}} =
             post("flywheel_collect", %{run_id: id}, @review)

    assert record["ref"] == session.episode_id

    finding = %{
      key: "repeated-failures",
      owner: "ryker",
      kind: "code",
      evidence: [Map.take(record, ~w(source ref version))],
      proposal: %{
        title: "Stop repeated failures",
        example: "The same attempt repeats",
        benefit: "Less waiting",
        tradeoffs: "May stop sooner",
        change: "Bound repeated attempts",
        verification: "Compare failures per request",
        baseline: "Two repeats in the reviewed request",
        user_action: nil,
        confidence: "high",
        priority: "high"
      }
    }

    review = %{run_id: id, digest: digest, findings: [finding]}
    assert {200, %{"findings" => [finding_id]}} = post("flywheel_review", review, @review)
    assert {200, %{"replayed" => true}} = post("flywheel_review", review, @review)
    assert {200, %{"status" => "complete"}} = post("flywheel_finish", %{run_id: id}, @review)
    assert {200, report} = post("flywheel_report", %{})
    assert [%{"id" => ^finding_id, "status" => "proposed"}] = report["findings"]["items"]

    request = %{request | request_ref: "gap-test", source: "feedback"}
    assert {200, %{"run_id" => second}} = post("flywheel_start", request, @review)
    gap = %{run_id: second, status: "unavailable", reason: String.duplicate("資料不足", 30)}
    assert {200, _} = post("flywheel_gap", gap, @review)

    assert {200, %{"status" => "partial", "sources" => [source]}} =
             post("flywheel_finish", %{run_id: second}, @review)

    assert byte_size(source["reason"]) <= 240
    assert String.starts_with?(source["reason"], "資料不足")
    assert String.ends_with?(source["reason"], "…")
  end

  test "thread reviews continue after the last page of memory entries" do
    source = SavedEntities.source!("slack:T123:C456")
    memory = SavedEntities.memory!(source, "Checkout", "Stored text")

    memory
    |> Ecto.Changeset.change(source_thread_ref: source.episode.destination_thread_ref)
    |> Repo.update!()

    for index <- 1..6 do
      Repo.insert!(%MemoryReviewItem{
        ref: "review:#{index}",
        workspace_ref: memory.workspace_ref,
        kind: :stale,
        status: :pending,
        entry_refs: [memory.ref],
        reason: "Private review",
        source_digest: Ryker.CanonicalJSON.digest(index)
      })
    end

    assert {200, %{"thread_memory" => first}} = post("learning", %{episode_id: source.episode.id})
    assert %{"items" => [_], "next_page" => nil} = first["entries"]
    assert first["reviews"]["next_page"] == 2

    assert {200, %{"thread_memory" => last}} =
             post("learning", %{episode_id: source.episode.id, page: 2})

    assert last["entries"]["items"] == []
    assert %{"items" => [review], "next_page" => nil} = last["reviews"]
    refute review in first["reviews"]["items"]
    refute inspect(last) =~ "Private review"
  end

  test "the last page explicitly signals incomplete coverage without offering an invalid page" do
    result = Ryker.Operator.API.Page.from_list([1], 1_000, &Function.identity/1, true)
    assert result.items == [1]
    assert result.truncated
    refute result.next_page
  end

  defp post(operation, args, credential \\ @read) do
    response = request(operation, args, credential) |> call()
    {response.status, Jason.decode!(response.resp_body)}
  end

  defp request(operation, args, credential) do
    conn(:post, "/operator/v1/" <> operation, Jason.encode!(args))
    |> Map.put(:host, "127.0.0.1")
    |> put_req_header("content-type", "application/json")
    |> put_req_header("authorization", "Bearer " <> credential)
  end

  defp call(conn), do: Endpoint.call(conn, Endpoint.init([]))

  defp slack_input(event_ref, message_ref) do
    SlackInput.new(%{
      actor: %{kind: :user, ref: "U123"},
      channel_ref: "C456",
      content: %{
        "attachments" => [%{"fallback" => "retained"}],
        "blocks" => [],
        "files" => [%{"id" => "F123", "name" => "evidence.txt"}],
        "slack_event_kind" => "message",
        "subtype" => nil,
        "text" => "Investigate checkout latency"
      },
      event_kind: :message,
      event_ref: event_ref,
      message_ref: message_ref,
      occurred_at: @occurred_at,
      revision: 7,
      thread_ref: "1788512390.000100",
      workspace_ref: "T123"
    })
  end

  defp work_profile! do
    assert {:ok, profile} =
             WorkProfile.new(%{
               policy: "incident-read-v1",
               policy_digest: String.duplicate("a", 64),
               repository_ref: "ryker"
             })

    profile
  end

  defp decide(input_ref, action, messages, work_class) do
    assert {:ok, context} =
             Admission.context(input_ref,
               now: DateTime.add(@occurred_at, 10, :second),
               continuation_window: 30 * 60,
               history_window: 30 * 24 * 60 * 60,
               candidate_limit: 8
             )

    assert {:ok, decision} =
             Admission.Decision.parse(%{
               "action" => action,
               "episode_ref" => nil,
               "messages" => messages,
               "reactions" => nil,
               "relation" => "unrelated",
               "repository" => nil,
               "repository_source" => nil,
               "reason" => "Investigate the retained input.",
               "work_class" => work_class
             })

    assert {:ok, admitted} = Admission.commit(context, decision, "api:conversation")
    admitted
  end

  defp accept_input(input_ref) do
    admitted = decide(input_ref, "start_episode", nil, "standard")

    assert {:ok, _accepted} =
             Episodes.apply(%Episodes.Command.AcceptResult{
               decision_reason: "Private internal explanation",
               delivery: :none,
               delivery_ref: nil,
               episode_key: admitted.episode.key,
               expected_turn_ref: admitted.episode.owner_ref,
               next_turn_ref: nil,
               occurred_at: DateTime.add(@occurred_at, 20, :second),
               result_ref: "api:result"
             })

    admitted.episode.id
  end
end
