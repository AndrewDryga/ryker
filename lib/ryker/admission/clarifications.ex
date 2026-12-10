defmodule Ryker.Admission.Clarifications do
  @moduledoc """
  Routing's pre-work questions. The decided inbox entry keeps the question,
  the episode owns its input wait, and the ordinary routing outbox sends it.
  No Work session, tool token or execution authority is created to ask.
  """
  alias Ryker.Admission
  alias Ryker.Delivery
  alias Ryker.Episodes
  alias Ryker.ErrorDetail
  alias Ryker.Ingress
  alias Ryker.Knowledge
  alias Ryker.Learning
  alias Ryker.People
  alias Ryker.Repo
  alias Ryker.Slack
  require Logger

  @doc "Opaque recognition of delivery metadata, without retaining its input identifier or prose."
  def delivery_identity(ref) when is_binary(ref),
    do: "routing-delivery:" <> Ryker.Crypto.sha256_hex(ref)

  @doc false
  def message_identity(%{
        "metadata" => %{"event_type" => "ryker_delivery", "event_payload" => %{"id" => ref}}
      })
      when is_binary(ref),
      do: delivery_identity(ref)

  def message_identity(_message), do: nil

  @doc "Whether the request is waiting on routing's clarification rather than Work."
  def waiting?(%Episodes.Episode{
        id: episode_id,
        state: :waiting_for_input,
        owner_kind: :input,
        owner_ref: "routing-question:" <> id
      })
      when id == episode_id, do: true

  def waiting?(_episode), do: false

  @doc "Freeze ancestry for the earlier conversation the question could have quoted."
  def history_dependencies(%{decision_action: :ask} = entry) do
    bundle = entry.admission_context["conversation_context"] || %{}
    messages = [bundle["root"] | bundle["messages"] || []]
    visible = Enum.filter(messages, &(is_map(&1) and is_binary(get_in(&1, ["content", "text"]))))
    refs = Enum.map(visible, &{entry.destination_conversation_ref, &1["source_message_ref"]})
    inputs = Ingress.Inbox.Entry.Query.by_messages(refs) |> Repo.all()

    inputs =
      for e <- inputs,
          e.source_kind == entry.source_kind and e.source_ref == entry.source_ref and
            e.execution_mode == entry.execution_mode,
          into: %{},
          do: {{e.source_item_ref || e.native_input_id, e.revision}, e}

    groups = Enum.map(visible, &history_sources(&1, inputs))

    summary =
      if bundle["thread_summary"],
        do: Learning.LearningSources.document_sources(bundle["thread_summary"]),
        else: []

    known = [summary | Enum.reject(groups, &(&1 == :untracked))]
    %{"complete" => :untracked not in groups, "sources" => Learning.LearningSources.merge(known)}
  end

  def history_dependencies(_entry), do: nil

  defp history_sources(%{"routing_question_marker" => true}, _inputs), do: []

  defp history_sources(
         %{"retained" => true, "source_message_ref" => ref, "revision" => rev},
         inputs
       )
       when is_integer(rev) do
    case Map.get(inputs, {ref, rev}) do
      nil -> :untracked
      input -> Learning.LearningSources.for_entry(input)
    end
  end

  # Platform-only or generated prose has no frozen input receipt. It may be sent to
  # its original audience; never introduce the resulting question as a new model source.
  defp history_sources(_message, _inputs), do: :untracked

  # The exact question remains derived prose, never an independent source.
  defp document(%Episodes.Episode{id: id}), do: document(id)

  defp document(id) when is_binary(id) do
    case Repo.fetch(Ingress.Inbox.Entry.Query.by_id(id)) do
      {:ok,
       %Ingress.Inbox.Entry{
         decision_action: :ask,
         status: :decided,
         decision_document: %{"messages" => [question]},
         admission_context: context
       } = entry}
      when is_map(context) ->
        case {question_sources(entry, context), context["personal_source_dependencies"]} do
          {[_ | _] = sources, %{} = personal_sources} ->
            %{
              "kind" => "routing_clarification",
              "source_ref" => "routing-clarification:#{id}",
              "question" => question,
              "source_dependencies" => sources,
              "personal_source_dependencies" => personal_sources,
              "environment_ref" => entry.work_profile && entry.work_profile["environment_ref"],
              "environment_known" => true
            }

          _unproven ->
            nil
        end

      _not_retained ->
        nil
    end
  end

  defp question_sources(entry, context) do
    with {:ok, response} <- Repo.fetch(Delivery.RoutingResponse.Query.by_input_id(entry.id)),
         %{"complete" => true, "sources" => sources} <- response.question_history do
      Learning.LearningSources.merge([context["source_dependencies"], sources])
    else
      _unproven -> nil
    end
  end

  @doc false
  def sources(%{"source_ref" => "routing-clarification:" <> id} = supplied) do
    case document(id) do
      ^supplied -> supplied["source_dependencies"]
      _changed -> nil
    end
  end

  def sources(_document), do: nil

  @doc "Personal-fact receipts use the receiving actor, not the original actor as a privacy bypass."
  def fact_receipts(nil, _actor, _conversation), do: {:ok, %{}}

  def fact_receipts(
        %{"source_ref" => "routing-clarification:" <> id} = supplied,
        actor,
        conversation
      ) do
    with true <- is_list(sources(supplied)),
         {:ok, entry} <- Repo.fetch(Ingress.Inbox.Entry.Query.by_id(id)),
         true <- People.person_ref(entry) == actor,
         true <- entry.destination_conversation_ref == conversation do
      personal_sources = supplied["personal_source_dependencies"]

      case People.FactSnapshot.authorize_receipts(personal_sources, actor, conversation) do
        :ok -> {:ok, personal_sources}
        error -> error
      end
    else
      _unavailable -> :error
    end
  end

  def fact_receipts(_document, _actor, _conversation), do: :error

  @doc "An edit replaces the original instruction; its revoked prior question must not poison fresh Work."
  def work_document(episode) do
    with {:ok, entry} <- fetch_question(episode),
         nil <- Repo.one(Ingress.Inbox.Entry.Query.newest_later_revision(entry)),
         %{} = question <- document(episode),
         :ok <- authorize_document(question, entry) do
      question
    else
      _revised_original -> nil
    end
  end

  @doc false
  def offered_document(episode, entry) do
    with true <- waiting?(episode),
         %{} = question <- document(episode),
         :ok <- authorize_document(question, entry) do
      question
    else
      _not_authorized -> nil
    end
  end

  @doc false
  def authorize_document(nil, _entry), do: :ok

  def authorize_document(question, entry) do
    case Repo.transaction(fn -> authorize_document_locked(question, entry) end) do
      {:ok, result} -> result
      _unavailable -> :error
    end
  end

  defp authorize_document_locked(question, entry) do
    with %{} <- question,
         {:ok, _facts} <-
           fact_receipts(question, People.person_ref(entry), entry.destination_conversation_ref),
         {:ok, scope} <- Learning.Observations.fetch_and_lock_scope(entry, entry.repository_ref),
         true <- Learning.LearningSources.valid?(sources(question), scope) do
      :ok
    else
      _not_authorized -> :error
    end
  end

  @doc "Starts the input wait in admission's transaction; returns its kernel transition."
  def start_in_transaction(%Episodes.Episode{} = episode, %Ingress.Inbox.Entry{} = entry) do
    Episodes.apply_batch_in_transaction([
      %Episodes.Command.StartWait{
        episode_key: episode.key,
        expected_turn_ref: episode.owner_ref,
        kind: :input,
        occurred_at: Repo.now!(),
        wait_ref: "routing-question:#{entry.id}"
      }
    ])
  end

  @doc "Whether this same-person, same-thread input follows delivery of the exact question."
  def resumable?(%Episodes.Episode{} = episode, %Ingress.Input{actor: %{kind: :user}} = input) do
    case fetch_answered_question(episode, input) do
      {:ok, entry} -> input.event_kind == :edit or published_before?(entry.id, input.occurred_at)
      _not_an_answer -> false
    end
  end

  def resumable?(_episode, _input), do: false

  @doc "Whether a same-request answer must stay pending until the question's publication is known."
  def awaiting_delivery?(
        %Episodes.Episode{} = episode,
        %Ingress.Input{event_kind: :message} = input
      ) do
    with {:ok, entry} <- fetch_answered_question(episode, input),
         {:ok, %Delivery.RoutingResponse{status: status}} <-
           Repo.fetch(Delivery.RoutingResponse.Query.by_input_id(entry.id)) do
      status in [:pending, :blocked] and delivery_current?(entry)
    else
      _not_waiting_for_delivery -> false
    end
  end

  def awaiting_delivery?(_episode, _input), do: false

  def answerable?(episode, input) do
    deletes_original?(episode, input) or resumable?(episode, input) or
      awaiting_delivery?(episode, input)
  end

  defp fetch_answered_question(episode, %Ingress.Input{actor: %{kind: :user}} = input) do
    with true <- waiting?(episode),
         {:ok, entry} <- fetch_question(episode),
         true <-
           input.event_kind == :message or
             (input.event_kind == :edit and input.native_input_id == entry.native_input_id and
                input.revision > entry.revision),
         true <- input.actor.ref == entry.actor_ref,
         true <- input.source.kind == entry.source_kind and input.source.ref == entry.source_ref,
         true <- input.destination.transport == entry.destination_transport,
         true <- input.destination.conversation_ref == entry.destination_conversation_ref,
         true <- answers_in_place?(input, entry) do
      {:ok, entry}
    else
      _not_an_answer -> :error
    end
  end

  defp fetch_answered_question(_episode, _input), do: :error

  defp answers_in_place?(%{event_kind: :edit}, _entry), do: true

  defp answers_in_place?(input, entry) do
    case Repo.fetch(Delivery.RoutingResponse.Query.by_input_id(entry.id)) do
      {:ok, response} -> answer_matches_response?(input, response)
      {:error, :not_found} -> false
    end
  end

  defp answer_matches_response?(input, %{transport: "slack", thread_ref: nil} = response) do
    thread = input.destination.thread_ref

    Slack.ReplyPlacement.root?(input.source_item_ref, thread) or
      (is_binary(thread) and thread == get_in(response.external_receipt, ["message_ref"]))
  end

  defp answer_matches_response?(input, response) do
    input.destination.thread_ref == response.thread_ref
  end

  defp published_before?(input_id, occurred_at) do
    with {:ok, response} <- Repo.fetch(Delivery.RoutingResponse.Query.by_input_id(input_id)),
         {:ok, published_at} <- Delivery.RoutingResponse.published_at(response) do
      DateTime.compare(published_at, occurred_at) == :lt
    else
      _not_delivered -> false
    end
  end

  @doc false
  def deletes_original?(episode, %Ingress.Input{event_kind: :delete} = input) do
    with true <- waiting?(episode), {:ok, entry} <- fetch_question(episode) do
      entry.native_input_id == input.native_input_id
    else
      _not_the_original -> false
    end
  end

  def deletes_original?(_episode, _input), do: false

  @doc false
  def cancel_in_transaction(episode, ref, reason) do
    Episodes.apply_batch_in_transaction([
      %Episodes.Command.CancelEpisode{
        episode_key: episode.key,
        expected_owner: %{kind: episode.owner_kind, ref: episode.owner_ref},
        cancel_ref: ref,
        occurred_at: Repo.now!(),
        reason: reason
      }
    ])
  end

  @doc false
  def retire_in_transaction(entry) do
    case Repo.fetch(
           Episodes.Episode.Query.by_id(entry.episode_id)
           |> Episodes.Episode.Query.lock_for_update()
         ) do
      {:ok, episode} ->
        retire_wait(episode, entry)

      {:error, :not_found} ->
        :ok
    end
  end

  defp retire_wait(episode, entry) do
    revision = Repo.one(Ingress.Inbox.Entry.Query.newest_later_revision(entry))

    if waiting?(episode) and is_nil(revision) do
      with {:ok, _transitions} <-
             cancel_in_transaction(
               episode,
               "question-withdrawn:#{entry.id}",
               "The request or its clarification context changed. The request was stopped."
             ),
           do: :ok
    else
      :ok
    end
  end

  @doc "Check the question has sendable evidence before committing its input wait."
  def verify_enqueued(%Ingress.Inbox.Entry{decision_action: :ask, execution_mode: :live} = entry) do
    case delivery_status(entry) do
      :ok ->
        :ok

      {:error, reason} ->
        {:error, {:admission_rejected, {:clarification_context_unavailable, reason}}}
    end
  end

  def verify_enqueued(_entry), do: :ok

  @doc "Whether a queued routing question still belongs to its exact live request."
  def delivery_current?(%Ingress.Inbox.Entry{decision_action: :ask, status: :decided} = entry) do
    case Repo.transaction(fn -> delivery_status(entry) end) do
      {:ok, :ok} ->
        true

      {:ok, {:error, :request_withdrawn}} ->
        false

      unavailable ->
        Logger.warning(
          "Routing question cannot be delivered for #{entry.id}: #{ErrorDetail.detail(unavailable)}"
        )

        false
    end
  end

  def delivery_current?(_entry), do: false

  defp delivery_status(entry) do
    with {:ok, episode} <- Repo.fetch(Episodes.Episode.Query.by_id(entry.episode_id)),
         true <- waiting?(episode),
         nil <- Repo.one(Ingress.Inbox.Entry.Query.newest_later_revision(entry)),
         false <-
           Repo.exists?(Ingress.Inbox.Entry.Query.deletions_of_items([entry.native_input_id])) do
      delivery_evidence(entry)
    else
      _stopped_or_withdrawn -> {:error, :request_withdrawn}
    end
  end

  defp delivery_evidence(entry) do
    with {:ok, context} <- Admission.decided_context(entry),
         :ok <- Admission.reauthorize_work_scope(context),
         {:ok, sources} <- delivery_sources(entry, context),
         {:ok, scope} <- Learning.Observations.fetch_and_lock_scope(entry, entry.repository_ref),
         true <- Learning.LearningSources.valid?(sources, scope),
         :ok <-
           Learning.Observations.reauthorize(
             entry,
             entry.repository_ref,
             context.observations
           ),
         :ok <- Knowledge.still_current(entry, entry.repository_ref, context.knowledge) do
      :ok
    else
      false -> {:error, :sources_changed}
      error -> error
    end
  end

  defp delivery_sources(entry, context) do
    with [_ | _] = sources <- context.source_dependencies,
         {:ok, response} <- Repo.fetch(Delivery.RoutingResponse.Query.by_input_id(entry.id)),
         %{"sources" => history} when is_list(history) <- response.question_history,
         [_ | _] = combined <- Learning.LearningSources.merge([sources, history]) do
      {:ok, combined}
    else
      _unproven -> {:error, :source_receipts_unavailable}
    end
  end

  defp fetch_question(%Episodes.Episode{id: episode_id}) do
    case Repo.fetch(Ingress.Inbox.Entry.Query.by_id(episode_id)) do
      {:ok,
       %Ingress.Inbox.Entry{episode_id: ^episode_id, decision_action: :ask, status: :decided} =
           entry} ->
        {:ok, entry}

      _not_a_question ->
        {:error, :not_found}
    end
  end
end
