defmodule Ryker.Behaviors.Recall do
  @moduledoc """
  Reading confirmed behavior for a model: the preferences, guidance and
  standing assignments one turn is given, and the guidance a memory search
  reaches. A live read counts a use of the guidance it returns; a shadow turn
  reads the same and counts nothing.

  `Ryker.Behaviors` is the context's public boundary and forwards here.
  """
  alias Ryker.Behaviors
  alias Ryker.Behaviors.Behavior
  alias Ryker.Behaviors.StandingAssignmentRun
  alias Ryker.Episodes
  alias Ryker.Maps
  alias Ryker.Memories
  alias Ryker.Reference
  alias Ryker.Repo
  alias Ryker.Work

  @doc "Returns the bounded confirmed behavior context for one exact episode turn."
  @spec model_context(Episodes.Episode.t(), String.t() | nil, String.t() | nil) :: map()
  def model_context(%Episodes.Episode{} = episode, operator_ref, repository)
      when (is_binary(operator_ref) or is_nil(operator_ref)) and
             (is_binary(repository) or is_nil(repository)) do
    context = %{
      conversation_ref: episode.destination_conversation_ref,
      execution_mode: episode.execution_mode,
      operator_ref: operator_ref,
      repository: repository,
      workspace_ref: Episodes.Scope.workspace_ref(episode)
    }

    assignments = assignment_context(episode.id)
    {guidance, selection} = selected_guidance(context, assignments)

    %{
      "guidance" => guidance,
      "guidance_selection" => selection,
      "preferences" => effective_preferences(context),
      "standing_assignments" => assignments
    }
  end

  def model_context(_episode, _operator_ref, _repository),
    do: %{"guidance" => [], "preferences" => %{}, "standing_assignments" => []}

  @doc "Only still-current guidance contributes obligations; a withdrawn source cannot block work."
  def required_outputs(%Work.Turn{submission: %{"context" => context}}) do
    documents = get_in(context, ["operator_context", "guidance"]) || []
    references = Enum.map(documents, & &1["behavior_ref"])

    current =
      Behavior.Query.by_refs(references)
      |> Behavior.Query.by_kind(:guidance)
      |> Behavior.Query.by_status(:active)
      |> Behavior.Query.unexpired()
      |> Repo.all()
      |> Map.new(&{&1.ref, &1})

    for document <- documents,
        %Behavior{} = behavior <- [current[document["behavior_ref"]]],
        behavior.revision == document["revision"],
        requirement <- document["requirements"] || [] do
      Map.merge(requirement, %{"guidance_ref" => behavior.ref, "revision" => behavior.revision})
    end
  end

  def required_outputs(_turn), do: []

  @doc false
  def search_page(context, page) do
    case retrieval_context(context) do
      {:ok, context} -> search_visible_page(context, page)
      _ -> :done
    end
  end

  defp effective_preferences(context) do
    case retrieval_context(context) do
      {:ok, context} -> preference_context(context)
      {:error, _reason} -> %{}
    end
  end

  defp preference_context(context) do
    active_for_context(:preference, context)
    |> Enum.sort_by(&preference_rank/1)
    |> Enum.reduce(%{}, fn behavior, preferences ->
      Map.put_new(preferences, behavior.payload["key"], %{
        "behavior_ref" => behavior.ref,
        "scope" => Atom.to_string(behavior.scope_kind),
        "value" => behavior.payload["value"]
      })
    end)
  end

  # A required correction belongs to its assignment, not to whatever words
  # this run's notification happens to contain. Keep it ahead of optional
  # advice, without silently dropping requirements to the advisory limit.
  defp selected_guidance(context, assignments) do
    identities = Enum.map(assignments, & &1["assignment_identity"])
    references = Enum.map(assignments, & &1["assignment_ref"])

    candidates =
      active_for_context(:guidance, context)
      |> Enum.filter(fn behavior ->
        is_nil(behavior.payload["assignment_ref"]) or
          behavior.payload["assignment_ref"] in references or
          behavior.payload["assignment_identity"] in identities
      end)
      |> Enum.sort_by(&{preference_rank(&1), DateTime.to_unix(&1.updated_at, :microsecond) * -1})

    {required, optional} =
      Enum.split_with(candidates, &(List.wrap(&1.payload["requirements"]) != []))

    selected = required ++ Enum.take(optional, 20)
    documents = account_guidance(selected, context)
    included = MapSet.new(documents, & &1["behavior_ref"])

    {documents,
     %{
       "eligible" => length(candidates),
       "included" => length(documents),
       "omitted" =>
         for(
           behavior <- candidates,
           not MapSet.member?(included, behavior.ref),
           do: %{
             "behavior_ref" => behavior.ref,
             "revision" => behavior.revision,
             "subject" => behavior.identity_key
           }
         )
     }}
  end

  defp account_guidance([], _context), do: []

  defp account_guidance(behaviors, context) do
    behaviors |> current_guidance(context) |> Enum.map(&guidance_document/1)
  end

  defp current_guidance(behaviors, context) do
    # The share lock waits out a concurrent edit or delete and reads the result,
    # and holds no other turn's recall or snapshot back.
    current =
      Behavior.Query.unchanged(behaviors)
      |> Behavior.Query.by_status(:active)
      |> Behavior.Query.unexpired()
      |> Behavior.Query.select_ids()
      |> Behavior.Query.lock_for_share()
      |> Repo.all()

    charge_use(current, context)
    retained = MapSet.new(current)
    Enum.filter(behaviors, &MapSet.member?(retained, &1.id))
  end

  # A shadow turn reads what a live one would and counts no use: its reads kept
  # stale guidance out of the review queue (2026-10-04 review).
  defp charge_use(_ids, %{execution_mode: :shadow}), do: :ok
  defp charge_use(ids, _context), do: Behaviors.count_use(ids)

  @doc "Internal — the exact stable model projection of one guidance revision."
  def guidance_document(%Behavior{} = behavior) do
    %{
      "behavior_ref" => behavior.ref,
      "revision" => behavior.revision,
      "confirmed_at" => DateTime.to_iso8601(behavior.confirmed_at),
      "expires_at" => if(behavior.expires_at, do: DateTime.to_iso8601(behavior.expires_at)),
      "source_read" =>
        Memories.MemorySourceLink.message(
          behavior.source_transport,
          behavior.source_conversation_ref,
          behavior.source_message_ref,
          behavior.source_thread_ref
        ),
      "kind" => "guidance",
      "scope" => Atom.to_string(behavior.scope_kind),
      "subject" => behavior.payload["subject"],
      "summary" => behavior.payload["summary"],
      "text" => behavior.payload["text"],
      "visibility" => behavior.payload["visibility"]
    }
    |> Map.put("requirements", requirements(behavior))
    |> Map.put("correction_source", behavior.payload["correction_source"])
    |> Map.put("assignment_ref", behavior.payload["assignment_ref"])
    |> put_edit_provenance(behavior)
  end

  def guidance_document(_behavior), do: nil

  defp requirements(behavior) do
    for description <- behavior.payload["requirements"] || [] do
      %{
        "requirement_ref" => Behaviors.required_output_ref(behavior, description),
        "description" => description
      }
    end
  end

  defp put_edit_provenance(document, %Behavior{edited_at: %DateTime{} = edited_at} = behavior) do
    Map.put(document, "edit", %{
      "actor_ref" => behavior.edited_by_actor_ref,
      "edited_at" => DateTime.to_iso8601(edited_at),
      "review_ref" => behavior.edit_review_ref
    })
  end

  defp put_edit_provenance(document, _behavior), do: document

  defp search_visible_page(context, page) do
    fields = Behavior.Query.search_fields()

    Behavior.Query.by_workspace(context.workspace_ref)
    |> Behavior.Query.by_kind(:guidance)
    |> Behavior.Query.by_status(:active)
    |> Behavior.Query.unexpired()
    |> Behavior.Query.in_search_scope(context, page.scope)
    |> Behavior.Query.visible_to(:guidance, context)
    |> Memories.SearchPage.Query.related_originals(
      page,
      fields.conversation,
      fields.thread,
      fields.message
    )
    |> Memories.MemorySearchPage.one(page, fields.text, fields.changed, fields.source)
    |> account_search_result(context, page)
  end

  defp account_search_result({:ok, behavior, position}, context, page) do
    Memories.MemorySearchPage.include(page, guidance_document(behavior), position, fn ->
      current_guidance([behavior], context) != []
    end)
  end

  defp account_search_result(:done, _context, _page), do: :done

  defp active_for_context(kind, context) do
    now = Repo.now!()

    Behavior.Query.by_kind(kind)
    |> Behavior.Query.by_status(:active)
    |> Behavior.Query.by_workspace(context.workspace_ref)
    |> Behavior.Query.unexpired_at(now)
    |> Behavior.Query.by_any_scope(context_clauses(context))
    |> Behavior.Query.visible_to(kind, context)
    |> Behavior.Query.ordered_by_scope_precedence()
    |> limit_optional(kind)
    |> Repo.all()
  end

  # A workspace holds at most 500 active behaviors. Read all applicable
  # guidance before prioritizing requirements: 100 private operator notes
  # must not hide a conversation correction or its omission descriptor.
  defp limit_optional(query, :guidance), do: query
  defp limit_optional(query, _kind), do: Behavior.Query.limit_to(query, 100)

  defp assignment_context(episode_id) do
    episode_id
    |> StandingAssignmentRun.Query.decided_for_episode()
    |> Repo.all()
    |> Enum.reverse()
    |> Enum.map(fn {_run, behavior} ->
      %{
        "action" => "run_source_event_automation",
        "allowed_outputs" => ["ignore", "react", "reply"],
        "assignment_ref" => behavior.ref,
        "assignment_identity" => behavior.identity_key,
        "authority_ceiling" =>
          if(behavior.payload["start_tasks"] == true, do: "repository_write", else: "read_only"),
        "revision" => behavior.revision,
        "repository" => behavior.payload["repository"],
        "task" => behavior.payload["task"],
        "trigger" => %{
          "filter" => behavior.payload["filter"],
          "source_kind" => behavior.payload["source_kind"]
        }
      }
    end)
  end

  defp context_clauses(context) do
    [
      {:workspace, context.workspace_ref},
      {:conversation, context.conversation_ref},
      {:operator, context.operator_ref}
    ]
    |> maybe_repository(context.repository)
    |> Enum.reject(fn {_kind, ref} -> is_nil(ref) end)
  end

  defp maybe_repository(clauses, nil), do: clauses
  defp maybe_repository(clauses, repository), do: [{:repository, repository} | clauses]

  defp preference_rank(%Behavior{scope_kind: :operator}), do: 0
  defp preference_rank(%Behavior{scope_kind: :conversation}), do: 1
  defp preference_rank(%Behavior{scope_kind: :repository}), do: 2
  defp preference_rank(%Behavior{scope_kind: :workspace}), do: 3

  # A turn with no active message has no operator; it found no guidance at
  # all, the workspace's included (2026-10-04 review).
  defp retrieval_context(context) do
    fields = [:conversation_ref, :operator_ref, :repository, :workspace_ref]

    if Map.get(context, :execution_mode, :live) in [:live, :shadow] and
         Maps.exact_keys?(context, fields, [:execution_mode]) and
         Enum.all?([:conversation_ref, :workspace_ref], &Reference.valid?(context[&1])) and
         Enum.all?([:operator_ref, :repository], &optional_reference?(context[&1])) do
      {:ok, context}
    else
      {:error, :invalid_behavior_context}
    end
  end

  defp optional_reference?(value), do: is_nil(value) or Reference.valid?(value)
end
