defmodule Ryker.Memories.ReviewProof.Query do
  @moduledoc "Native row versions and custody for a staff review, without returning source text."
  use Ryker, :query
  alias Ryker.Episodes
  alias Ryker.Knowledge
  alias Ryker.Learning
  alias Ryker.Records
  alias Ryker.Work

  def finding(id) do
    from(r in Records.Record.Query.finding(id),
      join: t in Work.Turn,
      on: t.id == r.turn_id,
      join: s in Work.Session,
      on: s.id == t.session_id,
      join: e in Episodes.Episode,
      on: e.id == r.episode_id,
      select:
        {r, fragment("?.xmin::text", r), not is_nil(s.environment_ref),
         fragment(
           """
           encode(sha256(convert_to(jsonb_build_array(?, ?, ?, ?, ?, ?, ?, ?, ?)::text, 'UTF8')), 'hex')
           """,
           e.execution_mode,
           e.destination_transport,
           e.destination_conversation_ref,
           e.destination_thread_ref,
           s.environment_ref,
           s.repository_ref,
           s.policy_digest,
           s.authority_digest,
           s.emisar_account_ref
         )}
    )
  end

  def evidence(episode, refs) do
    from(r in Records.Record.Query.current_evidence(episode),
      where: r.ref in ^refs,
      order_by: r.ref,
      select: {r, fragment("?.xmin::text", r)}
    )
  end

  def occurrences(episode) do
    from(c in Episodes.CorrelationClaim.Query.by_episode_id(episode),
      order_by: [
        fragment("jsonb_build_array(?, ?, ?)::text", c.scope_ref, c.namespace, c.occurrence_ref),
        c.id
      ],
      select:
        {fragment(
           "encode(sha256(convert_to(jsonb_build_array(?, ?, ?)::text, 'UTF8')), 'hex')",
           c.scope_ref,
           c.namespace,
           c.occurrence_ref
         ), type(fragment("greatest(?, ?)", c.updated_at, c.inserted_at), :utc_datetime_usec),
         fragment("?.xmin::text", c)}
    )
  end

  def topic(id) do
    from(h in Knowledge.ConversationKnowledge.Query.by_id(id),
      select: {h, fragment("?.xmin::text", h)}
    )
  end

  def revision(id) do
    from(r in Knowledge.KnowledgeRevision.Query.by_knowledge_id(id),
      order_by: [desc: r.version],
      limit: 1,
      select:
        {r, fragment("?.xmin::text", r),
         fragment(
           """
           encode(sha256(convert_to(jsonb_build_array(?::jsonb, ?::jsonb, ?, ?, ?)::text, 'UTF8')), 'hex')
           """,
           r.state,
           r.source_dependencies,
           r.source_generation,
           r.source_input_id,
           r.source_result_ref
         )}
    )
  end

  def sources(id, generation) do
    from(s in Knowledge.KnowledgeSource.Query.by_generation(id, generation),
      join: o in Learning.ConversationObservation,
      on: o.id == s.observation_id,
      order_by: o.id,
      select:
        {s.receipt_fingerprint, fragment("?.xmin::text", s), o.id, fragment("?.xmin::text", o)}
    )
  end

  def for_update(queryable), do: lock(queryable, "FOR UPDATE")
  def for_share(queryable), do: lock(queryable, "FOR SHARE")
end
