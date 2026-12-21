defmodule Ryker.ControlPlane.LearningActivity do
  @moduledoc """
  The Learning page's read model: whether background learning runs here, the
  messages it has not read yet, the batches that need a person, what it did
  recently, the handovers that could not be saved, and one batch with its
  frozen attempts, each linked to its learning card on the Timeline. Read-only.
  """
  alias Ryker.Config
  alias Ryker.ControlPlane.{Activity, ConversationMemory, ConversationProjection}
  alias Ryker.ControlPlane.{LearningActivity, LearningRequests, PagedRelation, Paths}
  alias Ryker.ControlPlane.RepositoryNames
  alias Ryker.InspectionRedactor
  alias Ryker.Knowledge
  alias Ryker.Learning
  alias Ryker.Repo
  alias Ryker.Settings
  alias Ryker.Slack
  alias Ryker.Wording

  @page_size 20
  @states ~w(queued running applied no_change deferred superseded dropped)a
  # The recent list's outcome filter, in the order the page offers it; the
  # batches that need a person are listed on their own, so no outcome here
  # includes them.
  @outcomes [
    {"updated", [:applied]},
    {"no_change", [:no_change]},
    {"in_progress", [:queued, :running]},
    {"sources_changed", [:superseded]}
  ]
  @query_keys ~w(batch attempt_page outcome page attention_page handover_page)

  @doc "The query keys the Learning page reads."
  def query_keys, do: @query_keys

  @doc "The recent list's outcome filters, in the order the page offers them."
  def outcomes, do: Enum.map(@outcomes, &elem(&1, 0))

  def project(params) do
    queue = queue_status()
    secrets = InspectionRedactor.configured_secrets()
    enabled = not is_nil(Config.get_env(:learning))
    worker_running = not is_nil(Process.whereis(Learning.Runtime))
    outcome = if List.keymember?(@outcomes, params["outcome"], 0), do: params["outcome"], else: ""
    selected = selected_batch(params, secrets)

    recent_statuses =
      case List.keyfind(@outcomes, outcome, 0) do
        {_outcome, statuses} -> statuses
        nil -> @states -- [:deferred]
      end

    %{
      state:
        state(
          setting_enabled(),
          enabled,
          worker_running,
          enabled and policy_refused?(),
          applying?()
        ),
      enabled: enabled,
      worker_running: worker_running,
      counts: batch_counts(),
      waiting_inputs: queue.waiting,
      oldest_waiting_at: queue.oldest,
      waiting_for_work: queue.held,
      attention: batches([:deferred], "attention_page", params, secrets),
      recent: Map.put(batches(recent_statuses, "page", params, secrets), :outcome, outcome),
      handover_failures: handover_failures(params),
      selected: selected
    }
  end

  # What a person should read first. The saved choice leads, so the line
  # agrees with the switch the moment it is pressed: turned off is off while
  # the runtime lets running passes finish, and turned on is starting until
  # the runtime has applied it. The runtime then says whether learning runs.
  defp state(false, _enabled, _worker, _refused, _applying), do: :off
  defp state(_setting, true, true, true, _applying), do: :paused
  defp state(_setting, true, true, _refused, _applying), do: :on
  defp state(_setting, true, false, _refused, _applying), do: :not_running
  defp state(true, false, _worker, _refused, true), do: :starting
  defp state(true, false, _worker, _refused, false), do: :cannot_start
  defp state(nil, false, _worker, _refused, _applying), do: :off

  # Whether the newest saved settings are still being applied to the runtime.
  defp applying?, do: Repo.exists?(Settings.Installation.Query.applying())

  # The worker gave a session of the configured policy more than an isolated
  # scratch, so learning holds every new attempt until the policy changes.
  defp policy_refused? do
    case Learning.Runtime.configured_options() do
      {:ok, settings} -> Learning.Batches.policy_refused?(settings)
      {:error, _reason} -> false
    end
  end

  defp setting_enabled, do: Repo.one(Settings.Learning.Query.select_enabled())

  defp batches(statuses, key, params, secrets) do
    page =
      statuses
      |> Learning.Batch.Query.by_statuses()
      |> read(key, [desc: :inserted_at, desc: :id], params)

    context = context(page.items)

    %{
      items: Enum.map(page.items, &batch(&1, secrets, context)),
      page: page.page,
      pages: page.pages,
      total: page.total
    }
  end

  # What a page of batches needs beyond each row: the names of its direct
  # conversations and which stopped batches Ryker still checks on.
  defp context(rows) do
    direct =
      for row <- rows, row.transport == "control_plane", uniq: true, do: row.conversation_ref

    stopped = for row <- rows, row.status == :deferred, do: row.id

    rechecked =
      if stopped == [],
        do: MapSet.new(),
        else:
          stopped
          |> Learning.LearningRun.Query.by_batch_ids()
          |> Learning.LearningRun.Query.unstopped()
          |> Learning.LearningRun.Query.select_batch_ids()
          |> Repo.all()
          |> MapSet.new()

    exhausted = for row <- rows, row.error_code == "learning_retry_exhausted", do: row.id
    latest = latest_failures(exhausted)

    %{
      titles: ConversationProjection.titles(direct),
      rechecked: rechecked,
      causes: specific_attempt_causes(latest),
      contracts: contract_errors(latest),
      names: if(Enum.any?(rows, & &1.repository_ref), do: RepositoryNames.all(), else: %{}),
      now: DateTime.utc_now()
    }
  end

  defp read(query, key, order, params),
    do: PagedRelation.read(query, order, key, params, page_size: @page_size)

  defp batch_counts do
    Map.new(@states, &{&1, 0})
    |> Map.merge(Map.new(Repo.all(Learning.Batch.Query.counts_by_status())))
  end

  @doc "Counts messages inside the learning queue separately from those held by unfinished work."
  def queue_status(destination \\ nil) do
    {pending, pending_at} = queue_count(Learning.LearningInput.Query.pending(), destination)
    {assigned, assigned_at} = queue_count(LearningActivity.Query.assigned_messages(), destination)

    held =
      Learning.LearningInput.Query.waiting_for_work()
      |> at_destination(destination)
      |> Repo.aggregate(:count)

    %{waiting: pending + assigned, oldest: oldest(pending_at, assigned_at), held: held}
  end

  defp queue_count(query, destination) do
    query
    |> at_destination(destination)
    |> LearningActivity.Query.select_count_and_oldest()
    |> Repo.one()
  end

  defp at_destination(query, {transport, conversation}),
    do: LearningActivity.Query.sent_to(query, transport, conversation)

  defp at_destination(query, nil), do: query

  defp selected_batch(params, secrets) do
    with {:ok, id} <- Ecto.UUID.cast(params["batch"]),
         {:ok, %Learning.Batch{} = batch} <- Repo.fetch(Learning.Batch.Query.by_id(id)) do
      selected(batch, params, secrets)
    else
      _ -> nil
    end
  end

  defp handover_failures(params) do
    page =
      read(
        LearningActivity.Query.failed_handovers(),
        "handover_page",
        [desc: :accepted_at, desc: :id],
        params
      )

    items =
      Enum.map(page.items, fn item ->
        %{
          turn_id: item.turn_id,
          conversation: Slack.Names.destination(item.conversation),
          at: item.accepted_at,
          explanation: handover_error(item.error_code),
          response_status: if(item.delivered_at, do: "Reply sent", else: "Reply not confirmed"),
          request_path: Paths.request_attempt(item.episode_id, item.turn_id)
        }
      end)

    %{total: page.total, page: page.page, pages: page.pages, items: items}
  end

  defp handover_error("source_capacity"),
    do: "Its source history exceeded the safe memory limit, so no conversation context was saved."

  defp handover_error("no_sources"),
    do: "No complete, usable source history was available. No unsupported summary was saved."

  defp handover_error(_) do
    "Conversation context could not be saved. Inspect the original run for its retained inputs."
  end

  defp selected(row, params, secrets) do
    # SELECTs only. The mutation owner rechecks source eligibility and both
    # scope-wide execution guards inside its locked, audited transaction.
    outstanding = outstanding_execution?(row)
    busy = scope_busy?(row)
    relearn = if row.status == :deferred, do: relearn_topics(row), else: []

    {policy, configuration_error} =
      case Learning.Runtime.configured_options() do
        {:ok, settings} -> {settings.policy, nil}
        {:error, reason} -> {nil, error(reason)}
      end

    batch(row, secrets, context([row]))
    |> Map.merge(attempts(row, params))
    |> Map.merge(%{
      learned: learned(row, secrets),
      relearn: relearn,
      retry_available: retryable?(row, relearn, outstanding or busy, policy),
      retry_blocked:
        retry_reason(row.status, outstanding, busy) ||
          if(row.status == :deferred, do: configuration_error),
      # A stopped batch can be dropped once no model execution of its
      # conversation is still unconfirmed (`Batches.drop_in_transaction/2`).
      drop_available: row.status == :deferred and not outstanding
    })
  end

  # What the batch's last applied attempt did, in the model's own words: the
  # reason it gave, and each topic it created, updated or left as it was, with
  # the topic's key, its summary, the topic's page and the attempt's card on
  # the Timeline. Andrew, 2026-09-28: the batch page "should show how
  # knowledge was updated, link to referred learning, Model's reason …,
  # summary, link to topic, topic key".
  defp learned(row, secrets) do
    run =
      row.id
      |> Learning.LearningRun.Query.by_batch_id()
      |> Learning.LearningRun.Query.by_status(:applied)
      |> Learning.LearningRun.Query.unpruned()
      |> Learning.LearningRun.Query.ordered_by_recent()
      |> Learning.LearningRun.Query.limit_to(1)
      |> Learning.LearningRun.Query.select_results()
      |> Repo.one()

    with %{result: result} when is_binary(result) <- run,
         {:ok, %{} = decoded} <- Jason.decode(result) do
      decoded = InspectionRedactor.document(decoded, secrets)
      topics = topics_written(run.id)
      proposals = List.wrap(decoded["updates"])
      all_saved? = Learning.LearningRun.all_topics_applied?(run, proposals)

      %{
        reason: present_text(decoded["reason"]),
        path: LearningRequests.paths([run])[run.id],
        updates:
          for %{} = update <- proposals,
              all_saved? or update["action"] == "defer" or
                Map.has_key?(topics, update["topic_key"]) do
            key = update["topic_key"]

            %{
              action: update["action"],
              title: present_text(update["title"]) || key || "Untitled topic",
              summary: present_text(update["summary"]),
              key: key,
              path: topics[key] && ConversationMemory.topic_path(topics[key])
            }
          end
      }
    else
      _nothing_applied -> nil
    end
  end

  # The topics an attempt wrote, by key: each revision names the attempt that
  # wrote it (`learning:<attempt>:<result digest>`).
  defp topics_written(run_id),
    do: run_id |> LearningActivity.Query.topics_written() |> Repo.all() |> Map.new()

  defp present_text(text) when is_binary(text) and text != "", do: text
  defp present_text(_text), do: nil

  # One more start is offered only to a stopped batch nothing else holds,
  # under a working policy, and never while a stale topic would stop it again.
  defp retryable?(%{status: :deferred}, [], false = _held, policy) when not is_nil(policy),
    do: true

  defp retryable?(_row, _relearn, _held, _policy), do: false

  @doc """
  The learned topics a batch stopped on because they lost the messages they
  were learned from, each with where to relearn it.

  Only a batch stopped by such a topic has any. Every start meets the same
  topic until it is relearned from messages that still exist, or forgotten,
  so these, not another start, are what moves the batch; once none is left,
  one more start can update it. A forgotten topic is gone for good, so it is
  never one of them.
  """
  @spec relearn_topics(Learning.Batch.t()) :: [
          %{id: String.t(), title: String.t(), path: String.t()}
        ]
  def relearn_topics(%Learning.Batch{} = batch) do
    if cause_code(batch) == "knowledge_target_unavailable",
      do: stale_topics(batch),
      else: []
  end

  def relearn_topics(_batch), do: []

  @doc """
  What stopped a batch, as its code. A batch stops with the code of what
  stopped it; one that stopped before a stale topic had a code of its own
  used every start on that topic, and its attempts carry the cause instead
  (QA re-test, 2026-09-26: batch 96368bd7 still offered "Grant one more
  start"). The same rule applies to it, whatever date it has.
  """
  @spec cause_code(Learning.Batch.t()) :: String.t() | nil
  def cause_code(%Learning.Batch{error_code: "learning_retry_exhausted", id: id}),
    do: Map.get(specific_attempt_causes(latest_failures([id])), id, "learning_retry_exhausted")

  def cause_code(%Learning.Batch{error_code: code}), do: code

  @doc "The last error in each listed batch, with a summary length when the worker recorded one."
  def last_attempt_errors(ids) do
    latest = latest_failures(ids)
    contracts = contract_errors(latest)
    Map.new(latest, fn {id, run} -> {id, contracts[id] || run.error_code} end)
  end

  defp latest_failures([]), do: []
  defp latest_failures(ids), do: Repo.all(LearningActivity.Query.latest_errors(ids))

  # Recover a specific cause for older batches whose last start was reported as exhausted.
  defp specific_attempt_causes(latest) do
    latest
    |> Enum.map(fn {id, run} -> {id, Learning.LearningRun.failure_code(run)} end)
    |> Enum.filter(fn {_id, code} ->
      code in ["knowledge_target_unavailable", "learning_provider_limited"]
    end)
    |> Map.new()
  end

  # The terminal receipt names the failed contract. The worker sent the
  # validation detail back with its correction, which may quote private text.
  # Read only those failed turns on this page and show only the two counts.
  defp contract_errors(attempts) do
    failed = for {key, %{error_code: "output_contract_failed", id: id}} <- attempts, do: {key, id}
    details = failed |> Enum.map(&elem(&1, 1)) |> summary_errors()
    Map.new(failed, fn {key, id} -> {key, details[id] || "output_contract_failed"} end)
  end

  defp summary_errors([]), do: %{}

  defp summary_errors(ids) do
    ids
    |> LearningActivity.Query.contract_prompts()
    |> Repo.all()
    |> Enum.reduce(%{}, fn {id, payload}, errors ->
      case summary_error(payload) do
        nil -> errors
        reason -> Map.put_new(errors, id, reason)
      end
    end)
  end

  @correction "Your previous final response was rejected by output contract "
  @summary_error ~r|- at '/updates/\d{1,2}/summary': maxLength: got (\d{1,3}(?:,\d{3}){0,2}), want (\d{1,3}(?:,\d{3}){0,2})(?![,\d])|

  defp summary_error(%{"state" => "sent", "parts" => [%{"kind" => "text", "text" => text} | _]})
       when is_binary(text) do
    with <<@correction, _digest::binary-size(64), ".\nvalidation failed: ", detail::binary>> <-
           text,
         [actual, maximum] <- Regex.run(@summary_error, detail, capture: :all_but_first),
         count = character_count(actual),
         limit = character_count(maximum),
         true <- count > limit and limit > 0 do
      {:summary_too_long, count, limit}
    else
      _ -> nil
    end
  end

  defp summary_error(_payload), do: nil

  defp character_count(number), do: number |> String.replace(",", "") |> String.to_integer()

  defp stale_topics(batch) do
    topics =
      Knowledge.ConversationKnowledge.Query.all()
      |> Knowledge.ConversationKnowledge.Query.by_conversation(
        batch.transport,
        batch.conversation_ref
      )
      |> Knowledge.ConversationKnowledge.Query.unforgotten()
      |> Knowledge.ConversationKnowledge.Query.by_repository_ref(batch.repository_ref)
      |> Knowledge.ConversationKnowledge.Query.ordered_by_recently_updated()
      |> Knowledge.ConversationKnowledge.Query.limit_to(20)
      |> Repo.all()

    available = ConversationMemory.available_ids(topics)

    topics
    |> Enum.reject(&MapSet.member?(available, &1.id))
    |> ConversationMemory.present()
    |> Enum.map(
      &%{id: &1.id, title: &1.title, path: ConversationMemory.topic_path(&1.id) <> "#relearn"}
    )
  end

  defp outstanding_execution?(row) do
    row.scope_key
    |> Learning.LearningRun.Query.by_scope()
    |> Learning.LearningRun.Query.unstopped()
    |> Repo.exists?()
  end

  defp scope_busy?(row) do
    row.scope_key
    |> Learning.Batch.Query.by_scope_key()
    |> Learning.Batch.Query.excluding_id(row.id)
    |> Learning.Batch.Query.active()
    |> Repo.exists?()
  end

  defp retry_reason(status, _outstanding, _busy) when status != :deferred, do: nil

  defp retry_reason(:deferred, true, _busy) do
    "An earlier model execution has not been confirmed stopped. Ryker must reconcile it before another start."
  end

  defp retry_reason(:deferred, false, true),
    do: "Another batch in this conversation is already queued or running."

  defp retry_reason(:deferred, false, false), do: nil

  defp attempts(row, params) do
    page =
      row.id
      |> Learning.LearningRun.Query.by_batch_id()
      |> Learning.LearningRun.Query.select_attempts()
      |> read("attempt_page", [desc: :inserted_at, desc: :id], params)

    offset = (page.page - 1) * @page_size
    # Each attempt is read on its learning card on the Timeline.
    paths = LearningRequests.paths(page.items)
    contracts = contract_errors(Enum.map(page.items, &{&1.id, &1}))

    attempts =
      page.items
      |> Enum.with_index()
      |> Enum.map(fn {attempt, index} ->
        attempt
        |> Map.drop([:result, :stop_receipt, :inputs, :remote_stopped_at])
        |> Map.merge(%{
          number: page.total - offset - index,
          error: error(contracts[attempt.id]) || attempt_error(attempt),
          label: attempt_label(attempt),
          path: paths[attempt.id]
        })
      end)

    %{
      attempts: attempts,
      attempt_page: page.page,
      attempt_pages: page.pages
    }
  end

  @doc """
  What one attempt came to, from its own saved result; the batch it belongs to
  can end differently. The Learning page and the attempt's Timeline card read
  it the same way.
  """
  def attempt_label(%{status: :applied, pruned_at: nil, applied_topic_count: 0}),
    do: "No change needed"

  def attempt_label(%{status: :applied, pruned_at: nil, result: result})
      when is_binary(result) do
    # Reselection changes the batch, never the outcome of an earlier attempt.
    case Jason.decode(result) do
      {:ok, %{"updates" => updates}} when is_list(updates) ->
        if Enum.all?(updates, &(&1["action"] == "defer")),
          do: "No change needed",
          else: "Knowledge updated"

      _ ->
        "Learning completed"
    end
  end

  def attempt_label(%{status: :applied}), do: "Learning completed"

  def attempt_label(%{status: :rejected, error_code: code})
      when code in ~w(learning_execution_timeout learning_preparation_timeout learning_pickup_timeout
                      learning_model_timeout learning_validation_timeout),
      do: "Learning timed out"

  def attempt_label(%{status: status}), do: label(status)

  defp batch(row, secrets, context) do
    code = Map.get(context.causes, row.id, row.error_code)
    repository = RepositoryNames.name(context.names, row.repository_ref)

    %{
      id: row.id,
      status: row.status,
      label: label(row.status),
      conversation: conversation(row, context.titles, repository),
      source_ref: if(row.transport == "github", do: row.conversation_ref),
      conversation_path: Activity.conversation_path(row.transport, row.conversation_ref),
      repository: repository,
      mode: row.execution_mode,
      input_count: row.input_count,
      start_count: row.start_count,
      start_limit: row.start_limit,
      budget_version: row.budget_version,
      at: row.inserted_at,
      completed_at: row.completed_at,
      next_check: next_check(row, context),
      error: error(context.contracts[row.id] || code),
      error_code: InspectionRedactor.artifact(code, secrets: secrets).text,
      path: path(row.id)
    }
  end

  # A direct conversation is named by its title, like Chat names it; every
  # one of them read "Direct conversation" on its own.
  defp conversation(%{transport: "control_plane", conversation_ref: ref}, titles, _repository) do
    case titles[ref] do
      nil -> Slack.Names.destination(ref)
      title -> "Direct conversation · " <> title
    end
  end

  defp conversation(%{transport: "github"}, _titles, repository),
    do: repository || "GitHub repository"

  defp conversation(row, _titles, _repository), do: Slack.Names.destination(row.conversation_ref)

  # When Ryker looks at the batch again, only while that is still ahead: a
  # queued batch waiting out its delay, or a stopped one whose model run it
  # still reconciles. A stopped batch nothing checks again has no next check.
  defp next_check(%{next_attempt_at: %DateTime{} = at} = row, context) do
    scheduled =
      row.status == :queued or
        (row.status == :deferred and MapSet.member?(context.rechecked, row.id))

    if scheduled and DateTime.compare(at, context.now) == :gt, do: at
  end

  defp next_check(_row, _context), do: nil

  @doc "Where one batch opens on the Learning page."
  def path(id), do: Paths.query("/memory/learning", %{"batch" => id})

  def retry_resource(id, version), do: id <> ":" <> Integer.to_string(version)

  def label(:queued), do: "Queued"
  def label(:running), do: "Learning"
  def label(:applied), do: "Knowledge updated"
  def label(:no_change), do: "No change needed"
  def label(:deferred), do: "Needs attention"
  def label(:superseded), do: "Sources no longer available"
  def label(:dropped), do: "Dropped"
  def label(:prepared), do: "Prepared"
  def label(:responded), do: "Response recorded"
  def label(:rejected), do: "Response rejected"
  def label(:stale), do: "Sources or topic changed"

  @doc """
  Why one attempt ended. An attempt that first could not be reconciled reads
  as unconfirmed only until it has stop proof: seven attempts on 2026-09-24
  said the model "may still be running" when they had never sent it anything.
  """
  def attempt_error(%{stop_receipt: %{"kind" => "attempt_expired"}}) do
    "The worker never confirmed that this attempt stopped. No worker run lasts longer than a day, so Ryker closed it after that and learned from these messages again."
  end

  def attempt_error(%{error_code: "learning_remote_unresolved", stop_receipt: %{} = stop}) do
    if stop["kind"] == "never_submitted",
      do: error("learning_session_unconfirmed"),
      else: "Ryker could not confirm this model execution at first, then confirmed it stopped."
  end

  def attempt_error(attempt), do: error(Learning.LearningRun.failure_code(attempt))

  def error(nil), do: nil

  def error("source_capacity") do
    "The messages behind this are too many to read together. What Ryker already learned stays, and other conversations still learn."
  end

  def error("scope_capacity") do
    "These messages come from too many places to learn from together. What Ryker already learned stays."
  end

  def error("learning_provider_limited") do
    "The model provider rate-limited the attempt. A retry waits at least ten minutes from the refusal."
  end

  def error("learning_provider_failed"),
    do: "The worker reported that the model provider did not complete the attempt."

  def error("learning_execution_timeout"),
    do: "Learning timed out. This attempt did not record which step ran out of time."

  def error("learning_preparation_timeout"),
    do: "Ryker timed out waiting for the worker to prepare the learning session."

  def error("learning_pickup_timeout"),
    do: "Ryker timed out waiting for the worker to start the submitted learning turn."

  def error("learning_model_timeout"),
    do: "The model started but did not return an answer in time."

  def error("learning_validation_timeout"),
    do: "Ryker received an answer but could not validate it in time."

  def error("learning_context_stale"),
    do: "A topic changed while Ryker was learning. Ryker needs a fresh briefing to update it."

  def error("learning_judgment_deferred"),
    do: "The model found nothing safe and useful to change. Its reason is saved in the attempt."

  def error("learning_retry_exhausted"),
    do: "Ryker used every try it had. Look at the attempts before you give it one more."

  def error("learning_remote_unresolved") do
    "The worker has not confirmed that this attempt stopped. Ryker checks again every hour and starts nothing new in this conversation until it does, or until a day has passed and nothing more can arrive from it."
  end

  def error("learning_attempt_expired") do
    "The worker never confirmed that the last attempt stopped. After a day nothing more can arrive from it, so Ryker closed it and starts again with a fresh session."
  end

  def error("learning_session_unconfirmed") do
    "The worker session could not be confirmed, so nothing was sent to the model. Ryker starts again with a fresh session."
  end

  def error("learning_session_not_isolated") do
    "The worker reported more access than learning allows, so Ryker sent it nothing. Check the worker's version before trying again."
  end

  def error("learning_policy_changed"),
    do: "The learning settings changed before this attempt started, so it never ran."

  def error("learning_remote_outstanding") do
    "Ryker hasn't confirmed that an earlier model run stopped. It starts this one once it has."
  end

  def error("learning_scope_busy"),
    do: "Another batch in this conversation is queued or running. Try after it finishes."

  def error("learning_retry_conflict"),
    do: "This batch changed after you opened it. Reload the page, then try again."

  def error("learning_disabled"),
    do: "Learning is off. Turn it on, then try again."

  def error("learning_configuration_invalid"),
    do: "Learning's settings aren't valid. Fix them in Settings, then try again."

  def error("learning_source_stale") do
    "A message it read was changed, deleted or expired, so this batch can't run again as it was."
  end

  def error("knowledge_anchor_not_sourced") do
    "A topic it wrote named something Ryker could not find in these messages, so Ryker refused to save it."
  end

  def error("knowledge_match_ambiguous") do
    "These messages fit more than one learned topic, and Ryker could not safely choose between them."
  end

  def error("knowledge_target_unavailable") do
    "The messages behind a topic it would update changed or are gone, so Ryker didn't update it."
  end

  def error("learning_capacity_exceeded") do
    "These messages and the topic history they add to are more than one learning request can hold, so trying again won't help on its own."
  end

  def error("knowledge_source_capacity_exceeded") do
    "This topic holds as many source messages as it can. What it has is kept, and trying again won't make room."
  end

  def error("invalid_learning_result") do
    "The model's answer wasn't in the form Ryker needs. The answer and what was wrong with it are saved in the attempt."
  end

  def error("output_contract_failed"),
    do: "The model’s answer did not match the required format, so Ryker could not save it."

  def error({:summary_too_long, count, limit}) do
    "A topic summary had #{Wording.number(count)} characters. The limit was #{Wording.number(limit)}."
  end

  def error("learning_match_required") do
    "Ryker found a topic that may already cover this. The next try compares the two before making a new one."
  end

  def error("nothing_to_learn") do
    "Only greetings, thanks or short replies like \"ok\", so Ryker did not ask a model to learn from them."
  end

  def error("learning_input_too_large") do
    "This message is more than one learning request can hold, so Ryker learned from the others without it."
  end

  def error("source_unavailable") do
    "The messages were deleted or changed before Ryker learned from them, so there was nothing left to read."
  end

  def error("learning_result_pruned"),
    do: "The model's saved answer has expired. What it led to is still recorded."

  def error(code) when is_atom(code), do: error(Atom.to_string(code))

  def error(_) do
    "Learning stopped for a reason Ryker doesn't recognize. The attempt and its error are saved."
  end

  defp oldest(nil, right), do: right
  defp oldest(left, nil), do: left
  defp oldest(left, right), do: if(DateTime.compare(left, right) == :lt, do: left, else: right)
end
