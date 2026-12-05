defmodule Ryker.Evals.LearningProbe do
  @moduledoc """
  An authored, held-out question through ordinary Work after a learning replay.

  Called only by LearningRunner after its disposable-database qualification and
  successful batches. This does not qualify admission decisions, explicit memory
  search, cross-channel recall, or public Slack delivery. No learning dispatcher
  runs after the question is admitted.
  """
  import Ecto.Query
  alias Ryker.{Admission, CanonicalJSON, Repo}
  alias Ryker.Admission.Decision
  alias Ryker.Delivery.Adapters
  alias Ryker.Evals.{Evidence, LearningQuality, SessionCleanup, SlackDeliveryPublisher}
  alias Ryker.Ingress.{Inbox, Input}
  alias Ryker.Ingress.Inbox.Entry
  alias Ryker.Knowledge.KnowledgeExposure
  alias Ryker.Learning.LearningRun
  alias Ryker.Work.{Session, Turn}

  @doc false
  def run(probe, settings, source_id, sources, judge_options) do
    question = probe.question
    source = Repo.get!(Entry, source_id)
    before_runs = Repo.aggregate(LearningRun, :count)
    # The state the world's inert publishers keep (`Ryker.Evals.DeliveryPublisher`).
    {:ok, publisher} =
      Agent.start_link(fn ->
        %{deliveries: %{}, lose_next_response: 0, order: [], receipts: %{}}
      end)

    try do
      {:ok, episode} = admit(source, question, settings)
      outcome = work(settings, 120)
      turn = Repo.one!(from(t in Turn, where: t.episode_id == ^episode.id))
      delivery = deliver(publisher)
      cleanup = cleanup(settings, 20)
      turn = Repo.get!(Turn, turn.id)
      session = Repo.get!(Session, turn.session_id)
      exposures = Repo.all(from(e in KnowledgeExposure, where: e.session_id == ^session.id))

      {retrieval, recall_passed, control_clean?} = measure_recall(probe, turn, exposures)
      execution_passed = control_clean? and settled?(turn, cleanup, before_runs)
      answer_quality = assess_answer(execution_passed, turn, probe, sources, judge_options)

      %{
        provenance: "authored held-out question; not a recorded source or expected model answer",
        scope:
          "same conversation, new live-mode episode, forced host routing; only an inert publisher is configured",
        proof: "ordinary Work automatic recall and validation; inert delivery only",
        not_qualified: [
          "explicit search_memory invocation",
          "cross-channel recall"
        ],
        question: question,
        question_sha256: CanonicalJSON.digest(question),
        episode_id: episode.id,
        outcome: inspect(outcome, printable_limit: 4000),
        delivery: inspect(delivery),
        cleanup: cleanup,
        turn: Evidence.record(turn),
        session: Evidence.record(session),
        condition: probe.condition,
        retrieval: retrieval,
        knowledge_exposures: Enum.map(exposures, &Evidence.record/1),
        execution_passed: execution_passed,
        answer_quality: answer_quality,
        passed: execution_passed and recall_passed and answer_quality.status == :passed
      }
    after
      Agent.stop(publisher)
    end
  end

  defp measure_recall(probe, turn, exposures) do
    shown =
      get_in(turn.submission || %{}, ["context", "operator_context", "continuity", "knowledge"]) ||
        []

    retrieval =
      if probe.expected do
        LearningQuality.retrieval(
          probe.expected,
          Enum.map(shown, &{&1["source_ref"], &1["version"]})
        )
      end

    case {probe.condition, retrieval} do
      {:without_topics, _} -> {retrieval, true, shown == [] and exposures == []}
      {:with_topics, %{hits: hits}} -> {retrieval, hits > 0, true}
      {:with_topics, nil} -> {nil, exposures != [], true}
    end
  end

  defp settled?(turn, cleanup, before_runs) do
    turn.status == :settled and turn.delivered_at != nil and cleanup == :discarded and
      Repo.aggregate(LearningRun, :count) == before_runs
  end

  defp assess_answer(true, turn, probe, sources, judge_options) do
    answer = (turn.delivery_document || %{})["message"]
    LearningQuality.assess(probe, sources, answer, judge_options)
  end

  defp assess_answer(false, _turn, _probe, _sources, _judge_options) do
    %{status: :unassessed, checks: [], reason: :execution_failed, judgment: nil}
  end

  defp admit(source, question, settings) do
    id = "learning-probe:" <> Ecto.UUID.generate()
    now = DateTime.utc_now()

    with {:ok, input} <-
           Input.new(%{
             actor: %{kind: :user, ref: "learning-evaluation-author"},
             content: %{"text" => question},
             destination: %{
               transport: source.destination_transport,
               conversation_ref: source.destination_conversation_ref,
               thread_ref: source.destination_thread_ref
             },
             event_kind: :message,
             event_ref: id,
             native_input_id: id,
             occurred_at: now,
             occurred_at_source: :ingress,
             revision: 1,
             source: %{kind: source.source_kind, ref: source.source_ref},
             source_capabilities: %{},
             source_item_ref: nil
           }),
         {:ok, %{entry: entry}} <-
           Inbox.record(input,
             execution_mode: :live,
             work_profile: %{
               policy: settings.policy,
               policy_digest: settings.policy_digest,
               repository_ref: nil
             }
           ),
         {:ok, %{entry: %{id: claimed_id}, lease_ref: lease}} <-
           Inbox.claim_next("learning-probe-admission", Repo.now!(), 300),
         true <- claimed_id == entry.id,
         {:ok, context} <-
           Admission.context(Inbox.ref(entry),
             lease_ref: lease,
             now: now,
             continuation_window: 30 * 60,
             history_window: 30 * 24 * 60 * 60
           ),
         {:ok, result} <-
           Admission.commit(
             context,
             %Decision{
               action: :start_episode,
               episode_ref: nil,
               relation: :unrelated,
               reason: "Authored held-out recall evaluation; routing is not under test.",
               repository_source: nil,
               work_class: :standard
             },
             id,
             lease_ref: lease,
             work_policy: %{
               name: settings.policy,
               digest: settings.policy_digest,
               repository_ref: nil
             }
           ) do
      {:ok, result.episode}
    else
      error -> {:error, {:learning_probe_admission, inspect(error)}}
    end
  end

  # Normal Work keeps its own poll, lease and retry budgets. Do not move durable
  # retry clocks or reinterpret a pending remote operation as another model run.
  defp work(_settings, 0), do: {:error, :probe_poll_budget_exhausted}

  defp work(settings, left) do
    case Ryker.Work.Dispatcher.run_once(
           worker_ref: "learning-probe-work",
           executor_options: [
             api: settings.api,
             client: settings.client,
             require_project_isolation: true,
             require_repository_read_only: true,
             platform_tools: []
           ]
         ) do
      {:ok, {:executed, value}} ->
        {:ok, {:executed, value}}

      {:ok, {:blocked, value}} ->
        {:ok, {:blocked, value}}

      {:error, reason} ->
        {:error, reason}

      {:ok, {:deferred, {:work_poll_window_elapsed, _}}} ->
        Process.sleep(1000)
        work(settings, left - 1)

      {:ok, {:deferred, value}} ->
        {:ok, {:deferred, value}}

      _ ->
        Process.sleep(1000)
        work(settings, left - 1)
    end
  end

  defp deliver(publisher) do
    {:ok, adapters} =
      Adapters.new(%{
        "slack" => %{
          binding: publisher,
          message_publisher: SlackDeliveryPublisher,
          reaction_publisher: SlackDeliveryPublisher
        }
      })

    Ryker.Delivery.Dispatcher.run_once(
      worker_ref: "learning-probe-delivery",
      kind: :message,
      adapters: adapters
    )
  end

  defp cleanup(settings, passes) do
    options = [api: settings.api, client: settings.client, worker_ref: "learning-probe-cleanup"]

    case SessionCleanup.drain(options, passes) do
      :ok -> :discarded
      {:error, _reason} -> :unfinished
    end
  end
end
