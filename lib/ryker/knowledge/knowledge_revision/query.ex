defmodule Ryker.Knowledge.KnowledgeRevision.Query do
  @moduledoc "Every version of each topic, for every read of `conversation_knowledge_revisions`."
  use Ryker, :query
  alias Ryker.Knowledge.{ConversationKnowledge, KnowledgeRevision}

  def all, do: from(revisions in KnowledgeRevision, as: :conversation_knowledge_revisions)

  def by_knowledge_id(queryable \\ all(), knowledge_id),
    do: where(queryable, [conversation_knowledge_revisions: r], r.knowledge_id == ^knowledge_id)

  def by_knowledge_ids(queryable \\ all(), knowledge_ids),
    do: where(queryable, [conversation_knowledge_revisions: r], r.knowledge_id in ^knowledge_ids)

  def by_version(queryable, version),
    do: where(queryable, [conversation_knowledge_revisions: r], r.version == ^version)

  def lock_for_share(queryable), do: lock(queryable, "FOR SHARE")

  def ordered_by_version(queryable),
    do: order_by(queryable, [conversation_knowledge_revisions: r], asc: r.version)

  @doc "The exact versions a Work session retained, in lock order."
  def exposed_versions(exposures) do
    rows = Enum.map(exposures, &Map.take(&1, [:knowledge_id, :version]))
    types = %{knowledge_id: :binary_id, version: :integer}

    from(r in all(),
      join: e in values(rows, types),
      on: e.knowledge_id == r.knowledge_id and e.version == r.version,
      order_by: [asc: r.knowledge_id, asc: r.version],
      select: map(r, [:knowledge_id, :version, :source_generation, :state, :source_dependencies])
    )
  end

  @doc "Referenced revisions still in the current generation that have kept their words."
  def current_references(references) do
    rows =
      for reference <- references do
        %{
          knowledge_id: reference["knowledge_id"],
          generation: reference["generation"],
          version: reference["through_version"]
        }
      end

    types = %{knowledge_id: :binary_id, generation: :integer, version: :integer}

    from(r in all(),
      join: ref in values(rows, types),
      on:
        ref.knowledge_id == r.knowledge_id and ref.generation == r.source_generation and
          ref.version == r.version,
      join: head in ConversationKnowledge,
      on: head.id == r.knowledge_id and head.source_generation == r.source_generation,
      where: fragment(~s(?::jsonb <> '{"retention":"pruned"}'::jsonb), r.state)
    )
  end
end
