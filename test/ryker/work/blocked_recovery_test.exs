defmodule Ryker.Work.BlockedRecoveryTest do
  use Ryker.DataCase, async: true
  alias Ryker.CoopFleet.{Bridge, Client, Command, ControlPlane, JobAuthority, JobSpec, Placement}
  alias Ryker.CoopFleet.ControlPlane.Placements
  alias Ryker.Episodes
  alias Ryker.ErrorDetail
  alias Ryker.Fixtures.{Answers, CoopWorkers, WorkerJob, WorkSessions}
  alias Ryker.Fixtures.{Corrections, TaskOffer}
  alias Ryker.Fixtures.Episodes, as: EpisodeFixtures
  alias Ryker.Operator.FailureDismissals
  alias Ryker.Records
  alias Ryker.Work.{BlockedRecovery, Cancellation, Custody, Dispatcher, OperationKeys}
  alias Ryker.Work.{CandidateResponse, Final, RecheckJob, Session, Submission, Turn, Worker}

  defmodule StaleWait do
    @moduledoc false
    def run(_claim, _options), do: {:error, :work_wait_state_changed}
  end

  # An observer gets one attempt. Without the tool gateway it cannot
  # cite any live evidence and would only replace the original failure.
  test "an offline gateway leaves the original owner available for a real observation" do
    episode = alert!()
    stopped = history_stop!(episode)
    poll!([])
    assert Repo.reload!(stopped).status == :blocked
    poll!()
    assert Repo.reload!(stopped).status == :superseded
  end

  test "an observer cannot turn a stale answer into an unrestricted rerun" do
    episode = alert!()
    stopped = history_stop!(episode)
    poll!()

    assert Dispatcher.run_once(worker_ref: "worker:check", lease_seconds: 60, executor: StaleWait) ==
             {:ok, {:deferred, {:work_stop_pending, :work_wait_state_changed}}}

    assert {:ok, stop} = Custody.claim_next("worker:stop", 60, :work)
    assert stop.turn.cancellation_intent["action"] == "block"
    assert stop.turn.turn_ref == "turn:recheck:#{stopped.id}"
  end

  test "an automated message cannot rearm a failed observer" do
    episode = alert!()
    history_stop!(episode)
    poll!()
    second = history_stop!(Repo.reload!(episode))
    current = queue!(episode)
    [ref] = current.queued_input_refs

    assert {:ok, {:ok, held}} =
             Repo.transaction(fn -> Custody.resume_blocked_in_transaction(current, ref) end)

    assert held.owner_ref == second.turn_ref
    assert Repo.reload!(second).status == :blocked
  end

  # Five observations stopped during filtered setup before a single prompt
  # reached the provider. An ordinary operator retry would drop their limits.
  test "a fixed worker can take one fresh restricted setup after an account refusal" do
    {episode, refused} = refused_observer!(:direct)
    original = Repo.get!(Session, refused.session_id)
    {:ok, client} = Client.new(workspace_ref: "observer-pool")
    {:ok, requirements} = Bridge.placement_requirements(original, client.bridge_options)

    # A stable build and the original controller-tools interface say nothing
    # about whether filtered setup can reach the relay on this worker.
    for {build, relay} <- [{"v18.2.0-5-gabcdef01", nil}, {"v20.1.0", "1"}, {"21.0.0", "3"}] do
      worker = heartbeat!("a-old", build, relay)

      assert Placements.placement_blocker(worker, original, requirements, Repo.now!()) ==
               :filtered_relay_unavailable

      poll_fleet!(client)
      assert Repo.reload!(refused).status == :blocked
    end

    upgraded = heartbeat!("b-upgraded", "20.1.0+local")
    refute Placements.placement_blocker(upgraded, original, requirements, Repo.now!())
    poll_fleet!(client)
    assert Repo.reload!(episode).owner_ref == "turn:recheck:#{refused.id}"
    assert Repo.reload!(refused).cancellation_receipt == refused.cancellation_receipt
    assert Repo.reload!(refused).last_error_detail == refused.last_error_detail
    assert {:ok, claim} = Custody.claim_next("worker:check", 60, :work)
    assert claim.session.id != original.id
    assert RecheckJob.restricted?(claim.session)
    assert claim.session.worker_job_document["model_credentials"] == "controller"

    heartbeat!("b-upgraded", "20.1.0+local", nil)

    assert {:error, {:coop_worker_capacity_unavailable, _}} =
             Bridge.place(claim.session, client.bridge_options)

    heartbeat!("b-upgraded", "20.1.0+local")

    assert {:ok, %{worker_id: "b-upgraded"} = placement} =
             Bridge.place(claim.session, client.bridge_options)

    downgraded = heartbeat!("b-upgraded", "20.1.0+local", "1")
    Placements.renew_worker_placements(downgraded, Repo.now!(), 60)
    assert Repo.reload!(placement).state == :revoking
    heartbeat!("b-upgraded", "20.1.0+local")
    again = refuse_setup!(claim, :direct)
    poll_fleet!(client)
    assert Repo.reload!(again).status == :blocked
  end

  test "exhausted setup can resume only with a current, capable worker in the same workspace" do
    {episode, refused} = refused_observer!(:exhausted)
    {:ok, client} = Client.new(workspace_ref: "observer-pool")
    {:ok, elsewhere} = Client.new(workspace_ref: "another-pool")
    current = heartbeat!("observer", "20.1.0")
    poll_fleet!(elsewhere)
    assert Repo.reload!(refused).status == :blocked
    Repo.update!(Ecto.Changeset.change(current, last_seen_at: DateTime.add(Repo.now!(), -61)))
    poll_fleet!(client)
    assert Repo.reload!(refused).status == :blocked
    heartbeat!("observer", "20.1.0")
    poll_fleet!(client)
    assert Repo.reload!(episode).owner_ref == "turn:recheck:#{refused.id}"
  end

  @old_gateway "https://ryker.example:4322/v1/state-tools/mcp"
  @relay_exit {:work_turn_terminal, "failed", "acp_process_error",
               "ACP child closed before its response (exit status 1; stderr 1 lines, 120 bytes, shape 450de0129969)"}
  @network_exit {:work_turn_terminal, "failed", "acp_process_error",
                 "ACP child closed before its response (exit status 1; stderr 1 lines, 163 bytes, shape 4a7d7da46d45; mentions network)"}
  @long_network_exit {:work_turn_terminal, "failed", "acp_process_error",
                      "ACP child closed before its response (exit status 1; stderr 1 lines, 164 bytes, shape 4a7d7da46d45; mentions network)"}

  test "the original owner waits for a worker capable of running a restricted observation" do
    episode = controller_alert!()
    stopped = terminal!(episode, "interrupted", :lost_placement)
    {:ok, client} = Client.new(workspace_ref: "observer-pool")
    poll_fleet!(client)
    assert Repo.reload!(stopped).status == :blocked
    heartbeat!("ready", "v20.1.0", "1")
    poll_fleet!(client)
    assert Repo.reload!(stopped).status == :blocked
    heartbeat!("ready", "v20.1.0")
    poll_fleet!(client)
    assert Repo.reload!(episode).owner_ref == "turn:recheck:#{stopped.id}"
  end

  # Eight observers could not start the broker, and two exceeded the
  # briefing budget before sending a prompt. Five had a prior failed
  # setup too. None reached a model or touched an incident.
  for {prior, failure} <- [
        {:original, @relay_exit},
        {:refusal, @relay_exit},
        {:original, {:work_active_input_bytes_overflow, 176_293, 163_840}},
        {:refusal, {:work_active_input_bytes_overflow, 168_562, 163_840}}
      ] do
    test "one restricted observation follows #{elem(failure, 0)} after #{prior}" do
      {episode, client} = observer!(unquote(prior))
      failure = unquote(Macro.escape(failure))
      stopped = launch_stop!(episode, failure)

      {:ok, elsewhere} = Client.new(workspace_ref: "other")
      poll_fleet!(elsewhere)
      assert Repo.reload!(stopped).status == :blocked
      poll_fleet!(client)
      current = Repo.reload!(episode)
      assert current.owner_ref == "turn:recheck:#{stopped.id}"
      assert current.active_input_refs == episode.active_input_refs
      assert Repo.reload!(stopped).cancellation_receipt == stopped.cancellation_receipt
      assert Repo.reload!(stopped).last_error_detail == stopped.last_error_detail
      next = Repo.one!(Session.Query.latest_of_episode(episode.id))
      assert RecheckJob.restricted?(next)
      assert next.id != stopped.session_id

      again = launch_stop!(current, failure)
      poll_fleet!(client)
      assert Repo.reload!(again).status == :blocked
    end
  end

  # Ten observers cleared the first launch checks only to get socket
  # paths too long for the filtered worker. A repeated exit must stop.
  for {prior, failure, network_exit} <- [
        {:lost_read, @relay_exit, @network_exit},
        {:refusal, @relay_exit, @long_network_exit},
        {:original, {:work_active_input_bytes_overflow, 176_293, 163_840}, @network_exit},
        {:refusal, {:work_active_input_bytes_overflow, 168_562, 163_840}, @long_network_exit}
      ] do
    test "a network stop after #{elem(failure, 0)} and #{prior} gets one restricted replacement" do
      {episode, client} = observer!(unquote(prior))
      failure = unquote(Macro.escape(failure))
      stopped = network_stop!(episode, client, failure, unquote(Macro.escape(network_exit)))
      heartbeat!("observer", "v20.1.0", "1")
      poll_fleet!(client)
      assert Repo.reload!(stopped).status == :blocked
      heartbeat!("observer", "v20.1.0")
      poll_fleet!(client)
      current = Repo.reload!(episode)
      assert current.owner_ref == "turn:recheck:#{stopped.id}"
      assert current.active_input_refs == episode.active_input_refs
      assert Repo.reload!(stopped).cancellation_receipt == stopped.cancellation_receipt
      assert RecheckJob.restricted?(Repo.one!(Session.Query.latest_of_episode(episode.id)))

      repeated = launch_stop!(current, @network_exit)
      poll_fleet!(client)
      assert Repo.reload!(repeated).status == :blocked
    end
  end

  test "a network stop alone cannot renew an observation" do
    {episode, client} = observer!(:original)
    stopped = launch_stop!(episode, @network_exit)
    poll_fleet!(client)
    assert Repo.reload!(stopped).status == :blocked
  end

  test "another network error of the same size leaves the failure visible" do
    {episode, client} = observer!(:original)
    other = String.replace(elem(@network_exit, 3), "4a7d7da46d45", "450de0129969")
    stopped = network_stop!(episode, client, @relay_exit, put_elem(@network_exit, 3, other))
    poll_fleet!(client)
    assert Repo.reload!(stopped).status == :blocked
  end

  test "a network stop cannot hide work by the preceding observer" do
    {episode, client} = observer!(:refusal)
    stopped = network_stop!(episode, client, @relay_exit, @network_exit)
    "turn:recheck:" <> parent_id = stopped.turn_ref
    parent = Repo.get!(Ryker.Work.Turn, parent_id)
    Ryker.StateTools.CallLog.record(%{turn: parent}, "list_goals", %{}, {:ok, []}, Repo.now!())
    poll_fleet!(client)
    assert Repo.reload!(stopped).status == :blocked
  end

  # The baseline was complete before a half-hour follow-up. A correction
  # hid its final state from the observer and left only "working" in view.
  test "a saved working state cannot strand an already completed health check" do
    {episode, client, stopped} = stale_observer!(:working)
    assert stopped.candidate_attempt == 1
    poll_fleet!(client)
    assert Repo.reload!(episode).owner_ref == "turn:recheck:#{stopped.id}"
    assert Repo.reload!(stopped).candidate == stopped.candidate
    assert RecheckJob.restricted?(Repo.one!(Session.Query.latest_of_episode(episode.id)))

    repeated = empty_observation!(Repo.reload!(episode), stopped.submission["context"])
    poll_fleet!(client)
    assert Repo.reload!(repeated).status == :blocked
  end

  test "a missing goal beyond the history window gets one fresh observation" do
    {episode, client, stopped} = stale_observer!(:missing)
    poll_fleet!(client)
    assert Repo.reload!(episode).owner_ref == "turn:recheck:#{stopped.id}"
  end

  test "a complete goal already in the briefing cannot justify a second observation" do
    {_episode, client, stopped} = stale_observer!(:completed)
    poll_fleet!(client)
    assert Repo.reload!(stopped).status == :blocked
  end

  test "an observation with the current goal projection cannot repeat on an empty conclusion" do
    {_episode, client, stopped} = stale_observer!(:projected)
    poll_fleet!(client)
    assert Repo.reload!(stopped).status == :blocked
  end

  test "a stale goal cannot authorize a second observation after an unexpected action" do
    {_episode, client, stopped} = stale_observer!(:working)
    Ryker.StateTools.CallLog.record(%{turn: stopped}, "run_action", %{}, {:ok, %{}}, Repo.now!())
    poll_fleet!(client)
    assert Repo.reload!(stopped).status == :blocked
  end

  # A reply disclosed what an offline reinstall could not prove. Two expired
  # timers still looked open after the original replay measurements finished.
  test "a completed timed check gets the missing delivery proof once without accepting an empty answer" do
    {episode, client, turn} = receipt_observer!(:missing)
    poll_fleet!(client)
    next = Repo.reload!(episode)
    assert next.owner_ref == "turn:recheck:#{turn.id}"
    assert RecheckJob.restricted?(Repo.one!(Session.Query.latest_of_episode(episode.id)))
    assert Repo.reload!(turn).candidate == turn.candidate
    assert Repo.reload!(turn).accepted_at == nil
    repeat = empty_observation!(next, turn.submission["context"])
    poll_fleet!(client)
    assert Repo.reload!(repeat).status == :blocked
  end

  test "a verified earlier disclosure permits one scope correction and never counts as current evidence" do
    {episode, _client, turn} = receipt_observer!(:included)
    result = %{delivery: :none, delivery_document: nil, continuation: %{"kind" => "complete"}}

    final = %{
      title: nil,
      pull_request_body: nil,
      settled_inputs: [],
      artifact_refs: [],
      record_refs: []
    }

    check = &Ryker.Work.Recheck.validate(%{episode: episode, turn: &1}, final, result)

    assert {:reject, [correction]} = check.(turn)
    assert correction =~ "cite_source"
    assert correction =~ "unverified"
    assert check.(%{turn | candidate_attempt: 2}) == {:error, :work_recheck_unresolved}
  end

  test "a previous Slack reply without any independent readings cannot trigger another check" do
    {_episode, client, turn} = receipt_observer!(:missing)
    Repo.delete_all(Ryker.StateTools.CallRecord.Query.by_turn_id(turn.id))
    poll_fleet!(client)
    assert Repo.reload!(turn).status == :blocked
  end

  test "a timed check cannot repeat when delivery proof was already included" do
    {_episode, client, turn} = receipt_observer!(:included)
    poll_fleet!(client)
    assert Repo.reload!(turn).status == :blocked
  end

  test "a missing reply receipt cannot authorize a new observation" do
    {episode, client, turn} = receipt_observer!(:missing)
    prior = Repo.get!(Turn, turn.submission["context"]["prior_outcome"]["source_turn_ref"])

    Repo.update!(
      Ecto.Changeset.change(prior, external_receipt_fingerprint: String.duplicate("d", 64))
    )

    poll_fleet!(client)
    assert Repo.reload!(episode).owner_ref == turn.turn_ref
  end

  # One report among six inspected sources cancelled an entire observation
  # before Coop could ask for a corrected list. Its session was already closed.
  test "a closed observation with one reported Slack citation gets one fresh read and keeps its evidence" do
    {episode, client, stopped} = mixed_observer!()

    records =
      episode.id
      |> Records.Record.Query.by_episode_id()
      |> Records.Record.Query.ordered_by_sequence()

    evidence = Repo.all(records)
    assert length(evidence) == 7
    assert Enum.count(evidence, & &1.directly_observed) == 6

    poll_fleet!(client)
    current = Repo.reload!(episode)
    assert current.owner_ref == "turn:recheck:#{stopped.id}"
    assert current.active_input_refs == episode.active_input_refs
    next = Repo.one!(Session.Query.latest_of_episode(episode.id))
    assert next.id != stopped.session_id
    assert RecheckJob.restricted?(next)
    prior = Repo.reload!(stopped)
    assert prior.candidate == stopped.candidate
    assert prior.cancellation_receipt == stopped.cancellation_receipt
    assert Repo.all(records) == evidence

    repeated = citation_stop!(current)
    poll_fleet!(client)
    assert Repo.reload!(repeated).status == :blocked
  end

  test "a missing candidate receipt prevents a citation retry" do
    {_episode, client, stopped} = mixed_observer!()
    Repo.delete_all(CandidateResponse.Query.current_attempt(stopped))
    poll_fleet!(client)
    assert Repo.reload!(stopped).status == :blocked
  end

  test "a citation without its retained diagnostic read cannot support a replacement" do
    {_episode, client, stopped} = mixed_observer!()
    Repo.delete_all(Ryker.StateTools.CallRecord.Query.by_turn_id(stopped.id))
    poll_fleet!(client)
    assert Repo.reload!(stopped).status == :blocked
  end

  test "an action outside the observed reads prevents a citation retry" do
    {episode, client, stopped} = mixed_observer!()
    Ryker.StateTools.CallLog.record(%{turn: stopped}, "run_action", %{}, {:ok, %{}}, Repo.now!())
    poll_fleet!(client)
    assert Repo.reload!(stopped).status == :blocked
    assert Repo.reload!(episode).owner_ref == stopped.turn_ref
  end

  test "a later input keeps a mixed observation with its original owner" do
    {episode, client, stopped} = mixed_observer!()
    current = queue!(episode)
    poll_fleet!(client)
    assert Repo.reload!(stopped).status == :blocked
    assert Repo.reload!(episode).queued_input_refs == current.queued_input_refs
  end

  test "an unresolved observation outside the verified launch history cannot renew itself" do
    {episode, client} = observer!(:original)
    stopped = citation_stop!(episode)
    poll_fleet!(client)
    assert Repo.reload!(stopped).status == :blocked
  end

  test "the only ignored command remains the original verified lost read" do
    {episode, client} = observer!(:lost_read)
    stopped = launch_stop!(episode, @relay_exit)
    poll_fleet!(client)
    assert Repo.reload!(episode).owner_ref == "turn:recheck:#{stopped.id}"
  end

  test "a tool call contradicts a prelaunch failure" do
    {episode, client} = observer!(:original)
    stopped = launch_stop!(episode, @relay_exit)
    Ryker.StateTools.CallLog.record(%{turn: stopped}, "list_goals", %{}, {:ok, []}, Repo.now!())
    poll_fleet!(client)
    assert Repo.reload!(stopped).status == :blocked
  end

  test "an earlier refusal must retain its exact recorded transfer" do
    {episode, client} = observer!(:refusal)
    stopped = launch_stop!(episode, @relay_exit)
    "turn:recheck:" <> parent_id = stopped.turn_ref
    parent = Repo.get!(Ryker.Work.Turn, parent_id)

    Repo.update!(
      Ecto.Changeset.change(parent, cancellation_receipt_fingerprint: String.duplicate("0", 64))
    )

    poll_fleet!(client)
    assert Repo.reload!(stopped).status == :blocked
  end

  test "a different child failure cannot be retried as a gateway refusal" do
    {episode, client} = observer!(:original)

    stopped =
      launch_stop!(episode, put_elem(@relay_exit, 3, "ACP child closed before its response"))

    poll_fleet!(client)
    assert Repo.reload!(stopped).status == :blocked
  end

  test "a worker upgrade cannot change the cause or scope of a stopped observer" do
    {episode, refused} = refused_observer!(:different_failure)
    {:ok, client} = Client.new(workspace_ref: "observer-pool")
    heartbeat!("observer", "20.1.0")
    poll_fleet!(client)
    assert Repo.reload!(episode).owner_ref == refused.turn_ref
  end

  test "an intervening message keeps setup blocked after a worker upgrade" do
    {episode, refused} = refused_observer!(:direct)
    current = queue!(episode)
    {:ok, client} = Client.new(workspace_ref: "observer-pool")
    heartbeat!("observer", "20.1.0")
    poll_fleet!(client)
    assert Repo.reload!(refused).status == :blocked
    assert Repo.reload!(episode).queued_input_refs == current.queued_input_refs
  end

  test "a message admitted after the stop cannot be consumed by a background transfer" do
    episode = alert!()
    stopped = terminal!(episode, "interrupted", :lost_placement)
    current = queue!(episode)
    poll!()
    assert Repo.reload!(stopped).status == :blocked
    assert Repo.reload!(current).queued_input_refs == current.queued_input_refs
  end

  # A reboot alert cleared during the investigation. The adapter later
  # exited before returning an answer, stranding both notices.
  test "a terminal alert and its already admitted recovery are observed together exactly once" do
    episode = alert!()

    stopped =
      terminal!(
        episode,
        "failed",
        {:work_turn_terminal, "failed", "acp_process_error",
         "ACP child closed before its response (exit status 2; stderr 1 lines, 36 bytes, shape 9965618345e4)"},
        fn -> queue!(episode) end
      )

    [update] = Repo.reload!(episode).queued_input_refs
    poll!()
    current = Repo.reload!(episode)
    assert current.owner_ref == "turn:recheck:#{stopped.id}"
    assert current.active_input_refs == episode.active_input_refs ++ [update]
    assert current.queued_input_refs == []
    original = Repo.reload!(stopped)
    assert original.cancellation_receipt == stopped.cancellation_receipt
    assert original.submission == stopped.submission
    assert original.selected_input_refs == episode.active_input_refs
    second = history_stop!(current)
    poll!()
    assert Repo.reload!(second).status == :blocked
  end

  # An app acknowledged an incident by editing its message. The edit was
  # already admitted to the same investigation when the worker restarted.
  test "only the original automated alert and its precisely admitted current edit can transfer" do
    episode = alert!(true, :app)

    stopped =
      terminal!(episode, "interrupted", :lost_placement, fn ->
        queue!(episode, :app, kind: :edit, revision: 2, ts: "1787832000.000100")
      end)

    [edit] = Repo.reload!(episode).queued_input_refs
    poll!()
    resumed = Repo.reload!(episode)
    assert resumed.owner_ref == "turn:recheck:#{stopped.id}"
    assert resumed.active_input_refs == episode.active_input_refs ++ [edit]
    assert resumed.queued_input_refs == []

    assert {:ok, observer} = Custody.claim_next("worker:check", 60, :work)
    assert {:ok, submission} = Ryker.Inspectors.submission(observer)
    current = Enum.filter(submission["context"]["inputs"]["items"], & &1["current"])
    assert [%{"revision" => 2}] = current
  end

  test "an admitted edit cannot skip an unaccounted intermediate revision" do
    episode = alert!()

    stopped =
      terminal!(episode, "interrupted", :lost_placement, fn ->
        notice!(:bot, kind: :edit, revision: 2, ts: "1787832000.000100")
        queue!(episode, :bot, kind: :edit, revision: 3, ts: "1787832000.000100")
      end)

    poll!()
    assert Repo.reload!(stopped).status == :blocked
  end

  test "an unmatched source revision prevents observation even after an admitted edit" do
    episode = alert!()

    stopped =
      terminal!(episode, "interrupted", :lost_placement, fn ->
        queue!(episode, :bot, kind: :edit, revision: 2, ts: "1787832000.000100")
      end)

    notice!(:bot, kind: :edit, revision: 3, ts: "1787832000.000100")
    poll!()
    assert Repo.reload!(stopped).status == :blocked
  end

  for {name, actor, attrs} <- [
        {"a person", :user, []},
        {"a different bot", :bot, [actor: "B2"]},
        {"another installation", :bot, [slack_bot_user_ref: "U2"]},
        {"an edit of a different message", :bot, [kind: :edit, revision: 2]}
      ] do
    test "an update from #{name} cannot join a terminal observation" do
      episode = alert!()

      stopped =
        terminal!(episode, "interrupted", :lost_placement, fn ->
          queue!(episode, unquote(actor), unquote(attrs))
        end)

      poll!()
      assert Repo.reload!(stopped).status == :blocked
    end
  end

  # One alert lost its corrections to rejected output. Its two follow-ups
  # were verified, but a two-input transfer stranded the entire observation.
  test "both admitted updates join the original alert in a single read-only briefing" do
    episode = alert!()

    stopped =
      terminal!(
        episode,
        "failed",
        {:work_turn_terminal, "failed", "output_contract_failed",
         "caller rejected semantic output after 3 attempts"},
        fn ->
          queue!(episode)
          queue!(episode, :bot, ts: "1787832002.000100")
        end
      )

    [first, second] = Repo.reload!(episode).queued_input_refs
    poll!()
    current = Repo.reload!(episode)
    assert current.owner_ref == "turn:recheck:#{stopped.id}"
    assert current.active_input_refs == episode.active_input_refs ++ [first, second]
    assert current.queued_input_refs == []
    assert current.queued_input_order_keys == []
    assert Repo.reload!(stopped).selected_input_refs == episode.active_input_refs
    assert Repo.reload!(stopped).submission == stopped.submission

    assert {:ok, observer} = Custody.claim_next("worker:check", 60, :work)
    assert observer.session.worker_job_document["repository_read_only"]
    assert {:ok, submission} = Ryker.Inspectors.submission(observer)
    inputs = submission["context"]["inputs"]["items"]
    assert Enum.map(inputs, & &1["source_ref"]) == current.active_input_refs
    assert Enum.all?(inputs, & &1["current"])
  end

  # An app started an investigation with an edit. Its next message was
  # already waiting when the worker was interrupted, leaving both stranded.
  test "a current opening edit can be observed with the app's later message" do
    episode = alert!(true, :app, kind: :edit, revision: 2)

    stopped =
      terminal!(episode, "interrupted", :lost_placement, fn -> queue!(episode, :app) end)

    [update] = Repo.reload!(episode).queued_input_refs
    poll!()
    current = Repo.reload!(episode)
    assert current.owner_ref == "turn:recheck:#{stopped.id}"
    assert current.active_input_refs == episode.active_input_refs ++ [update]
    assert current.queued_input_refs == []

    assert {:ok, observer} = Custody.claim_next("worker:check", 60, :work)
    assert {:ok, submission} = Ryker.Inspectors.submission(observer)
    inputs = submission["context"]["inputs"]["items"]
    assert Enum.map(inputs, & &1["revision"]) == [2, 1]
    assert Enum.all?(inputs, & &1["current"])
  end

  test "one update admitted after the stop keeps the whole queue out of the observation" do
    episode = alert!()
    stopped = terminal!(episode, "interrupted", :lost_placement, fn -> queue!(episode) end)
    current = queue!(episode, :bot, ts: "1787832002.000100")
    poll!()
    assert Repo.reload!(stopped).status == :blocked
    assert Repo.reload!(episode).queued_input_refs == current.queued_input_refs
  end

  for {name, content} <- [
        {"an oversized input", %{"text" => String.duplicate("a", 32_768)}},
        {"a file", %{"files" => [%{"id" => "file"}]}}
      ] do
    test "a batch containing #{name} cannot be observed in part" do
      episode = alert!()

      stopped =
        terminal!(episode, "interrupted", :lost_placement, fn ->
          queue!(episode)
          queue!(episode, :bot, ts: "1787832002.000100", content: unquote(Macro.escape(content)))
        end)

      poll!()
      assert Repo.reload!(stopped).status == :blocked
      assert length(Repo.reload!(episode).queued_input_refs) == 2
    end
  end

  test "an explicit human follow-up can still resume a failed observer" do
    episode = alert!()
    history_stop!(episode)
    poll!()
    second = history_stop!(Repo.reload!(episode))
    current = queue!(episode, :user)
    [ref] = current.queued_input_refs

    assert {:ok, {:ok, resumed}} =
             Repo.transaction(fn -> Custody.resume_blocked_in_transaction(current, ref) end)

    assert resumed.owner_ref != second.turn_ref
    assert ref in resumed.active_input_refs
  end

  test "a pending post keeps the alert blocked" do
    episode = alert!()
    stopped = terminal!(episode, "interrupted", :lost_placement)

    Repo.insert!(%Ryker.Delivery.PlatformAction{
      id: Ecto.UUID.generate(),
      episode_id: episode.id,
      turn_id: stopped.id,
      action_ref: "update:1",
      host_slot: "update:1",
      tool: :post_slack_message,
      kind: :message,
      transport: "slack",
      conversation_ref: episode.destination_conversation_ref,
      thread_ref: episode.destination_thread_ref,
      document: %{"message" => "Run finished"},
      intent_fingerprint: String.duplicate("e", 64),
      status: :pending
    })

    poll!()
    assert Repo.reload!(stopped).status == :blocked
  end

  test "a mismatched cancellation fingerprint cannot authorize a new job" do
    episode = alert!()
    stopped = terminal!(episode, "interrupted", :lost_placement)

    Repo.update!(
      Ecto.Changeset.change(stopped, cancellation_receipt_fingerprint: String.duplicate("a", 64))
    )

    poll!()
    assert Repo.reload!(stopped).status == :blocked
  end

  test "a missing pinned job rolls back the entire transfer" do
    episode = alert!(false)
    stopped = history_stop!(episode)
    poll!()
    assert Repo.reload!(stopped).status == :blocked
    assert Repo.reload!(episode).owner_ref == stopped.turn_ref
  end

  # A database rollback stopped an alert before its follow-up reached a worker.
  # The fixed reader was never invoked for tasks already stuck in that state.
  test "an unsubmitted history read can restart once without losing the original stop" do
    episode = alert!()
    stopped = history_stop!(episode)
    poll!()

    resumed = Repo.reload!(episode)
    assert resumed.owner_ref == "turn:recheck:#{stopped.id}"
    assert resumed.active_input_refs == episode.active_input_refs
    assert resumed.queued_input_refs == []
    original = Repo.reload!(stopped)
    assert original.status == :superseded
    assert original.last_error_detail == stopped.last_error_detail
    assert original.cancellation_receipt == stopped.cancellation_receipt

    second = history_stop!(resumed)
    poll!()
    assert Repo.reload!(resumed).owner_ref == second.turn_ref
    assert Repo.reload!(second).status == :blocked
  end

  # The recovery update arrived during the same alert, before Work submitted.
  # The first run has to read both messages or it could act on an old firing.
  test "the alert and its queued update reach the same fresh briefing" do
    episode = alert!()
    stopped = history_stop!(episode)
    current = queue!(episode)
    assert length(current.queued_input_refs) == 1

    poll!()

    resumed = Repo.reload!(current)
    assert resumed.owner_ref == "turn:recheck:#{stopped.id}"
    assert resumed.active_input_refs == current.active_input_refs ++ current.queued_input_refs
    assert resumed.queued_input_refs == []
  end

  test "a new source revision holds a retry until it has been considered" do
    episode = alert!()
    stopped = history_stop!(episode)

    Answers.slack_message!(
      workspace: "T123",
      channel: "C456",
      text: "Run finished",
      ts: "1787832000.000100",
      actor_kind: :bot,
      actor: "B1",
      kind: :edit,
      revision: 2,
      slack_audience: :ambient,
      slack_bot_user_ref: "U1"
    )

    poll!()
    assert Repo.reload!(stopped).status == :blocked
  end

  test "an operator acknowledgement keeps a stopped history read out of recovery" do
    episode = alert!()
    stopped = history_stop!(episode)
    [row] = Ryker.ControlPlane.Failure.Query.blocked_work() |> Repo.all()
    {_, _, stop} = row
    assert {:ok, _left} = FailureDismissals.leave("work", episode.key, stop <> ":stopped", "test")
    poll!()
    assert Repo.reload!(stopped).status == :blocked
  end

  test "a person joining a stopped alert prevents a background restart" do
    episode = alert!()
    stopped = history_stop!(episode)

    Answers.slack_message!(
      workspace: "T123",
      channel: "C456",
      text: "Please investigate",
      ts: "1787832001.000100",
      thread: "1787832000.000100"
    )
    |> Answers.decide!("continue_episode", episode.id)

    poll!()
    assert Repo.reload!(stopped).status == :blocked
  end

  test "another host exception does not release a stopped episode" do
    episode = alert!()
    stopped = history_stop!(episode, KeyError)
    poll!()
    assert Repo.reload!(stopped).status == :blocked
  end

  # Four distinct investigations reached their attempt limit while the two
  # workers rebooted. A sent turn may have performed actions before it stopped.
  test "a confirmed interruption gets a fresh isolated observer once, never a replay" do
    episode = alert!()
    stopped = terminal!(episode, "interrupted", :lost_placement)

    previous =
      Answers.post!(
        %{episode: episode, turn: stopped},
        "Run finished",
        "1787832100.000100",
        Repo.now!()
      )

    old = Repo.get!(Session, stopped.session_id)
    poll!()
    resumed = Repo.reload!(episode)
    assert resumed.owner_ref == "turn:recheck:#{stopped.id}"
    original = Repo.reload!(stopped)
    assert original.status == :superseded
    assert original.cancellation_receipt == stopped.cancellation_receipt
    assert original.last_error_detail == stopped.last_error_detail
    assert original.submission == stopped.submission
    assert Repo.reload!(old).worker_job_document == old.worker_job_document

    {:ok, recheck} = Custody.claim_next("worker:check", 60, :work)
    session = recheck.session
    assert session.id != old.id
    assert session.generation == old.generation + 1
    refute session.coop_session_id
    refute session.workspace_task
    refute session.publication_target
    job = session.worker_job_document
    assert job["job_ref"] == session.external_ref
    assert job["repository_read_only"]
    assert job["egress"] == %{"mode" => "filtered", "rules" => [], "export_destinations" => false}
    assert job["environment"] == %{}
    refute Map.has_key?(job, "runtime")
    assert JobSpec.digest(job) == {:ok, session.worker_job_digest}
    assert session.worker_job_digest != old.worker_job_digest
    assert Repo.reload!(previous) == previous
    assert RecheckJob.restricted?(session)
    refute RecheckJob.restricted?(old)
    refute RecheckJob.restricted?(%{session | worker_job_digest: old.worker_job_digest})
    reopened = put_in(job, ["egress", "export_destinations"], true)
    {:ok, digest} = JobSpec.digest(reopened)

    refute RecheckJob.restricted?(%{
             session
             | worker_job_document: reopened,
               worker_job_digest: digest
           })

    assert JobAuthority.ensure_pinned(session, nil, nil) == {:ok, session}

    # An ordinary rerun would leave the restricted owner namespace.
    assert {:error, _} =
             Custody.request_transfer(
               episode.id,
               episode.key,
               resumed.owner_ref,
               "turn:unrestricted",
               "transfer:unrestricted"
             )

    assert Repo.reload!(episode).owner_ref == resumed.owner_ref
  end

  test "the failed operation alone cannot reopen a worker that completed its turn" do
    episode = alert!()
    stopped = terminal!(episode, "completed", :lost_placement)
    poll!()
    assert Repo.reload!(stopped).status == :blocked
    assert Repo.reload!(episode).owner_ref == stopped.turn_ref
  end

  # A worker never returned a GET. A day after the interruption the orphan
  # sweep recorded it as uncertain, stranding the alert for another ten days.
  test "a lost read of the stopped turn permits only a restricted observation" do
    episode = alert!()
    stopped = terminal!(episode, "interrupted", :lost_placement)
    read = delivered!(stopped, "get_turn", stopped.coop_turn_id)
    poll!()
    assert Repo.reload!(stopped).status == :blocked

    assert ControlPlane.settle_orphaned_commands(DateTime.add(Repo.now!(), 2, :day)) == {:ok, 1}
    lost = Repo.reload!(read)
    assert lost.status == :uncertain
    refute BlockedRecovery.settled_stop?(episode, stopped)
    poll!()
    assert Repo.reload!(episode).owner_ref == "turn:recheck:#{stopped.id}"
    assert Repo.reload!(stopped).cancellation_receipt == stopped.cancellation_receipt
    assert Repo.reload!(lost) == lost
    assert {:ok, observer} = Custody.claim_next("worker:check", 60, :work)
    assert RecheckJob.restricted?(observer.session)
  end

  for {kind, target} <- [{"get_turn", :other}, {"cancel_turn", :same}] do
    test "an uncertain #{kind} for the #{target} turn still blocks observation" do
      episode = alert!()
      stopped = terminal!(episode, "interrupted", :lost_placement)
      turn_id = if unquote(target) == :other, do: "coop-turn:other", else: stopped.coop_turn_id
      delivered!(stopped, unquote(kind), turn_id)
      assert ControlPlane.settle_orphaned_commands(DateTime.add(Repo.now!(), 2, :day)) == {:ok, 1}
      poll!()
      assert Repo.reload!(stopped).status == :blocked
    end
  end

  defp delivered!(stopped, kind, turn_id) do
    worker = heartbeat!("old-worker", "v18.2.0", nil)
    receipt = stopped.cancellation_receipt
    payload = %{"coop_session_id" => receipt["remote_session_id"], "coop_turn_id" => turn_id}

    placement =
      Repo.insert!(%Placement{
        session_id: stopped.session_id,
        worker_id: worker.id,
        generation: 1,
        lease_ref: "lease:#{stopped.id}",
        lease_expires_at: stopped.cancelled_at,
        state: :replaced,
        requirements: %{},
        requirements_fingerprint: Ryker.CanonicalJSON.digest(%{})
      })

    Repo.insert!(%Command{
      placement_id: placement.id,
      worker_id: worker.id,
      session_id: stopped.session_id,
      placement_generation: placement.generation,
      kind: kind,
      payload: payload,
      payload_fingerprint: Ryker.CanonicalJSON.digest(payload),
      idempotency_key: Command.read_key("get_turn"),
      status: :delivered,
      delivered_at: DateTime.add(stopped.cancelled_at, -60, :minute)
    })
  end

  test "a policy refusal is terminal even with a matching worker receipt" do
    episode = alert!()

    stopped =
      terminal!(
        episode,
        "failed",
        {:work_turn_terminal, "failed", "acp_protocol_error", "refused"}
      )

    poll!()
    assert Repo.reload!(stopped).status == :blocked
  end

  # Two follow-ups lost all three corrections to invalid references.
  test "failed correction rounds are eligible for a read-only recheck" do
    episode = alert!()

    stopped =
      terminal!(
        episode,
        "failed",
        {:work_turn_terminal, "failed", "output_contract_failed",
         "caller rejected semantic output after 3 attempts"}
      )

    poll!()
    assert Repo.reload!(episode).owner_ref == "turn:recheck:#{stopped.id}"
  end

  # Two alerts stayed blocked because a host wakeup or a completed sibling
  # verification did not have a Slack inbox row of its own.
  test "a timer verified against an answered wait keeps its exact current input" do
    episode = timer_alert!()

    stopped =
      terminal!(
        episode,
        "failed",
        {:work_turn_terminal, "failed", "output_contract_failed",
         "caller rejected semantic output after 3 attempts"}
      )

    poll!()
    current = Repo.reload!(episode)
    assert current.owner_ref == "turn:recheck:#{stopped.id}"
    assert current.active_input_refs == episode.active_input_refs
  end

  test "an accepted verification in history leaves the subsequent Slack alert current" do
    episode = verified_alert!()
    stopped = terminal!(episode, "cancelled", :work_continuation_deadline_elapsed)
    poll!()
    current = Repo.reload!(episode)
    assert current.owner_ref == "turn:recheck:#{stopped.id}"
    assert current.active_input_refs == episode.active_input_refs
  end

  test "a timer with different instructions cannot borrow an answered wait" do
    episode = timer_alert!()
    stopped = terminal!(episode, "cancelled", :work_continuation_deadline_elapsed)
    alter_host_event!(episode, ["payload", "content", "verification"], "Run finished")
    poll!()
    assert Repo.reload!(stopped).status == :blocked
  end

  test "a verification with a different return message cannot borrow the accepted child" do
    episode = verified_alert!()
    stopped = terminal!(episode, "cancelled", :work_continuation_deadline_elapsed)
    alter_host_event!(episode, ["payload", "text"], "Incident verification is blocked.")
    poll!()
    assert Repo.reload!(stopped).status == :blocked
  end

  test "a wakeup cannot absorb another notification or discard its queue" do
    episode = timer_alert!()
    stopped = terminal!(episode, "cancelled", :work_continuation_deadline_elapsed)
    current = queue!(episode)
    poll!()
    assert Repo.reload!(stopped).status == :blocked
    assert Repo.reload!(episode).queued_input_refs == current.queued_input_refs
  end

  defp alter_host_event!(episode, path, text) do
    [host] =
      for %{kind: :input_admitted, payload: %{"actor_ref" => "system:" <> _}} = event <-
            Ryker.Inspectors.episode_events(episode.key),
          do: event

    payload = put_in(host.payload, path, text)

    Repo.update!(
      Ecto.Changeset.change(host,
        payload: payload,
        fingerprint: Ryker.CanonicalJSON.digest(payload)
      )
    )
  end

  defp timer_alert! do
    episode = alert!()
    claim = source_claim!(episode.id)
    now = Repo.now!()

    {:ok, wait} =
      Records.create(Records.token(claim.turn), "incident-timer", "event_wait", %{
        "deadline_at" => DateTime.to_iso8601(DateTime.add(now, 3600)),
        "event_matcher" => %{
          "type" => "after",
          "delay" => "10m",
          "on_timeout" => "Check backend health."
        },
        "kind" => "after",
        "verification" => "Check backend health."
      })

    deliver!(claim, [wait.ref], wait.continuation)

    {:ok, %{episode: resumed}} =
      Ryker.Waits.EventWaits.resume_at(wait.id, episode.id, DateTime.add(now, 900))

    resumed
  end

  defp verified_alert! do
    episode =
      :bot |> notice!(ts: "1787832000.000100") |> admit!(Ecto.UUID.generate(), "start_episode")

    {:ok, session} =
      WorkSessions.pin_episode(episode.id, "work-read-only", String.duplicate("a", 64),
        repository_ref: "ryker"
      )

    WorkerJob.pin!(session)
    for index <- [1, 2], do: next_notice!(episode, index)
    parent = source_claim!(episode.id)
    [input] = Records.TaskInstruction.current_inputs(parent)

    task =
      TaskOffer.payload(%{
        "purpose" => "verification",
        "return_to_incident" => true,
        "instruction_ref" => input["source_event_id"]
      })

    {:ok, offer} = Records.create(Records.token(parent.turn), "task", "task_offer", task)
    deliver!(parent, [offer.ref])
    queue!(episode, :bot, ts: "1787832003.000100")
    deliver!(source_claim!(episode.id), [])
    child = Ecto.UUID.generate()

    {:ok, _} =
      Episodes.apply(
        EpisodeFixtures.admit_input(%{episode_id: child, linked_episode_id: episode.id})
      )

    workspace =
      task |> Map.drop(~w(kind repository repository_source)) |> Map.put("offer_ref", offer.ref)

    {:ok, {:ok, _}} =
      Repo.transaction(fn ->
        Custody.pin_task_episode_in_transaction(
          child,
          "ryker-contributor",
          String.duplicate("b", 64),
          "ryker",
          workspace
        )
      end)

    offer
    |> Records.Record.Changeset.confirm(%{
      confirmed_at: Repo.now!(),
      confirmed_by_actor_ref: "system:proactive:test",
      confirmed_episode_id: child,
      confirmation_ref: input["source_event_id"],
      status: :confirmed
    })
    |> Repo.update!()

    deliver!(source_claim!(child), [])
    returned = source_claim!(episode.id)
    [verification] = Records.TaskInstruction.current_inputs(returned)
    assert verification["content"]["incident_verification"]["state"] == "complete"
    deliver!(returned, [])
    queue!(episode, :bot, ts: "1787832004.000100")
    next_notice!(episode, 5)
  end

  defp next_notice!(episode, index) do
    deliver!(source_claim!(episode.id), [])
    queue!(episode, :bot, ts: "178783200#{index}.000100")
  end

  defp source_claim!(id) do
    {:ok, claim} = Custody.claim_next("worker:brief", 60, :work)
    assert claim.episode.id == id
    :ok = Ryker.Knowledge.KnowledgeSnapshot.expose(claim, [])
    {:ok, submission} = Ryker.Inspectors.submission(claim)

    {:ok, turn} =
      Custody.freeze_submission(id, claim.turn.turn_ref, claim.lease_ref, submission,
        selected_input_refs: claim.episode.active_input_refs
      )

    %{claim | turn: turn}
  end

  defp deliver!(claim, refs, continuation \\ %{"kind" => "complete"}) do
    reply = %{
      "delivery" => "reply",
      "decision_reason" => nil,
      "message" => "Checking backend health.",
      "outcome" => %{"state" => "complete", "record_refs" => refs, "artifact_refs" => []}
    }

    accepted = Corrections.accept!(claim, reply, continuation)
    Corrections.deliver!(claim, accepted)
  end

  defp terminal!(episode, outcome, reason, before_stop \\ fn -> :ok end, context \\ %{}) do
    {:ok, claim} = Custody.claim_next("worker:work", 60, :work)
    id = episode.id
    ref = episode.owner_ref
    lease = claim.lease_ref

    {schema, version} =
      if reason == :work_recheck_unresolved,
        do: {Final.json_schema(:shadow), "work-final-live-v4"},
        else: {%{"type" => "object"}, "work-final-live-v3"}

    prompt =
      if context == %{},
        do: "Answer the person.",
        else: Ryker.Work.Prompt.build(context, :recheck, nil)

    {:ok, submission} = Submission.new(context, prompt, schema, version)

    {:ok, _} =
      Custody.freeze_submission(id, ref, lease, submission,
        selected_input_refs: episode.active_input_refs
      )

    session = bind_session!(claim)

    {:ok, turn} =
      Custody.bind_turn(
        id,
        ref,
        lease,
        session.generation,
        claim.turn.submit_generation,
        "coop-turn:#{claim.turn.id}"
      )

    before_stop.()

    reason =
      if reason == :lost_placement,
        do: {:work_retry_exhausted, {:coop_session_replacement_required, session.id, 1}},
        else: reason

    {code, detail} = ErrorDetail.describe(reason, :work_execution_failed)
    {:ok, _} = Custody.request_block(id, episode.key, ref, lease, "#{code}: #{detail}")
    {:ok, stop} = Custody.claim_next("worker:stop", 60, :work)

    {:ok, receipt} =
      Cancellation.terminal_receipt(
        session.coop_session_id,
        turn.coop_turn_id,
        outcome,
        OperationKeys.cancel(turn.id, 1),
        "closed",
        OperationKeys.cancel_close(turn)
      )

    {:ok, blocked} = Custody.settle_cancellation(id, episode.key, ref, stop.lease_ref, receipt)

    # Keep the fixture's stop on the same clock as Ecto's input events.
    # A few milliseconds of drift to the test database can invert a pair.
    Repo.update!(
      Ecto.Changeset.change(blocked.turn, cancelled_at: DateTime.utc_now(:microsecond))
    )
  end

  defp poll! do
    poll!(
      state_tools_endpoint: "https://ryker.example/v1/state-tools/mcp",
      state_tools_secret: String.duplicate("s", 32),
      state_tool_capabilities: Ryker.StateTools.Capabilities.default()
    )
  end

  defp poll!(executor_options) do
    {:ok, state} =
      Worker.setup(
        recover_blocked: true,
        dispatcher_options: [
          worker_ref: "worker:recover",
          lease_seconds: 60,
          executor_options: executor_options
        ]
      )

    Worker.poll(state)
  end

  defp poll_fleet!(client) do
    poll!(
      client: client,
      state_tools_endpoint: "https://ryker.example/v1/state-tools/mcp",
      state_tools_secret: String.duplicate("s", 32)
    )
  end

  defp heartbeat!(id, version, relay_version \\ "2") do
    cert = :crypto.hash(:sha256, id) |> Base.encode16(case: :lower)
    {:ok, worker} = CoopWorkers.authorize(id, "observer-pool", cert)
    now = Repo.now!()

    worker
    |> Ryker.CoopFleet.Worker.Changeset.heartbeat(%{
      protocol_version: "2",
      build_version: version,
      clock_at: now,
      last_seen_at: now,
      sandbox_digest: String.duplicate("a", 64),
      state: :eligible,
      capabilities:
        for(
          {name, v} <- [
            {"controller-tools", "1"},
            {"model-proxy", "1"},
            {"controller-tools-relay", relay_version}
          ],
          is_binary(v),
          do: %{"name" => name, "version" => v}
        ),
      capacity: %{
        "state" => "eligible",
        "session_slots_free" => 2,
        "turn_slots_free" => 2,
        "workspace_slots_free" => 2
      }
    })
    |> Repo.update!()
  end

  defp observer!(prior) do
    {:ok, client} = Client.new(workspace_ref: "observer-pool")
    heartbeat!("observer", "v20.1.0")

    episode =
      if prior == :refusal do
        {episode, _refused} = refused_observer!(:direct)
        episode
      else
        episode = controller_alert!()
        original = terminal!(episode, "interrupted", :lost_placement)

        if prior == :lost_read do
          delivered!(original, "get_turn", original.coop_turn_id)

          assert ControlPlane.settle_orphaned_commands(DateTime.add(Repo.now!(), 2, :day)) ==
                   {:ok, 1}
        end

        episode
      end

    poll_fleet!(client)
    current = Repo.reload!(episode)
    assert "turn:recheck:" <> _ = current.owner_ref
    {current, client}
  end

  defp controller_alert! do
    episode = alert!()
    session = Repo.get_by!(Session, episode_id: episode.id)
    job = Map.put(session.worker_job_document, "model_credentials", "controller")
    {:ok, digest} = JobSpec.digest(job)
    session |> Session.Changeset.pin_worker_job(job, digest) |> Repo.update!()
    episode
  end

  defp refused_observer!(failure) do
    episode = controller_alert!()
    terminal!(episode, "interrupted", :lost_placement)
    {:ok, client} = Client.new(workspace_ref: "observer-pool")
    worker = heartbeat!("observer-setup", "v20.1.0")
    poll_fleet!(client)
    Repo.update!(Ecto.Changeset.change(worker, last_seen_at: DateTime.add(Repo.now!(), -61)))
    {:ok, claim} = Custody.claim_next("worker:work", 60, :work)
    {claim.episode, refuse_setup!(claim, failure)}
  end

  defp network_stop!(episode, client, failure, network_exit) do
    stopped = launch_stop!(episode, failure)
    poll_fleet!(client)
    current = Repo.reload!(episode)
    assert current.owner_ref == "turn:recheck:#{stopped.id}"
    launch_stop!(current, network_exit)
  end

  defp receipt_observer!(proof) do
    {episode, client, first} = stale_observer!(:timed)
    poll_fleet!(client)
    current = Repo.reload!(episode)
    assert current.owner_ref == "turn:recheck:#{first.id}"

    {records, goals} =
      Records.recheck_records(current, Repo.one!(Session.Query.latest_of_episode(episode.id)))

    context =
      first.submission["context"] |> Map.merge(%{"current_goals" => goals, "records" => records})

    assert Enum.any?(records, &(&1["kind"] == "event_wait" and &1["status"] == "open"))
    prior = Repo.get!(Turn, context["prior_outcome"]["source_turn_ref"])

    context =
      if proof == :included,
        do: Map.put(context, "prior_reply_delivered_at", DateTime.to_iso8601(prior.delivered_at)),
        else: context

    {current, client, empty_observation!(current, context)}
  end

  defp elapsed_observation!(token) do
    {:ok, wait} =
      Records.create(token, "followup", "event_wait", %{
        "deadline_at" => "2099-12-18T21:55:00Z",
        "event_matcher" => %{
          "type" => "at",
          "at" => "2099-12-18T21:33:00Z",
          "on_timeout" => "Check whether queues drained."
        },
        "kind" => "at",
        "verification" => "Verify the queues and delivery counts after the rejoin."
      })

    deadline = "2021-12-18T21:55:00Z"

    payload =
      put_in(wait.payload, ["event_matcher", "at"], "2021-12-18T21:33:00Z")
      |> Map.put("deadline_at", deadline)

    continuation = Map.put(wait.continuation, "deadline_at", deadline)

    digest =
      Ryker.CanonicalJSON.digest(%{"payload" => payload, "continuation" => continuation})

    Repo.update!(
      Ecto.Changeset.change(wait,
        payload: payload,
        continuation: continuation,
        payload_fingerprint: digest
      )
    )
  end

  defp stale_observer!(view) do
    episode = controller_alert!()
    episode = if view == :timed, do: next_notice!(episode, 1), else: episode

    terminal!(episode, "interrupted", :lost_placement, fn ->
      token = Records.token(Repo.fetch!(Turn.Query.current(episode)))

      if view == :timed, do: elapsed_observation!(token)

      {:ok, _} =
        Records.create(token, "baseline", "goal", %{
          "id" => "baseline",
          "stage" => "planning",
          "kind" => if(view == :timed, do: "schedule", else: "check"),
          "authority" => "read_only",
          "requested_outcome" => "Review the plan and establish affected-service baseline",
          "completion_contract" =>
            "Verify running revision and readiness before apply where observable.",
          "required" => true
        })

      for state <- ["working", "completed"] do
        {:ok, _} =
          Records.create(token, state, "goal_state", %{
            "goal_id" => "baseline",
            "state" => state
          })
      end
    end)

    {:ok, client} = Client.new(workspace_ref: "observer-pool")
    heartbeat!("observer", "v20.1.0")
    poll_fleet!(client)
    network_stop!(Repo.reload!(episode), client, @relay_exit, @long_network_exit)
    poll_fleet!(client)
    current = Repo.reload!(episode)
    context = saved_briefing(view, episode)
    {current, client, empty_observation!(current, context)}
  end

  defp saved_briefing(view, episode) do
    records = Records.retained_records(episode.id)
    earlier = Enum.reject(records, &(&1["payload"]["state"] == "completed"))

    case view do
      :timed ->
        prior = Repo.one!(Turn.Query.by_episode_id(episode.id) |> Turn.Query.having_result())

        %{
          "records" => earlier,
          "prior_outcome" => Records.DerivedContext.delivery_document(prior)
        }

      :missing ->
        %{"records" => []}

      :working ->
        %{"records" => earlier}

      :completed ->
        %{"records" => records}

      :projected ->
        %{"records" => [], "current_goals" => [%{"id" => "baseline", "state" => "completed"}]}
    end
  end

  defp empty_observation!(episode, context) do
    terminal!(
      episode,
      "cancelled",
      :work_recheck_unresolved,
      fn ->
        turn = Repo.fetch!(Turn.Query.current(episode))

        Ryker.StateTools.CallLog.record(
          %{turn: turn},
          "get_work_state",
          %{},
          {:ok, %{}},
          Repo.now!()
        )

        timed = Map.has_key?(context, "prior_outcome")
        if timed, do: Ryker.Fixtures.Cases.read_log!(turn, "1038306 deliveries and empty queues")

        reason =
          if timed do
            "The recheck verified 1,038,306 deliveries and empty queues. Earlier write loss remains unverified."
          else
            "Production passed, but development returned HTTP 503. The baseline review remains open."
          end

        body =
          Jason.encode!(%{
            "decision_reason" => reason,
            "delivery" => "none",
            "message" => nil,
            "title" => nil,
            "outcome" => %{"state" => "complete", "record_refs" => [], "artifact_refs" => []}
          })

        {:ok, _} =
          Custody.stage_candidate(
            episode.id,
            turn.turn_ref,
            turn.lease_ref,
            nil,
            nil,
            body,
            Ryker.Crypto.sha256_hex(body),
            1
          )
      end,
      context
    )
  end

  defp mixed_observer! do
    {episode, client} = observer!(:refusal)
    network_stop!(episode, client, @relay_exit, @long_network_exit)
    poll_fleet!(client)
    current = Repo.reload!(episode)
    {current, client, citation_stop!(current)}
  end

  defp citation_stop!(episode) do
    terminal!(episode, "cancelled", :work_recheck_unresolved, fn ->
      turn = Repo.fetch!(Turn.Query.current(episode))
      excerpt = "connection attempt exhausted its deadline"
      slack = "slack-source:v1:T123:C456:message:1787832000.000100"
      sources = for n <- 1..6, do: Ryker.Fixtures.Cases.read_log!(turn, excerpt, "logs:#{n}")

      refs =
        for {source, n} <- Enum.with_index(sources ++ [slack]) do
          payload = %{
            "claim_id" => "check-#{n}",
            "source_type" => if(source == slack, do: "slack", else: "emisar"),
            "source_name" => "Worker status",
            "source_id" => source,
            "source_excerpt" => excerpt,
            "supersedes" => [],
            "relation" => "supports",
            "observation" => "The worker timed out."
          }

          {:ok, evidence} =
            Records.create(Records.token(turn), "citation-#{n}", "evidence", payload)

          evidence.ref
        end

      body =
        Jason.encode!(%{
          "decision_reason" => "The worker timed out.",
          "delivery" => "none",
          "message" => nil,
          "title" => nil,
          "outcome" => %{"state" => "complete", "record_refs" => refs, "artifact_refs" => []}
        })

      sha = Ryker.Crypto.sha256_hex(body)

      {:ok, _} =
        Custody.stage_candidate(episode.id, turn.turn_ref, turn.lease_ref, nil, nil, body, sha, 1)
    end)
  end

  defp launch_stop!(episode, {:work_active_input_bytes_overflow, _, _} = reason) do
    {:ok, claim} = Custody.claim_next("worker:work", 60, :work)
    session = bind_session!(claim)
    block_setup!(episode, claim, reason, session)
  end

  defp launch_stop!(episode, reason), do: terminal!(episode, "failed", reason)

  defp bind_session!(%{episode: episode, lease_ref: lease, session: session}) do
    {:ok, bound} =
      Custody.bind_session(
        episode.id,
        episode.owner_ref,
        lease,
        session.generation,
        session.create_generation,
        session.coop_session_id || "coop-session:#{session.id}"
      )

    if Ryker.Work.Recheck.recheck?(episode.owner_ref) do
      {:ok, _turn} =
        Custody.bind_state_tools(
          episode.id,
          episode.owner_ref,
          lease,
          @old_gateway,
          String.duplicate("b", 64)
        )
    end

    bound
  end

  defp refuse_setup!(claim, failure) do
    message = "controller job network rules: native account is removed or needs host recovery"
    refusal = {:coop_operation_failed, "network_unavailable", message}

    reason =
      case failure do
        :direct ->
          refusal

        :exhausted ->
          {:work_retry_exhausted, refusal}

        :different_failure ->
          {:coop_operation_failed, "network_unavailable", "network unavailable"}
      end

    block_setup!(claim.episode, claim, reason)
  end

  defp alert!(pin \\ true, actor_kind \\ :bot, options \\ []) do
    entry = notice!(actor_kind, Keyword.merge([ts: "1787832000.000100", thread: nil], options))
    id = Ecto.UUID.generate()
    episode = admit!(entry, id, "start_episode")

    assert {:ok, session} =
             WorkSessions.pin_episode(id, "work-read-only", String.duplicate("a", 64))

    if pin, do: WorkerJob.pin!(session)
    episode
  end

  defp queue!(episode, actor_kind \\ :bot, options \\ []) do
    actor_kind |> notice!(options) |> admit!(episode.id, "continue_episode")
  end

  defp notice!(actor_kind, options) do
    defaults = [
      workspace: "T123",
      channel: "C456",
      text: "Run finished",
      actor_kind: actor_kind,
      actor: "B1",
      slack_audience: :ambient,
      slack_bot_user_ref: "U1",
      ts: "1787832001.000100",
      thread: "1787832000.000100"
    ]

    Answers.slack_message!(Keyword.merge(defaults, options))
  end

  defp admit!(entry, id, action) do
    command =
      EpisodeFixtures.admit_input(%{
        episode_id: id,
        episode_key: "alert:#{id}",
        turn_ref: "turn:#{entry.id}",
        destination: %{
          conversation_ref: entry.destination_conversation_ref,
          thread_ref: entry.destination_thread_ref,
          transport: entry.destination_transport
        },
        actor_ref: "slack:#{entry.actor_kind}:#{entry.actor_ref}",
        revision: entry.revision,
        native_input_id: entry.native_input_id,
        occurred_at: entry.occurred_at,
        payload: %{
          "content" => entry.content,
          "event_kind" => Atom.to_string(entry.event_kind),
          "event_ref" => entry.event_ref,
          "native_input_id" => entry.native_input_id,
          "revision" => entry.revision,
          "source" => %{"kind" => entry.source_kind, "ref" => entry.source_ref}
        }
      })

    assert {:ok, %{episode: episode}} = Episodes.apply(command)
    Answers.decide!(entry, action, id)
    episode
  end

  defp history_stop!(episode, exception \\ MatchError) do
    {:ok, claim} = Custody.claim_next("worker:work", 60, :work)
    site = "lib/ryker/records/derived_context.ex:71: Ryker.Records.DerivedContext.filter/4"

    block_setup!(episode, claim, {:work_host_exception, exception, site})
  end

  defp block_setup!(episode, claim, reason, session \\ nil) do
    {code, detail} = ErrorDetail.describe(reason, :work_execution_failed)

    {:ok, _} =
      Custody.request_block(
        episode.id,
        episode.key,
        episode.owner_ref,
        claim.lease_ref,
        "#{code}: #{detail}"
      )

    {:ok, stop} = Custody.claim_next("worker:stop", 60, :work)

    {:ok, receipt} =
      if session do
        Cancellation.absent_receipt(
          OperationKeys.create(stop.session),
          nil,
          session.coop_session_id,
          "closed",
          OperationKeys.cancel_close(stop.turn)
        )
      else
        Cancellation.absent_receipt(OperationKeys.create(stop.session), nil, nil, nil, nil)
      end

    {:ok, blocked} =
      Custody.settle_cancellation(
        episode.id,
        episode.key,
        episode.owner_ref,
        stop.lease_ref,
        receipt
      )

    blocked.turn
  end
end
