defmodule Ryker.Admission.Executor do
  @moduledoc """
  Runs one durable ingress input through Coop's admission model turn.

  Coop enforces the JSON Schema and repairs malformed output in the native
  session. This module then checks the frozen host-owned candidate set. A
  semantic rejection goes back to the same Coop turn; a valid decision is
  committed through `Ryker.Admission`.
  """
  alias Ryker.Admission
  alias Ryker.Admission.{Attempts, Context, Decision, FleetSession, Prompt}
  alias Ryker.Coop
  alias Ryker.CoopFleet
  alias Ryker.Crypto
  alias Ryker.Ingress
  alias Ryker.Knowledge
  alias Ryker.Learning
  alias Ryker.Records
  alias Ryker.Reference
  alias Ryker.Repo
  alias Ryker.Work
  require Logger

  @retryable_terminal_turn_states ~w(failed)
  @stopped_turn_states ~w(cancelled interrupted budget_exhausted)
  @waiting_turn_states ~w(queued starting running)
  @operation_waiting_states ~w(reserved running)

  @spec run(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def run(input_ref, options) do
    with {:ok, settings} <- settings(options),
         {:ok, settings} <- start_deadline(settings),
         :ok <- renew_lease(settings),
         {:ok, entry} <- Ingress.Inbox.fetch(input_ref),
         :ok <- Ryker.GitHub.RequestAuthority.check_entry(entry),
         {:ok, entry, context} <- execution_context(input_ref, entry, settings) do
      case host_decision(context) do
        {kind, %Decision{} = decision} when kind in [:unfurled, :same_request] ->
          settle_reused(entry, context, kind, decision, settings)

        {kind, %Decision{} = decision} ->
          settle_host(entry, context, kind, decision, settings)

        nil ->
          run_model(entry, context, settings)
      end
    else
      :error -> {:error, {:admission_execution_failed, :input_not_found}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp run_model(entry, context, settings) do
    with {:ok, attempt} <- Attempts.prepare(entry, settings),
         settings <-
           Map.merge(settings, %{policy: attempt.policy, policy_digest: attempt.policy_digest}),
         :ok <- Attempts.observe(entry, "execution_requested", %{}, settings),
         {:ok, session, settings} <- acquire_session(entry, settings),
         :ok <- bind_execution_session(entry, session, settings),
         settings <- Map.put(settings, :execution_target, session["target"]),
         :ok <-
           Attempts.observe(
             entry,
             "execution_requested",
             %{session_ref: session["id"], execution_target: session["target"]},
             settings
           ) do
      run_context(entry, session, context, settings)
    end
  end

  # A deletion leaves a model nothing to weigh, so routing never spends a turn
  # on one. A deleted message that work owns joins that work, which shows Work
  # the message is gone; what Ryker kept of it was withdrawn as the deletion
  # arrived (`Ryker.Ingress.Inbox`). One no work owns is left alone. A model
  # turn here once risked a reply, a reaction or new work for a message that no
  # longer exists, could leave derived records in place by choosing to ignore
  # it, and while the model account was out it held every later message in the
  # conversation behind it (manual testing, 2026-09-26).
  defp deletion_decision(%Context{input: %Ingress.Input{event_kind: :delete}} = context) do
    case Admission.fetch_source_owner(context) do
      {:error, :not_found} ->
        decision(:ignore, nil, :unrelated, nil, "The person deleted a message no work was using.")

      {:ok, owner} ->
        case Enum.find(context.candidates, &(&1.episode.id == owner.id)) do
          nil ->
            nil

          candidate ->
            decision(
              :continue_episode,
              candidate.ref,
              :same_work,
              :standard,
              "The person deleted a message this work was using."
            )
        end
    end
  end

  defp deletion_decision(_context), do: nil

  # A decision a person made with a button reaches learning as Ryker's own
  # message (`Ryker.Learning.Decisions`). It asks for nothing: no model weighs
  # it and no work starts.
  defp decision_receipt(%Context{input: input}) do
    if Learning.Decisions.receipt?(input) do
      decision(
        :ignore,
        nil,
        :unrelated,
        nil,
        "Ryker recorded a decision a person made without a message, for learning."
      )
    end
  end

  # Some inputs leave a model nothing to decide.
  defp host_decision(context) do
    cond do
      decision = decision_receipt(context) -> {:decision, decision}
      decision = deletion_decision(context) -> {:deletion, decision}
      decision = replaced_decision(context) -> {:replaced, decision}
      decision = review_request_decision(context) -> {:github_review_request, decision}
      decision = answer_decision(context) -> {:answer, decision}
      decision = unfurled_decision(context) -> {:unfurled, decision}
      decision = Admission.BatchRouting.related_decision(context) -> {:same_request, decision}
      true -> nil
    end
  end

  defp review_request_decision(%Context{
         input_entry: %Ingress.Inbox.Entry{
           source_kind: "github",
           engagement_receipt: %{"reason" => "review_request"},
           content: %{"event_name" => event_name} = content,
           repository_ref: repository_ref
         },
         repository_choices: choices
       })
       when event_name in ["pull_request", "pull_request_review_comment"] do
    review =
      decision(
        :start_episode,
        nil,
        :unrelated,
        :standard,
        "A GitHub user requested a pull request review."
      )

    # GitHub freezes the binding's Work placement before admission runs.
    head = get_in(content, ["payload", "pull_request", "head", "sha"])

    source =
      if is_binary(repository_ref) and Ryker.GitObject.id?(head),
        do: %{"kind" => "commit", "sha" => head}

    %{review | repository: if(choices != [], do: repository_ref), repository_source: source}
  end

  defp review_request_decision(_context), do: nil

  # Slack unfurls a link with the same words while routing is reading the
  # first version. Routing both once cost 38s for a one-line answer. Bot
  # messages can change state entirely inside a block, so compare all content.
  defp unfurled_decision(
         %Context{
           input: %Ingress.Input{event_kind: :edit},
           input_entry: %Ingress.Inbox.Entry{source_kind: "slack"} = entry
         } = context
       ) do
    previous = Repo.one(Ingress.Inbox.Entry.Query.preceding_revision(entry))

    if previous && same_author?(previous, entry) do
      reuse_revision(context, previous)
    end
  end

  defp unfurled_decision(_context), do: nil

  defp same_author?(previous, entry) do
    keys =
      ~w(actor_ref actor_kind destination_conversation_ref destination_thread_ref
              slack_audience slack_bot_user_ref work_profile work_policy work_policy_digest repository_ref)a

    Map.take(previous, keys) == Map.take(entry, keys)
  end

  # Observe only a previously ignored, unchanged report, with no outstanding
  # candidate to wake. Never suppress a different service at the same SHA.
  defp reuse_revision(
         %{
           input_entry: %{actor_kind: actor, slack_audience: :ambient} = entry,
           candidates: [],
           batch_inputs: []
         },
         %{
           status: :decided,
           decision_action: :ignore,
           episode_id: nil,
           operational_pruned_at: nil
         } = previous
       )
       when actor in [:app, :bot] do
    if DateTime.diff(entry.inserted_at, previous.inserted_at) in 0..120 and
         unchanged_message?(previous, entry) do
      decision(:ignore, nil, :unrelated, nil, "An unchanged edit of the same passive report.")
    end
  end

  defp reuse_revision(
         %{input_entry: entry},
         %{status: :superseded, decision_document: %{} = document, decision_ref: "" <> ref} =
           previous
       ) do
    with false <- String.starts_with?(ref, "host:"),
         true <- unchanged_message?(previous, entry),
         {:ok, decision} <- Decision.parse(document) do
      decision
    else
      _ -> nil
    end
  end

  defp reuse_revision(_, _), do: nil

  defp unchanged_message?(
         %{actor_kind: :user, content: %{"text" => text}},
         %{content: %{"text" => text}}
       )
       when is_binary(text), do: true

  defp unchanged_message?(previous, entry) do
    Map.delete(previous.content, "slack_event_kind") ==
      Map.delete(entry.content, "slack_event_kind")
  end

  # The reused decision was weighed against the first version's context; one the commit refuses
  # now is routed like any message.
  defp settle_reused(entry, context, kind, decision, settings) do
    case settle_host(entry, context, kind, decision, settings) do
      {:ok, settled} -> {:ok, settled}
      {:error, _refused} -> run_model(entry, context, settings)
    end
  end

  # A message replaced before routing read it is set aside for its newer version, as Slack's link
  # unfurl replaces every posted link a second later. Routing its first words cost a model turn,
  # which the commit then set aside, and the newer version waited behind it (2026-10-10).
  defp replaced_decision(%Context{input_entry: %Ingress.Inbox.Entry{} = entry}) do
    if Repo.one(Ingress.Inbox.Entry.Query.newest_later_revision(entry)) do
      reason = "A newer version of the message arrived before Ryker read it."
      decision(:ignore, nil, :unrelated, nil, reason)
    end
  end

  defp replaced_decision(_context), do: nil

  # An answer on Ryker's own question card goes to the work that asked it. Routing weighed each one
  # like a message: it chose "reply" for one of Andrew's answers and "quick_reply · unrelated" for
  # another, so the request went on waiting for an answer it had ("Needs your input") and the
  # answer became a request of its own (2026-10-01). Only the button carries the question's ref; a
  # typed reply is still routed, since its words may be about something else.
  defp answer_decision(%Context{
         input: %Ingress.Input{
           content: %{"input_request_ref" => ref, "interaction_kind" => "button"}
         },
         candidates: candidates
       })
       when is_binary(ref) do
    with {:ok, %Records.Record{kind: "input_request", episode_id: episode_id}} <-
           Repo.fetch(Records.Record.Query.by_ref(ref)),
         %{ref: candidate_ref} <- Enum.find(candidates, &(&1.episode.id == episode_id)) do
      decision(
        :continue_episode,
        candidate_ref,
        :same_work,
        :standard,
        "The person answered the question this work asked."
      )
    else
      _not_waiting_here -> nil
    end
  end

  defp answer_decision(_context), do: nil

  # Creating the routing session was the longest wait before the model
  # started: 5.6 s of the 28.6 s a plain "hi" took on the live install on
  # 2026-09-26. A session started ahead of time skips it; with none ready,
  # routing creates its own exactly as before.
  defp acquire_session(entry, settings) do
    case claim_ready_session(entry, settings) do
      {:ok, ready, origin} ->
        settings =
          Map.merge(settings, %{session_external_ref: ready.external_ref, session_origin: origin})

        with {:ok, session} <- ready_session(ready, settings),
             do: {:ok, session, settings}

      :none ->
        settings =
          Map.merge(settings, %{
            session_external_ref: session_external_ref(entry),
            session_origin: :created
          })

        with :ok <- prepare_execution_session(entry, settings),
             {:ok, session} <- ensure_session(entry, settings),
             do: {:ok, session, settings}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # A claimed session is this generation's for good. One Coop no longer holds
  # open, or whose worker can no longer run it, spends the generation, so the
  # next run takes another or creates one instead of waiting on this one. A
  # later run of the same generation may find it closed: its turn finished
  # before that run stopped, and is read back like a created session's.
  defp ready_session(%{coop_session_id: coop_session_id}, settings) do
    allowed =
      if settings.session_origin == :resumed, do: ~w(open closed discarded), else: ["open"]

    with :ok <- renew_lease(settings) do
      settings.api.get_session(settings.client, coop_session_id)
    end
    |> case do
      {:ok, session} ->
        case validate_session_state(session, settings, coop_session_id, allowed) do
          {:ok, session} -> {:ok, session}
          {:error, reason} -> generation_spent({:ready_session_unavailable, reason})
        end

      {:error, {:coop_session_replacement_required, _session_id, _generation} = reason} ->
        generation_spent({:ready_session_unavailable, reason})

      {:error, {:coop_session_replacement_pending, _session_id, _generation, _until} = reason} ->
        generation_spent({:ready_session_unavailable, reason})

      {:error, {:coop_error, 404, _code, _detail} = reason} ->
        generation_spent({:ready_session_unavailable, reason})

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp decision(action, episode_ref, relation, work_class, reason) do
    %Decision{
      action: action,
      episode_ref: episode_ref,
      relation: relation,
      reason: reason,
      repository_source: nil,
      work_class: work_class
    }
  end

  defp settle_host(entry, context, kind, decision, settings) do
    with {:ok, work_policy} <- work_policy(entry, decision, settings),
         {:ok, result} <-
           Admission.commit(context, decision, "host:#{kind}:#{entry.id}",
             lease_ref: settings.lease_ref,
             work_policy: work_policy
           ) do
      {:ok, %{cleanup: :none, decision: decision, result: result, session_id: nil, turn_id: nil}}
    else
      # This host decision has no pending submission to reconcile. A rejected
      # start cannot succeed by reading the same frozen active set again.
      {:error, {:admission_rejected, :context_stale, _, _} = reason} -> generation_spent(reason)
      {:error, reason} -> {:error, reason}
    end
  end

  defp run_context(entry, session, context, settings) do
    with :ok <- reauthorize_context(entry, context),
         {:ok, turn} <- ensure_turn(entry, session, context, settings),
         {:ok, decision, candidate_sha256} <- await_decision(turn, context, entry, settings),
         {:ok, work_policy} <- work_policy(entry, decision, settings),
         :ok <- reauthorize_context(entry, context),
         {:ok, result} <-
           Admission.commit(context, decision, decision_ref(turn, candidate_sha256),
             lease_ref: settings.lease_ref,
             work_policy: work_policy
           ) do
      {:ok,
       %{
         cleanup: close_decided(session, entry, settings),
         decision: decision,
         result: result,
         session_id: session["id"],
         turn_id: turn["id"]
       }}
    else
      {:error, {:admission_rejected, {:clarification_context_unavailable, _cause}} = reason} ->
        close_then(session, entry, settings, generation_spent(reason))

      # Another conversation claimed the same work after routing started.
      # A frozen start decision cannot select the winner. Let one fresh
      # generation reconsider under the current scope and permission checks.
      {:error, {:admission_rejected, :occurrence_claimed, _details} = reason} ->
        if entry.execution_generation == 1,
          do: close_then(session, entry, settings, generation_spent(reason)),
          else: block_after_close(session, entry, settings, reason)

      {:error, {:admission_rejected, :context_stale, _, _} = reason} ->
        close_then(session, entry, settings, generation_spent(reason))

      {:error, {:admission_rejected, :work_scope_not_allowed} = reason} ->
        close_then(session, entry, settings, generation_spent(reason))

      {:error, {:admission_execution_blocked, reason}} ->
        block_after_close(session, entry, settings, reason)

      {:error, :episode_cancelled = reason} ->
        close_then(session, entry, settings, generation_spent(reason))

      {:error, {:admission_generation_spent, _reason}} = error ->
        close_then(session, entry, settings, error)

      {:error, {:coop_protocol_error, :validated_candidate_mismatch} = reason} ->
        block_after_close(session, entry, settings, reason)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp reauthorize_context(entry, context) do
    with :ok <- Admission.reauthorize_work_scope(context),
         :ok <-
           Admission.stale_at(
             Learning.Observations.reauthorize(entry, entry.repository_ref, context.observations),
             :routing_observations
           ) do
      Admission.stale_at(
        Knowledge.still_current(entry, entry.repository_ref, context.knowledge),
        :routing_topics
      )
    end
  end

  defp work_policy(_entry, %Decision{work_class: nil}, _settings), do: {:ok, nil}

  # A new episode in an environment with several repositories is about the
  # one the decision chose. On its default branch the work only reads it, so
  # it runs in the profile's default placement, which mounts it too; another
  # source of it is that repository's own working copy. Every other route
  # takes the profile's default placement.
  defp work_policy(
         %{work_profile: profile} = entry,
         %Decision{work_class: work_class} = decision,
         _settings
       )
       when is_map(profile) do
    with {:ok, restored} <- Ingress.WorkProfile.restore(profile),
         {:ok, original} <- placement(restored, decision, work_class) do
      {:ok, verification_policy(entry, decision, restored, original)}
    end
  end

  defp work_policy(
         %{work_policy: policy, work_policy_digest: digest, repository_ref: repository_ref},
         %Decision{},
         _settings
       )
       when is_binary(policy) and is_binary(digest) do
    {:ok, %{digest: digest, name: policy, repository_ref: repository_ref}}
  end

  defp work_policy(_entry, %Decision{}, settings) do
    {:ok, %{digest: settings.policy_digest, name: settings.policy, repository_ref: nil}}
  end

  defp placement(profile, decision, work_class) do
    repository = decision.repository

    if Work.ReadySessions.pooled_source?(decision.repository_source) and
         not (decision.action == :continue_episode and is_binary(repository)),
       do: Ingress.WorkProfile.reading_placement(profile, work_class, repository),
       else: Ingress.WorkProfile.policy_for(profile, work_class, repository)
  end

  # The router can identify routine work. Only the host selects either policy,
  # from the same immutable profile, and only the model choice may differ.
  defp verification_policy(entry, %{verification: kind} = decision, profile, original)
       when is_binary(kind) and is_binary(original.authority_digest) do
    with true <- Work.Verification.eligible?(kind, entry.content),
         {:ok, light} <- placement(profile, decision, :conversational),
         true <- Map.drop(light, [:name, :digest]) == Map.drop(original, [:name, :digest]) do
      Map.put(light, :verification, %{
        "kind" => kind,
        "opening" => "ingress-turn:#{entry.id}",
        "policy" => original.name,
        "policy_digest" => original.digest
      })
    else
      _ -> original
    end
  end

  defp verification_policy(_, _, _, original), do: original

  defp admission_context(input_ref, settings) do
    Admission.context(input_ref,
      source_reader: settings.source_reader,
      candidate_limit: settings.candidate_limit,
      continuation_window: settings.continuation_window,
      history_window: settings.history_window,
      lease_ref: settings.lease_ref,
      now: settings.now.()
    )
  end

  defp execution_context(input_ref, %{admission_context: nil}, settings) do
    with {:ok, context} <- admission_context(input_ref, settings),
         snapshot <- Context.snapshot(context),
         {:ok, entry} <- Ingress.Inbox.bind_context(input_ref, settings.lease_ref, snapshot) do
      {:ok, entry, %{context | input_entry: entry}}
    end
  end

  defp execution_context(_input_ref, entry, settings) do
    case Admission.restore_context(entry, settings.lease_ref) do
      {:ok, context} ->
        {:ok, entry, context}

      {:error, {:admission_rejected, :work_scope_not_allowed} = reason} ->
        generation_spent(reason)

      {:error, {:admission_rejected, :context_stale, _, _} = reason} ->
        generation_spent(reason)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp ensure_session(entry, settings) do
    key = create_key(entry)

    with :ok <- renew_lease(settings) do
      settings.api.operation_by_key(settings.client, key)
    end
    |> case do
      :not_found ->
        create_session(entry, key, settings)

      {:ok, operation} ->
        session_from_operation(operation, key, settings, settings.max_polls)

      {:error, reason} ->
        {:error, reason}
    end
    |> case do
      # The placement that addressed this generation's session expired before
      # the worker ever created it, so the fleet fences every further command
      # for that session. Work rotates to a new session; admission's session
      # identity is its execution generation, so spend the generation and let
      # the next attempt place a fresh one instead of retrying a dead identity.
      {:error, {:coop_session_replacement_required, _session_id, _generation} = reason} ->
        generation_spent(reason)

      other ->
        other
    end
  end

  defp create_session(entry, key, settings) do
    task = session_external_ref(entry)

    with :ok <-
           Coop.API.prepare_create_session(
             settings.api,
             settings.client,
             key,
             settings.policy,
             task,
             nil
           ),
         :ok <- renew_lease(settings) do
      settings.api.create_session(settings.client, key, settings.policy, task, nil)
    end
    |> case do
      {:ok, %{"session" => session}} when is_map(session) ->
        validate_session(session, settings)

      {:ok, %{"operation" => operation}} when is_map(operation) ->
        session_from_operation(operation, key, settings, settings.max_polls)

      {:ok, _response} ->
        {:error, {:coop_protocol_error, :create_session_response}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp session_from_operation(operation, key, settings, polls_left) do
    with {:ok, resource_id} <-
           operation_resource(
             operation,
             "session",
             "CreateRemoteSession",
             key,
             settings,
             polls_left
           ) do
      with {:ok, session} <- settings.api.get_session(settings.client, resource_id) do
        validate_session_state(
          session,
          settings,
          resource_id,
          ~w(open closed discarded)
        )
      end
    end
  end

  defp ensure_turn(entry, session, context, settings) do
    key = turn_key(entry)

    with :ok <- renew_lease(settings) do
      settings.api.operation_by_key(settings.client, key)
    end
    |> case do
      # The run that claimed this session stopped before its turn ran there.
      # A claimed session carries the turn of that run or none, so it is
      # closed on the way out and the message runs on another session.
      :not_found when settings.session_origin == :resumed ->
        generation_spent({:ready_session_abandoned, session["id"]})

      :not_found ->
        submit_turn(entry, session, context, key, settings)

      {:ok, operation} ->
        turn_from_operation(operation, session["id"], key, settings)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp submit_turn(entry, session, context, key, settings) do
    prompt = context |> Prompt.build() |> Prompt.render()

    schema = Admission.output_schema(context)

    with :ok <- renew_lease(settings),
         {:ok, artifact} <-
           Attempts.freeze(entry, %{"prompt" => prompt, "output_schema" => schema}, settings),
         {:ok, current_session} <- settings.api.get_session(settings.client, session["id"]),
         {:ok, current_session} <-
           validate_session(current_session, settings, session["id"]),
         {:ok, revision} <- Coop.Documents.revision(current_session, :session_revision),
         :ok <- reauthorize_context(entry, context),
         :ok <- Ryker.GitHub.RequestAuthority.check_entry(entry),
         {:ok, response} <-
           settings.api.submit_turn(
             settings.client,
             session["id"],
             key,
             revision,
             artifact.submission["prompt"],
             artifact.submission["output_schema"]
           ) do
      case response do
        %{"turn" => turn} when is_map(turn) ->
          validate_turn(turn, session["id"])

        %{"operation" => operation} when is_map(operation) ->
          turn_from_operation(operation, session["id"], key, settings)

        _response ->
          {:error, {:coop_protocol_error, :submit_turn_response}}
      end
    end
  end

  defp turn_from_operation(operation, session_id, key, settings) do
    with {:ok, resource_id} <-
           operation_resource(
             operation,
             "turn",
             "SubmitTurn",
             key,
             settings,
             settings.max_polls
           ),
         {:ok, turn} <- settings.api.get_turn(settings.client, session_id, resource_id) do
      validate_turn(turn, session_id, resource_id)
    end
  end

  defp operation_resource(
         %{"method" => method, "state" => "succeeded"} = operation,
         type,
         method,
         _key,
         _settings,
         _left
       ) do
    if operation["resource_type"] == type and Reference.valid?(operation["resource_id"]),
      do: {:ok, operation["resource_id"]},
      else: {:error, {:coop_protocol_error, :operation_resource}}
  end

  defp operation_resource(
         %{"method" => method, "state" => "failed"} = operation,
         _type,
         method,
         _key,
         _settings,
         _left
       ) do
    generation_spent(
      {:coop_operation_failed, operation["error_code"] || "failed",
       operation["error_detail"] || "Coop operation failed"}
    )
  end

  defp operation_resource(
         %{"method" => method, "state" => "uncertain"} = operation,
         _type,
         method,
         _key,
         _settings,
         _left
       ) do
    {:error,
     {:admission_execution_blocked,
      {:coop_operation_uncertain, operation["error_code"] || "uncertain",
       operation["error_detail"] || "Coop operation outcome is uncertain"}}}
  end

  defp operation_resource(
         %{"method" => method, "state" => state},
         type,
         method,
         key,
         settings,
         left
       )
       when state in @operation_waiting_states and left > 0 do
    with :ok <- renew_lease(settings),
         :ok <- poll_wait(settings, :operation) do
      case settings.api.operation_by_key(settings.client, key) do
        {:ok, operation} ->
          operation_resource(operation, type, method, key, settings, left - 1)

        :not_found ->
          {:error, {:coop_protocol_error, :operation_disappeared}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp operation_resource(
         %{"method" => method, "state" => state},
         _type,
         method,
         _key,
         _settings,
         0
       )
       when state in @operation_waiting_states,
       do: {:error, {:coop_timeout, :operation}}

  defp operation_resource(
         %{"method" => _actual},
         _type,
         _expected,
         _key,
         _settings,
         _left
       ),
       do: {:error, {:coop_protocol_error, :operation_method}}

  defp operation_resource(_operation, _type, _method, _key, _settings, _left),
    do: {:error, {:coop_protocol_error, :operation_state}}

  defp await_decision(turn, context, entry, settings) do
    await_decision(turn, context, entry, settings, settings.max_polls)
  end

  defp await_decision(turn, context, entry, settings, left) do
    with :ok <- Attempts.observe_turn(entry, turn, settings) do
      # Telemetry has separate retry custody and must never reject a valid routing decision.
      _ = Work.Activity.sync_admission(entry, turn["session_id"], settings)
      observed_decision(turn, context, entry, settings, left)
    end
  end

  defp observed_decision(
         %{"state" => "awaiting_validation", "candidate" => candidate} = turn,
         context,
         entry,
         settings,
         left
       )
       when is_map(candidate) do
    candidate_decision(turn, candidate, context, entry, settings, left)
  end

  defp observed_decision(
         %{
           "state" => "completed",
           "assistant_message" => message,
           "validation_attempt" => validation_attempt,
           "validation_candidate_sha256" => candidate_sha256,
           "validation_receipt" => validation_receipt
         },
         context,
         _entry,
         _settings,
         _left
       )
       when is_binary(message) and is_integer(validation_attempt) and validation_attempt > 0 and
              is_binary(candidate_sha256) and
              is_binary(validation_receipt) do
    if Reference.valid?(validation_receipt) and Crypto.sha256_hex(message) == candidate_sha256 do
      case parse_and_validate(message, context) do
        {:ok, decision} -> {:ok, decision, candidate_sha256}
        {:error, reason} -> generation_spent(reason)
      end
    else
      generation_spent({:coop_protocol_error, :validation_receipt})
    end
  end

  defp observed_decision(
         %{"state" => "completed"},
         _context,
         _entry,
         _settings,
         _left
       ),
       do: generation_spent({:coop_protocol_error, :validation_receipt})

  defp observed_decision(%{"state" => state} = turn, _context, _entry, _settings, _left)
       when state in @retryable_terminal_turn_states do
    generation_spent({:coop_turn_failed, state, turn["error_code"], turn["error_detail"]})
  end

  # A run the worker cancelled, interrupted or ran out of budget for decided
  # nothing, and nothing on the worker can read the message from it again. It
  # spends its generation, so the message is read again by a fresh run within
  # the dispatcher's retry budget; nobody is asked to send it again.
  defp observed_decision(%{"state" => state} = turn, _context, _entry, _settings, _left)
       when state in @stopped_turn_states do
    generation_spent({:coop_turn_stopped, state, turn["error_code"], turn["error_detail"]})
  end

  defp observed_decision(%{"state" => state} = turn, context, entry, settings, left)
       when state in @waiting_turn_states and left > 0 do
    with :ok <- renew_lease(settings) do
      poll_decision(turn, context, entry, settings, left)
    end
  end

  defp observed_decision(%{"state" => state}, _context, _entry, _settings, 0)
       when state in @waiting_turn_states,
       do: {:error, {:coop_timeout, :turn}}

  defp observed_decision(_turn, _context, _entry, _settings, _left),
    do: {:error, {:coop_protocol_error, :turn_state}}

  defp poll_decision(turn, context, entry, settings, left) do
    with :ok <- poll_wait(settings, :turn),
         {:ok, current} <-
           settings.api.get_turn(settings.client, turn["session_id"], turn["id"]),
         {:ok, current} <- validate_turn(current, turn["session_id"], turn["id"]) do
      await_decision(current, context, entry, settings, left - 1)
    end
  end

  defp candidate_decision(turn, candidate, context, entry, settings, left) do
    with {:ok, message, candidate_sha256, candidate_attempt} <-
           Coop.Documents.candidate(candidate),
         :ok <- Attempts.observe(entry, "host_validation", %{}, settings) do
      case parse_and_validate(message, context) do
        {:ok, decision} ->
          accept_candidate(
            turn,
            decision,
            candidate_sha256,
            candidate_attempt,
            context,
            entry,
            settings,
            left
          )

        {:error, {:admission_rejected, :work_scope_not_allowed} = reason} ->
          generation_spent(reason)

        {:error, reason} ->
          refuse_candidate(turn, candidate, message, reason, context, entry, settings, left)
      end
    end
  end

  # The refused answer is kept for training before it is sent back: every
  # turn observed after it replaces the attempt's response.
  defp refuse_candidate(turn, candidate, message, reason, context, entry, settings, left) do
    correction = violation(reason)

    refused = %{
      "attempt" => candidate["attempt"],
      "sha256" => candidate["sha256"],
      "answer" => message,
      "reason" => Admission.refusal(reason),
      "correction" => correction
    }

    with :ok <- Attempts.reject(entry, refused, settings) do
      reject_candidate(
        turn,
        candidate["sha256"],
        candidate["attempt"],
        correction,
        context,
        entry,
        settings,
        left
      )
    end
  end

  defp accept_candidate(
         turn,
         decision,
         candidate_sha256,
         candidate_attempt,
         context,
         entry,
         settings,
         left
       ) do
    key = validation_key(entry, candidate_attempt, candidate_sha256, "accept")

    with :ok <- renew_lease(settings) do
      settings.api.validate_candidate(
        settings.client,
        turn["session_id"],
        turn["id"],
        key,
        candidate_sha256,
        :accept
      )
    end
    |> case do
      {:ok, %{"turn" => completed}} ->
        with {:ok, completed} <-
               validate_turn(completed, turn["session_id"], turn["id"]),
             :ok <- exact_validation_attempt(completed, candidate_attempt),
             {:ok, completed_decision, completed_sha256} <-
               await_decision(completed, context, entry, settings, left),
             :ok <-
               validated_candidate_matches(
                 decision,
                 candidate_sha256,
                 completed_decision,
                 completed_sha256
               ) do
          {:ok, completed_decision, completed_sha256}
        end

      {:ok, _response} ->
        {:error, {:coop_protocol_error, :validation_response}}

      {:error, _reason} = error ->
        validation_error(error)
    end
  end

  defp reject_candidate(
         turn,
         candidate_sha256,
         candidate_attempt,
         correction,
         context,
         entry,
         settings,
         left
       ) do
    key = validation_key(entry, candidate_attempt, candidate_sha256, "reject")
    violations = [correction]

    with :ok <- renew_lease(settings) do
      settings.api.validate_candidate(
        settings.client,
        turn["session_id"],
        turn["id"],
        key,
        candidate_sha256,
        {:reject, violations}
      )
    end
    |> case do
      {:ok, %{"turn" => current}} ->
        with {:ok, current} <- validate_turn(current, turn["session_id"], turn["id"]) do
          await_decision(current, context, entry, settings, left)
        end

      {:ok, _response} ->
        {:error, {:coop_protocol_error, :validation_response}}

      {:error, _reason} = error ->
        validation_error(error)
    end
  end

  defp validated_candidate_matches(
         submitted_decision,
         submitted_sha256,
         completed_decision,
         completed_sha256
       ) do
    if submitted_sha256 == completed_sha256 and
         Decision.fingerprint(submitted_decision) == Decision.fingerprint(completed_decision),
       do: :ok,
       else: {:error, {:coop_protocol_error, :validated_candidate_mismatch}}
  end

  defp parse_and_validate(message, context) do
    with {:ok, document} <- decode_candidate(message),
         {:ok, decision} <- Decision.parse(document),
         {:ok, _selection} <- Admission.validate(context, decision) do
      {:ok, decision}
    end
  end

  defp decode_candidate(message) do
    case Jason.decode(message) do
      {:ok, document} when is_map(document) -> {:ok, document}
      _other -> {:error, {:invalid_candidate, :json_object}}
    end
  end

  defp violation({:admission_rejected, :action_not_allowed, details}) do
    "action #{inspect(details[:submitted])} is unavailable for this source. Choose an action from allowed_actions and set its dependent fields to match the response schema."
  end

  defp violation({:admission_rejected, :unknown_candidate}) do
    "episode_ref does not match a supplied candidate. Copy the exact episode_ref of a matching candidate and use one of its allowed relations. If no candidate fits, set episode_ref to null and relation to unrelated, then choose an allowed action for new work or a standalone reply."
  end

  defp violation({:admission_rejected, :relation_not_allowed, details}) do
    "relation #{inspect(details[:submitted])} is unavailable for the selected episode_ref. Use one of #{inspect(details[:allowed])} only if it fits the message. Otherwise choose another supplied candidate or use episode_ref null with relation unrelated."
  end

  defp violation({:admission_rejected, :source_item_owner, details}) do
    "This event revises a message that earlier work already owns, so it stays with that work: return episode_ref #{details[:owner_ref]} with relation same_work, or history_only when that work was cancelled."
  end

  defp violation({:admission_rejected, :reaction_not_allowed, details}) do
    "These emoji are unavailable for this source: #{inspect(details[:submitted])}. Choose reactions only from the allowed emoji names: #{inspect(details[:allowed])}."
  end

  defp violation({:admission_rejected, :reactions_not_available}) do
    "This source cannot take a reaction. Set reactions to null; a quick_reply answers with its messages alone."
  end

  defp violation({:admission_rejected, :repository_source_not_available}) do
    "repository_source is unavailable for this source: the route selected no repository. Use null."
  end

  defp violation({:admission_rejected, :repository_required, details}) do
    "A repository is required from #{inspect(details[:allowed])} to start standard or deep Work on this route. For this person's own pending conversational clarification, choose continue_episode with same_work, work_class conversational and repository null. Use quick_reply for a separate short answer. Ask for a repository only when the Work needs that choice and the conversation cannot identify one."
  end

  defp violation({:admission_rejected, :not_conversational_clarification}) do
    "A conversational continuation is only for this person's pending routing clarification. Use reply for an already-started conversation or quick_reply for a separate short answer."
  end

  defp violation({:admission_rejected, :repository_not_allowed, details}) do
    offered = Enum.take(details[:allowed], 3)

    "repository #{inspect(details[:submitted])} is unavailable. Copy the exact matching reference from repository_choices. Offered choices include #{inspect(offered)}. If more than one fits and the choice matters, ask which repository to use."
  end

  defp violation({:admission_rejected, :repository_not_available}) do
    "repository is unavailable for this source: its environment offers no choice of repository. Use null."
  end

  defp violation({:invalid_decision, :repository}) do
    "repository must be null except on start_episode or when a standard or deep continuation starts Work after a routing clarification. Choose one of repository_choices there. A conversational continuation sends repository null. Already-started Work keeps its pinned repository."
  end

  defp violation({:invalid_decision, :repository_source}) do
    "repository_source must be null, or on start_episode one of the four authorized selector shapes: {\"kind\":\"default\"}, {\"kind\":\"branch\",\"name\":...}, {\"kind\":\"pull_request\",\"number\":...}, {\"kind\":\"commit\",\"sha\":<full lowercase object id>}. Other actions keep the source their work already pinned."
  end

  defp violation({:invalid_decision, :messages}) do
    "messages must be null except on quick_reply (one to three short messages) or ask (exactly one question). Each item is nonblank text of at most 1,000 characters."
  end

  defp violation({:invalid_decision, :reactions}) do
    "reactions must be one to three different emoji names on react, null or one to three different emoji names on quick_reply, and null on every other action."
  end

  defp violation({:invalid_decision, field}) do
    "Fix #{field} using the attached response schema for the selected action. Return the full routing decision with every required field."
  end

  defp violation({:invalid_candidate, :json_object}) do
    "Return exactly one JSON object matching the attached response schema."
  end

  defp violation(_reason) do
    "Ryker could not use this routing decision. Check the action against allowed_actions, copy any supplied candidate or repository references exactly, and return one JSON object matching the response schema."
  end

  # The decision is saved before the session closes, so the person waits for
  # neither the close nor its bookkeeping: validating, closing and saving took
  # 6.4 s of a 28.6 s "hi" on the live install on 2026-09-26. The saved input
  # holds no lease any more, and closing its generation's own session needs
  # none. A close that fails changes nothing: retention cleanup closes the
  # session of every decided input (`Ryker.Retention.Custody`).
  defp close_decided(session, entry, settings) do
    case close_owned_session(session, entry, settings) do
      :ok ->
        :closed

      {:error, reason} ->
        Logger.info(
          "routing session #{session["id"]} left for cleanup after its decision: " <>
            inspect(reason, limit: 5)
        )

        :pending
    end
  end

  defp close_session(session, entry, settings) do
    with :ok <- renew_lease(settings), do: close_owned_session(session, entry, settings)
  end

  defp close_owned_session(session, entry, settings) do
    with {:ok, current} <- settings.api.get_session(settings.client, session["id"]),
         {:ok, current} <-
           validate_session_state(
             current,
             settings,
             session["id"],
             ~w(open exhausted closed discarded),
             :cleanup
           ),
         :ok <- close_current_session(current, entry, settings) do
      _ = Work.Activity.close_admission(entry, session["id"])
      settle_execution_session(entry, session["id"], settings)
    end
  end

  defp close_current_session(%{"state" => state}, _entry, _settings)
       when state in ["closed", "discarded"],
       do: :ok

  defp close_current_session(%{"id" => session_id, "revision" => revision}, entry, settings)
       when is_binary(session_id) and is_integer(revision) and revision > 0 do
    case settings.api.close_session(
           settings.client,
           session_id,
           close_key(entry),
           revision
         ) do
      {:ok, %{"session" => closed}} when is_map(closed) ->
        case validate_session_state(
               closed,
               settings,
               session_id,
               ~w(closed discarded),
               :cleanup
             ) do
          {:ok, _closed} -> :ok
          {:error, reason} -> {:error, reason}
        end

      {:ok, _response} ->
        {:error, {:coop_protocol_error, :close_session_response}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp close_current_session(_session, _entry, _settings),
    do: {:error, {:coop_protocol_error, :session_state}}

  defp settings(options) when is_list(options) do
    allowed = [
      :api,
      :bind_execution_session,
      :candidate_limit,
      :claim_ready_session,
      :client,
      :continuation_window,
      :history_window,
      :lease_ref,
      :maximum_elapsed_ms,
      :max_polls,
      :monotonic_ms,
      :now,
      :policy,
      :policy_digest,
      :poll_interval_ms,
      :prepare_execution_session,
      :renew_lease,
      :settle_execution_session,
      :source_reader,
      :sleep
    ]

    if Keyword.keyword?(options) and Enum.all?(Keyword.keys(options), &(&1 in allowed)) do
      validate_settings(%{
        source_reader: Keyword.get(options, :source_reader),
        api: Keyword.fetch!(options, :api),
        bind_execution_session:
          Keyword.get(options, :bind_execution_session, &FleetSession.bind/2),
        candidate_limit: Keyword.get(options, :candidate_limit, 20),
        claim_ready_session:
          Keyword.get(options, :claim_ready_session, fn _entry, _policy -> :none end),
        client: Keyword.fetch!(options, :client),
        continuation_window: Keyword.get(options, :continuation_window, 30 * 60),
        history_window: Keyword.get(options, :history_window, 30 * 24 * 60 * 60),
        lease_ref: Keyword.fetch!(options, :lease_ref),
        maximum_elapsed_ms: Keyword.get(options, :maximum_elapsed_ms, 30_000),
        max_polls: Keyword.get(options, :max_polls, 600),
        monotonic_ms:
          Keyword.get(options, :monotonic_ms, fn -> System.monotonic_time(:millisecond) end),
        now: Keyword.get(options, :now, &DateTime.utc_now/0),
        policy: Keyword.fetch!(options, :policy),
        policy_digest: Keyword.fetch!(options, :policy_digest),
        poll_interval_ms: Keyword.get(options, :poll_interval_ms, 250),
        prepare_execution_session:
          Keyword.get(options, :prepare_execution_session, &FleetSession.ensure/2),
        renew_lease: Keyword.fetch!(options, :renew_lease),
        settle_execution_session:
          Keyword.get(options, :settle_execution_session, &FleetSession.settle/2),
        sleep: Keyword.get(options, :sleep, &Process.sleep/1)
      })
    else
      {:error, {:invalid_admission_executor, :options}}
    end
  rescue
    KeyError -> {:error, {:invalid_admission_executor, :options}}
  end

  defp settings(_options), do: {:error, {:invalid_admission_executor, :options}}

  defp validate_settings(settings) do
    with :ok <- executor_value(is_atom(settings.api) and not is_nil(settings.api), :api),
         :ok <-
           executor_value(
             is_function(settings.bind_execution_session, 2),
             :bind_execution_session
           ),
         :ok <-
           executor_value(is_function(settings.claim_ready_session, 2), :claim_ready_session),
         :ok <- executor_value(is_function(settings.now, 0), :now),
         :ok <- executor_value(is_function(settings.renew_lease, 0), :renew_lease),
         :ok <- executor_value(is_function(settings.sleep, 1), :sleep),
         :ok <- executor_value(Reference.valid?(settings.policy), :policy),
         :ok <- executor_value(Crypto.sha256_hex?(settings.policy_digest), :policy_digest),
         :ok <-
           executor_value(
             is_function(settings.prepare_execution_session, 2),
             :prepare_execution_session
           ),
         :ok <- executor_value(Reference.valid?(settings.lease_ref), :lease_ref),
         :ok <- executor_value(positive?(settings.candidate_limit), :candidate_limit),
         :ok <- executor_value(positive?(settings.continuation_window), :continuation_window),
         :ok <- valid_history_window(settings),
         :ok <- executor_value(positive?(settings.maximum_elapsed_ms), :maximum_elapsed_ms),
         :ok <- executor_value(positive?(settings.max_polls), :max_polls),
         :ok <- executor_value(is_function(settings.monotonic_ms, 0), :monotonic_ms),
         :ok <-
           executor_value(
             is_function(settings.settle_execution_session, 2),
             :settle_execution_session
           ),
         :ok <- valid_poll_interval(settings.poll_interval_ms) do
      {:ok, settings}
    end
  end

  defp valid_history_window(settings) do
    executor_value(
      positive?(settings.history_window) and
        settings.history_window >= settings.continuation_window,
      :history_window
    )
  end

  defp valid_poll_interval(value) do
    executor_value(is_integer(value) and value >= 0, :poll_interval_ms)
  end

  defp start_deadline(settings) do
    case settings.monotonic_ms.() do
      now when is_integer(now) ->
        {:ok, Map.put(settings, :deadline_ms, now + settings.maximum_elapsed_ms)}

      _invalid ->
        {:error, {:invalid_admission_executor, :monotonic_ms}}
    end
  end

  defp poll_wait(settings, phase) do
    remaining = settings.deadline_ms - settings.monotonic_ms.()

    if remaining <= 0 do
      {:error, {:coop_timeout, phase}}
    else
      settings.sleep.(min(settings.poll_interval_ms, remaining))

      if settings.monotonic_ms.() >= settings.deadline_ms,
        do: {:error, {:coop_timeout, phase}},
        else: :ok
    end
  end

  defp executor_value(true, _field), do: :ok
  defp executor_value(false, field), do: {:error, {:invalid_admission_executor, field}}

  defp create_key(entry) do
    "ryker:admission:create:#{entry.id}:g#{entry.execution_generation}"
  end

  defp session_external_ref(entry),
    do: "ryker-admission:#{entry.id}:g#{entry.execution_generation}"

  defp validate_session(session, settings, expected_id \\ nil)

  defp validate_session(session, settings, expected_id),
    do: validate_session_state(session, settings, expected_id, ["open"])

  defp validate_session_state(session, settings, expected_id, allowed_states, purpose \\ :execute)

  defp validate_session_state(
         %{
           "id" => id,
           "state" => state
         } = session,
         settings,
         expected_id,
         allowed_states,
         purpose
       ) do
    cond do
      not Reference.valid?(id) or (expected_id != nil and id != expected_id) ->
        {:error, {:coop_protocol_error, :session_identity}}

      state not in allowed_states ->
        {:error, {:coop_protocol_error, :session_state}}

      not exact_job_receipt?(session, settings, purpose) ->
        {:error, {:coop_protocol_error, :session_authority}}

      true ->
        {:ok, session}
    end
  end

  defp validate_session_state(_session, _settings, _expected_id, _allowed_states, _purpose),
    do: {:error, {:coop_protocol_error, :session_resource}}

  defp exact_job_receipt?(remote, settings, purpose) do
    case Repo.fetch(Work.Session.Query.by_external_ref(settings.session_external_ref)) do
      {:ok, %Work.Session{policy: policy, policy_digest: digest} = saved_session}
      when policy == settings.policy and digest == settings.policy_digest ->
        if purpose == :cleanup,
          do: CoopFleet.JobAuthority.exact_cleanup_receipt(saved_session, remote) == :ok,
          else: CoopFleet.JobAuthority.exact_receipt(saved_session, remote) == :ok

      _missing ->
        false
    end
  end

  defp validate_turn(turn, expected_session_id, expected_turn_id \\ nil)

  defp validate_turn(
         %{"id" => id, "session_id" => session_id} = turn,
         expected_session_id,
         expected_turn_id
       ) do
    cond do
      not Reference.valid?(id) ->
        {:error, {:coop_protocol_error, :turn_identity}}

      session_id != expected_session_id ->
        {:error, {:coop_protocol_error, :turn_session_identity}}

      expected_turn_id != nil and id != expected_turn_id ->
        {:error, {:coop_protocol_error, :turn_identity}}

      true ->
        {:ok, turn}
    end
  end

  defp validate_turn(_turn, _expected_session_id, _expected_turn_id),
    do: {:error, {:coop_protocol_error, :turn_resource}}

  defp turn_key(entry) do
    "ryker:admission:turn:#{entry.id}:g#{entry.execution_generation}:#{entry.admission_context_fingerprint}"
  end

  defp validation_key(entry, candidate_attempt, candidate_sha256, verdict) do
    "ryker:admission:validate:#{entry.id}:g#{entry.execution_generation}:a#{candidate_attempt}:v#{entry.validation_generation}:#{candidate_sha256}:#{verdict}"
  end

  defp exact_validation_attempt(%{"validation_attempt" => attempt}, attempt), do: :ok

  defp exact_validation_attempt(_completed, _expected),
    do: {:error, {:coop_protocol_error, :validation_attempt}}

  defp close_key(entry),
    do: "ryker:admission:close:#{entry.id}:g#{entry.execution_generation}"

  defp decision_ref(turn, sha256), do: "coop-admission:#{turn["id"]}:#{sha256}"

  defp validation_error({:error, {:coop_error, 503, "session_cleanup_error", _detail} = reason}),
    do: {:error, {:admission_validation_generation_spent, reason}}

  defp validation_error({:error, {:coop_error, 409, "operation_uncertain", _detail} = reason}),
    do: {:error, {:admission_execution_blocked, reason}}

  defp validation_error(error), do: error

  defp generation_spent(reason), do: {:error, {:admission_generation_spent, reason}}

  defp renew_lease(settings) do
    case settings.renew_lease.() do
      :ok -> :ok
      {:error, reason} -> {:error, reason}
      _other -> {:error, {:admission_execution_failed, :lease_renewal}}
    end
  end

  defp close_then(
         session,
         entry,
         settings,
         {:error, {:admission_generation_spent, reason}}
       ) do
    # A terminal turn has consumed this immutable execution generation whether
    # or not cleanup of its already-broken remote session succeeds. Preserve
    # that primary result so the dispatcher advances the generation; otherwise
    # retries and an operator rearm reconcile the same terminal turn forever.
    _ = close_session(session, entry, settings)
    {:error, {:admission_generation_spent, reason}}
  end

  defp block_after_close(session, entry, settings, reason) do
    case close_session(session, entry, settings) do
      :ok ->
        {:error, {:admission_execution_blocked, reason}}

      {:error, cleanup_error} ->
        {:error,
         {:admission_execution_blocked, {reason, {:session_cleanup_failed, cleanup_error}}}}
    end
  end

  defp positive?(value), do: is_integer(value) and value > 0

  defp claim_ready_session(entry, settings) do
    case settings.claim_ready_session.(entry, %{
           digest: settings.policy_digest,
           name: settings.policy
         }) do
      {:ok, %{coop_session_id: id, external_ref: ref} = ready, origin}
      when is_binary(id) and is_binary(ref) and origin in [:claimed, :resumed] ->
        {:ok, ready, origin}

      :none ->
        :none

      {:error, reason} ->
        {:error, reason}

      _other ->
        {:error, {:admission_execution_failed, :claim_ready_session}}
    end
  end

  defp prepare_execution_session(entry, settings) do
    settings.prepare_execution_session.(entry, %{
      digest: settings.policy_digest,
      name: settings.policy
    })
    |> callback_result(:prepare_execution_session)
  end

  defp bind_execution_session(entry, %{"id" => session_id}, settings) do
    settings.bind_execution_session.(entry, session_id)
    |> callback_result(:bind_execution_session)
  end

  defp bind_execution_session(_entry, _session, _settings),
    do: {:error, {:coop_protocol_error, :session_identity}}

  defp settle_execution_session(entry, session_id, settings) do
    settings.settle_execution_session.(entry, session_id)
    |> callback_result(:settle_execution_session)
  end

  defp callback_result(:ok, _operation), do: :ok
  defp callback_result({:ok, _value}, _operation), do: :ok
  defp callback_result({:error, reason}, _operation), do: {:error, reason}

  defp callback_result(_other, operation),
    do: {:error, {:admission_execution_failed, operation}}
end
