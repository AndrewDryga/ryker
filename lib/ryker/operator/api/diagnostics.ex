defmodule Ryker.Operator.API.Diagnostics do
  @moduledoc "Read-only installation diagnostics. Retained identities and timings, never raw prompts, arguments or results."
  alias Ryker.ControlPlane
  alias Ryker.ConversationRef
  alias Ryker.CoopFleet
  alias Ryker.Episodes
  alias Ryker.Feedback
  alias Ryker.Improvement
  alias Ryker.Ingress
  alias Ryker.Observability
  alias Ryker.Operator.API.{Fleet, Page, Query, Review}
  alias Ryker.Operator.SlackReplay
  alias Ryker.{Repo, Settings}
  alias Ryker.StateTools
  alias Ryker.Work

  @input ~w(id episode_id occurred_at event_kind execution_mode status decision_action
    last_error_code attempt_count next_attempt_at operational_pruned_at)a
  @routing ~w(id input_id generation phase execution_target inserted_at updated_at operational_pruned_at)a
  @delivery ~w(id input_id delivery_ref kind status attempt_count last_error_code delivered_at)a
  @turn ~w(id session_id coop_turn_id status execution_target last_error_code work_attempt_count
    next_attempt_at delivery_ref delivery_attempt_count accepted_at delivered_at cancelled_at
    operational_pruned_at inserted_at updated_at)a
  @usage ~w(id source_id session_id kind generation execution_mode execution_target status
    usage_recorded usage_cost_recorded usage_cost_usd usage_input_tokens usage_output_tokens
    usage_provider_ms usage_host_ms usage_queued_ms measurement_error_code recorded_at)a

  def read("status", _args, _page) do
    case Observability.ready() do
      {state, %{queues: queues, fleet: fleet} = ready} ->
        {:ok,
         %{
           version: to_string(Application.spec(:ryker, :vsn) || "unknown"),
           ready: state == :ok,
           problems: if(state == :ok, do: [], else: Observability.problems(ready)),
           queues: queues,
           fleet:
             Map.take(
               fleet,
               ~w(eligible_workers fresh_workers stale_workers capacity workers
            expired_current_placements event_cursor_lag oldest_queued_command_age_seconds storage)a
             )
         }}

      _unavailable ->
        {:error, :unavailable}
    end
  end

  def read("workers", _args, page), do: Fleet.workers(page)
  def read("worker", args, page), do: Fleet.worker(args["worker_id"], page)
  def read("explain_placement", args, page), do: Fleet.explain(args["session_id"], page)
  def read("flywheel_catalog", _args, _page), do: {:ok, Review.catalog()}
  def read("flywheel_report", _args, page), do: {:ok, Review.report(page)}

  def read("thread", args, page) do
    with {:ok, settings} <- Settings.fetch(),
         workspace when is_binary(workspace) <- settings.slack.workspace_ref do
      conversation = ConversationRef.slack(workspace, args["channel"])
      query = Query.thread(conversation, args["thread_ts"])
      sessions = Query.admission_sessions(query) |> Fleet.sessions(page)

      {:ok,
       %{
         inputs: inputs(query, page),
         admission_sessions: sessions,
         routing: Page.recent(Query.attempts(query), page, @routing),
         routing_delivery: Page.recent(Query.responses(query), page, @delivery)
       }}
    else
      _missing -> {:error, :workspace_not_configured}
    end
  end

  def read("trace", %{"episode_id" => id}, page) do
    with {:ok, episode} <- Repo.fetch(Episodes.Episode.Query.by_id(id)) do
      query = Ingress.Inbox.Entry.Query.by_episode_id(id)

      {:ok,
       %{
         episode: Map.take(episode, ~w(id execution_mode state linked_episode_id owner_kind
          owner_deadline_at history_pruned_at inserted_at updated_at)a),
         inputs: inputs(query, page),
         waits:
           Page.recent(
             Query.waits(id),
             page,
             ~w(id status source_kind poll_after deadline_at last_observed_at resolution_kind)a
           ),
         routing: Page.recent(Query.attempts(query), page, @routing),
         routing_delivery: Page.recent(Query.responses(query), page, @delivery),
         turns: Page.recent(Work.Turn.Query.by_episode_id(id), page, @turn),
         sessions: Fleet.sessions(Work.Session.Query.by_episode_id(id), page),
         tools:
           Page.recent(
             StateTools.CallRecord.Query.latest_by_episode_id(id, Page.size()),
             page,
             ~w(id turn_id tool status called_at answered_at)a,
             :called_at
           )
       }}
    end
  end

  def read("usage", %{"episode_id" => id}, page) do
    with {:ok, _episode} <- Repo.fetch(Episodes.Episode.Query.by_id(id)) do
      {:ok,
       %{
         episode_id: id,
         executions: Page.recent(Query.execution_usage(id), page, @usage, :recorded_at)
       }}
    end
  end

  def read("learning", %{"episode_id" => id}, page) do
    with {:ok, episode} <- Repo.fetch(Episodes.Episode.Query.by_id(id)) do
      {:ok,
       %{
         episode_id: id,
         feedback:
           Page.recent(
             Feedback.Signal.Query.by_episode_id(id),
             page,
             ~w(id kind category value source occurred_at)a
           ),
         diagnoses:
           Page.recent(
             Improvement.Candidate.Query.by_episode_id(id),
             page,
             ~w(id status category step confidence signal_count forgotten_at analyzed_at)a
           ),
         thread_memory: memory(episode, page)
       }}
    end
  end

  def read("models", _args, page) do
    with {:ok, settings} <- Settings.fetch() do
      accounts =
        settings.work.model_accounts |> Enum.sort() |> Enum.drop((page - 1) * Page.size())

      {:ok, %{accounts: Page.from_list(accounts, page, &model/1)}}
    end
  end

  def read("failures", _args, page) do
    start = (page - 1) * Page.size()
    request = %{"page" => Integer.to_string(div(start, 100) + 1)}

    with {:ok, result} <- ControlPlane.FailureProjection.page(request) do
      rows = Enum.drop(result.rows, rem(start, 100))
      {:ok, %{failures: Page.from_list(rows, page, &failure/1, result.older != :none)}}
    end
  end

  def read("replay_status", args, _page) do
    with {:ok, status} <- SlackReplay.fetch(args["input_ref"]) do
      report =
        Map.take(
          status,
          ~w(admission_status episode_id execution_mode replay_input_ref source_input_ref work_status)a
        )

      outcome = status.outcome && Map.take(status.outcome, [:delivery, :status])
      {:ok, Map.put(report, :outcome, outcome)}
    end
  end

  defp inputs(query, page) do
    result = Page.recent(query, page, @input, :occurred_at)

    Map.update!(result, :items, fn rows ->
      Enum.map(rows, &Map.put(&1, :input_ref, "ingress-input:" <> &1.id))
    end)
  end

  defp memory(%{destination_conversation_ref: conversation, destination_thread_ref: thread}, page)
       when is_binary(conversation) and is_binary(thread) do
    memories = Query.memories(conversation, thread)

    entries =
      memories
      |> Page.recent(
        page,
        ~w(id ref kind status scope_kind recall_count last_recalled_at last_reviewed_at expires_at)a
      )

    reviews = Query.reviews(memories) |> Page.recent(page, ~w(id status kind action reviewed_at)a)
    %{entries: entries, reviews: reviews}
  end

  defp memory(_episode, _page), do: nil

  defp model(reference) do
    capacity =
      case CoopFleet.ModelPermits.capacity(reference) do
        {:ok, limits} -> limits
        {:error, _missing} -> nil
      end

    %{reference: reference, access: CoopFleet.ModelAccounts.status(reference), capacity: capacity}
  end

  defp failure(item) do
    item
    |> Map.take(
      ~w(kind ref status episode_id session_id input_id delivery_kind attempt_count stop_code summary updated_at action)a
    )
    |> Map.put(:recovery, recovery(item[:work_recovery]))
  end

  defp recovery(nil), do: nil

  defp recovery(brief),
    do: Map.take(brief, ~w(action fingerprint kind headline next_step workspace_repair_required)a)
end
