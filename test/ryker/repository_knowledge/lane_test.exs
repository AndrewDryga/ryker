defmodule Ryker.RepositoryKnowledge.LaneTest do
  use Ryker.DataCase, async: false
  import Ecto.Query
  alias Ryker.Accounting.Execution
  alias Ryker.ControlPlane.RepositoryProjection
  alias Ryker.CoopFleet.JobTemplates
  alias Ryker.GitHub.Onboarding
  alias Ryker.Inspectors
  alias Ryker.{IntegrationSetup, RepositoryKnowledge, Settings}
  alias Ryker.RepositoryKnowledge.{Dispatcher, Entry, Prompt, Run}
  alias Ryker.Retention.Cleanup
  alias Ryker.TestSupport.{FakeCoopAPI, FakeGitHubRepository}
  alias Ryker.Work.Session

  @actor "control-plane:local"
  @fixtures "test/ryker/repository_knowledge/fixtures"
  # The commit PR 84 read, and later heads of the same default branch.
  @head "783fc4801d274d5ee05feb3fbc5c70981b1bbd7a"
  @merged "1111111111111111111111111111111111111111"
  @pushed "2222222222222222222222222222222222222222"
  @later "3333333333333333333333333333333333333333"

  # The fleet answers every Coop mutation with an operation still running
  # and the worker finishes it a moment later (the fake's asynchronous mode);
  # a fake that answered at once would prove nothing about waiting.
  defmodule API do
    alias Ryker.TestSupport.FakeCoopAPI, as: Fake

    defdelegate prepare_create_session(client, key, policy, ref, source), to: Fake
    defdelegate create_session(client, key, policy, ref, source), to: Fake
    defdelegate get_session(client, id), to: Fake
    defdelegate get_turn(client, session_id, turn_id), to: Fake
    defdelegate cancel_turn(client, session_id, turn_id, key, revision), to: Fake
    defdelegate operation_by_key(client, key), to: Fake

    def submit_frozen_turn(client, session_id, key, revision, submission, nil, []) do
      Agent.update(
        client,
        &Map.update(&1, :submissions, [submission], fn all -> all ++ [submission] end)
      )

      Fake.submit_turn(
        client,
        session_id,
        key,
        revision,
        submission["prompt"],
        submission["output_schema"]
      )
    end

    def validate_frozen_candidate(client, session_id, turn_id, key, _attempt, sha256, verdict),
      do: Fake.validate_candidate(client, session_id, turn_id, key, sha256, verdict)
  end

  # A mirror of a large repository that takes longer than the lease to
  # prepare. Halfway through, a rival worker tries to take the run.
  defmodule SlowPreparationAPI do
    alias Ryker.RepositoryKnowledge.Custody
    alias Ryker.RepositoryKnowledge.LaneTest.API

    def prepare_create_session(client, key, policy, ref, source) do
      # Longer than the test's one-second lease.
      # credo:disable-for-next-line Ryker.Checks.TestNoProcessSleep
      Process.sleep(1_600)
      rival = Custody.claim("knowledge-rival", %{lease_seconds: 60}, ["emisar"])
      send(self(), {:rival_claim, rival})
      API.prepare_create_session(client, key, policy, ref, source)
    end

    defdelegate create_session(client, key, policy, ref, source), to: API
    defdelegate get_session(client, id), to: API
    defdelegate get_turn(client, session_id, turn_id), to: API
    defdelegate cancel_turn(client, session_id, turn_id, key, revision), to: API
    defdelegate operation_by_key(client, key), to: API

    defdelegate submit_frozen_turn(client, session_id, key, revision, submission, gate, extra),
      to: API

    defdelegate validate_frozen_candidate(
                  client,
                  session_id,
                  turn_id,
                  key,
                  attempt,
                  sha,
                  verdict
                ),
                to: API
  end

  # A GitHub that answers one read slowly, once armed: longer than the test's
  # one-second lease. Halfway through, a rival worker tries to take the run.
  defmodule SlowReadRemote do
    alias Ryker.RepositoryKnowledge.Custody
    alias Ryker.TestSupport.FakeGitHubRepository

    defdelegate head(binding, repository), to: FakeGitHubRepository
    defdelegate tree(binding, repository, commit), to: FakeGitHubRepository
    defdelegate recent_commits(binding, repository, commit), to: FakeGitHubRepository
    defdelegate changes(binding, repository, base, head), to: FakeGitHubRepository

    def read(binding, repository, path, ref) do
      if Agent.get_and_update(__MODULE__, &{&1, false}) do
        # credo:disable-for-next-line Ryker.Checks.TestNoProcessSleep
        Process.sleep(1_600)
        rival = Custody.claim("knowledge-rival", %{lease_seconds: 60}, ["emisar"])
        send(self(), {:rival_claim, rival})
      end

      FakeGitHubRepository.read(binding, repository, path, ref)
    end
  end

  # The fleet as a run's stop paths meet it: a source that could not be
  # prepared, a worker that cannot address the session it just created, a
  # submit whose answer was lost before Coop took it, and a submit Coop
  # reports failed. Each fault is armed in the fake's
  # state and fires once; everything else is the asynchronous fake above.
  defmodule StopAPI do
    alias Ryker.RepositoryKnowledge.LaneTest.API

    def get_session(client, id) do
      if fault?(client, :unaddressable),
        do: {:error, {:coop_session_replacement_required, id, 1}},
        else: API.get_session(client, id)
    end

    def submit_frozen_turn(client, session_id, key, revision, submission, gate, extra) do
      if fault?(client, :lost_submit),
        do: {:error, :socket_closed},
        else: API.submit_frozen_turn(client, session_id, key, revision, submission, gate, extra)
    end

    def operation_by_key(client, "ryker:knowledge:submit:" <> _run = key) do
      if fault?(client, :failed_submit) do
        {:ok,
         %{
           "error_code" => "repository_unavailable",
           "id" => "op_submit_failed",
           "method" => "SubmitTurn",
           "state" => "failed"
         }}
      else
        API.operation_by_key(client, key)
      end
    end

    def operation_by_key(client, key), do: API.operation_by_key(client, key)

    def prepare_create_session(client, key, policy, ref, source) do
      if fault?(client, :unprepared),
        do: {:error, :repository_source_unavailable},
        else: API.prepare_create_session(client, key, policy, ref, source)
    end

    defdelegate create_session(client, key, policy, ref, source), to: API
    defdelegate get_turn(client, session_id, turn_id), to: API
    defdelegate cancel_turn(client, session_id, turn_id, key, revision), to: API

    defdelegate validate_frozen_candidate(client, session, turn, key, attempt, sha256, verdict),
      to: API

    # A fault armed with `arm/2` fires on its first use and never again.
    defp fault?(client, fault),
      do: Agent.get_and_update(client, &{Map.get(&1, fault, false), Map.put(&1, fault, false)})

    def arm(client, fault), do: Agent.update(client, &Map.put(&1, fault, true))
  end

  # Every preparation of the session is refused before it reaches the worker.
  defmodule RefusedPreparationAPI do
    alias Ryker.RepositoryKnowledge.LaneTest.API

    def prepare_create_session(_client, _key, _policy, _ref, _source),
      do: {:error, {:coop_worker_source_refused, "AndrewDryga/emisar", "skypjack/entt"}}

    defdelegate create_session(client, key, policy, ref, source), to: API
    defdelegate get_session(client, id), to: API
    defdelegate get_turn(client, session_id, turn_id), to: API
    defdelegate cancel_turn(client, session_id, turn_id, key, revision), to: API
    defdelegate operation_by_key(client, key), to: API

    defdelegate submit_frozen_turn(client, session_id, key, revision, submission, gate, extra),
      to: API

    defdelegate validate_frozen_candidate(client, session_id, turn_id, key, attempt, sha, v),
      to: API
  end

  # No worker takes the repository's sessions.
  defmodule NoWorkerAPI do
    @moduledoc false
    def accepts_session?(_client, _session), do: false
  end

  setup do
    {:ok, snapshot} = Settings.initialize(@actor)

    {:ok, snapshot} =
      Settings.put_repository(
        %{
          ref: "emisar",
          display_name: "AndrewDryga/emisar",
          github_repository: "AndrewDryga/emisar",
          base_branch: "main"
        },
        snapshot.installation.revision,
        @actor
      )

    {:ok, _snapshot} =
      Settings.put_github_binding(
        %{
          name: "emisar",
          repository_ref: "emisar",
          installation_id: 10,
          repository_id: 20,
          ryker_actor_id: 30
        },
        snapshot.installation.revision,
        @actor
      )

    :ok
  end

  # Andrew, 2026-09-27: "those are pretty weak summaries for the repo, should
  # we do something better than that?!" A repository just added gets a
  # document a model wrote from reading it, checked against it.
  #
  # Andrew, 2026-09-28: "Since we refresh repo knowledge daily should we save
  # its state locally instead of DB? I don't want to make daily PRs to update
  # those files." Every write was proposed besides in a draft pull request,
  # and four stood open (emisar#85, ryker#10, coop#17, test#1) for knowledge
  # Ryker already kept and briefed Work with. A finished run is the
  # repository's knowledge at once, and GitHub is only read.
  test "a finished knowledge run becomes the repository's knowledge without a pull request" do
    github!()
    coop = coop!([answer_json()], turn_wait_polls: 2)

    assert Onboarding.run("emisar", api: FakeGitHubRepository) == {:ok, :ready}
    assert repository().onboarding_state == :ready
    assert repository().source_commit == @head

    results = drain(settings(coop))
    assert {:ok, :written} in results

    # GitHub is only read: the head, the tree and the files the answer
    # cites. Nothing is written there, and a RYKER.md the repository holds is
    # never asked for by name.
    assert FakeGitHubRepository.calls() |> Enum.map(&call_kind/1) |> Enum.uniq() |> Enum.sort() ==
             [:head, :read, :recent_commits, :tree]

    refute Enum.any?(FakeGitHubRepository.calls(), &match?({:read, "RYKER.md", _ref}, &1))

    # The model read exactly the default branch head, read-only, alone.
    state = FakeCoopAPI.state(coop)
    assert state.create_sources == [%{"kind" => "commit", "sha" => @head}]
    assert [submission] = state.submissions
    assert submission["contract_version"] == Prompt.contract_version()
    assert submission["output_schema"] == Prompt.output_schema()
    assert submission["prompt"] =~ ~s("name":"AndrewDryga/emisar")
    assert submission["prompt"] =~ ~s("portal/mix.exs")

    # The checked document, which pins no link, is the repository's
    # knowledge until tomorrow's check.
    entry = Inspectors.repository_knowledge("emisar")
    document = entry.document

    assert {entry.phase, entry.document_by, entry.document_commit, entry.error} ==
             {:idle, :model, @head, nil}

    assert String.starts_with?(document, "# RYKER.md\n\nWritten by Ryker from `783fc48` on ")
    assert document =~ "[portal/](portal/) — Elixir/Phoenix control plane"
    assert document =~ "- `./run help` — Lists every contributor command."
    refute document =~ "://"
    refute document =~ @head
    assert entry.reason == "Ryker has no RYKER.md for this repository yet."
    assert DateTime.diff(entry.next_check_at, Repo.now!()) in 86_000..86_400

    # The turn stopped with proof, so cleanup may close its session, and it
    # is metered under the repository's GitHub conversation.
    [run] = Repo.all(from(run in Run, where: run.repository_ref == "emisar"))
    assert {run.status, run.dropped_count} == {:applied, 0}
    assert %DateTime{} = run.remote_stopped_at

    session = Repo.get_by!(Session, execution_kind: :knowledge, knowledge_run_id: run.id)
    assert session.repository_ref == "emisar"
    assert session.repository_source == %{"kind" => "commit", "sha" => @head}

    assert Repo.exists?(
             DateTime.utc_now()
             |> Cleanup.Query.eligible()
             |> Session.Query.by_id(session.id)
           )

    assert Repo.exists?(
             from(execution in Execution,
               where:
                 execution.kind == "knowledge" and execution.source_id == ^run.id and
                   execution.repository_ref == "emisar" and
                   execution.conversation_ref == "github:emisar:repository:20"
             )
           )

    # Written once: nothing is due until tomorrow's check.
    assert Dispatcher.run_once(settings(coop)) == {:ok, :idle}
  end

  # Structural variation of a recorded answer using real public commit subjects,
  # not a claim that a model already inferred this convention for the fixture repo.
  test "a naming observation keeps the history supplied to its run even after a new push" do
    history =
      Jason.decode!(File.read!("testdata/repository_knowledge/commit-history.json"))["commits"]

    refs = history |> Enum.take(2) |> Enum.map(& &1["sha"])
    observed = %{"rule" => "Use an imperative subject.", "source_commits" => refs}
    result = answer() |> Map.put("conventions", [observed]) |> Jason.encode!()
    github!(recent_commits: history)
    ready!()
    coop = coop!([result])
    step_until_submitted!(coop)

    FakeGitHubRepository.update(&%{&1 | head: @pushed, recent_commits: []})
    assert {:ok, :written} in drain(settings(coop))

    [run] = runs()
    assert Prompt.recent_commits(run.prompt) == history
    assert run.manifest["recent_commits"] == length(history)
    assert run.source_commit == @head
    assert run.dropped_count == 0
    entry = Inspectors.repository_knowledge("emisar")
    assert entry.document =~ "Observed in recent commits, not a documented requirement"
    assert entry.document =~ hd(history)["subject"]

    assert Enum.filter(FakeGitHubRepository.calls(), &(call_kind(&1) == :recent_commits)) ==
             [{:recent_commits, @head}]
  end

  test "unavailable commit history waits before submitting knowledge with missing evidence" do
    github!(errors: %{recent_commits: {:error, {:github_onboarding, :rate_limited}}})
    ready!()
    coop = coop!([answer_json()])
    drain(settings(coop), 3)
    assert runs() == []
    assert Map.get(FakeCoopAPI.state(coop), :submissions, []) == []

    FakeGitHubRepository.update(&%{&1 | errors: %{}})
    retry_due!()
    assert {:ok, :written} in drain(settings(coop))
  end

  # Mirroring a large repository before its session can be created can take
  # minutes, and nothing renewed the lease meanwhile: another worker took the
  # run over mid-preparation. The 2026-09-28 review found it in Work first.
  test "a source preparation that outlasts the lease keeps the run" do
    github!()
    coop = coop!([answer_json()], turn_wait_polls: 2)
    assert Onboarding.run("emisar", api: FakeGitHubRepository) == {:ok, :ready}

    results = drain(settings(coop, api: SlowPreparationAPI, lease_seconds: 1))

    assert_received {:rival_claim, {:ok, :idle}}
    assert {:ok, :written} in results
    assert Inspectors.repository_knowledge("emisar").document_by == :model
  end

  # Checking an answer reads the repository's tree and every file it cites
  # from GitHub, which can outlast the lease. The lease was renewed once before
  # the reads, so a slow read let another worker take the run halfway
  # (2026-10-04 review); it is kept throughout, as a source preparation's is.
  test "reading the files an answer cites keeps the run" do
    github!()
    ready!()
    {:ok, _slow} = Agent.start_link(fn -> false end, name: SlowReadRemote)
    coop = coop!([answer_json()])
    step_until_submitted!(coop)
    Agent.update(SlowReadRemote, fn _ -> true end)

    drain(settings(coop, remote: SlowReadRemote, lease_seconds: 1))

    assert_received {:rival_claim, {:ok, :idle}}
    assert Inspectors.repository_knowledge("emisar").document_by == :model
  end

  # tenant's RYKER.md for tenantcorp/tenant-core retried its session 456 times on 2026-10-03,
  # once a minute, and nothing anywhere said why: the step's error was dropped. A submodule
  # Ryker was never given refuses every try alike, and two repositories still tried once a
  # minute all day, 575 times (2026-11-21): the write now stops until the next daily check.
  test "a source no retry can fetch stops the write until the next check, and says why" do
    github!()
    coop = coop!([answer_json()])
    ready!()

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        drain(settings(coop, api: RefusedPreparationAPI), 4)
      end)

    assert log =~ "repository knowledge for emisar stops until the next daily check"
    assert log =~ "skypjack/entt"
    refute log =~ "could not take its next step"

    entry = Inspectors.repository_knowledge("emisar")
    assert {entry.phase, entry.error_code} == {:idle, "repository_knowledge_source_refused"}
    assert entry.error =~ "submodules can't be fetched"
    assert DateTime.diff(entry.next_check_at, Repo.now!()) > 23 * 3_600
    assert Ryker.RepositoryKnowledge.Custody.fetch_outstanding("emisar") == {:error, :not_found}
  end

  # With no worker taking the repository's sessions the write waited a minute
  # at a time for good, the page said only "Writing knowledge" and the log
  # nothing (2026-10-04 review). It says why, logs it once, and waits longer
  # while the cause stays the same.
  test "a write no worker will take says why, once, and waits longer each time" do
    github!()
    coop = coop!([answer_json()])
    ready!()

    log =
      ExUnit.CaptureLog.capture_log(fn -> drain(settings(coop, api: NoWorkerAPI), 3) end)

    entry = Inspectors.repository_knowledge("emisar")
    assert {entry.phase, entry.error_code} == {:write, "repository_knowledge_worker_unavailable"}
    assert entry.error =~ "worker"
    assert log =~ "repository knowledge for emisar waits"
    first = DateTime.diff(entry.next_attempt_at, Repo.now!())

    retry_due!()

    again =
      ExUnit.CaptureLog.capture_log(fn ->
        Dispatcher.run_once(settings(coop, api: NoWorkerAPI))
      end)

    refute again =~ "waits"

    assert DateTime.diff(Inspectors.repository_knowledge("emisar").next_attempt_at, Repo.now!()) >
             first
  end

  # Andrew, 2026-09-27: "also when those are updated?" Once a day each
  # repository is checked; a push that touches no file a teammate reads to
  # learn it costs no model turn, and each rewrite is the knowledge at once.
  test "the daily check rewrites only when the default branch moved and a key file changed" do
    github!()
    changed = Map.put(answer(), "purpose", answer()["purpose"] <> " It is dual-licensed.")
    later = Map.put(answer(), "purpose", answer()["purpose"] <> " It is MIT-licensed.")
    coop = coop!([answer_json(), Jason.encode!(changed), Jason.encode!(later)])
    written!(coop)

    # A push that changed only code: one step, the check, and no turn.
    FakeGitHubRepository.push(@head, @merged, ["portal/apps/emisar/lib/emisar.ex"])
    due!()

    assert drain(settings(coop)) == [{:ok, :step}, {:ok, :idle}]
    assert length(FakeCoopAPI.state(coop).submissions) == 1
    assert Inspectors.repository_knowledge("emisar").phase == :idle

    # A README change is worth a turn, and its document is the knowledge.
    FakeGitHubRepository.push(@head, @pushed, ["README.md", "runner/main.go"])
    due!()
    drain(settings(coop))

    assert length(FakeCoopAPI.state(coop).submissions) == 2
    entry = Inspectors.repository_knowledge("emisar")
    assert entry.reason == "These files changed: README.md."
    assert entry.document =~ "dual-licensed"

    # The next rewrite replaces it the same way.
    FakeGitHubRepository.push(@pushed, @later, ["portal/mix.exs"])
    due!()
    drain(settings(coop))

    assert length(FakeCoopAPI.state(coop).submissions) == 3
    entry = Inspectors.repository_knowledge("emisar")
    assert entry.document =~ "Written by Ryker from `3333333` on "
    assert entry.document =~ "MIT-licensed"
  end

  # A check's reason names the files that changed as GitHub lists them, and a
  # name typed on a Mac keeps each accent apart from its letter. The reason
  # was cut to 512 of what a reader sees as characters, up to twice as many
  # code points as the row's check allows, so the write failed the check
  # (2026-10-08).
  test "a long reason naming changed files is cut to what the row keeps" do
    github!()
    coop = coop!([answer_json(), answer_json()])
    written!(coop)

    accented = String.duplicate("e\u0301", 150)
    paths = for n <- 1..5, do: "guides/#{n}-#{accented}/README.md"
    FakeGitHubRepository.push(@head, @pushed, paths)
    due!()
    drain(settings(coop))

    reason = Inspectors.repository_knowledge("emisar").reason
    assert String.starts_with?(reason, "These files changed: guides/1-")
    assert String.ends_with?(reason, "…")
    assert Ryker.Text.char_length(reason) == 512
  end

  test "a week after the last write, any code change is enough" do
    github!()
    coop = coop!([answer_json(), answer_json()])
    written!(coop)

    # Code only, six days after the write: nothing.
    age!(6)
    FakeGitHubRepository.push(@head, @pushed, ["runner/main.go"])
    due!()
    drain(settings(coop))
    assert length(FakeCoopAPI.state(coop).submissions) == 1

    # Seven days: the same kind of change is read again.
    age!(7)
    due!()
    drain(settings(coop))
    assert length(FakeCoopAPI.state(coop).submissions) == 2

    assert Inspectors.repository_knowledge("emisar").reason ==
             "A week has passed since the last write, and code changed."
  end

  # "Refresh knowledge" on the Repositories page: the same rewrite, at once,
  # whatever the rules say.
  test "refresh writes RYKER.md again at once, and says so while it is being written" do
    github!()
    coop = coop!([answer_json(), answer_json()])
    written!(coop)

    assert RepositoryKnowledge.refresh("emisar", @actor) == {:ok, :requested}
    entry = Inspectors.repository_knowledge("emisar")
    assert {entry.phase, entry.requested_by} == {:write, @actor}
    assert entry.reason == "Someone asked for it on the Repositories page."

    # Asked again while it is under way, it is the same write.
    assert {:ok, _yielded} = Dispatcher.run_once(settings(coop))
    assert RepositoryKnowledge.refresh("emisar", @actor) == {:ok, :already_writing}

    drain(settings(coop))
    assert length(FakeCoopAPI.state(coop).submissions) == 2

    # The rewrite is the repository's knowledge as soon as it is written.
    assert applied_runs() == 2
    assert Inspectors.repository_knowledge("emisar").phase == :idle

    assert RepositoryKnowledge.refresh("missing", @actor) == {:error, :repository_not_found}
  end

  # Review of the knowledge lane, 2026-09-28: every reason GitHub gave was
  # read as one another try would meet again, so a 502 while a refresh
  # someone asked for read the repository gave the refresh up until the
  # next day's check, with nothing on the page to say it had been dropped.
  @tag :capture_log
  test "GitHub failing for a moment keeps a requested refresh, and tries it again shortly" do
    github!()
    coop = coop!([answer_json(), answer_json()])
    written!(coop)
    assert RepositoryKnowledge.refresh("emisar", @actor) == {:ok, :requested}

    FakeGitHubRepository.update(
      &%{&1 | errors: %{head: {:error, {:github_onboarding, :response}}}}
    )

    assert {:ok, _yielded} = Dispatcher.run_once(settings(coop, retry_delay_seconds: 60))

    # The refresh is kept, and the entry says why it waits.
    entry = Inspectors.repository_knowledge("emisar")

    assert {entry.phase, entry.requested_by, entry.error_code} ==
             {:write, @actor, "repository_knowledge_github_unavailable"}

    assert DateTime.diff(entry.next_attempt_at, Repo.now!()) in 55..60

    FakeGitHubRepository.update(&%{&1 | errors: %{}})
    retry_due!()
    drain(settings(coop))

    assert length(FakeCoopAPI.state(coop).submissions) == 2
    assert applied_runs() == 2
  end

  # The outline stands in when no model could finish, and a README Ryker
  # cannot read failed it as if GitHub had not answered, every minute.
  test "the outline stands in without a README Ryker cannot read" do
    github!(files: Map.put(files!(), "README.md", :unreadable))
    ready!()
    invented = Jason.encode!(invented_answer())
    coop = coop!([invented, invented])

    drain(settings(coop), 60)

    outline = Inspectors.repository_knowledge("emisar").document
    assert Inspectors.repository_knowledge("emisar").document_by == :outline
    assert outline =~ "The README does not say what the repository is for."
  end

  test "a removed repository is never checked, and a turn already out is only stopped" do
    github!()
    ready!()
    coop = coop!([answer_json()], turn_wait_polls: 1)

    # The model turn is out at Coop when the repository is removed.
    step_until_submitted!(coop)

    {:ok, _removed} =
      IntegrationSetup.remove_repository("emisar", "control-plane:local",
        storage_root: System.tmp_dir!()
      )

    drain(settings(coop), 40)

    [run] = Repo.all(from(run in Run, where: run.repository_ref == "emisar"))
    assert run.error_code == "repository_knowledge_removed"
    assert %DateTime{} = run.remote_stopped_at
    assert Enum.map(FakeCoopAPI.state(coop).validations, & &1.verdict) == []

    # Due or not, it is never taken up again.
    Repo.update_all(Entry, set: [next_check_at: DateTime.add(DateTime.utc_now(), -60)])
    assert Dispatcher.run_once(settings(coop)) == {:ok, :idle}
  end

  # The model's answer is an input: one that names nothing the repository
  # holds is never accepted. A repository no model ever wrote gets the
  # outline instead, which says what it is.
  test "an answer that names nothing real is refused, and the outline stands in" do
    github!()
    ready!()
    invented = Jason.encode!(invented_answer())
    coop = coop!([invented, invented])

    drain(settings(coop), 60)

    [first, second] =
      Repo.all(from(run in Run, where: run.repository_ref == "emisar", order_by: run.generation))

    assert {first.status, first.error_code} == {:rejected, "repository_knowledge_unusable"}
    assert {second.status, second.error_code} == {:rejected, "repository_knowledge_unusable"}
    assert Enum.map(FakeCoopAPI.state(coop).validations, & &1.verdict) == []

    [_first_prompt, second_prompt] = Enum.map(FakeCoopAPI.state(coop).submissions, & &1["prompt"])
    assert second_prompt =~ "named nothing Ryker"

    outline = Inspectors.repository_knowledge("emisar").document
    assert Inspectors.repository_knowledge("emisar").document_by == :outline
    refute outline =~ "src/"

    entry = Inspectors.repository_knowledge("emisar")
    assert entry.document_by == :outline

    assert entry.error ==
             "RYKER.md is only an outline: the model named nothing Ryker could find in the " <>
               "repository. Ryker tries again with the next daily check, or refresh knowledge."
  end

  # Review of the knowledge lane, 2026-09-28: an answer the custody refuses
  # to keep (larger than a run holds) read as Coop not answering, so the
  # same turn was asked about again and again for a day and a half, left
  # open at the worker, with no start spent. It ends its attempt now: the
  # turn is cancelled and stopped, and the next start is made.
  test "an answer too large to keep ends its attempt, and the next start is made" do
    github!()
    ready!()
    coop = coop!([String.duplicate("a", 131_073), answer_json()])

    drain(settings(coop), 60)

    [first, second] =
      Repo.all(from(run in Run, where: run.repository_ref == "emisar", order_by: run.generation))

    assert {first.status, first.error_code} == {:rejected, "invalid_repository_knowledge"}
    assert %DateTime{} = first.remote_stopped_at
    assert first.stop_receipt["state"] == "cancelled"
    assert first.result == nil

    assert second.status == :applied
    assert length(FakeCoopAPI.state(coop).submissions) == 2
    assert Inspectors.repository_knowledge("emisar").document_by == :model
  end

  # Review of the knowledge lane, 2026-09-28: the rendered RYKER.md had no
  # bound of its own, but both tables keep at most 48 KiB of it. An
  # answer within every limit of the contract can render larger, since each
  # path is written twice in its link, once percent-encoded, and keeping it
  # raised at the database on every step. It is refused as unusable first.
  test "a document too large to keep is refused as unusable, and the next start is made" do
    directories = for n <- 10..49, do: "d#{n}" <> String.duplicate("𝒜", 120)
    github!(tree: Enum.map(directories, &{&1, "tree"}), files: %{})
    ready!()

    large = %{
      answer()
      | "components" =>
          Enum.map(directories, &%{"path" => &1, "what_it_does" => String.duplicate("a", 400)}),
        "build_test_run" => [],
        "deploy_release" => [],
        "conventions" => [],
        "where_to_look" =>
          directories
          |> Enum.take(20)
          |> Enum.map(&%{"task" => String.duplicate("b", 200), "path" => &1}),
        "open_questions" => []
    }

    small = %{large | "components" => Enum.take(large["components"], 1), "where_to_look" => []}
    assert byte_size(Jason.encode!(large)) <= 131_072
    coop = coop!([Jason.encode!(large), Jason.encode!(small)])

    drain(settings(coop), 60)

    [first, second] =
      Repo.all(from(run in Run, where: run.repository_ref == "emisar", order_by: run.generation))

    assert {first.status, first.error_code, first.document} ==
             {:rejected, "repository_knowledge_unusable", nil}

    assert second.status == :applied
    assert Inspectors.repository_knowledge("emisar").document_by == :model
  end

  test "a model's RYKER.md is kept when a rewrite names nothing real" do
    github!()
    invented = Jason.encode!(invented_answer())
    coop = coop!([answer_json(), invented, invented])
    written = written!(coop)

    assert RepositoryKnowledge.refresh("emisar", @actor) == {:ok, :requested}
    drain(settings(coop), 60)

    entry = Inspectors.repository_knowledge("emisar")
    assert {entry.phase, entry.document} == {:idle, written.document}

    assert entry.error ==
             "RYKER.md was not updated: the model named nothing Ryker could find in the " <>
               "repository. Ryker tries again with the next daily check, or refresh knowledge."
  end

  # A repository row counts the tasks people asked for there. Reading the
  # repository for its RYKER.md is none of them: the first console run showed
  # emisar with "1 task" before anyone had asked Ryker anything.
  test "reading a repository for its RYKER.md is not counted as a task there" do
    github!()
    coop = coop!([answer_json()])
    written!(coop)

    assert Repo.exists?(from(session in Session, where: session.execution_kind == :knowledge))
    assert %{items: [%{ref: "emisar", sessions: 0}]} = RepositoryProjection.list(%{})
  end

  # Knowledge ran on the repository's standard Work policy, whose open network
  # let any file in the repository have the model fetch or send something
  # (2026-10-04 review).
  test "a repository is read for its RYKER.md on a job that reaches only the model provider" do
    github!()
    coop = coop!([answer_json()])
    written!(coop)

    session = Repo.get_by!(Session, execution_kind: :knowledge)
    {:ok, snapshot} = Settings.fetch()

    template =
      Enum.find(
        JobTemplates.from_settings(snapshot),
        &(&1.policy_name == session.policy and &1.policy_digest == session.policy_digest)
      )

    assert JobTemplates.execution(snapshot.work, template.purpose, true)["egress"] == %{
             "mode" => "filtered",
             "rules" => [],
             "export_destinations" => false
           }
  end

  # The worker sleeps until the next check falls due, as a UTC DateTime,
  # whatever shape the database's aggregate came back in.
  test "the lane sleeps until the next check falls due" do
    github!()
    coop = coop!([answer_json()])
    written!(coop)

    due = Dispatcher.next_due_at(DateTime.add(DateTime.utc_now(), -1, :second))
    assert %DateTime{time_zone: "Etc/UTC"} = due
    assert DateTime.diff(due, Repo.now!()) in 86_000..86_400
  end

  # -- Helpers ---------------------------------------------------------------------

  # A run that ends without a document still has to say why, with the proof
  # that nothing it started is still running at the worker, before the next
  # start may be made. None of these stops was reached by a test before
  # (2026-10-04 review), and each is the only way out of its state.
  # The Repositories page redraws when a repository's knowledge entry
  # changes. Until 2026-10-08 no test held a change to announcing itself.
  test "a check asked for a repository reaches the pages that show it" do
    :ok = RepositoryKnowledge.subscribe()
    assert RepositoryKnowledge.check_soon("ryker") == :ok
    assert_receive {:repository_knowledge_updated, "ryker"}
  end

  describe "a run that ends without a document" do
    setup do
      github!()
      :ok
    end

    test "a session create Coop reports failed stops the run on that proof" do
      ready!()
      coop = coop!([answer_json()], fail_first_operation: true)

      drain(settings(coop))

      [failed, written] = runs()
      assert failed.error_code == "repository_knowledge_worker_refused"

      assert %{
               "kind" => "failed_operation",
               "phase" => "create",
               "method" => "CreateRemoteSession"
             } =
               failed.stop_receipt

      assert written.status == :applied
    end

    # Eight repository reads in the three weeks to 2026-10-12 ended because the worker refused
    # them (box image not built, its agent closed, no network setup) and each said "the model
    # stopped before it answered", which sent the reader to the provider. On 2026-10-11 the
    # bundled worker refused every read for hours because its restricted network was not set up.
    test "a worker without the restricted network a read needs says so, not that the model stopped" do
      ready!()

      coop =
        coop!([answer_json()],
          fail_first_operation: %{
            "error_code" => "network_unavailable",
            "error_detail" =>
              "network_unavailable: this host is not set up for filtered runs with this Docker " <>
                "and these agents — run 'coop net setup' first"
          }
        )

      drain(settings(coop))

      [failed, written] = runs()
      assert failed.error_code == "repository_knowledge_network_unavailable"
      assert written.status == :applied

      assert RepositoryKnowledge.failure(:repository_knowledge_network_unavailable) =~
               "the worker could not prepare the restricted network"

      refute RepositoryKnowledge.failure(:repository_knowledge_worker_refused) =~ "model"
    end

    @account_refusal %{
      "error_code" => "network_unavailable",
      "error_detail" =>
        "network_unavailable: controller job network rules: native account is removed or needs host recovery"
    }

    # Retrying a failed GitHub read for the fallback outline should not spend
    # a second job on a worker that already refused this account.
    test "the first outline can retry GitHub without repeating a refused account" do
      ready!()
      coop = coop!([answer_json()], fail_first_operation: @account_refusal)
      settings = settings(coop, retry_delay_seconds: 60)

      FakeGitHubRepository.update(
        &%{&1 | errors: %{read: {:error, {:github_onboarding, :response}}}}
      )

      drain(settings)
      retry_due!()
      drain(settings)
      assert length(runs()) == 1

      assert Inspectors.repository_knowledge("emisar").error_code ==
               "repository_knowledge_github_unavailable"

      FakeGitHubRepository.update(&%{&1 | errors: %{}})
      retry_due!()
      drain(settings)
      entry = Inspectors.repository_knowledge("emisar")
      assert entry.document_by == :outline
      assert entry.error_code == "repository_knowledge_account_unavailable"
      assert [%{status: :rejected}] = runs()
    end

    # Three repositories spent both daily starts on a worker account refusal for
    # days. Network setup had already passed, so repeating it could not help.
    test "a refused native account keeps the last document until recovery or the next check" do
      old = written!(coop!([answer_json()]))
      coop = coop!([answer_json()], fail_first_operation: @account_refusal)

      assert RepositoryKnowledge.refresh("emisar", @actor) == {:ok, :requested}
      drain(settings(coop))

      entry = Inspectors.repository_knowledge("emisar")
      assert entry.error_code == "repository_knowledge_account_unavailable"
      assert entry.error =~ "worker"
      assert entry.error =~ "model account"
      assert entry.phase == :idle
      assert DateTime.diff(entry.next_check_at, Repo.now!()) > 86_000
      assert entry.document_run_id == old.document_run_id
      assert [_, %{status: :rejected, stop_receipt: %{"kind" => "failed_operation"}}] = runs()

      assert RepositoryKnowledge.refresh("emisar", @actor) == {:ok, :requested}
      drain(settings(coop))
      assert applied_runs() == 2
      assert is_nil(Inspectors.repository_knowledge("emisar").error_code)
    end

    test "a session the worker cannot address before the turn is sent is given up" do
      ready!()
      coop = coop!([answer_json()])
      StopAPI.arm(coop, :unaddressable)

      drain(settings(coop, api: StopAPI))

      [given_up, written] = runs()
      assert given_up.error_code == "repository_knowledge_session_unaddressable"

      assert %{
               "kind" => "never_submitted",
               "reason" => "coop_session_replacement_required",
               "session" => "unaddressable"
             } = given_up.stop_receipt

      assert is_nil(given_up.submit_revision)
      assert written.status == :applied
    end

    test "a run that ended before its session was asked for stops with nothing to stop" do
      ready!()
      coop = coop!([answer_json()])
      StopAPI.arm(coop, :unprepared)

      # Preparing the source fails, so the run exists and nothing was created.
      run_until!(settings(coop, api: StopAPI), fn ->
        runs() != [] and not Map.get(FakeCoopAPI.state(coop), :unprepared)
      end)

      [run] = runs()
      end!(run)

      run_until!(settings(coop, api: StopAPI), fn ->
        not is_nil(Repo.get!(Run, run.id).remote_stopped_at)
      end)

      [stopped | _next] = runs()
      assert stopped.stop_receipt == %{"kind" => "never_created"}
      refute "ryker:knowledge:create:#{run.id}" in FakeCoopAPI.state(coop).create_keys
    end

    test "a run that ended before its turn was sent stops on Coop's word that no submit exists" do
      ready!()
      coop = coop!([answer_json()])
      StopAPI.arm(coop, :lost_submit)

      # The submit's answer is lost before Coop took it; the step tries again
      # later, and the attempt ends meanwhile.
      run_until!(settings(coop, api: StopAPI), fn ->
        not Map.get(FakeCoopAPI.state(coop), :lost_submit)
      end)

      [run] = runs()
      assert is_nil(run.coop_turn_id)
      end!(run)

      run_until!(settings(coop, api: StopAPI), fn ->
        not is_nil(Repo.get!(Run, run.id).remote_stopped_at)
      end)

      [stopped | _next] = runs()

      assert %{"kind" => "never_submitted", "session_id" => session_id, "submit_revision" => _} =
               stopped.stop_receipt

      assert is_binary(session_id)
      assert Map.get(FakeCoopAPI.state(coop), :submissions, []) |> length() <= 1
    end

    test "a submit Coop reports failed stops the run on that proof" do
      ready!()
      coop = coop!([answer_json()])
      StopAPI.arm(coop, :failed_submit)

      drain(settings(coop, api: StopAPI))

      [failed, written] = runs()
      assert failed.error_code == "repository_knowledge_worker_refused"

      assert %{"kind" => "failed_operation", "phase" => "submit", "method" => "SubmitTurn"} =
               failed.stop_receipt

      assert written.status == :applied
    end

    test "a turn past its time is cancelled and the run stops once Coop says it ended" do
      ready!()
      coop = coop!([answer_json(), answer_json()], turn_wait_polls: 1_000)
      step_until_submitted!(coop)
      [run] = runs()
      started!(run, -120)

      # The turn is cancelled, then waited for until Coop says it ended.
      timed_out = settings(coop, execution_timeout_seconds: 60)

      run_until!(timed_out, fn -> not is_nil(Repo.get!(Run, run.id).remote_stopped_at) end)

      [stopped | _next] = runs()
      assert stopped.error_code == "repository_knowledge_execution_timeout"
      assert %DateTime{} = stopped.remote_stopped_at
      assert stopped.stop_receipt["state"] == "cancelled"
      assert FakeCoopAPI.state(coop).turn["state"] == "cancelled"
    end

    test "a run no turn of which can still be running is closed on the clock alone" do
      ready!()
      coop = coop!([answer_json(), answer_json()], turn_wait_polls: 1_000)
      step_until_submitted!(coop)
      [run] = runs()
      started!(run, -(24 * 3_600 + 1_800 + 60))

      run_until!(settings(coop), fn -> not is_nil(Repo.get!(Run, run.id).remote_stopped_at) end)

      [closed | _next] = runs()
      assert closed.error_code == "repository_knowledge_attempt_expired"

      assert %{"kind" => "attempt_expired", "closed_after_seconds" => 88_200} =
               closed.stop_receipt

      assert closed.stop_receipt["turn_id"] == Repo.get!(Run, run.id).coop_turn_id
    end
  end

  defp runs do
    Repo.all(
      from(run in Run,
        where: run.repository_ref == "emisar",
        order_by: [asc: run.inserted_at, asc: run.id]
      )
    )
  end

  # The attempt ended while nothing was out at the worker yet, as
  # `Custody.end_attempt/3` ends a run that had not started.
  defp end!(run) do
    Repo.update_all(from(row in Run, where: row.id == ^run.id),
      set: [status: :stale, error_code: "repository_knowledge_superseded"]
    )
  end

  defp started!(run, seconds) do
    Repo.update_all(from(row in Run, where: row.id == ^run.id),
      set: [started_at: DateTime.add(DateTime.utc_now(), seconds, :second)]
    )
  end

  # Takes due steps, each made due at once, until `done?` holds.
  defp run_until!(settings, done?, limit \\ 20) do
    Enum.reduce_while(1..limit, nil, fn pass, _ ->
      retry_due!()
      {:ok, _result} = Dispatcher.run_once(settings)

      cond do
        done?.() -> {:halt, :ok}
        pass == limit -> flunk("still not done after #{limit} steps")
        true -> {:cont, nil}
      end
    end)
  end

  defp github!(options \\ []) do
    start_supervised!(
      {FakeGitHubRepository,
       Keyword.merge([head: @head, tree: tree!(), files: files!()], options)}
    )
  end

  # Set up as onboarding leaves it, with its first check asked for.
  defp ready! do
    assert Onboarding.run("emisar", api: FakeGitHubRepository) == {:ok, :ready}
  end

  # Set up and written by the model.
  defp written!(coop) do
    ready!()
    drain(settings(coop))
    entry = Inspectors.repository_knowledge("emisar")
    assert entry.document_by == :model
    entry
  end

  defp applied_runs do
    Repo.aggregate(
      from(run in Run, where: run.repository_ref == "emisar" and run.status == :applied),
      :count
    )
  end

  defp due!,
    do: Repo.update_all(Entry, set: [next_check_at: DateTime.add(DateTime.utc_now(), -60)])

  defp retry_due!,
    do: Repo.update_all(Entry, set: [next_attempt_at: DateTime.add(DateTime.utc_now(), -60)])

  defp age!(days) do
    Repo.update_all(Entry,
      set: [document_at: DateTime.add(DateTime.utc_now(), -days * 86_400 - 60)]
    )
  end

  defp step_until_submitted!(coop) do
    Enum.reduce_while(1..20, nil, fn _pass, _ ->
      {:ok, _result} = Dispatcher.run_once(settings(coop))

      if Map.get(FakeCoopAPI.state(coop), :submissions, []) != [],
        do: {:halt, :ok},
        else: {:cont, nil}
    end)
  end

  defp repository, do: Enum.find(Settings.fetch!().repositories, &(&1.ref == "emisar"))

  # What GitHub was asked, without its arguments: `:head`, `:tree`, `:read`.
  defp call_kind(call) when is_tuple(call), do: elem(call, 0)
  defp call_kind(call), do: call

  defp settings(coop, overrides \\ []) do
    Map.merge(
      %{
        api: API,
        client: coop,
        remote: FakeGitHubRepository,
        worker_ref: "knowledge-test",
        poll_interval_ms: 100,
        idle_interval_ms: 10_000,
        execution_timeout_seconds: 1_800,
        lease_seconds: 300,
        step_delay_seconds: 0,
        retry_delay_seconds: 0
      },
      Map.new(overrides)
    )
  end

  defp coop!(answers, options \\ []) do
    {:ok, coop} =
      FakeCoopAPI.start_link(
        answers,
        Keyword.merge(
          [async_create: true, async_submit: true, async_operations_running: true],
          options
        )
      )

    coop
  end

  # Runs the queue until it has nothing to do, as the worker would.
  defp drain(settings, limit \\ 40) do
    Enum.reduce_while(1..limit, [], fn _pass, results ->
      case Dispatcher.run_once(settings) do
        {:ok, :idle} = idle -> {:halt, results ++ [idle]}
        {:ok, %Entry{}} -> {:cont, results ++ [{:ok, :step}]}
        result -> {:cont, results ++ [result]}
      end
    end)
  end

  defp answer,
    do: Path.join([@fixtures, "emisar", "answer.json"]) |> File.read!() |> Jason.decode!()

  defp answer_json, do: Jason.encode!(answer())

  defp invented_answer do
    %{
      answer()
      | "components" => [%{"path" => "src/", "what_it_does" => "The source."}],
        "build_test_run" => [
          %{"command" => "make test", "what_it_does" => "Tests.", "source_file" => "Makefile"}
        ]
    }
  end

  defp tree! do
    [@fixtures, "emisar", "tree.tsv"]
    |> Path.join()
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(fn line ->
      [type, path] = String.split(line, "\t", parts: 2)
      {path, type}
    end)
  end

  defp files! do
    root = Path.join([@fixtures, "emisar", "files"])

    root
    |> Path.join("**")
    |> Path.wildcard(match_dot: true)
    |> Enum.filter(&File.regular?/1)
    # A harvested .exs is kept as .exs.fixture, so ExUnit does not take it
    # for a test file.
    |> Map.new(
      &{&1 |> Path.relative_to(root) |> String.trim_trailing(".fixture"), File.read!(&1)}
    )
  end
end
