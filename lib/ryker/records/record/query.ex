defmodule Ryker.Records.Record.Query do
  @moduledoc "Episode state records (findings, citations, offers), for every read of `episode_state_records`."
  use Ryker, :query
  alias Ryker.Episodes
  alias Ryker.Ingress
  alias Ryker.Records.{Record, Response}
  alias Ryker.Work

  def all, do: from(records in Record, as: :episode_state_records)

  @doc "Open proposals belonging to a settled draft or to one of its exact withdrawn instructions."
  def unsettled_task_offers(episode_id, turn_id, instructions) do
    from(record in all(),
      where:
        record.episode_id == ^episode_id and record.kind == "task_offer" and
          record.status == :open,
      where:
        record.turn_id == ^turn_id or
          fragment("?::jsonb->>'instruction_ref'", record.payload) in ^instructions
    )
  end

  @doc "The confirmed task started by this exact admitted input."
  def for_source_entry(entry) do
    from(r in Record,
      as: :episode_state_records,
      join: e in Episodes.Event,
      on: r.confirmation_ref == type(e.id, :string),
      where: r.episode_id == ^entry.episode_id and e.episode_id == ^entry.episode_id,
      where: r.kind == "task_offer" and r.status == :confirmed and e.kind == :input_admitted,
      where: fragment("?::jsonb #>> '{payload,event_ref}' = ?", e.payload, ^entry.event_ref),
      order_by: [asc: r.inserted_at],
      limit: 1
    )
  end

  @doc "The task already started for this source instruction, across model retries."
  def started_for_instruction(episode_id, instruction_ref, repository) do
    from([episode_state_records: r] in all(),
      where:
        r.episode_id == ^episode_id and r.kind == "task_offer" and r.status == :confirmed and
          r.confirmation_ref == ^instruction_ref and
          fragment("?::jsonb->>'repository'", r.payload) == ^repository,
      order_by: [asc: r.inserted_at],
      limit: 1
    )
  end

  @doc "Open fact proposals named in the reply that was delivered to their originating conversation."
  def delivered_memory_offers do
    from(r in open(),
      join: turn in Work.Turn,
      on: turn.id == r.turn_id and turn.episode_id == r.episode_id,
      where: r.kind == "memory_offer" and not is_nil(turn.delivered_at),
      where: fragment("?::jsonb->>'delivery' = 'reply'", turn.delivery_document),
      where:
        fragment(
          "jsonb_exists(?::jsonb #> '{outcome,record_refs}', ?)",
          turn.delivery_document,
          r.ref
        ),
      select: %{
        id: r.id,
        episode_id: r.episode_id,
        turn_id: r.turn_id,
        subject: fragment("?::jsonb->>'subject'", r.payload)
      }
    )
  end

  @doc "Question references included in a confirmed visible answer from this episode."
  def select_delivered_question_refs(queryable \\ all()) do
    from([episode_state_records: r] in queryable,
      join: t in Work.Turn,
      as: :episode_work_turns,
      on: t.episode_id == r.episode_id,
      where:
        r.kind == "input_request" and not is_nil(t.delivered_at) and
          fragment("?::jsonb->>'delivery' = 'reply'", t.delivery_document) and
          fragment(
            "jsonb_exists(?::jsonb #> '{outcome,record_refs}', ?)",
            t.delivery_document,
            r.ref
          ),
      distinct: true,
      select: r.ref
    )
  end

  def by_id(queryable \\ all(), id), do: where(queryable, [episode_state_records: r], r.id == ^id)

  def by_ref(queryable \\ all(), ref),
    do: where(queryable, [episode_state_records: r], r.ref == ^ref)

  def finding(id),
    do: where(all(), [episode_state_records: r], r.id == ^id and r.kind == "finding")

  def reusable_finding(queryable) do
    where(
      queryable,
      [episode_state_records: r],
      is_nil(r.finding_timeline_at) and
        fragment("COALESCE(?::jsonb->>'status', '') <> 'checkpoint'", r.payload)
    )
  end

  def related_to(id), do: where(all(), [episode_state_records: r], r.related_finding_id == ^id)

  def ordered_by_id(queryable), do: order_by(queryable, [episode_state_records: r], asc: r.id)

  def finding_producers(ids) do
    from(r in by_ids(ids),
      join: t in Work.Turn,
      on: t.id == r.turn_id,
      join: s in Work.Session,
      on: s.id == t.session_id,
      join: e in Episodes.Episode,
      on: e.id == r.episode_id,
      select:
        {r.id,
         %{
           mode: e.execution_mode,
           transport: e.destination_transport,
           conversation: e.destination_conversation_ref,
           thread: e.destination_thread_ref,
           environment: s.environment_ref,
           repository: s.repository_ref,
           policy: s.policy_digest,
           authority: s.authority_digest,
           account: s.emisar_account_ref
         }}
    )
  end

  def repeated_findings(record) do
    occurrences =
      from(c in Episodes.CorrelationClaim,
        join: mine in Episodes.CorrelationClaim,
        on:
          mine.episode_id == ^record.episode_id and mine.scope_ref == c.scope_ref and
            mine.namespace == c.namespace and mine.occurrence_ref == c.occurrence_ref,
        select: c.episode_id
      )

    from(r in reusable_finding(all()),
      where:
        r.id != ^record.id and r.kind == "finding" and r.status == :open and
          is_nil(r.related_finding_id),
      where: r.episode_id == ^record.episode_id or r.episode_id in subquery(occurrences),
      where: fragment("?::jsonb->>'what' = ?", r.payload, ^record.payload["what"]),
      order_by: [asc: r.id],
      limit: 12
    )
  end

  def supported_explanations(episode_id) do
    from(r in reusable_finding(all()),
      where: r.episode_id == ^episode_id and r.kind == "finding" and r.status == :open,
      where:
        fragment(
          "?::jsonb->>'status' = 'explained' AND jsonb_array_length(NULLIF(?::jsonb->'cause_evidence', 'null'::jsonb)) > 0",
          r.payload,
          r.payload
        ),
      order_by: [desc: r.sequence]
    )
    |> with_current_citations()
    |> without_corrected_evidence()
  end

  @doc "IDs of findings whose original citations remain available and current."
  def supported_finding_ids(ids) do
    ids
    |> by_ids()
    |> by_kind("finding")
    |> with_current_citations()
    |> without_corrected_evidence()
    |> select([episode_state_records: r], r.id)
  end

  defp with_current_citations(query) do
    where(
      query,
      [episode_state_records: r],
      fragment(
        """
        NOT EXISTS (
          SELECT 1 FROM jsonb_array_elements_text(NULLIF(?::jsonb->'cause_evidence', 'null'::jsonb)) AS citation(ref)
          WHERE NOT EXISTS (
            SELECT 1 FROM episode_state_records AS evidence
            WHERE evidence.episode_id = ? AND evidence.ref = citation.ref AND evidence.kind = 'evidence'
              AND evidence.status IN ('open', 'confirmed')
          )
        )
        """,
        r.payload,
        r.episode_id
      )
    )
  end

  @doc "The update that moves the records `queryable` selects to `status`, by the database's clock."
  def transition(queryable, status) do
    from(r in queryable,
      update: [set: [status: ^status, updated_at: fragment("clock_timestamp()")]],
      select: r
    )
  end

  def by_ids(queryable \\ all(), ids),
    do: where(queryable, [episode_state_records: r], r.id in ^ids)

  def by_refs(queryable \\ all(), refs),
    do: where(queryable, [episode_state_records: r], r.ref in ^refs)

  @doc "Records made by the Work turns of session `session_id`."
  def by_session_id(session_id) do
    from(r in all(),
      join: t in Work.Turn,
      on: t.id == r.turn_id,
      where: t.session_id == ^session_id
    )
  end

  def by_turn_id(queryable \\ all(), turn_id),
    do: where(queryable, [episode_state_records: r], r.turn_id == ^turn_id)

  def by_confirmed_episode_id(queryable, episode_id),
    do: where(queryable, [episode_state_records: r], r.confirmed_episode_id == ^episode_id)

  def select_episode_ids(queryable),
    do: select(queryable, [episode_state_records: r], r.episode_id)

  def by_operation_id(queryable, operation_id),
    do: where(queryable, [episode_state_records: r], r.operation_id == ^operation_id)

  def excluding_operation(queryable, operation_id),
    do: where(queryable, [episode_state_records: r], r.operation_id != ^operation_id)

  def by_subject_ref(queryable, subject_ref),
    do: where(queryable, [episode_state_records: r], r.subject_ref == ^subject_ref)

  def by_subject_refs(queryable, subject_refs),
    do: where(queryable, [episode_state_records: r], r.subject_ref in ^subject_refs)

  def by_kind(queryable, kind), do: where(queryable, [episode_state_records: r], r.kind == ^kind)

  @doc "Filed, withdrawn or corrected conclusions still present in the accepted answer."
  def retired_case_findings(queryable, refs, message) do
    corrections = active_corrections()
    reported = unverified_diagnosis()

    from(r in queryable,
      where:
        (r.id in subquery(reported) or
           (r.kind == "finding" and
              (r.status in [:dismissed, :superseded] or not is_nil(r.finding_timeline_at))) or
           (r.kind in ["finding", "alert_assessment", "evidence"] and
              exists(subquery(corrections)))) and
          (r.ref in ^refs or
             fragment(
               "strpos(?, nullif(COALESCE(?::jsonb ->> 'what', ?::jsonb ->> 'cause', ?::jsonb ->> 'observation'), '')) > 0",
               ^message,
               r.payload,
               r.payload,
               r.payload
             ))
    )
  end

  @doc "Assessments accepted in this answer or produced by its own Work turn."
  def case_assessments(queryable, turn_id, refs) do
    turn_ids = List.wrap(turn_id)

    from(r in queryable,
      where:
        r.kind == "alert_assessment" and r.status in [:open, :confirmed] and
          (r.turn_id in ^turn_ids or r.ref in ^refs)
    )
  end

  @doc "Current, operator-linked explanations within the same investigation."
  def case_resolutions(queryable) do
    from(r in exclude(queryable, :order_by),
      where: exists(subquery(operator_resolution())),
      order_by: [desc: not is_nil(r.diagnosis_confirmed_by), desc: r.sequence],
      limit: 2
    )
  end

  def confirmed_diagnoses(episode_id) do
    from(r in by_episode_id(episode_id), where: not is_nil(r.diagnosis_confirmed_by))
  end

  def latest_diagnosis_review(episode_id) do
    from(r in by_episode_id(episode_id),
      join: review in Ryker.Records.FindingReview,
      on: review.finding_id == r.id,
      where: review.action in ["confirm_diagnosis", "withdraw_diagnosis"],
      order_by: [desc: review.inserted_at, desc: review.id],
      limit: 1,
      select: review.id
    )
  end

  def except_id(queryable, id), do: where(queryable, [episode_state_records: r], r.id != ^id)

  # The same selection controls capture and whether a reported explanation can
  # re-enter related outcomes after a person explicitly resolves it.
  defp operator_resolution do
    direct = direct_selection()
    linked = linked_selection()
    selected = dynamic(^direct or ^linked)

    from(original in Record,
      where: original.episode_id == parent_as(:episode_state_records).episode_id,
      where: ^selected
    )
  end

  defp direct_selection do
    current =
      all()
      |> with_current_citations()
      |> without_corrected_evidence()
      |> select([episode_state_records: r], r.id)

    dynamic(
      [original],
      original.id == parent_as(:episode_state_records).id and original.id in subquery(current) and
        not is_nil(original.diagnosis_confirmed_by) and original.status == :open and
        is_nil(original.finding_timeline_at) and is_nil(original.related_finding_id)
    )
  end

  defp linked_selection do
    dynamic(
      [original],
      is_nil(parent_as(:episode_state_records).diagnosis_reviewed_at) and
        original.resolution_finding_id == parent_as(:episode_state_records).id and
        original.kind == "finding" and original.status == :answered and
        not is_nil(original.finding_resolved_by) and is_nil(original.finding_timeline_at) and
        fragment("?::jsonb ->> 'status' = 'unexplained'", original.payload)
    )
  end

  @doc "Explained findings cited or stated in the actual accepted answer, never an arbitrary earlier note."
  def case_final_findings(queryable, refs, message) do
    from(r in queryable,
      where:
        r.kind == "finding" and r.status in [:open, :confirmed] and is_nil(r.finding_timeline_at) and
          fragment("?::jsonb ->> 'status' = 'explained'", r.payload) and
          (r.ref in ^refs or
             fragment("strpos(?, nullif(?::jsonb ->> 'what', '')) > 0", ^message, r.payload)),
      order_by: [desc: r.sequence],
      limit: 32
    )
  end

  def by_payload(queryable, payload),
    do: where(queryable, [episode_state_records: r], r.payload == ^payload)

  @doc "Accepted, referenced correction results with bounded turn receipts, newest first."
  def accepted_guidance_results(references) do
    all()
    |> by_kind("guidance_result")
    |> in_use()
    |> join(:inner, [episode_state_records: r], t in Work.Turn,
      on: t.id == r.turn_id,
      as: :episode_work_turns
    )
    |> where(
      [episode_state_records: r, episode_work_turns: t],
      fragment("?::jsonb ->> 'guidance_ref'", r.payload) in ^references and
        not is_nil(t.accepted_at) and t.status in [:delivery_pending, :settled] and
        fragment(
          "jsonb_exists(?::jsonb #> '{outcome,record_refs}', ?)",
          t.delivery_document,
          r.ref
        )
    )
    |> order_by([episode_state_records: r, episode_work_turns: t],
      desc: t.accepted_at,
      desc: r.sequence
    )
    |> select([episode_state_records: r, episode_work_turns: t], %{
      "accepted_at" => t.accepted_at,
      "delivered_at" => t.delivered_at,
      "episode_id" => r.episode_id,
      "payload" => r.payload,
      "record_ref" => r.ref
    })
  end

  @doc "Evidence still supported by the investigation, including corrections recorded in later turns."
  def current_evidence(episode_id) do
    episode_id
    |> by_episode_id()
    |> by_kind("evidence")
    |> in_use()
    |> without_corrected_evidence()
  end

  def without_corrected_evidence(queryable, rechecking_turn_id \\ nil) do
    corrections =
      if is_nil(rechecking_turn_id),
        do: active_corrections(),
        else: where(active_corrections(), [c], c.turn_id != ^rechecking_turn_id)

    where(queryable, [episode_state_records: r], not exists(subquery(corrections)))
  end

  # Corrections are append-only. The original remains open for the timeline, but
  # neither it nor a finding or assessment that cites it can supply current proof.
  defp active_corrections do
    from(c in Record,
      where:
        c.episode_id == parent_as(:episode_state_records).episode_id and
          c.kind == "evidence" and c.status in [:open, :confirmed],
      where: fragment("?::jsonb -> 'supersedes' <> '[]'::jsonb", c.payload),
      where:
        fragment(
          """
          jsonb_exists_any(?::jsonb -> 'supersedes',
            ARRAY[?::text] || ARRAY(SELECT jsonb_array_elements_text(
               COALESCE(NULLIF(?::jsonb -> 'cause_evidence', 'null'::jsonb),
                      NULLIF(?::jsonb -> 'evidence_refs', 'null'::jsonb), '[]'::jsonb))))
          """,
          c.payload,
          parent_as(:episode_state_records).ref,
          parent_as(:episode_state_records).payload,
          parent_as(:episode_state_records).payload
        ),
      select: 1
    )
  end

  @doc "Current evidence taking the place of any of these exact references."
  def superseding_evidence(episode_id, references) do
    episode_id
    |> by_episode_id()
    |> by_kind("evidence")
    |> in_use()
    |> where(
      [episode_state_records: r],
      fragment("?::jsonb -> 'supersedes' <> '[]'::jsonb", r.payload)
    )
    |> where(
      [episode_state_records: r],
      fragment("jsonb_exists_any(?::jsonb -> 'supersedes', ?)", r.payload, ^references)
    )
  end

  @doc "Still in use: open or confirmed."
  def in_use(queryable),
    do: where(queryable, [episode_state_records: r], r.status in [:open, :confirmed])

  @doc "Open, or a question even once answered: a question owns its wait until admission resumes."
  def open_or_question(queryable) do
    where(
      queryable,
      [episode_state_records: r],
      r.status == :open or r.kind == "input_request"
    )
  end

  def without_wait_error(queryable),
    do: where(queryable, [episode_state_records: r], is_nil(r.wait_error))

  def ordered_by_sequence(queryable),
    do: order_by(queryable, [episode_state_records: r], asc: r.sequence)

  def ordered_by_sequence_desc(queryable),
    do: order_by(queryable, [episode_state_records: r], desc: r.sequence)

  @doc "The ref of the Work turn that made each record."
  def select_turn_refs(queryable),
    do: from(r in queryable, join: t in Work.Turn, on: t.id == r.turn_id, select: t.turn_ref)

  def select_payloads(queryable), do: select(queryable, [episode_state_records: r], r.payload)

  @doc "Each record's title, as its payload names it."
  def select_titles(queryable),
    do: select(queryable, [episode_state_records: r], fragment("(?::jsonb)->>'title'", r.payload))

  def select_latest_insert(queryable),
    do: select(queryable, [episode_state_records: r], max(r.inserted_at))

  @doc "Records other than progress Work reported about feedback on its pull request."
  def not_feedback_progress(queryable) do
    where(
      queryable,
      [episode_state_records: r],
      fragment("COALESCE((?::jsonb)->>'phase', '') NOT LIKE 'feedback:%'", r.payload)
    )
  end

  @doc """
  Episode `episode_id`'s 16 latest open publication offers made by a settled
  turn, each with that turn's delivered answer, as `{record, delivery_document}`.
  """
  def delivered_publication_offers(episode_id) do
    from(record in all(),
      join: turn in Work.Turn,
      on: turn.id == record.turn_id and turn.episode_id == record.episode_id,
      where:
        record.episode_id == ^episode_id and record.kind == "publication_offer" and
          record.status == :open and turn.status == :settled,
      order_by: [desc: record.sequence],
      limit: 16,
      select: {record, turn.delivery_document}
    )
  end

  def select_ids_and_payloads(queryable),
    do: select(queryable, [episode_state_records: r], {r.id, r.payload})

  def limit_to(queryable, count), do: limit(queryable, ^count)

  @doc "Record `ref` with the episode and the Work turn that made it, as `{record, episode, turn}`."
  def by_ref_with_origin_turn(ref) do
    from(r in all(),
      join: e in Episodes.Episode,
      on: e.id == r.episode_id,
      join: t in Work.Turn,
      on: t.id == r.turn_id and t.episode_id == r.episode_id,
      where: r.ref == ^ref,
      select: {r, e, t}
    )
  end

  @doc "The latest offer confirmed as task `episode_id`."
  def task_offer_confirming(episode_id) do
    from(r in all(),
      where: r.kind == "task_offer" and r.confirmed_episode_id == ^episode_id,
      order_by: [desc: r.confirmed_at],
      limit: 1
    )
  end

  # An old classification only tells us what the model concluded. A signed choice
  # may still establish that exact finding; old acknowledgements and restores cannot.
  defp unverified_diagnosis do
    from(r in all(),
      where: r.episode_id == parent_as(:episode_state_records).episode_id,
      where:
        not r.directly_observed and
          ((r.kind == "finding" and fragment("?::jsonb->>'status' = 'explained'", r.payload) and
              not exists(subquery(operator_resolution()))) or
             (r.kind == "alert_assessment" and
                fragment("?::jsonb->>'cause_status' = 'identified'", r.payload))),
      select: r.id
    )
  end

  @doc "An episode's latest `limit` findings and evidence still in use, as a later outcome recalls them."
  def outcome_records(episode_id, limit) do
    reported = unverified_diagnosis()

    from(r in all(),
      where: r.id not in subquery(reported),
      where:
        r.episode_id == ^episode_id and
          r.kind in ["evidence", "coverage", "finding", "progress", "alert_assessment"] and
          r.status in [:open, :confirmed] and
          (r.kind != "finding" or
             (is_nil(r.finding_timeline_at) and
                fragment("COALESCE(?::jsonb->>'status', '') <> 'checkpoint'", r.payload))),
      order_by: [desc: r.sequence],
      limit: ^limit
    )
    |> without_corrected_evidence()
  end

  def by_episode_id(queryable \\ all(), episode_id),
    do: where(queryable, [episode_state_records: r], r.episode_id == ^episode_id)

  def by_status(queryable, status),
    do: where(queryable, [episode_state_records: r], r.status == ^status)

  def open(queryable \\ all()),
    do: where(queryable, [episode_state_records: r], r.status == :open)

  def cooling_wait_refs(queryable, retry_before) do
    queryable
    |> by_wait_error("resume_failed")
    |> where([episode_state_records: r], r.updated_at > ^retry_before)
    |> select([episode_state_records: r], r.ref)
  end

  def by_wait_error(queryable, code),
    do: where(queryable, [episode_state_records: r], r.wait_error == ^code)

  @doc "An episode's open wait `wait_ref`."
  def open_wait(episode_id, wait_ref) do
    episode_id
    |> by_episode_id()
    |> open()
    |> where([episode_state_records: r], r.ref == ^wait_ref and r.kind == "event_wait")
  end

  @doc """
  A watch for a source event with no hard deadline: a question may leave it
  open beside it, and it holds no episode by itself.
  """
  def event_only_wait do
    dynamic(
      [episode_state_records: r],
      r.kind == "event_wait" and
        fragment("?::jsonb->'event_matcher'->>'type' = 'source_event'", r.payload) and
        fragment("?::jsonb->>'deadline_at' IS NULL", r.payload)
    )
  end

  def event_only_waits(queryable), do: where(queryable, ^event_only_wait())

  @doc "Event waits whose deadline is after `now`: a timer, or a watch that times out."
  def pending_by_clock(queryable, now) do
    where(
      queryable,
      [episode_state_records: r],
      r.kind == "event_wait" and
        fragment("(?::jsonb->>'deadline_at')::timestamptz > ?", r.payload, ^now)
    )
  end

  def ordered_by_oldest(queryable),
    do: order_by(queryable, [episode_state_records: r], asc: r.inserted_at, asc: r.id)

  def select_rows(queryable), do: select(queryable, [episode_state_records: r], r)
  def lock_for_share(queryable), do: lock(queryable, "FOR SHARE")
  def lock_for_update(queryable), do: lock(queryable, "FOR UPDATE")

  def by_kinds(queryable \\ all(), kinds),
    do: where(queryable, [episode_state_records: r], r.kind in ^kinds)

  @doc """
  The offer `ref` of one of `kinds` with the episode and Work turn that made
  it, all three locked, as its confirmation reads them.
  """
  def offer_with_origin(ref, kinds) do
    ref
    |> by_ref()
    |> by_kinds(kinds)
    |> with_joined_origin()
    |> lock("FOR UPDATE")
  end

  @doc """
  The question `ref` of episode `episode_id` a person answered live, with the
  answer and the message that gave it, all three locked: a decided message
  from a user, its bodies still kept.
  """
  def answered_question(ref, episode_id) do
    from(record in all(),
      join: response in Response,
      on: response.record_id == record.id,
      join: entry in Ingress.Inbox.Entry,
      on: entry.id == response.inbox_entry_id,
      where:
        record.ref == ^ref and record.kind == "input_request" and record.status == :answered and
          record.episode_id == ^episode_id and entry.episode_id == ^episode_id and
          entry.status == :decided and entry.actor_kind == :user and
          entry.execution_mode == :live and is_nil(entry.operational_pruned_at),
      select: {record, response, entry},
      lock: "FOR UPDATE"
    )
  end

  @doc "Candidate answer provenance only; callers must recheck the locked question before saving."
  def answered_question_source(ref, episode_id),
    do: ref |> answered_question(episode_id) |> exclude(:lock)

  @doc """
  The open readiness offer of `episode_id`'s turn `turn_id` that confirmed
  task `task_ref` asked for, as `{offer, task}`. Its confirmed task grant is
  independent of delivery in the conversation that requested it.
  """
  def task_readiness(episode_id, turn_id, task_ref) do
    from(offer in all(),
      join: task in Record,
      on: task.ref == ^task_ref and task.confirmed_episode_id == ^episode_id,
      where:
        offer.episode_id == ^episode_id and offer.turn_id == ^turn_id and
          offer.kind == "publication_offer" and offer.status == :open and
          offer.operation_id == "host:publication:ready",
      where: task.kind == "task_offer" and task.status == :confirmed,
      select: {offer, task}
    )
  end

  @doc """
  The open publication offer `record_ref` with its episode, the turn that
  made it and that turn's session, as `{record, episode, turn, session}`.
  """
  def publication_offer(record_ref) do
    from(record in all(),
      join: episode in Episodes.Episode,
      on: episode.id == record.episode_id,
      join: turn in Work.Turn,
      on: turn.id == record.turn_id and turn.episode_id == record.episode_id,
      join: session in Work.Session,
      on: session.id == turn.session_id and session.episode_id == record.episode_id,
      where:
        record.ref == ^record_ref and record.kind == "publication_offer" and
          record.status == :open,
      select: {record, episode, turn, session}
    )
  end

  @doc """
  Who confirmed the task episode `episode_id` runs, for `repository`: the
  first confirmed task offer naming it.
  """
  def task_grant(episode_id, repository) do
    from(task in all(),
      where:
        task.kind == "task_offer" and task.status == :confirmed and
          task.confirmed_episode_id == ^episode_id and
          fragment("(?::jsonb) ->> 'repository' = ?", task.payload, ^repository),
      order_by: [asc: task.sequence],
      limit: 1,
      select: task.confirmed_by_actor_ref
    )
  end

  @doc """
  The incident offer `record_ref` with its episode, the turn that made it and
  that turn's session, as `{record, episode, turn, session}`. Only the offer's
  row is locked: it serializes its requests and investigations, and locking
  the episode, turn and session made every write to that conversation's work
  wait for the request (2026-10-04 review).
  """
  def incident_offer(record_ref) do
    from(record in all(),
      join: episode in Episodes.Episode,
      on: episode.id == record.episode_id,
      join: turn in Work.Turn,
      on: turn.id == record.turn_id and turn.episode_id == record.episode_id,
      join: session in Work.Session,
      on: session.id == turn.session_id and session.episode_id == turn.episode_id,
      where:
        record.ref == ^record_ref and record.kind == "task_offer" and
          fragment("(?::jsonb ->> 'kind') = 'incident'", record.payload),
      select: {record, episode, turn, session},
      lock: fragment("FOR UPDATE OF ?", record)
    )
  end

  @doc "Each record with the episode and the Work turn that made it."
  def with_joined_origin(queryable) do
    queryable
    |> join(:inner, [episode_state_records: r], e in Episodes.Episode,
      on: e.id == r.episode_id,
      as: :episode_kernel_episodes
    )
    |> join(:inner, [episode_state_records: r], t in Work.Turn,
      on: t.id == r.turn_id and t.episode_id == r.episode_id,
      as: :episode_work_turns
    )
    |> select(
      [episode_state_records: r, episode_kernel_episodes: e, episode_work_turns: t],
      {r, e, t}
    )
  end
end
