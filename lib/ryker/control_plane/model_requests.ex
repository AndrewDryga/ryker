defmodule Ryker.ControlPlane.ModelRequests do
  @moduledoc "Bounded, explicitly sensitive read boundary for retained model requests."
  alias Ryker.Accounting
  alias Ryker.Admission
  alias Ryker.ControlPlane.{Activity, CallRun, CompletionReviews, ContextSearch, ContextSelection}
  alias Ryker.ControlPlane.EpisodeProjection
  alias Ryker.ControlPlane.{EpisodeTrace, FeedbackProjection, ImprovementRequests}
  alias Ryker.ControlPlane.EpisodeTrace.{CaseFile, Input, Step}
  alias Ryker.ControlPlane.{LearningRequests, PagedRelation, PageRead}
  alias Ryker.ControlPlane.{Paths, RepositoryNames, SentPrompts}
  alias Ryker.ControlPlane.{ThreadContext, Units, UsageProjection}
  alias Ryker.CoopFleet
  alias Ryker.Crypto
  alias Ryker.Delivery
  alias Ryker.Episodes
  alias Ryker.Ingress
  alias Ryker.InspectionRedactor, as: Redactor
  alias Ryker.PromptDocument
  alias Ryker.Repo
  alias Ryker.Slack
  alias Ryker.UTCDateTime
  alias Ryker.Wording
  alias Ryker.Work

  @page_size 20
  @timeline_max_pages 10
  @response_page_size 10
  @artifact_bytes 2 * 1_024 * 1_024

  defmodule Reading do
    @moduledoc """
    What one page reads its model calls with: the rows it loaded once for all
    of them, the artifacts the reader opened, the secrets every artifact is
    redacted with, and whether the row being read has expired.
    """
    @enforce_keys [:secrets, :request_id, :opened]
    defstruct @enforce_keys ++
                [
                  execution_mode: nil,
                  sessions: %{},
                  admission_failures: %{},
                  previous_failures: %{},
                  title_updates: %{},
                  candidate_episodes: %{},
                  saved_messages: %{},
                  sent_prompts: %{},
                  response_windows: %{},
                  responses: %{},
                  response_times: %{},
                  responses_limited: false,
                  expired: false
                ]
  end

  # Input identities address a specific incoming message, including messages
  # routed into an existing conversation rather than starting a new episode.
  def episode_ref("ingress-input:" <> id = ref) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, %Ingress.Inbox.Entry{episode_id: episode_id}} when not is_nil(episode_id) <-
           Repo.fetch(Ingress.Inbox.Entry.Query.by_id(id)),
         {:ok, %Episodes.Episode{key: key}} <-
           Repo.fetch(Episodes.Episode.Query.by_id(episode_id)) do
      key
    else
      _ -> ref
    end
  end

  def episode_ref(ref), do: ref

  @doc "A bounded chronological document, with bulk-loaded custody and no per-request tool queries."
  def timeline(ref, params) do
    case Repo.fetch(Episodes.Episode.Query.by_key(episode_ref(ref))) do
      {:error, :not_found} -> :not_found
      {:ok, episode} -> timeline_for(episode, params)
    end
  end

  @doc """
  The artifact ids a reader has opened, from page params.

  Only artifacts a reader actually opened are prepared. Everything else keeps
  its size and digest so the card can say what is behind the disclosure
  without paying for it on every refresh.
  """
  def disclosed(%{"disclosed" => ids}) when is_list(ids),
    do: MapSet.new(Enum.filter(ids, &is_binary/1))

  def disclosed(_params), do: MapSet.new()

  defp timeline_for(episode, params) do
    disclosed = disclosed(params)
    page = min(PagedRelation.requested(params, "calls"), @timeline_max_pages)
    limit = page * @page_size

    turn_window = EpisodeTrace.recent_turns(episode.id, limit + 1)

    turns =
      turn_window
      |> Enum.take(limit)
      |> include_selected_turn(selected_timeline_turn(episode, params))

    entry_window =
      episode.id
      |> Ingress.Inbox.Entry.Query.by_episode_id()
      |> Ingress.Inbox.Entry.Query.ordered_by_recent()
      |> Ingress.Inbox.Entry.Query.limit_to(limit + 1)
      |> Repo.all()

    entries = Enum.take(entry_window, limit)
    ids = Enum.map(entries, & &1.id)

    attempt_window =
      ids
      |> Admission.Attempt.Query.by_input_ids()
      |> Admission.Attempt.Query.ordered_by_recent()
      |> Admission.Attempt.Query.limit_to(limit + 1)
      |> Repo.all()

    attempts = Enum.take(attempt_window, limit)

    truncated =
      length(turn_window) > limit or length(entry_window) > limit or
        length(attempt_window) > limit

    admission_failures = admission_failures(ids, attempts)
    previous_failures = previous_failures(attempts, admission_failures)

    session_ids = Enum.map(turns, & &1.session_id)

    sessions =
      episode.id
      |> Work.Session.Query.by_episode_id()
      |> Work.Session.Query.by_ids(session_ids)
      |> Repo.all()
      |> Map.new(&{&1.id, &1})

    title_updates = title_updates(episode.id)

    reading =
      %Reading{
        secrets: Redactor.configured_secrets(),
        request_id: episode.id,
        execution_mode: episode.execution_mode,
        sessions: sessions,
        admission_failures: admission_failures,
        previous_failures: previous_failures,
        opened: disclosed,
        title_updates: title_updates,
        candidate_episodes: candidate_episodes(entries),
        saved_messages: saved_messages(episode.id, turns),
        sent_prompts:
          sent_prompts(
            Work.ActivityEvent.Query.by_episode_id(episode.id),
            Enum.map(turns, & &1.coop_turn_id) ++ Enum.map(attempts, & &1.turn_ref)
          )
      }
      |> with_responses(turns, params)

    work =
      turns
      |> Enum.filter(&briefed?/1)
      |> Enum.flat_map(fn turn ->
        turn
        |> inspect_turn(reading)
        |> request_events(
          {:turn, turn.id},
          "request-#{turn.id}",
          work_result_at(turn, reading),
          turn.candidate != nil or turn.validation_history != [] or turn.accepted_at != nil,
          Paths.request(episode.id) <> "#request-#{turn.id}",
          %{kind: :work, run: CallRun.from_turn(turn), title_update: title_updates[turn.id]}
        )
      end)

    by_input = Enum.group_by(attempts, & &1.input_id)

    retained_inputs =
      ids
      |> Admission.Attempt.Query.by_input_ids()
      |> Admission.Attempt.Query.select_input_ids()
      |> Repo.all()
      |> MapSet.new()

    admission =
      Enum.flat_map(entries, fn entry ->
        missing = if MapSet.member?(retained_inputs, entry.id), do: [], else: [nil]
        Enum.flat_map(Map.get(by_input, entry.id, missing), &admission_events(entry, &1, reading))
      end)

    # Background learning over this request's messages: the same model-request
    # cards, filed in the Learning chapter.
    learning =
      episode.id
      |> Ingress.Inbox.Entry.Query.by_episode_id()
      |> Ingress.Inbox.Entry.Query.ordered_by_occurred_at_desc()
      |> Ingress.Inbox.Entry.Query.limit_to(200)
      |> Ingress.Inbox.Entry.Query.select_ids()
      |> Repo.all()
      |> Enum.reverse()
      |> LearningRequests.entries(
        secrets: reading.secrets,
        disclosed: disclosed,
        scope: :request
      )

    completion_reviews =
      CompletionReviews.entries(turns, secrets: reading.secrets, disclosed: disclosed)

    {:ok,
     %{
       items: with_model_choice(work ++ admission ++ learning ++ completion_reviews),
       truncated: truncated,
       call_history: %{
         page: page,
         shown:
           length(turns) + length(attempts) +
             Enum.count(entries, fn entry ->
               not MapSet.member?(retained_inputs, entry.id) and not host_routed?(entry)
             end),
         more: if(truncated && page < @timeline_max_pages, do: page + 1)
       }
     }}
  end

  # The title each accepted answer gave the request where it changed it: the
  # first answer that named the request, and each later one that renamed it.
  # An answer that kept the title, or set none, changed nothing (Andrew,
  # 2026-09-27: "do not show it if title stayed the same"). The request's title
  # is adopted from the accepted answer the same way
  # (`Ryker.Episodes.RoutingDigests.accept_title_in_transaction/2`).
  defp title_updates(episode_id) do
    episode_id
    |> Work.Turn.Query.accepted_titles(500)
    |> Repo.all()
    |> Enum.reduce({%{}, nil}, fn
      {id, title}, {updates, current} when is_binary(title) and title != current ->
        {Map.put(updates, id, title), title}

      _unchanged, acc ->
        acc
    end)
    |> elem(0)
  end

  # Current settings explain a retained request only when the exact template
  # digest matches. A reused name must never rewrite historical model evidence.
  defp with_model_choice(items) do
    bindings =
      case PageRead.fetch_settings() do
        {:ok, snapshot} ->
          Map.new(
            CoopFleet.JobTemplates.from_settings(snapshot),
            &{{&1.policy_name, &1.policy_digest}, &1}
          )

        _unavailable ->
          %{}
      end

    Enum.map(items, fn
      %{kind: :request, policy: policy} = item when is_binary(policy) ->
        binding = bindings[{policy, item[:policy_digest]}]

        Map.put(item, :model_choice, %{
          purpose: binding && binding.purpose,
          scope_kind: binding && binding.scope_kind,
          scope_name: scope_name(binding),
          scope_ref: binding && binding.scope_ref,
          settings: not is_nil(binding)
        })

      item ->
        item
    end)
  end

  # A repository's settings name it the way GitHub does (`RepositoryNames`).
  defp scope_name(%{scope_kind: :repository, scope_ref: ref}), do: RepositoryNames.name(ref)
  defp scope_name(_binding), do: nil

  defp selected_timeline_turn(episode, %{"attempt" => id}) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} ->
        id |> Work.Turn.Query.by_id() |> Work.Turn.Query.by_episode_id(episode.id) |> Repo.peek()

      :error ->
        nil
    end
  end

  defp selected_timeline_turn(_episode, _params), do: nil

  defp include_selected_turn(turns, nil), do: turns

  defp include_selected_turn(turns, selected) do
    [selected | turns]
    |> Enum.uniq_by(& &1.id)
    |> Enum.sort_by(&{&1.inserted_at, &1.id}, :desc)
  end

  defp admission_events(entry, nil, reading) do
    if host_routed?(entry), do: [], else: recorded_admission_events(entry, nil, reading)
  end

  defp admission_events(entry, attempt, reading) do
    if briefed?(attempt),
      do: recorded_admission_events(entry, attempt, reading),
      else: search_event(entry, attempt, reading)
  end

  # A host decision with no attempt never submitted a model call.
  # Only its exact durable marker suppresses a missing-attempt placeholder;
  # an actual retained attempt always remains visible, including after pruning.
  defp host_routed?(%Ingress.Inbox.Entry{id: id, decision_ref: ref}),
    do: ref in ["host:answer:#{id}", "host:github_review_request:#{id}"]

  defp recorded_admission_events(entry, attempt, reading) do
    generation = if attempt, do: attempt.generation, else: entry.execution_generation
    request = inspect_entry(entry, attempt, generation, reading)
    request = %{request | at: if(attempt, do: attempt.inserted_at, else: entry.inserted_at)}
    failure = if attempt, do: reading.admission_failures[attempt.id]
    completed = admission_completed_at(attempt)

    search_event(entry, attempt, reading) ++
      request_events(
        request,
        {:input, entry.id},
        "admission-#{entry.id}-#{generation}",
        completed,
        attempt != nil and attempt.phase in ~w(response_received host_validation committed),
        Paths.request(reading.request_id) <> "#admission-#{entry.id}-#{generation}",
        %{
          failure: failure,
          kind: :admission,
          run: CallRun.from_attempt(attempt),
          retried_after: attempt && reading.previous_failures[attempt.id]
        }
      )
  end

  # How Ryker gathered earlier work and memory is its own step, before the
  # briefing that shows what the model was sent. Only the current attempt's
  # snapshot is kept, so an older attempt has no search card rather than a
  # newer attempt's search.
  defp search_event(
         %Ingress.Inbox.Entry{} = entry,
         %Admission.Attempt{generation: generation} = attempt,
         reading
       )
       when generation == entry.execution_generation do
    case ContextSearch.present(entry.admission_context) do
      nil ->
        []

      search ->
        at = attempt.inserted_at
        id = "search-#{entry.id}-#{generation}"
        search = Map.put(search, :record_open, MapSet.member?(reading.opened, id <> "-record"))

        [
          %{
            id: "event-" <> id,
            owner: {:input, entry.id},
            at: at,
            sort_at: at,
            kind: :event,
            band: :routing,
            step:
              Step.step(id, :routing, at, %{
                actor: "Ryker",
                owner: {:input, entry.id},
                input_id: entry.id,
                search:
                  Map.put(
                    search,
                    :briefing_href,
                    if(briefed?(attempt), do: "#admission-#{entry.id}-#{generation}")
                  ),
                details: [],
                stage: "Search",
                summary: nil,
                title: "Search for related history"
              })
          }
        ]
    end
  end

  defp search_event(_entry, _attempt, _reading), do: []

  # What a Work turn was sent was chosen before its briefing; the choice and
  # what it left out are their own card, first.
  # A Work briefing card shows what the model was given, so a run with no
  # briefing recorded yet has none: one still setting up its worker session
  # showed a card whose every part read "Not recorded" (Andrew, 2026-10-15).
  # A run whose briefing retention pruned after it reached the worker keeps
  # its card.
  # Allocating a worker records an attempt before any prompt exists. Its
  # custody transitions explain the wait; it is not a model-call briefing.
  defp briefed?(%Admission.Attempt{
         submission: nil,
         submission_fingerprint: nil,
         turn_ref: nil,
         response: nil,
         operational_pruned_at: nil,
         phase: phase
       })
       when phase in ["context_prepared", "execution_requested"],
       do: false

  defp briefed?(%Admission.Attempt{}), do: true

  defp briefed?(%Work.Turn{
         submission: nil,
         submission_fingerprint: nil,
         coop_turn_id: nil,
         remote_queued_at: nil,
         remote_started_at: nil,
         operational_pruned_at: nil
       }),
       do: false

  defp briefed?(%Work.Turn{}), do: true

  # The messages each continued turn's session already held, by turn: every
  # message the earlier runs of its chain sent, the first run's whole set and
  # each later run's new ones. The chain is followed from the turn's own
  # parent_submission_ref through runs of the same session and request, so
  # another session's or request's messages are never read; a run retention
  # removed ends it, and the turn says some are no longer kept.
  defp saved_messages(episode_id, turns) do
    continued =
      for %Work.Turn{operational_pruned_at: nil} = turn <- turns,
          %{"mode" => "continuation", "parent_submission_ref" => ref} <- [work_context(turn)],
          is_binary(ref),
          do: {turn, ref}

    if continued == [] do
      %{}
    else
      contexts = session_contexts(episode_id, turns, continued)

      Map.new(continued, fn {turn, ref} ->
        {turn.id, saved_chain(contexts, turn.session_id, ref, [], MapSet.new())}
      end)
    end
  end

  # The frozen context of every run in the continued turns' sessions, by
  # session and fingerprint, read once however many turns walk through it.
  defp session_contexts(episode_id, turns, continued) do
    sessions = continued |> Enum.map(fn {turn, _ref} -> turn.session_id end) |> Enum.uniq()

    older =
      episode_id
      |> Work.Turn.Query.by_episode_id()
      |> Work.Turn.Query.by_session_ids(sessions)
      |> Work.Turn.Query.excluding_ids(Enum.map(turns, & &1.id))
      |> Repo.all()

    for %Work.Turn{submission_fingerprint: fingerprint} = turn <- turns ++ older,
        turn.session_id in sessions and is_binary(fingerprint),
        into: %{},
        do: {{turn.session_id, fingerprint}, chain_link(turn)}
  end

  defp chain_link(%Work.Turn{operational_pruned_at: nil} = turn),
    do: work_context(turn) || :unreadable

  defp chain_link(%Work.Turn{}), do: :pruned

  defp saved_chain(contexts, session_id, ref, later, seen) do
    link = if MapSet.member?(seen, ref), do: :unreadable, else: contexts[{session_id, ref}]

    case link do
      %{"mode" => "full", "inputs" => inputs} ->
        %{messages: unique_messages(message_items(inputs) ++ later), complete?: true}

      %{"mode" => "continuation", "current_inputs" => inputs, "parent_submission_ref" => parent} ->
        saved_chain(
          contexts,
          session_id,
          parent,
          message_items(inputs) ++ later,
          MapSet.put(seen, ref)
        )

      # No run of this session and request has this fingerprint, so nothing
      # shows the session held anything before this turn.
      nil when later == [] ->
        nil

      # Retention removed this run's submission, or it cannot be read: the
      # chain ends, with what the later runs sent.
      _ended ->
        %{messages: unique_messages(later), complete?: false}
    end
  end

  defp work_context(%Work.Turn{submission: %{"prompt" => prompt}}) do
    case PromptDocument.decode(prompt) do
      %{"work" => %{} = context} -> context
      _unreadable -> nil
    end
  end

  defp work_context(_turn), do: nil

  defp message_items(%{"items" => items}) when is_list(items), do: Enum.filter(items, &is_map/1)
  defp message_items(_inputs), do: []

  # A message a later run sent again is still one message: the first copy
  # stays, keyed by its source and revision, so an edit stays its own message.
  defp unique_messages(messages) do
    messages
    |> Enum.reduce({[], MapSet.new()}, &keep_first/2)
    |> elem(0)
    |> Enum.reverse()
  end

  defp keep_first(%{"source_ref" => ref} = message, {kept, seen}) when is_binary(ref) do
    key = {ref, message["revision"]}

    if MapSet.member?(seen, key),
      do: {kept, seen},
      else: {[message | kept], MapSet.put(seen, key)}
  end

  defp keep_first(message, {kept, seen}), do: {[message | kept], seen}

  defp admission_failures([], _attempts), do: %{}

  defp admission_failures(input_ids, attempts) do
    transitions =
      input_ids
      |> Ingress.InputCustodyTransition.Query.by_input_ids()
      |> Ingress.InputCustodyTransition.Query.by_kinds([:retry_scheduled, :blocked])
      |> Ingress.InputCustodyTransition.Query.ordered_by_occurred_at_and_sequence()
      |> Repo.all()
      |> Enum.group_by(& &1.input_id)

    # The failure that ended an attempt is the first retry or stop after its
    # answer came back. A transport timeout while it was still running only
    # reattached the same call, and a committed attempt ended in its decision.
    Map.new(attempts, fn attempt ->
      ended = admission_completed_at(attempt) || attempt.inserted_at

      failure =
        if attempt.phase != "committed" do
          transitions
          |> Map.get(attempt.input_id, [])
          |> Enum.find(&(DateTime.compare(&1.occurred_at, ended) != :lt))
        end

      {attempt.id, routing_failure(failure)}
    end)
  end

  # A retried routing call knows why the one before it ended: that failure
  # happened first, so naming it on the retry is not reading ahead.
  defp previous_failures(attempts, failures) do
    attempts
    |> Enum.group_by(& &1.input_id)
    |> Enum.flat_map(fn {_input, attempts} ->
      by_generation = Map.new(attempts, &{&1.generation, &1})

      for attempt <- attempts,
          %Admission.Attempt{} = previous_attempt <- [by_generation[attempt.generation - 1]],
          briefed?(previous_attempt),
          %{} = failure <- [failures[previous_attempt.id]] do
        {attempt.id,
         Map.merge(failure, %{
           generation: previous_attempt.generation,
           href: "#" <> failure_card(previous_attempt)
         })}
      end
    end)
    |> Map.new()
  end

  # The card a failed call is read on: its result card once the call had a
  # response or finished, else its request card.
  defp failure_card(previous) do
    card = "admission-#{previous.input_id}-#{previous.generation}"

    if previous.phase in ~w(response_received host_validation committed) or
         admission_completed_at(previous),
       do: card <> "-result",
       else: card
  end

  defp routing_failure(nil), do: nil

  defp routing_failure(transition) do
    explanation = Work.FailureCause.explain(transition.detail)

    %{
      code: transition.error_code,
      detail: transition.detail,
      summary:
        if(explanation,
          do: explanation.cause,
          else: Wording.words(transition.error_code)
        )
    }
  end

  defp admission_completed_at(%{milestones: %{"response_received" => at}}) do
    case DateTime.from_iso8601(at) do
      {:ok, time, _offset} -> time
      _invalid -> nil
    end
  end

  defp admission_completed_at(_), do: nil

  # A rejected answer has no accepted/remote-finished receipt. Its check is
  # still dated evidence, not an undated result to append after later runs.
  defp work_result_at(turn, reading) do
    checks =
      for %{"recorded_at" => value} <- turn.validation_history || [],
          {:ok, at} <- [UTCDateTime.parse(value)],
          do: at

    # A staged answer already has its own receipt while validation is pending.
    # Never file it at the briefing's start or a previous candidate's rejection.
    received = reading.response_times[{turn.id, turn.candidate_attempt, turn.candidate_sha256}]

    [received, turn.remote_finished_at, turn.accepted_at | checks]
    |> Enum.reject(&is_nil/1)
    |> Enum.max(DateTime, fn -> nil end)
  end

  defp request_events(
         request,
         owner,
         id,
         completed,
         has_result,
         href,
         metadata
       ) do
    kind = metadata.kind
    failure = Map.get(metadata, :failure)

    {submission, outcome} =
      Enum.split_with(
        request.sections,
        &(&1.id in ~w(input instructions context tools contract request skills))
      )

    start = %{
      id: id,
      owner: owner,
      at: request.at,
      sort_at: request.at,
      counts: Map.get(request, :counts, %{}),
      skill_names: Map.get(request, :skill_names),
      selection: Map.get(request, :selection),
      sent: Map.get(request, :sent),
      title: request.title,
      target: request.target,
      status: request.status,
      fingerprint: Map.get(request, :fingerprint),
      policy: Map.get(request, :policy),
      policy_digest: Map.get(request, :policy_digest),
      request_id: request.id,
      generation: Map.get(request, :generation),
      generations: Map.get(request, :generations),
      failure: failure,
      execution_mode: Map.get(request, :execution_mode),
      source_kind: kind,
      phase: :submission,
      sections: submission,
      # The briefing names Slack people while it is drawn; the names known
      # then are part of the entry, so a later one draws it again.
      names: Slack.Names.revision(),
      href: href,
      band: :ready,
      kind: :request
    }

    result =
      if completed || has_result,
        do: [
          Map.merge(start, %{
            id: id <> "-result",
            at: completed,
            sort_at: completed || request.at,
            band: if(kind == :admission, do: :ready, else: :answer),
            title: request.title <> " · result",
            phase: :result,
            sections: outcome,
            run: Map.get(metadata, :run),
            retried_after: Map.get(metadata, :retried_after),
            title_update: Map.get(metadata, :title_update)
          })
        ],
        else: []

    [start | result]
  end

  @doc """
  The page of one message that has no request of its own: what it says and
  who sent it, what routing decided and what Ryker sent, the cards that show
  how routing got there, the thread around it, and the background learning
  that read it. A message that became part of a request answers with that
  request's reference instead.
  """
  def project_input(id, params) when is_map(params) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, %Ingress.Inbox.Entry{} = entry} <- Repo.fetch(Ingress.Inbox.Entry.Query.by_id(id)) do
      secrets = Redactor.configured_secrets()
      disclosed = disclosed(params)
      now = DateTime.utc_now()
      message = CaseFile.input_message(entry, disclosed)

      responses =
        id
        |> Delivery.RoutingResponse.Query.by_input_id()
        |> Delivery.RoutingResponse.Query.ordered_by_position()
        |> Repo.all()

      {:ok,
       %{
         episode_ref: EpisodeProjection.key(entry.episode_id),
         # What people said about the answer routing sent by itself.
         feedback: FeedbackProjection.for_request({:input, id}),
         self_analysis:
           ImprovementRequests.entries([input_id: id], secrets: secrets, disclosed: disclosed),
         input_id: id,
         # The request page's header, for a message: what it says as people
         # read it, what happened to it in the words Activity uses, and where
         # to read it where it was sent.
         heading: %{
           title: CaseFile.message_heading(message),
           state: input_state(entry, now),
           received_at: entry.occurred_at || entry.inserted_at,
           source: Input.message_link(entry),
           conversation_link:
             Activity.conversation_link(
               entry.destination_transport,
               entry.destination_conversation_ref,
               entry.execution_mode
             ),
           thread_link: ThreadContext.link(entry)
         },
         message: message,
         metrics: %{response_ms: response_ms(entry, responses), cost: routing_cost(entry)},
         preparation: EpisodeTrace.input_preparation(entry),
         timeline: input_request_events(entry, disclosed, secrets),
         answer: routing_answer(entry, responses, message),
         learning:
           [entry.id]
           |> LearningRequests.entries(secrets: secrets, disclosed: disclosed, scope: :message)
           |> with_model_choice(),
         recovery: admission_recovery(entry),
         names: Slack.Names.revision()
       }}
    else
      _missing -> :not_found
    end
  end

  defp input_state(entry, now), do: Repo.one!(Activity.Query.input_state(entry.id, now))

  # From the message to the first answer or reaction reaching the
  # conversation, as a request's response time is measured.
  defp response_ms(%Ingress.Inbox.Entry{occurred_at: %DateTime{} = sent}, responses) do
    case for(
           %Delivery.RoutingResponse{status: :delivered, delivered_at: %DateTime{} = at} <-
             responses,
           do: at
         ) do
      [] -> nil
      delivered -> max(DateTime.diff(Enum.min(delivered, DateTime), sent, :millisecond), 0)
    end
  end

  defp response_ms(_entry, _responses), do: nil

  # Routing is the only spend a message without a request has.
  defp routing_cost(%Ingress.Inbox.Entry{id: id}) do
    totals =
      nil
      |> Accounting.Execution.Query.ledger("all")
      |> Accounting.Execution.Query.admission_calls(id)
      |> UsageProjection.totals()

    if totals.costed + totals.estimated > 0, do: Units.cost(totals)
  end

  # What Ryker sent without work, the last stage of a message routing handled
  # itself: each message as it reached the conversation and each reaction, in
  # the order routing wrote them, or why it stayed quiet.
  defp routing_answer(entry, [_first | _rest] = responses, message),
    do: Enum.map(responses, &routing_answer_entry(entry, &1, message))

  defp routing_answer(
         %Ingress.Inbox.Entry{status: :decided, decision_action: :ignore} = entry,
         [],
         _message
       ) do
    reason =
      case entry.decision_document do
        %{"reason" => reason} when is_binary(reason) -> reason
        _none -> nil
      end

    [
      event_entry(
        Step.step("routing-quiet-#{entry.id}", :answer, decided_at(entry), %{
          actor: "Ryker",
          details: [],
          stage: "Answer",
          summary: reason || "Routing decided the message needed no response.",
          title: "Ryker stayed quiet"
        })
      )
    ]
  end

  defp routing_answer(_entry, [], _message), do: []

  defp routing_answer_entry(
         entry,
         %Delivery.RoutingResponse{kind: :message, status: :delivered} = response,
         message
       ) do
    text = Redactor.artifact(response.document["message"], max_bytes: 12_000)

    at =
      if entry.decision_action == :ask,
        do: Delivery.RoutingResponse.timeline_at(response),
        else: response.delivered_at

    %{
      id: "routing-response-#{response.id}",
      kind: :message,
      at: at,
      band: :answer,
      message: %{
        id: response.id,
        title: if(entry.decision_action == :ask, do: "Clarification", else: "Quick reply"),
        actor: "Ryker",
        at: at,
        status: "Sent",
        text: text.text,
        available: text.state == :retained,
        transport: entry.destination_transport,
        workspace: message[:workspace]
      }
    }
  end

  defp routing_answer_entry(entry, %Delivery.RoutingResponse{} = response, _message),
    do: event_entry(routing_answer_step(response, entry.decision_action))

  # When routing's decision was saved, from the attempt that made it; the
  # message row's own timestamp moves whenever the row changes again.
  defp decided_at(entry) do
    with {:ok, %Admission.Attempt{milestones: %{"committed" => committed}}} <-
           Repo.fetch(Admission.Attempt.Query.by_generation(entry.id, entry.execution_generation)),
         {:ok, at, _offset} <- DateTime.from_iso8601(committed) do
      at
    else
      _not_recorded -> entry.updated_at
    end
  end

  defp event_entry(step), do: %{id: "event-#{step.id}", kind: :event, step: step, at: step.at}

  defp routing_answer_step(response, action) do
    {state, tone} =
      case response.status do
        :delivered -> {"Sent", :good}
        :pending -> {"Sending", nil}
        :blocked -> {"Stopped", :bad}
        :cancelled -> {"Cancelled", nil}
        :superseded -> {"Superseded", nil}
      end

    Step.step(
      "routing-response-#{response.id}",
      :answer,
      response.delivered_at || response.inserted_at,
      %{
        actor: "Ryker",
        details: [],
        stage: "Answer",
        state: state,
        summary: routing_answer_words(response),
        title: routing_answer_title(action, response.kind),
        tone: tone
      }
    )
  end

  defp routing_answer_title(:ask, _kind), do: "Clarification"
  defp routing_answer_title(_action, :message), do: "Quick reply"
  defp routing_answer_title(_action, :reaction), do: "Reaction"

  defp routing_answer_words(%Delivery.RoutingResponse{
         kind: :message,
         document: %{"message" => message}
       }),
       do: message

  defp routing_answer_words(%Delivery.RoutingResponse{
         kind: :reaction,
         document: %{"emoji_name" => emoji}
       }),
       do: ":#{emoji}:"

  defp input_request_events(entry, disclosed, secrets) do
    attempts =
      entry.id
      |> Admission.Attempt.Query.by_input_id()
      |> Admission.Attempt.Query.ordered_by_generation_desc()
      |> Admission.Attempt.Query.limit_to(@page_size)
      |> Repo.all()
      |> Enum.reverse()

    # A card stands for a routing attempt that ran. The next attempt of a
    # blocked or waiting input has none until it starts; the queue card and the
    # attention banner say what the input is waiting for. A decision whose
    # attempt records were never kept or have expired still shows its card.
    attempts =
      if attempts == [] and entry.status in [:decided, :superseded],
        do: [nil],
        else: attempts

    ran = Enum.reject(attempts, &is_nil/1)

    reading = %Reading{
      secrets: secrets,
      request_id: entry.id,
      execution_mode: entry.execution_mode,
      admission_failures: admission_failures([entry.id], ran),
      opened: disclosed,
      candidate_episodes: candidate_episodes([entry]),
      sent_prompts:
        sent_prompts(
          Work.ActivityEvent.Query.by_admission_input_id(entry.id),
          Enum.map(ran, & &1.turn_ref)
        )
    }

    Enum.flat_map(attempts, &admission_events(entry, &1, reading))
  end

  # What the worker recorded sending for each Coop turn on the page, read
  # once for all of them.
  defp sent_prompts(owned, coop_turn_ids) do
    ids = coop_turn_ids |> Enum.filter(&is_binary/1) |> Enum.uniq()

    if ids == [] do
      %{}
    else
      owned
      |> Work.ActivityEvent.Query.visible()
      |> Work.ActivityEvent.Query.prompts_sent(ids)
      |> Repo.all()
      |> Enum.group_by(& &1.coop_turn_id)
    end
  end

  # A call's sends are shown against the prompt it saved, so an expired call,
  # which keeps none, and a call never submitted show nothing.
  defp sent(_reading, nil, _submission), do: nil
  defp sent(%Reading{expired: true}, _coop_turn_id, _submission), do: nil
  defp sent(_reading, _coop_turn_id, submission) when submission == %{}, do: nil

  defp sent(%Reading{} = reading, coop_turn_id, submission) do
    reading.sent_prompts
    |> Map.get(coop_turn_id, [])
    |> SentPrompts.present(
      %{prompt: submission["prompt"], output_schema: submission["output_schema"]},
      reading.secrets
    )
  end

  defp inspect_turn(%Work.Turn{} = turn, %Reading{} = reading) do
    session = Map.fetch!(reading.sessions, turn.session_id)
    expired = not is_nil(turn.operational_pruned_at)
    reading = %{reading | expired: expired}
    submission = if expired, do: %{}, else: turn.submission || %{}
    prompt = PromptDocument.decode(submission["prompt"])
    context = prompt["work"]
    work = if is_map(context), do: context, else: %{}

    tools =
      Map.take(work, ~w(controller_tools source_and_action_tools workspace))

    selection = ContextSelection.present(turn.selection_ledger)

    saved =
      with %{messages: messages} = found <- reading.saved_messages[turn.id],
           do: %{found | messages: Redactor.redact(messages, reading.secrets)}

    sections = [
      folded_section(
        "instructions",
        "Ryker instructions",
        prompt["instructions"],
        "work-#{turn.id}-instructions",
        reading
      ),
      skill_section(submission["skill_documents"], turn.id, reading),
      section("context", "Messages and selected context", context, reading),
      section(
        "tools",
        "Advertised tools and workspace scope",
        if(tools != %{}, do: tools),
        reading
      ),
      folded_section(
        "contract",
        "Required output contract",
        submission["output_schema"],
        "work-#{turn.id}-contract",
        reading
      ),
      request_section(
        "Submitted prompt · sanitized raw view",
        submission["prompt"],
        "work-#{turn.id}-request",
        reading
      ),
      section("candidate", "Response to validate", unless(expired, do: turn.candidate), reading),
      validation_section(turn, reading),
      section(
        "delivery",
        "Validated response",
        unless(expired, do: turn.delivery_document),
        reading
      )
    ]

    %{
      id: turn.id,
      skill_names: skill_names(work, reading),
      counts: Map.put(work_counts(context, selection, saved), :opened, reading.opened),
      selection: selection && Map.take(selection, [:limits]),
      sent: sent(reading, turn.coop_turn_id, submission),
      title: "Work request",
      at: turn.inserted_at,
      status: turn.status,
      target: turn.execution_target || "Execution target not recorded",
      policy: session.policy,
      policy_digest: session.policy_digest,
      fingerprint: turn.submission_fingerprint,
      execution_mode: reading.execution_mode,
      sections:
        sections
        |> Enum.reject(&is_nil/1)
        |> Enum.map(fn section ->
          section
          |> Map.put(:source_kind, :work)
          |> Map.put_new(:artifact_id, "work-#{turn.id}-#{section.id}")
        end)
    }
  end

  defp inspect_entry(%Ingress.Inbox.Entry{} = entry, attempt, generation, %Reading{} = reading) do
    expired = not is_nil(entry.operational_pruned_at)
    reading = %{reading | expired: expired}
    generation = min(generation, entry.execution_generation)
    submission = admission_submission(attempt, expired)

    prompt = PromptDocument.decode(submission["prompt"])
    response = if not expired, do: attempt_value(attempt, :response)

    %{
      id: entry.id,
      counts:
        Map.put(admission_counts(entry, prompt["context"], reading), :opened, reading.opened),
      sent: sent(reading, attempt_value(attempt, :turn_ref), submission),
      title: "Admission · execution #{generation}",
      generation: generation,
      generations: entry.execution_generation,
      at: entry.inserted_at,
      status: entry.status,
      target: attempt_value(attempt, :execution_target) || "Execution target not recorded",
      policy: attempt_value(attempt, :policy) || "Admission",
      policy_digest: attempt_value(attempt, :policy_digest),
      fingerprint:
        attempt_value(attempt, :submission_fingerprint) || entry.admission_context_fingerprint,
      sections:
        entry
        |> admission_sections(attempt, submission, prompt, response, generation, reading)
        |> Enum.map(fn section ->
          section
          |> Map.put(:source_kind, :admission)
          |> Map.put_new(:artifact_id, "admission-#{entry.id}-#{generation}-#{section.id}")
        end)
    }
  end

  # Every counted row says what it counted over. Sent is counted from the
  # frozen context, which is the exact set that reached the model, so a stale
  # or wrong ledger can never inflate it. How many there were comes from the
  # selection ledger recorded while the selection was made, and a row names it
  # only when some were not sent ("12 of 16 source notes"). The message rows
  # get the earlier messages a new session left out and the ones a continued
  # session already held.
  defp work_counts(context, selection, saved) when is_map(context) do
    listed = if selection, do: selection.listed, else: %{}

    %{}
    |> put_continuity_counts(context, listed)
    |> put_listed_counts(context, listed)
    |> Map.put("work_messages", %{left_out: selection && selection.left_out, saved: saved})
  end

  defp work_counts(_context, _selection, _saved), do: %{}

  # Source notes and maintained topics are two different kinds of record, so
  # the continuity row names each count rather than summing them.
  defp put_continuity_counts(counts, context, listed) do
    parts =
      for {key, label} <- [{"observations", "source note"}, {"knowledge", "saved topic"}],
          included = get_in(context, ["operator_context", "continuity", key]),
          is_list(included),
          do: sent_of(length(included), listed[key], &Wording.count(&1, label))

    case parts do
      [] -> counts
      parts -> Map.put(counts, "continuity", count(Enum.join(parts, " · "), true))
    end
  end

  defp put_listed_counts(counts, context, listed) do
    Enum.reduce(
      [
        {"records", ["records"]},
        {"related_outcomes", ["related_outcomes"]},
        {"guidance", ["operator_context", "guidance"]},
        {"memory", ["operator_context", "memory"]},
        {"standing_assignments", ["operator_context", "standing_assignments"]}
      ],
      counts,
      fn {key, path}, counts ->
        case get_in(context, path) do
          included when is_list(included) ->
            label = sent_of(length(included), listed[key], &to_string/1) <> " included"
            Map.put(counts, key, count(label, true))

          _absent ->
            counts
        end
      end
    )
  end

  defp sent_of(sent, {_included, eligible}, words), do: "#{sent} of #{words.(eligible)}"
  defp sent_of(sent, nil, words), do: words.(sent)

  # The briefing shows what the model was sent and counts only that; what the
  # search found and left out is the search card's, before it. Candidate refs
  # resolve to their episodes' timelines for links.
  defp admission_counts(entry, context, %Reading{candidate_episodes: resolved})
       when is_map(context) do
    %{"candidate_episodes" => Map.get(resolved, entry.id, %{})}
  end

  defp admission_counts(_entry, _context, _reading), do: %{}

  # A candidate card shows what the router read: the digest and the first and
  # latest messages. The rest of that episode belongs to its own timeline, so
  # the card links there. Opaque candidate refs name the same episode in every
  # generation, so the current snapshot resolves them all.
  defp candidate_episodes(entries) do
    inputs = Map.new(entries, &{&1.id, candidate_refs(&1.admission_context)})
    ids = inputs |> Map.values() |> Enum.flat_map(&Map.keys/1) |> Enum.uniq()

    # Check existence once across attempts, but resolve a reference only
    # against the input whose search returned it.
    links = episode_links(ids)

    Map.new(inputs, fn {input_id, candidates} ->
      resolved = for {id, ref} <- candidates, href = links[id], into: %{}, do: {ref, href}
      {input_id, resolved}
    end)
  end

  defp candidate_refs(%{"candidates" => candidates}) when is_list(candidates) do
    for %{"episode_id" => id, "episode_ref" => ref} <- candidates,
        is_binary(ref),
        {:ok, id} <- [Ecto.UUID.cast(id)],
        into: %{},
        do: {id, ref}
  end

  defp candidate_refs(_snapshot), do: %{}

  defp episode_links([]), do: %{}

  defp episode_links(ids) do
    ids
    |> Episodes.Episode.Query.by_ids()
    |> Episodes.Episode.Query.select_ids()
    |> Repo.all()
    |> Map.new(&{&1, Paths.request(&1)})
  end

  defp count(label, known?), do: %{label: label, known?: known?}

  defp with_responses(%Reading{} = reading, turns, params) do
    windows = Map.new(turns, &{&1.id, response_window(&1, params)})

    attempts =
      for turn <- turns,
          is_nil(turn.operational_pruned_at),
          numbers = window_attempts(windows[turn.id]),
          numbers != [],
          do: {turn.id, numbers}

    rows =
      attempts
      |> Work.CandidateResponse.Query.latest_of_attempts(@response_page_size)
      |> Repo.all()

    times =
      turns
      |> Enum.filter(&is_integer(&1.candidate_attempt))
      |> Enum.map(&{&1.id, [&1.candidate_attempt]})
      |> Work.CandidateResponse.Query.select_recorded_at_of_attempts()
      |> Repo.all()
      |> Map.new(fn {id, attempt, digest, at} -> {{id, attempt, digest}, at} end)

    %{
      reading
      | response_windows: windows,
        responses: Map.new(rows, &{{&1.turn_id, &1.candidate_attempt}, &1}),
        response_times: times,
        responses_limited: length(rows) == @response_page_size
    }
  end

  defp window_attempts(window),
    do: for(%{"candidate_attempt" => attempt} <- window, is_integer(attempt), do: attempt)

  # The checks whose responses a turn's card loads: the latest page of them,
  # or the page an older response's link names.
  defp response_window(turn, params) do
    history = if is_list(turn.validation_history), do: turn.validation_history, else: []
    total = length(history)

    offset =
      if params["responses_page"] do
        pages = max(1, ceil(total / @response_page_size))
        (min(PagedRelation.requested(params, "responses_page"), pages) - 1) * @response_page_size
      else
        max(total - @response_page_size, 0)
      end

    Enum.slice(history, offset, @response_page_size)
  end

  defp validation_section(turn, %Reading{} = reading) do
    window = reading.response_windows[turn.id]

    responses =
      for %{"candidate_attempt" => attempt} <- window,
          is_integer(attempt),
          into: %{},
          do: {attempt, response_artifact(turn, attempt, reading)}

    history =
      unless reading.expired do
        %{
          "verdict" => turn.validation_intent,
          "history" => window,
          "candidate_attempt" => turn.candidate_attempt,
          "accepted_at" => UTCDateTime.iso8601(turn.accepted_at)
        }
      end

    "validation"
    |> section("Host validation and repair history", history, reading)
    |> Map.merge(%{
      responses: responses,
      response_links: response_links(turn, responses, reading)
    })
  end

  defp response_artifact(turn, attempt, %Reading{} = reading) do
    case reading.responses[{turn.id, attempt}] do
      %{body: body, sha256: digest, byte_size: bytes, operational_pruned_at: pruned_at} ->
        reading = %{reading | expired: reading.expired or not is_nil(pruned_at)}
        retained = unless reading.expired, do: body
        artifact = Redactor.artifact(retained, redaction(reading))

        if reading.expired || (artifact.sha256 == digest && artifact.bytes == bytes),
          do: artifact,
          else: Redactor.artifact(nil, redaction(reading))

      nil ->
        absent_response(reading)
    end
  end

  defp absent_response(%Reading{} = reading) do
    artifact = Redactor.artifact(nil, redaction(reading))

    if reading.responses_limited and not reading.expired,
      do: %{artifact | state: :not_loaded},
      else: artifact
  end

  defp response_links(turn, responses, %Reading{} = reading) do
    for {%{"candidate_attempt" => attempt, "candidate_sha256" => digest}, index} <-
          Enum.with_index(turn.validation_history || []),
        is_integer(attempt),
        into: %{} do
      artifact = responses[attempt]

      current? =
        artifact && artifact.state == :not_recorded && current_response?(turn, attempt, digest)

      artifact = linked_response(artifact, digest, current?)

      page = div(index, @response_page_size) + 1

      {"turn-#{turn.id}-validation-#{attempt}",
       %{
         attempt: attempt,
         prefix: "turn-#{turn.id}",
         artifact: artifact,
         # Only the answer that was accepted changed the title.
         title_update:
           if(turn.accepted_at && attempt == turn.candidate_attempt,
             do: reading.title_updates[turn.id]
           ),
         # An archived response is read in its own check's card, on the page of
         # checks that holds it. The latest answer with no archive of its own
         # is read where the timeline shows it: its model call's result card.
         href:
           if(current?,
             do: response_request_path(turn, reading, %{}) <> "#request-#{turn.id}-result",
             else:
               response_request_path(turn, reading, %{responses_page: page}) <>
                 "#turn-#{turn.id}-response-#{attempt}-body"
           )
       }}
    end
  end

  defp linked_response(artifact, digest, current?) do
    if artifact && !current? && artifact.state != :not_loaded &&
         (artifact.state != :retained || artifact.sha256 == digest),
       do: artifact
  end

  defp current_response?(
         %{operational_pruned_at: nil, candidate_attempt: attempt, candidate: body},
         attempt,
         digest
       )
       when is_binary(body),
       do: Crypto.sha256_hex(body) == digest

  defp current_response?(_turn, _attempt, _digest), do: false

  defp response_request_path(turn, %Reading{request_id: request_id}, params) do
    query = Map.put(params, :attempt, turn.id)
    Paths.query(Paths.request(request_id), query)
  end

  defp admission_recovery(%{status: :blocked} = entry) do
    %{
      summary: Redactor.artifact(entry.last_error_code || "Routing stopped", max_bytes: 200).text,
      href: Paths.action("admission", Ingress.Inbox.ref(entry), "rearm")
    }
  end

  defp admission_recovery(_), do: nil

  defp admission_sections(entry, attempt, submission, prompt, response, generation, reading) do
    expired = reading.expired

    [
      section("input", "Source input", unless(expired, do: entry.content), reading),
      folded_section(
        "instructions",
        "Ryker's routing instructions",
        prompt["instructions"],
        "admission-#{entry.id}-#{generation}-instructions",
        reading
      ),
      section(
        "context",
        "What routing was given",
        unless(expired, do: prompt["context"]),
        reading
      ),
      # Only the current attempt's search is retained; an older attempt's card
      # must not show the snapshot a later attempt replaced it with.
      section(
        "routing",
        "Routing evidence",
        unless(expired or generation != entry.execution_generation,
          do: routing_evidence(entry)
        ),
        reading
      ),
      request_section(
        "Submitted prompt",
        submission["prompt"],
        "admission-#{entry.id}-#{generation}-request",
        reading
      ),
      folded_section(
        "contract",
        "Required output contract",
        submission["output_schema"],
        "admission-#{entry.id}-#{generation}-contract",
        reading
      ),
      section("response", "Observed model response", response, reading),
      section(
        "candidate",
        "Committed admission decision",
        unless(expired or generation != entry.execution_generation,
          do: entry.decision_document
        ),
        reading
      ),
      section(
        "progress",
        "Observed execution milestones",
        admission_milestones(attempt),
        reading
      ),
      section(
        "measurements",
        "Reported usage and timing",
        attempt_value(attempt, :measurements),
        reading
      )
    ]
  end

  # The shortlist the model saw is only half the story: which lanes were
  # searched, how many eligible episodes were examined, what was omitted and
  # why the cutoff fell where it did are host facts, recorded when the context
  # was frozen. Without them an operator cannot tell a bounded search from a
  # missing one.
  defp routing_evidence(%Ingress.Inbox.Entry{admission_context: %{} = snapshot}) do
    evidence = Map.take(snapshot, ["routing_receipt", "context_manifest"])
    if map_size(evidence) > 0, do: evidence
  end

  defp routing_evidence(_entry), do: nil

  defp admission_submission(%{operational_pruned_at: nil, submission: submission}, false),
    do: submission || %{}

  defp admission_submission(_attempt, _expired), do: %{}
  defp attempt_value(nil, _key), do: nil
  defp attempt_value(attempt, key), do: Map.get(attempt, key)
  defp admission_milestones(nil), do: nil

  defp admission_milestones(attempt),
    do: %{"phase" => attempt.phase, "milestones" => attempt.milestones}

  defp skill_names(%{"skills" => skills}, reading) when is_list(skills) do
    if Enum.all?(skills, &match?(%{"name" => name} when is_binary(name), &1)) do
      skills |> Enum.map(& &1["name"]) |> Redactor.redact(reading.secrets)
    end
  end

  defp skill_names(_, _), do: nil

  defp skill_section(documents, turn_id, reading)
       when is_map(documents) and map_size(documents) > 0 do
    text = documents |> Enum.sort() |> Enum.map_join("\n\n", fn {_name, document} -> document end)

    folded_section(
      "skills",
      "Procedures available on demand",
      text,
      "work-#{turn_id}-skills",
      reading
    )
  end

  defp skill_section(_documents, _turn_id, _reading), do: nil

  defp section(id, title, value, %Reading{} = reading) do
    artifact = Redactor.artifact(value, redaction(reading))
    %{id: id, title: title, artifact: artifact}
  end

  defp folded_section(id, title, value, artifact_id, reading) do
    display = if MapSet.member?(reading.opened, artifact_id), do: true, else: {:up_to, 2048}
    artifact = Redactor.artifact(value, [{:disclosed, display} | redaction(reading)])
    %{id: id, title: title, artifact_id: artifact_id, artifact: artifact}
  end

  # The submitted prompt is read as sent, and prepared only once its reader
  # opens it: it is the largest artifact on the page.
  defp request_section(title, value, artifact_id, %Reading{} = reading) do
    options =
      [preserve_format: true, disclosed: MapSet.member?(reading.opened, artifact_id)] ++
        redaction(reading)

    artifact = Redactor.artifact(value, options)
    %{id: "request", artifact_id: artifact_id, title: title, artifact: artifact}
  end

  # Every artifact on a page is redacted with the same secrets and bound.
  defp redaction(%Reading{secrets: secrets, expired: expired}),
    do: [secrets: secrets, max_bytes: @artifact_bytes, expired: expired]
end
