defmodule Ryker.Work.Turn.Query do
  @moduledoc "Work turns, for every read of `episode_work_turns`."
  use Ryker, :query
  alias Ryker.BrowserTests
  alias Ryker.ConversationRef
  alias Ryker.Episodes
  alias Ryker.GitHub
  alias Ryker.Records
  alias Ryker.Work.{Session, Turn}

  def all, do: from(turns in Turn, as: :episode_work_turns)

  @doc "Turns that own their working request and stopped."
  def blocked_owners(queryable \\ all()) do
    from([episode_work_turns: turn] in queryable,
      join: episode in Episodes.Episode,
      as: :episode_kernel_episodes,
      on:
        episode.id == turn.episode_id and episode.owner_kind == :turn and
          episode.owner_ref == turn.turn_ref,
      where: turn.status == :blocked and episode.state == :working
    )
  end

  @doc "Share a recent filtered setup refusal only across the same pinned Work policy."
  def recent_recheck_refusal(policy, digest, since) do
    refusal = Ryker.Coop.Documents.account_refusal()

    from(t in all(),
      join: s in Session,
      on: s.id == t.session_id,
      where: t.status in [:blocked, :pending, :cancel_pending] and t.updated_at >= ^since,
      where: s.policy == ^policy and s.policy_digest == ^digest,
      where: fragment("starts_with(?, ?)", t.turn_ref, "turn:recheck:"),
      where:
        fragment("strpos(?, ?) > 0", t.last_error_detail, ^refusal) or
          fragment("strpos(?, ?) > 0", t.cancellation_intent, ^refusal)
    )
  end

  @doc "A page of delivered Slack wait replies, excluding large prompts and tool output."
  def monitoring_replies(queryable \\ all(), after_id) do
    query =
      queryable
      |> join(:inner, [episode_work_turns: t], e in Episodes.Episode,
        as: :episode_kernel_episodes,
        on: e.id == t.episode_id
      )
      |> where(
        [episode_kernel_episodes: e],
        e.execution_mode == :live and is_nil(e.history_pruned_at)
      )
      |> where(
        [episode_work_turns: t],
        not is_nil(t.delivered_at) and is_nil(t.operational_pruned_at)
      )
      |> where(
        [episode_work_turns: t],
        fragment("?::jsonb->>'transport' = 'slack'", t.external_receipt)
      )
      |> where(
        [episode_work_turns: t],
        fragment("?::jsonb->>'wait_kind' = 'event'", t.continuation)
      )
      |> order_by([episode_work_turns: t], asc: t.id)
      |> limit(100)
      |> select(
        [episode_work_turns: t],
        struct(t, [
          :id,
          :episode_id,
          :session_id,
          :continuation,
          :external_receipt,
          :delivery_document,
          :delivered_at,
          :operational_pruned_at
        ])
      )

    if after_id, do: where(query, [episode_work_turns: t], t.id > ^after_id), else: query
  end

  def by_id(queryable \\ all(), id), do: where(queryable, [episode_work_turns: t], t.id == ^id)

  def by_episode_id(queryable \\ all(), episode_id),
    do: where(queryable, [episode_work_turns: t], t.episode_id == ^episode_id)

  def by_session_id(queryable \\ all(), session_id),
    do: where(queryable, [episode_work_turns: t], t.session_id == ^session_id)

  def by_session_ids(queryable \\ all(), session_ids),
    do: where(queryable, [episode_work_turns: t], t.session_id in ^session_ids)

  @doc "Turns that reached Coop or produced anything: a candidate or a result."
  def begun(queryable) do
    where(
      queryable,
      [episode_work_turns: t],
      not is_nil(t.coop_turn_id) or not is_nil(t.candidate) or not is_nil(t.result_ref)
    )
  end

  @doc "Latest accepted local candidate, including one completed during an older publish."
  def latest_publication_candidate(queryable \\ all(), episode_id, repository) do
    from([episode_work_turns: t] in queryable,
      join: r in Records.Record,
      as: :episode_records,
      on: r.turn_id == t.id and r.episode_id == t.episode_id,
      join: s in Session,
      as: :episode_work_sessions,
      on: s.id == t.session_id and s.episode_id == t.episode_id,
      where: t.episode_id == ^episode_id and s.repository_ref == ^repository,
      where: not is_nil(t.result_ref),
      where: r.kind == "publication_offer" and r.operation_id == "host:publication:ready",
      order_by: [desc: t.accepted_at, desc: t.id],
      limit: 1,
      select: {t, s}
    )
  end

  # A queued input may run under a system-generated turn ref. The host's
  # admission and the selected source keys still identify its actual work.
  defp with_repair_source(queryable) do
    from(t in queryable,
      left_join: e in Episodes.Event,
      as: :repair_input,
      on:
        e.episode_id == t.episode_id and e.kind == :input_admitted and
          fragment("? = ANY(?)", e.dedupe_key, t.selected_input_refs) and
          fragment(
            "?::jsonb #>> '{payload,source,kind}' = 'system' AND ?::jsonb #>> '{payload,source,ref}' = 'publication-review'",
            e.payload,
            e.payload
          )
    )
  end

  @doc "The completed round, including a later continuation of its accepted wait."
  def returned_publication_repair(turn, source) do
    ref = "turn:publication-fix:" <> source
    input = "publication-review:" <> source

    from([episode_work_turns: t, repair_input: e] in with_repair_source(all()),
      where:
        t.session_id == ^turn.session_id and t.episode_id == ^turn.episode_id and
          t.accepted_at <= ^turn.accepted_at,
      where: t.id == ^turn.id or fragment("?::jsonb ->> 'kind' = 'wait'", t.continuation),
      where:
        t.turn_ref == ^ref or fragment("?::jsonb ->> 'native_input_id' = ?", e.payload, ^input)
    )
  end

  @doc "Accepted reports from this publication's repair attempts through the current decision."
  def publication_fix_summaries(publication_id, episode_id, at) do
    ref = "turn:publication-fix:#{publication_id}:g%"
    input = "publication-review:#{publication_id}:g%"

    from([episode_work_turns: t, repair_input: e] in with_repair_source(all()),
      left_join: offer in GitHub.PushOffer,
      on:
        offer.publication_id == ^publication_id and
          fragment(
            "(? = 'turn:publication-fix:push-offer:' || ?::text OR ?::jsonb ->> 'native_input_id' = 'publication-review:push-offer:' || ?::text)",
            t.turn_ref,
            offer.id,
            e.payload,
            offer.id
          ),
      left_join: r in Records.Record,
      on:
        r.turn_id == t.id and r.kind == "publication_offer" and
          r.operation_id == "host:publication:ready",
      where: t.episode_id == ^episode_id and t.accepted_at <= ^at,
      where:
        like(t.turn_ref, ^ref) or
          fragment("?::jsonb ->> 'native_input_id' LIKE ?", e.payload, ^input) or
          not is_nil(offer.id),
      where: not is_nil(t.delivery_document) or not is_nil(r.id),
      distinct: true,
      order_by: [desc: t.accepted_at, desc: t.id],
      limit: 3,
      select:
        {t.accepted_at, t.id,
         fragment(
           "COALESCE(?::jsonb ->> 'body', ?::jsonb ->> 'message')",
           r.payload,
           t.delivery_document
         )}
    )
  end

  def by_delivery_ref(queryable \\ all(), delivery_ref),
    do: where(queryable, [episode_work_turns: t], t.delivery_ref == ^delivery_ref)

  @doc "Answers whose delivery is blocked."
  def blocked_deliveries(queryable \\ all()) do
    where(
      queryable,
      [episode_work_turns: t],
      t.status == :blocked and not is_nil(t.delivery_ref)
    )
  end

  def ordered_by_recently_updated(queryable),
    do: order_by(queryable, [episode_work_turns: t], desc: t.updated_at, desc: t.id)

  @doc "The latest turn of this session, including blocked or superseded turns."
  def latest_by_session_id(session_id),
    do: session_id |> by_session_id() |> ordered_by_recent() |> limit(1)

  @doc "Episode `episode_id`'s owning turn while it waits, unleased, to start."
  def waiting_owner(episode_id) do
    from(t in all(),
      join: e in Episodes.Episode,
      on: e.id == t.episode_id and t.turn_ref == e.owner_ref,
      where: t.episode_id == ^episode_id and t.status == :pending and is_nil(t.lease_ref)
    )
  end

  @doc """
  When the turns in `statuses` fall due after `since`, as
  `[next_attempt_at, lease_expires_at]`: the earliest retry, and the earliest
  lease that runs out.
  """
  def select_next_due_after(since, statuses) do
    from(t in all(),
      where: t.status in ^statuses,
      select: [
        filter(min(t.next_attempt_at), t.next_attempt_at > ^since),
        filter(min(t.lease_expires_at), not is_nil(t.lease_ref) and t.lease_expires_at > ^since)
      ]
    )
  end

  @doc """
  The turns of `episode`'s session `session_id` that a transfer left behind:
  pending or blocked under an owner the episode no longer has, oldest first.
  """
  def left_by_transfer(episode, session_id) do
    from(t in all(),
      where:
        t.episode_id == ^episode.id and t.session_id == ^session_id and
          t.turn_ref != ^episode.owner_ref and t.status in [:pending, :blocked],
      order_by: [asc: t.inserted_at, asc: t.id]
    )
  end

  def by_turn_ref(queryable, turn_ref),
    do: where(queryable, [episode_work_turns: t], t.turn_ref == ^turn_ref)

  @doc "Still running or stopped on a failure: pending, being cancelled or blocked."
  def unsettled(queryable) do
    where(
      queryable,
      [episode_work_turns: t],
      t.status in [:pending, :cancel_pending, :blocked]
    )
  end

  @doc "Session `session_id`'s turn the state-tools binding `endpoint`/`token_sha256` was made for."
  def state_tools_bound(session_id, endpoint, token_sha256) do
    where(
      all(),
      [episode_work_turns: t],
      t.session_id == ^session_id and t.state_tools_endpoint == ^endpoint and
        t.state_tools_token_sha256 == ^token_sha256
    )
  end

  @doc """
  The turn whose delivered reply is Slack message `message_ref` in channel
  `channel_ref` of `workspace_ref`, in thread `thread_ref` (nil: not in a
  thread), found by the message's ref (`episode_work_turns_receipt_message`):
  the lookup read every delivered turn's receipt as JSON on each repaint
  (2026-10-04 review).
  """
  def delivered_slack_message(workspace_ref, channel_ref, message_ref, thread_ref) do
    conversation_ref = ConversationRef.slack(workspace_ref, channel_ref)

    from(t in all(),
      where:
        not is_nil(t.external_receipt) and
          fragment("(?::jsonb)->>'transport' = 'slack'", t.external_receipt) and
          fragment("(?::jsonb)->>'conversation_ref' = ?", t.external_receipt, ^conversation_ref) and
          fragment("(?::jsonb)->>'message_ref' = ?", t.external_receipt, ^message_ref),
      order_by: [desc: t.delivered_at, desc: t.id],
      limit: 1
    )
    |> in_receipt_thread(thread_ref)
  end

  defp in_receipt_thread(queryable, nil) do
    where(
      queryable,
      [episode_work_turns: t],
      fragment("(?::jsonb)->>'thread_ref' IS NULL", t.external_receipt)
    )
  end

  defp in_receipt_thread(queryable, thread_ref) do
    where(
      queryable,
      [episode_work_turns: t],
      fragment("(?::jsonb)->>'thread_ref' = ?", t.external_receipt, ^thread_ref)
    )
  end

  @doc "Delivered Work replies that make the given Slack thread part of the same discussion."
  def delivered_in_slack_thread(conversation, ref, before) do
    from(t in all(),
      where:
        t.delivered_at <= ^before and
          fragment("(?::jsonb ->> 'transport') = 'slack'", t.external_receipt) and
          fragment("(?::jsonb ->> 'conversation_ref')", t.external_receipt) == ^conversation and
          fragment(
            "coalesce(?::jsonb ->> 'thread_ref', ?::jsonb ->> 'message_ref')",
            t.external_receipt,
            t.external_receipt
          ) == ^ref,
      order_by: [desc: t.delivered_at, desc: t.id],
      limit: 20,
      select: t.episode_id
    )
  end

  def last_answer_thread(episode_id, conversation_ref, before) do
    from(t in all(),
      where:
        t.episode_id == ^episode_id and t.delivered_at < ^before and
          fragment("(?::jsonb ->> 'conversation_ref')", t.external_receipt) == ^conversation_ref,
      order_by: [desc: t.delivered_at, desc: t.id],
      limit: 1
    )
  end

  def cancelling(queryable),
    do: where(queryable, [episode_work_turns: t], t.status == :cancel_pending)

  def cancelling_create(queryable, key, now) do
    queryable
    |> cancelling()
    |> where(
      [episode_work_turns: t],
      t.remote_operation_kind == :create_session and t.remote_operation_key == ^key and
        t.lease_expires_at > ^now and is_nil(t.submission) and is_nil(t.coop_turn_id)
    )
  end

  @doc "Turns still to start, run, stop or deliver."
  def unfinished(queryable) do
    where(
      queryable,
      [episode_work_turns: t],
      t.status in [:pending, :cancel_pending, :delivery_pending]
    )
  end

  def having_result(queryable),
    do: where(queryable, [episode_work_turns: t], not is_nil(t.result_ref))

  def select_ids(queryable), do: select(queryable, [episode_work_turns: t], t.id)

  @doc "Turns that froze this exact admitted input as work they selected."
  def selected_input(queryable, input_ref),
    do: where(queryable, [episode_work_turns: t], ^input_ref in t.selected_input_refs)

  def having_selected_inputs(queryable),
    do: where(queryable, [episode_work_turns: t], not is_nil(t.selected_input_refs))

  @doc "The inputs each turn chose to answer, as `{id, episode_id, selected_input_refs}`."
  def select_selected_inputs(queryable),
    do: select(queryable, [episode_work_turns: t], {t.id, t.episode_id, t.selected_input_refs})

  @doc "Turns with browser evidence or a publication handoff; ordinary Chat history needs no extra reads."
  def having_artifact_evidence(queryable) do
    from([episode_work_turns: t] in queryable,
      left_join: report in BrowserTests.Report,
      as: :browser_test_reports,
      on: report.turn_id == t.id,
      left_join: event in Episodes.Event,
      as: :episode_kernel_events,
      on:
        event.episode_id == t.episode_id and event.kind == :input_admitted and
          event.dedupe_key in t.selected_input_refs and
          fragment("?::jsonb #>> '{payload,content,kind}' = 'publication_result'", event.payload),
      where:
        not is_nil(report.id) or not is_nil(event.id) or
          fragment(
            "coalesce(?::jsonb #> '{outcome,artifact_refs}', '[]'::jsonb) <> '[]'::jsonb",
            t.delivery_document
          ),
      distinct: true
    )
  end

  @doc "Only accepted selection, source and retention metadata; no prompts or artifact bytes."
  def select_artifact_evidence(queryable) do
    select(
      queryable,
      [episode_work_turns: t],
      struct(t, [
        :id,
        :episode_id,
        :session_id,
        :selected_input_refs,
        :accepted_at,
        :completion_receipt,
        :candidate_sha256,
        :candidate_attempt,
        :coop_turn_id,
        :operational_pruned_at,
        :delivery_document,
        :validation_intent
      ])
    )
  end

  @doc "Retained replies whose frozen input names this candidate; Completion verifies its host origin."
  def reporting_candidate(queryable, id) do
    from([episode_work_turns: t] in queryable,
      join: event in Episodes.Event,
      as: :episode_kernel_events,
      on: event.episode_id == t.episode_id and event.dedupe_key in t.selected_input_refs,
      where:
        event.kind == :input_admitted and
          fragment("?::jsonb #>> '{payload,content,candidate_turn_id}' = ?", event.payload, ^id),
      where:
        not is_nil(t.accepted_at) and not is_nil(t.delivery_document) and
          is_nil(t.operational_pruned_at),
      distinct: true
    )
  end

  @doc "Each turn's Coop turn and when it was pruned, as `{coop_turn_id, operational_pruned_at}`."
  def select_pruning(queryable),
    do: select(queryable, [episode_work_turns: t], {t.coop_turn_id, t.operational_pruned_at})

  @doc "The Emisar account the session of turn `turn_id` of `episode_id` ran with."
  def session_emisar_authority(turn_id, episode_id) do
    from(t in all(),
      join: s in Session,
      on: s.id == t.session_id and s.episode_id == t.episode_id,
      where: t.id == ^turn_id and t.episode_id == ^episode_id,
      select: {s.emisar_connection_ref, s.emisar_account_ref, s.emisar_rpc_url}
    )
  end

  def select_episode_ids(queryable),
    do: select(queryable, [episode_work_turns: t], t.episode_id)

  def by_ids(queryable \\ all(), ids), do: where(queryable, [episode_work_turns: t], t.id in ^ids)

  def select_sessions(queryable),
    do: select(queryable, [episode_work_turns: t], {t.id, t.session_id})

  @doc """
  The latest delivered replies (at most eight) the platform named `target`
  in their receipts, each with its episode and delivery reference.
  """
  def delivered_as(target) do
    from(t in all(),
      join: e in Episodes.Episode,
      on: e.id == t.episode_id,
      where:
        t.status == :settled and not is_nil(t.delivered_at) and not is_nil(t.external_receipt) and
          fragment("(?::jsonb)->>'transport' = ?", t.external_receipt, ^target.transport) and
          fragment(
            "(?::jsonb)->>'conversation_ref' = ?",
            t.external_receipt,
            ^target.conversation_ref
          ) and
          fragment("(?::jsonb)->>'message_ref' = ?", t.external_receipt, ^target.message_ref),
      order_by: [desc: t.delivered_at, desc: t.id],
      limit: 8,
      select: {e, t.delivery_ref}
    )
  end

  @doc "An episode's latest settled turn that has a result."
  def latest_settled_with_result(episode_id) do
    from(t in all(),
      where: t.episode_id == ^episode_id and t.status == :settled and not is_nil(t.result_ref),
      order_by: [desc: t.accepted_at, desc: t.inserted_at, desc: t.id],
      limit: 1
    )
  end

  @doc "The turn and document of the most recently accepted answer, delivered or being delivered."
  def latest_answer_document(episode_id) do
    # Reopened work may close without a new delivered answer. An older turn in
    # that episode is not evidence for the new outcome.
    accepted =
      from(e in Episodes.Event,
        where: e.episode_id == ^episode_id and e.kind == :result_accepted,
        order_by: [desc: e.sequence],
        limit: 1,
        select: fragment("?::jsonb->>'result_ref'", e.payload)
      )

    from(t in all(),
      where:
        t.episode_id == ^episode_id and t.status in [:settled, :delivery_pending] and
          t.result_ref in subquery(accepted),
      order_by: [desc: t.accepted_at, desc: t.inserted_at],
      limit: 1,
      select: {t.id, t.delivery_document}
    )
  end

  @doc "The repository of an episode's latest turn whose session had one."
  def latest_repository_ref(episode_id) do
    from(t in all(),
      join: s in assoc(t, :session),
      where: t.episode_id == ^episode_id and not is_nil(s.repository_ref),
      order_by: [desc: t.inserted_at],
      limit: 1,
      select: s.repository_ref
    )
  end

  @doc "Advance through unacknowledged live owners without loading every turn's briefing."
  def next_blocked_recovery(queryable, cursor) do
    query =
      from([episode_work_turns: t, episode_kernel_episodes: e] in queryable,
        where: e.execution_mode == :live and is_nil(e.history_pruned_at),
        where: e.destination_transport == "slack" and not is_nil(t.last_error_detail),
        where:
          t.last_error_code == "work_execution_blocked" and not is_nil(t.cancellation_receipt),
        where: is_nil(t.operator_stop) and is_nil(t.operational_pruned_at),
        where: is_nil(t.delivery_ref) and is_nil(t.result_ref) and is_nil(t.lease_ref),
        order_by: [asc: t.id],
        limit: 1,
        select:
          {t.id, e.id, e.key, e.semantic_version,
           fragment(
             "starts_with(?, ?)",
             t.last_error_detail,
             "coop_workspace_checkpoint_required:"
           )}
      )

    if cursor, do: where(query, [episode_work_turns: t], t.id > ^cursor), else: query
  end

  @doc "Only a proven, superseded setup refusal may precede this observation."
  def prevents_recheck(episode_id, verified_stop_ids) do
    from(t in by_episode_id(episode_id),
      where: t.id not in ^verified_stop_ids,
      where:
        fragment("starts_with(?, ?)", t.turn_ref, "turn:recheck:") or
          t.status not in [:superseded, :settled] or not is_nil(t.remote_operation_kind) or
          not is_nil(t.lease_ref) or
          (t.status == :superseded and not is_nil(t.coop_turn_id) and
             is_nil(t.cancellation_receipt)) or
          (not is_nil(t.delivery_ref) and is_nil(t.external_receipt))
    )
  end

  @doc "One blocked GitHub owner for the poller's review check, in turn ID order."
  def blocked_github_review(queryable \\ all(), after_id) do
    query =
      from([episode_work_turns: t, episode_kernel_episodes: e] in blocked_owners(queryable),
        where: is_nil(t.operator_stop) and is_nil(t.candidate_sha256),
        where: e.execution_mode == :live and e.destination_transport == "github",
        where: e.queued_input_refs == [],
        order_by: [asc: t.id],
        limit: 1,
        select: {t.id, e.key}
      )

    if after_id, do: where(query, [episode_work_turns: t], t.id > ^after_id), else: query
  end

  @doc "The turn `owner_ref` that owns `episode_id` and stopped on a failure."
  def blocked_owner(episode_id, owner_ref) do
    from(t in all(),
      where: t.episode_id == ^episode_id and t.turn_ref == ^owner_ref and t.status == :blocked,
      limit: 1
    )
  end

  @doc """
  Each of `episode_ids`' latest accepted turn that keeps its bodies, with what
  it delivered and why, as candidate outcomes show it.
  """
  def latest_accepted_outcomes(episode_ids) do
    from(t in all(),
      where: t.episode_id in ^episode_ids,
      where: not is_nil(t.accepted_at) and is_nil(t.operational_pruned_at),
      distinct: t.episode_id,
      order_by: [asc: t.episode_id, desc: t.accepted_at, desc: t.id],
      select: {t.episode_id, t.delivery_document, t.delivered_at, t.validation_intent}
    )
  end

  def by_episode_ids(queryable \\ all(), episode_ids),
    do: where(queryable, [episode_work_turns: t], t.episode_id in ^episode_ids)

  def excluding_ids(queryable, ids),
    do: where(queryable, [episode_work_turns: t], t.id not in ^ids)

  @doc "Turns whose reply was delivered."
  def delivered(queryable \\ all()),
    do: where(queryable, [episode_work_turns: t], not is_nil(t.delivered_at))

  def delivered_after(queryable, at),
    do: where(queryable, [episode_work_turns: t], t.delivered_at > ^at)

  def delivered_since(queryable, at),
    do: where(queryable, [episode_work_turns: t], t.delivered_at >= ^at)

  def delivered_before(queryable, at),
    do: where(queryable, [episode_work_turns: t], t.delivered_at < ^at)

  def select_episode_deliveries(queryable),
    do: select(queryable, [episode_work_turns: t], {t.episode_id, t.delivered_at})

  def ordered_by_recent(queryable),
    do: order_by(queryable, [episode_work_turns: t], desc: t.inserted_at, desc: t.id)

  def ordered_by_oldest(queryable),
    do: order_by(queryable, [episode_work_turns: t], asc: t.inserted_at, asc: t.id)

  @doc "Each delivered answer as `{delivered_at, delivery_document}`."
  def select_deliveries(queryable),
    do: select(queryable, [episode_work_turns: t], {t.delivered_at, t.delivery_document})

  def limit_to(queryable, count), do: limit(queryable, ^count)

  @doc """
  The turn `episode` stands on: the one that owns it, the one delivering its
  answer, or else its latest.
  """
  def current(%Episodes.Episode{owner_kind: :turn, owner_ref: turn_ref, id: id}),
    do: id |> by_episode_id() |> by_turn_ref(turn_ref)

  def current(%Episodes.Episode{owner_kind: :delivery, owner_ref: delivery_ref, id: id}),
    do: id |> by_episode_id() |> by_delivery_ref(delivery_ref)

  def current(%Episodes.Episode{id: id}),
    do: id |> by_episode_id() |> ordered_by_recent() |> limit_to(1)

  @doc """
  The title each of `episode_id`'s accepted answers gave, in the order they
  were accepted, `limit` at most, as `{turn_id, title}`; an answer that set
  none reads nil.
  """
  def accepted_titles(episode_id, limit) do
    from(turn in all(),
      where:
        turn.episode_id == ^episode_id and not is_nil(turn.accepted_at) and
          not is_nil(turn.candidate),
      order_by: [asc: turn.accepted_at, asc: turn.id],
      limit: ^limit,
      # An accepted answer is a JSON object (`Ryker.Work.Validator`), and JSON
      # may escape a NUL, which Postgres refuses to read in any JSON value: one
      # anywhere in an answer failed the page (2026-10-05). It is read as a
      # space instead, which keeps the JSON valid.
      select:
        {turn.id,
         fragment(~S"(replace(?, '\u0000', '\u0020')::jsonb) ->> 'title'", turn.candidate)}
    )
  end

  @doc """
  What the turns of `queryable` used, summed: their reported cost and how
  many reported one, how many reported usage, their repairs, tokens, count and
  Work claims.
  """
  def select_usage_totals(queryable) do
    select(queryable, [episode_work_turns: t], %{
      cost:
        type(
          fragment(
            "COALESCE(SUM(CASE WHEN ? THEN COALESCE(?, 0) ELSE 0 END), 0)",
            t.usage_cost_recorded,
            t.usage_cost_usd
          ),
          :decimal
        ),
      costed:
        type(fragment("COUNT(*) FILTER (WHERE ?)::bigint", t.usage_cost_recorded), :integer),
      measured: type(fragment("COUNT(*) FILTER (WHERE ?)::bigint", t.usage_recorded), :integer),
      repairs:
        type(
          fragment(
            "COALESCE(SUM(GREATEST(COALESCE(?, 1) - 1, 0)), 0)::bigint",
            t.candidate_attempt
          ),
          :integer
        ),
      tokens:
        type(
          fragment(
            "COALESCE(SUM(CASE WHEN ? THEN COALESCE(?, 0) + COALESCE(?, 0) + COALESCE(?, 0) + COALESCE(?, 0) ELSE 0 END), 0)::bigint",
            t.usage_recorded,
            t.usage_input_tokens,
            t.usage_cached_input_tokens,
            t.usage_output_tokens,
            t.usage_reasoning_tokens
          ),
          :integer
        ),
      turns: count(t.id),
      work_claims: type(fragment("COALESCE(SUM(?), 0)::bigint", t.work_attempt_count), :integer)
    })
  end

  @doc "Turns whose reply reached a conversation on `transport`."
  def delivered_on(transport) do
    from(t in all(),
      join: e in Episodes.Episode,
      on: e.id == t.episode_id,
      where: e.destination_transport == ^transport and not is_nil(t.external_receipt)
    )
  end

  def by_status(queryable \\ all(), status),
    do: where(queryable, [episode_work_turns: t], t.status == ^status)

  def select_statuses(queryable), do: select(queryable, [episode_work_turns: t], t.status)

  @doc """
  The latest turn of the episode a schedule occurrence started, as an
  automation's runs show it, for a lateral join from
  `Ryker.Schedules.ScheduleOccurrence.Query`: one index read per run. Each
  run's turn came from a DISTINCT ON over every turn in the database, on every
  `get_automation` a model made (2026-10-04 review).
  """
  def latest_of_occurrence(queryable \\ all()) do
    from([episode_work_turns: t] in queryable,
      where: t.episode_id == parent_as(:episode_schedule_occurrences).child_episode_id,
      order_by: [desc: t.inserted_at, desc: t.id],
      limit: 1,
      select: %{
        accepted_at: t.accepted_at,
        delivered_at: t.delivered_at,
        episode_id: t.episode_id,
        failure_code: t.last_error_code,
        failure_detail: t.last_error_detail,
        finished_at: t.remote_finished_at,
        started_at: t.remote_started_at,
        turn_status: t.status,
        work_attempt_count: t.work_attempt_count
      }
    )
  end

  @doc "Turns whose bodies (briefing, answer, activity) retention already removed."
  def without_bodies(queryable \\ all()),
    do: where(queryable, [episode_work_turns: t], not is_nil(t.operational_pruned_at))

  @doc "Settled, with the briefing and the accepted result still kept."
  def settled_with_bodies(queryable) do
    where(
      queryable,
      [episode_work_turns: t],
      t.status == :settled and is_nil(t.operational_pruned_at) and not is_nil(t.submission) and
        not is_nil(t.candidate)
    )
  end

  def lock_for_update(queryable), do: lock(queryable, "FOR UPDATE")

  @doc "The owner and session to lock before reading the full turn under its own lock."
  def select_identity(queryable) do
    select(
      queryable,
      [episode_work_turns: t],
      struct(t, [:id, :episode_id, :session_id, :turn_ref, :status, :delivery_ref])
    )
  end

  @doc "Each turn with whether its lease is still current by the database clock."
  def select_with_lease_current(queryable) do
    select(
      queryable,
      [episode_work_turns: t],
      {t, t.lease_expires_at > fragment("clock_timestamp()")}
    )
  end

  def lock_for_share(queryable), do: lock(queryable, "FOR SHARE")
end
