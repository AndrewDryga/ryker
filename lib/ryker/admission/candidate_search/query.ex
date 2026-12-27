defmodule Ryker.Admission.CandidateSearch.Query do
  @moduledoc """
  The indexed lanes routing searches for the episodes one input may belong
  to (`Ryker.Admission.CandidateSearch`), and the counts that weigh its words
  and identifiers. Every lane reads only what `eligible/2` allows.
  """
  use Ryker, :query
  alias Ryker.Episodes
  alias Ryker.Ingress
  alias Ryker.Publication
  alias Ryker.Work

  @active_states [:working, :waiting_for_input, :waiting_for_event]

  # The episodes `request` may be offered in correlation `scope`: of its
  # execution mode, in a conversation the scope allows, with history kept.
  # Active long-running work stays eligible whatever the history window says;
  # the window only bounds how far completed history is offered. Work whose
  # every message was deleted is not offered: a question deleted and posted
  # again joined the deleted one's work and waited 37 s behind a turn that only
  # decided to stay silent (overnight QA, 2026-10-09).
  defp eligible(request, scope) do
    from(episode in Episodes.Episode.Query.all(),
      where:
        episode.execution_mode == ^request.execution_mode and
          episode.destination_conversation_ref in ^scope.conversation_refs and
          is_nil(episode.history_pruned_at),
      where: episode.state in ^@active_states or episode.updated_at >= ^request.history_cutoff,
      where: not exists(origins()) or exists(kept_origins())
    )
    |> in_work_scope(request.work_scope)
  end

  defp latest_work_session do
    from(session in Work.Session.Query.for_work(),
      where: session.episode_id == parent_as(:episode_kernel_episodes).id,
      order_by: [desc: session.generation],
      limit: 1
    )
  end

  @doc "Candidates pinned to a different PR, before or after the first push."
  def other_pull_requests(episode_ids, number) do
    publication =
      from(p in Publication.Publication.Query.all(),
        where: p.episode_id == parent_as(:episode_kernel_episodes).id,
        order_by: [desc: p.inserted_at, desc: p.id],
        limit: 1,
        select: %{number: p.pull_request_number}
      )

    from(e in Episodes.Episode.Query.by_ids(episode_ids),
      left_lateral_join: p in subquery(publication),
      as: :episode_publications,
      on: true,
      left_lateral_join: s in subquery(latest_work_session()),
      as: :episode_work_sessions,
      on: true,
      where:
        p.number != ^number or
          (fragment("?::jsonb->>'kind' = 'existing_pull_request'", s.publication_target) and
             fragment(
               "?::jsonb->>'number' <> ?",
               s.publication_target,
               ^Integer.to_string(number)
             )),
      select: e.id
    )
  end

  @doc "Episodes whose latest Work session belongs to the incoming environment and Emisar connection."
  def in_work_scope(queryable, work_scope), do: where(queryable, ^matches_scope(work_scope))

  defp matches_scope(work_scope) do
    latest = latest_work_session()

    matching =
      from(session in subquery(latest), as: :episode_work_sessions)
      |> Work.Session.Query.with_pin(work_scope)
      |> select([episode_work_sessions: s], 1)

    clarification =
      from(entry in Ingress.Inbox.Entry.Query.all(),
        where:
          entry.episode_id == parent_as(:episode_kernel_episodes).id and
            entry.decision_action == :ask,
        select: 1
      )

    matching_clarification =
      from([ingress_inbox_entries: e] in clarification,
        where:
          fragment(
            "(?::jsonb ->> 'environment_ref') IS NOT DISTINCT FROM ?::text",
            e.work_profile,
            ^work_scope.environment_ref
          ),
        where:
          fragment(
            "(?::jsonb ->> 'emisar_connection_ref') IS NOT DISTINCT FROM ?::text",
            e.work_profile,
            ^work_scope.emisar_connection_ref
          )
      )

    if Enum.all?(work_scope, fn {_field, value} -> is_nil(value) end) do
      dynamic(
        exists(matching) or
          (not exists(latest) and (not exists(clarification) or exists(matching_clarification)))
      )
    else
      dynamic(exists(matching) or (not exists(latest) and exists(matching_clarification)))
    end
  end

  defp origins do
    from(origin in Episodes.Origin.Query.all(),
      where: origin.episode_id == parent_as(:episode_kernel_episodes).id,
      select: 1
    )
  end

  defp kept_origins do
    from(origin in Episodes.Origin.Query.all(),
      left_join: deletion in Ingress.Inbox.Entry,
      on: deletion.native_input_id == origin.native_input_id and deletion.event_kind == :delete,
      where: origin.episode_id == parent_as(:episode_kernel_episodes).id and is_nil(deletion.id),
      select: 1
    )
  end

  # Match the latest revision first. An ineligible owner must not expose an
  # older revision from a different work scope.
  defp current_owner(native_input_id, transport, execution_mode) do
    current =
      native_input_id
      |> Episodes.Origin.Query.current_owner(transport, execution_mode)
      |> exclude(:select)
      |> select([origin], origin.episode_id)

    from(e in Episodes.Episode.Query.all(), where: e.id in subquery(current))
  end

  def owner_outside_scope(input, execution_mode, work_scope) do
    outside = dynamic(not (^matches_scope(work_scope)))

    current_owner(input.native_input_id, input.destination.transport, execution_mode)
    |> where(^outside)
  end

  def source_owner_id(request) do
    current_owner(request.native_input_id, request.transport, request.execution_mode)
    |> in_work_scope(request.work_scope)
    |> Episodes.Episode.Query.select_ids()
  end

  @doc "Load each match with its scope, ranking keys and summary, leaving the indexed text in SQL."
  def candidates(ids) do
    from(e in Episodes.Episode.Query.by_ids(ids),
      left_join: digest in Episodes.RoutingDigest,
      on: digest.episode_id == e.id,
      select:
        {e, struct(digest, [:episode_id, :conversation_refs, :anchor_keys, :title, :input_count])}
    )
  end

  @doc "The `limit` eligible episodes that share the most of `anchors`, then the latest."
  def identity_lane(request, scope, anchors, limit) do
    from(episode in eligible(request, scope),
      join: digest in Episodes.RoutingDigest,
      on: digest.episode_id == episode.id,
      where: fragment("? && ?::text[]", digest.anchor_keys, ^anchors),
      order_by: [
        desc:
          fragment(
            "cardinality(ARRAY(SELECT unnest(?) INTERSECT SELECT unnest(?::text[])))",
            digest.anchor_keys,
            ^anchors
          ),
        desc: episode.updated_at,
        asc: episode.id
      ],
      limit: ^limit,
      select: episode.id
    )
  end

  @doc """
  The `limit` eligible episodes of `request`'s thread, active ones first:
  those that answer there, and `origin_ids`, those with an input posted
  there. Thread gravity follows the exact transport, conversation and thread
  identity, never a bare timestamp: the same Slack thread_ts in two channels
  is two different threads.
  """
  def thread_lane(request, scope, origin_ids, limit) do
    from(episode in eligible(request, scope),
      where:
        (episode.destination_transport == ^request.transport and
           episode.destination_conversation_ref == ^scope.conversation_ref and
           episode.destination_thread_ref == ^request.thread_ref) or
          episode.id in ^origin_ids,
      order_by: [
        desc: episode.state in ^@active_states,
        desc: episode.updated_at,
        asc: episode.id
      ],
      limit: ^limit,
      select: episode.id
    )
  end

  @doc "Up to `limit` episodes with an input posted in `request`'s exact thread."
  def thread_origin_ids(request, scope, limit) do
    from(origin in Episodes.Origin,
      where:
        origin.transport == ^request.transport and
          origin.conversation_ref == ^scope.conversation_ref and
          origin.thread_ref == ^request.thread_ref,
      group_by: origin.episode_id,
      order_by: [desc: max(origin.occurred_at), asc: origin.episode_id],
      limit: ^limit,
      select: origin.episode_id
    )
  end

  @doc "The `limit` eligible episodes still active, the latest first."
  def recent_active_lane(request, scope, limit) do
    from(episode in eligible(request, scope),
      where: episode.state in ^@active_states,
      order_by: [desc: episode.updated_at, asc: episode.id],
      limit: ^limit,
      select: episode.id
    )
  end

  @doc "The routing digests of the episodes `request` may be offered."
  def searchable(request, scope) do
    from(digest in Episodes.RoutingDigest,
      join: episode in subquery(eligible(request, scope)),
      on: episode.id == digest.episode_id
    )
  end

  @doc """
  Of `searchable`'s digests, how many hold each of `lexemes` in their words,
  as `{lexeme, count}`; a lexeme none holds is left out.
  """
  def lexeme_counts(searchable, lexemes) do
    from(digest in searchable,
      cross_join: word in fragment("SELECT unnest(?::text[]) AS lexeme", ^lexemes),
      where:
        fragment(
          "? @@ to_tsquery('simple', quote_literal(?))",
          digest.search_vector,
          word.lexeme
        ),
      group_by: word.lexeme,
      select: {word.lexeme, count()}
    )
  end

  @doc "How many eligible episodes share each requested identifier, including those beyond the lane limit."
  def anchor_counts(searchable, anchors) do
    from(digest in searchable,
      inner_lateral_join: hit in fragment("SELECT unnest(?) AS key", digest.anchor_keys),
      on: hit.key in ^anchors,
      where: fragment("? && ?::text[]", digest.anchor_keys, ^anchors),
      group_by: hit.key,
      select: {hit.key, count(digest.episode_id, :distinct)}
    )
  end

  @doc """
  The `limit` eligible episodes whose words match `terms`, a `to_tsquery`
  expression, as `{id, matched}`, most matched first. `matched` sums the
  rarity (`idfs`) of each of `lexemes` the work holds, weighted by where it
  appears by `field_weights` (title, opening or latest message, elsewhere).
  """
  def text_lane(request, scope, terms, {lexemes, idfs}, field_weights, limit) do
    %{"A" => a, "B" => b, "C" => c, "D" => d} = field_weights

    scored =
      from(episode in eligible(request, scope),
        join: digest in Episodes.RoutingDigest,
        on: digest.episode_id == episode.id,
        where: fragment("? @@ to_tsquery('simple', ?)", digest.search_vector, ^terms),
        select: %{
          id: episode.id,
          updated_at: episode.updated_at,
          matched:
            fragment(
              """
              (SELECT coalesce(sum(q.idf * CASE
                  WHEN 'A' = ANY(u.weights) THEN ?::float8
                  WHEN 'B' = ANY(u.weights) THEN ?::float8
                  WHEN 'C' = ANY(u.weights) THEN ?::float8
                  ELSE ?::float8 END), 0)
               FROM unnest(?) AS u
               JOIN unnest(?::text[], ?::float8[]) AS q(lexeme, idf) ON q.lexeme = u.lexeme)
              """,
              ^a,
              ^b,
              ^c,
              ^d,
              digest.search_vector,
              ^lexemes,
              ^idfs
            )
        }
      )

    from(row in subquery(scored),
      order_by: [desc: row.matched, desc: row.updated_at, asc: row.id],
      limit: ^limit,
      select: {row.id, row.matched}
    )
  end

  @doc """
  The `limit` eligible episodes whose meaning vector from `model` is at
  least `floor` similar to `vector`, as IDs and similarities with the nearest
  first. The dot product of two normalized vectors is their cosine.
  """
  def meaning_lane(request, scope, model, vector, floor, limit) do
    scored =
      from(episode in eligible(request, scope),
        join: digest in Episodes.RoutingDigest,
        on: digest.episode_id == episode.id,
        where: digest.embedding_model == ^model,
        select: %{
          id: episode.id,
          updated_at: episode.updated_at,
          similarity:
            fragment(
              "(SELECT sum(a * b)::float8 FROM unnest(?, ?::real[]) AS t(a, b))",
              digest.embedding,
              ^vector
            )
        }
      )

    from(row in subquery(scored),
      where: row.similarity >= ^floor,
      order_by: [desc: row.similarity, desc: row.updated_at, asc: row.id],
      limit: ^limit,
      select: {row.id, row.similarity}
    )
  end

  @doc "The similarity of each of `episode_ids` with a `model` vector to `vector`."
  def similarities(episode_ids, model, vector) do
    from(digest in Episodes.RoutingDigest,
      where: digest.episode_id in ^episode_ids and digest.embedding_model == ^model,
      select:
        {digest.episode_id,
         fragment(
           "(SELECT sum(a * b)::float8 FROM unnest(?, ?::real[]) AS t(a, b))",
           digest.embedding,
           ^vector
         )}
    )
  end
end
