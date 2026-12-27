defmodule Ryker.GitHub.Router do
  @moduledoc """
  Minimal asynchronous GitHub App webhook ingress.

  A `202` response means the exact normalized event is durably queued. GitHub
  authentication and trusted binding checks happen before arbitrary payload
  content can reach the generic admission queue.
  """
  @behaviour Plug
  alias Ryker.Behaviors
  alias Ryker.Crypto
  alias Ryker.GitHub
  alias Ryker.GitHub.{Access, Auth, Binding, Confirmations, Engagement, Events, Labels}
  alias Ryker.GitHub.ReviewFollowup
  alias Ryker.GitHubActions
  alias Ryker.HTTPConnection
  alias Ryker.Ingress
  alias Ryker.Publication
  alias Ryker.Secret

  @lifecycle_events ~w(check_run check_suite pull_request status workflow_job workflow_run)
  @access_events ~w(installation installation_repositories repository)
  @conversation_events ~w(issue_comment pull_request_review pull_request_review_comment)

  @impl Plug
  def init(options) do
    bindings = Keyword.fetch!(options, :bindings)
    bot_login = Keyword.get(options, :bot_login)

    repository_access =
      Keyword.get(options, :repository_access, &unconfigured_repository_access/2)

    review_reply = Keyword.get(options, :review_reply, &unconfigured_review_reply/2)

    unless is_function(review_reply, 2),
      do: raise(ArgumentError, "GitHub review reply checker is invalid")

    secret = Keyword.fetch!(options, :secret)

    validate_options!(bindings, bot_login, repository_access, secret)

    binding_index = binding_index!(bindings)

    request_feedback = Keyword.get(options, :request_feedback, &unconfigured_request_feedback/3)

    unless is_function(request_feedback, 3),
      do: raise(ArgumentError, "GitHub request feedback is invalid")

    confirmations = confirmations(options)

    %{
      binding_index: binding_index,
      bindings: bindings,
      bot_login: bot_login,
      confirmations: confirmations,
      max_body_bytes:
        bindings
        |> Map.values()
        |> Enum.map(& &1.max_body_bytes)
        |> Enum.max(fn -> Binding.default_max_body_bytes() end),
      repository_access: repository_access,
      request_feedback: request_feedback,
      push_offer_reply: Keyword.get(options, :push_offer_reply, fn _, _ -> :none end),
      review_reply: review_reply,
      review_verdict: Keyword.get(options, :review_verdict, fn _, _, _ -> :not_found end),
      outstanding_review: Keyword.get(options, :outstanding_review, fn _, _, _ -> {:ok, nil} end),
      secret: secret
    }
  end

  defp validate_options!(bindings, bot_login, repository_access, secret) do
    # No binding is a verified App with no repository added yet: it still
    # answers GitHub's ping and installation events.
    unless is_map(bindings) and Enum.all?(bindings, &valid_binding_entry?/1),
      do: raise(ArgumentError, "GitHub bindings must map names to matching bindings")

    unless GitHub.webhook_secret?(secret),
      do: raise(ArgumentError, "GitHub webhook secret must be sealed and hold 32 to 1024 bytes")

    unless is_function(repository_access, 2),
      do: raise(ArgumentError, "GitHub repository access checker is invalid")

    unless GitHub.login?(bot_login), do: raise(ArgumentError, "GitHub bot login is invalid")
  end

  defp confirmations(options) do
    case Keyword.get(options, :confirmations) do
      nil -> nil
      configured -> Confirmations.options!(configured)
    end
  end

  @impl Plug
  def call(conn, options),
    do: conn |> HTTPConnection.close_after_refusal() |> route(options)

  defp route(%Plug.Conn{method: "POST", path_info: ["v1", "github"]} = conn, options),
    do: admit(conn, options)

  defp route(conn, _options),
    do: Ingress.InboundHTTP.respond(conn, 404, %{"error" => "not_found"})

  defp admit(conn, options) do
    with :ok <- Ingress.InboundHTTP.json_content_type(conn),
         {:ok, body, conn} <- Ingress.InboundHTTP.read_bounded_body(conn, options.max_body_bytes),
         :ok <- Auth.authorize(conn, Secret.reveal(options.secret), body),
         {:ok, delivery_ref} <-
           Ingress.InboundHTTP.required_header(conn, "x-github-delivery", :delivery_ref),
         {:ok, event_name} <-
           Ingress.InboundHTTP.required_header(conn, "x-github-event", :event_name),
         {:ok, payload} <- Ingress.InboundHTTP.decode_json(body, :object) do
      route_event(conn, options, body, delivery_ref, event_name, payload)
    else
      {:error, :unsupported_media_type} ->
        Ingress.InboundHTTP.respond(conn, 415, %{"error" => "unsupported_media_type"})

      {:error, :too_large} ->
        Ingress.InboundHTTP.respond(conn, 413, %{"error" => "payload_too_large"})

      {:error, :unauthorized} ->
        Ingress.InboundHTTP.respond(conn, 401, %{"error" => "unauthorized"})

      {:error, field} when field in [:delivery_ref, :event_name] ->
        Ingress.InboundHTTP.respond(conn, 400, %{"error" => "invalid_metadata"})

      {:error, :json} ->
        Ingress.InboundHTTP.respond(conn, 400, %{"error" => "invalid_json"})

      {:error, :body} ->
        Ingress.InboundHTTP.respond(conn, 503, %{"error" => "temporarily_unavailable"})
    end
  end

  defp route_event(conn, _options, _body, _delivery_ref, "ping", _payload),
    do: Ingress.InboundHTTP.respond(conn, 200, %{"status" => "ignored"})

  defp route_event(conn, options, body, delivery_ref, event_name, payload)
       when event_name in @access_events do
    bindings = Access.affected(event_name, payload, options.bindings)
    event_ref = authenticated_event_ref(body)

    receipts =
      Enum.map(bindings, &Events.record(&1, delivery_ref, event_ref, event_name, payload))

    case access_step(receipts, bindings, event_name, payload) do
      :conflict ->
        Ingress.InboundHTTP.respond(conn, 409, %{"error" => "event_conflict"})

      :unavailable ->
        Ingress.InboundHTTP.respond(conn, 503, %{"error" => "temporarily_unavailable"})

      :ignored ->
        Ingress.InboundHTTP.respond(conn, 200, %{"status" => "ignored"})

      :duplicate ->
        Ingress.InboundHTTP.respond(conn, 202, %{"status" => "duplicate"})

      :apply ->
        apply_access(conn, receipts, event_name, payload, options)
    end
  end

  defp route_event(conn, options, body, delivery_ref, event_name, payload) do
    with {:ok, binding} <- binding_for_payload(options.binding_index, payload),
         true <- byte_size(body) <= binding.max_body_bytes do
      event_ref = authenticated_event_ref(body)

      case Events.record(binding, delivery_ref, event_ref, event_name, payload) do
        {:ok, :duplicate} ->
          Ingress.InboundHTTP.respond(conn, 202, %{"status" => "duplicate"})

        {:ok, receipt} ->
          # The poller re-encodes the payload. Its receipt owns the original
          # input identity even if the listener died after recording that input.
          response =
            admit_event(
              conn,
              binding,
              delivery_ref,
              receipt.event_ref,
              event_name,
              payload,
              Map.put(options, :receipt, receipt)
            )

          _ = Events.complete(receipt, disposition(response), response_reason(response))
          response

        {:error, :github_event_conflict} ->
          Ingress.InboundHTTP.respond(conn, 409, %{"error" => "event_conflict"})

        {:error, _reason} ->
          Ingress.InboundHTTP.respond(conn, 503, %{"error" => "temporarily_unavailable"})
      end
    else
      false -> Ingress.InboundHTTP.respond(conn, 413, %{"error" => "payload_too_large"})
      {:error, :binding} -> Ingress.InboundHTTP.respond(conn, 400, %{"error" => "invalid_event"})
    end
  end

  # What an access event's receipts and bindings call for. A repository the
  # App was just given has no binding yet, so an event that adds one goes on
  # to Access, which checks the installation trust list before importing.
  defp access_step(receipts, bindings, event_name, payload) do
    cond do
      Enum.any?(receipts, &(&1 == {:error, :github_event_conflict})) -> :conflict
      Enum.any?(receipts, &match?({:error, _}, &1)) -> :unavailable
      bindings == [] and not Access.adds_repositories?(event_name, payload) -> :ignored
      receipts != [] and Enum.all?(receipts, &(&1 == {:ok, :duplicate})) -> :duplicate
      true -> :apply
    end
  end

  defp apply_access(conn, receipts, event_name, payload, options) do
    case Access.apply(event_name, payload, options.bindings) do
      {:ok, changed} ->
        complete_receipts(receipts, "metadata", "access_updated")

        Ingress.InboundHTTP.respond(conn, 202, %{
          "repositories" => length(changed),
          "status" => "updated"
        })

      {:error, _reason} ->
        complete_receipts(receipts, "failed", "settings_update_failed")
        Ingress.InboundHTTP.respond(conn, 503, %{"error" => "temporarily_unavailable"})
    end
  end

  defp complete_receipts(receipts, disposition, reason) do
    Enum.each(receipts, fn
      {:ok, receipt} -> Events.complete(receipt, disposition, reason)
      _duplicate -> :ok
    end)
  end

  # Status projection and request-label cleanup must not wake an active PR.
  defp admit_event(
         conn,
         binding,
         delivery_ref,
         event_ref,
         "pull_request",
         %{
           "action" => action,
           "label" => %{"name" => label}
         } = payload,
         options
       )
       when action in ["labeled", "unlabeled"] and label in ["ryker:review", "ryker:working"] do
    case Binding.authorize_payload(binding, payload) do
      :ok ->
        if Labels.review_request?("pull_request", payload) do
          admit_generic_event(
            conn,
            binding,
            delivery_ref,
            event_ref,
            "pull_request",
            payload,
            options
          )
        else
          Ingress.InboundHTTP.respond(conn, 200, %{"status" => "ignored"})
        end

      {:error, _reason} ->
        Ingress.InboundHTTP.respond(conn, 400, %{"error" => "invalid_event"})
    end
  end

  defp admit_event(conn, binding, delivery_ref, event_ref, event_name, payload, options)
       when event_name in @lifecycle_events do
    with :ok <- Binding.authorize_payload(binding, payload),
         :ok <- GitHub.CIRepairSignals.observe(binding, event_name, payload),
         false <- GitHub.Input.review_requested?(event_name, payload, binding),
         {:ok, outcome} <-
           Publication.Followups.nudge_github_event(
             binding.repository_full_name,
             event_name,
             event_ref,
             payload
           ) do
      route_lifecycle_outcome(
        conn,
        binding,
        delivery_ref,
        event_ref,
        event_name,
        payload,
        options,
        outcome
      )
    else
      # An explicit ask must reach fresh sender authorization and admission,
      # even when this PR already has a publication lifecycle to watch.
      true ->
        admit_generic_event(
          conn,
          binding,
          delivery_ref,
          event_ref,
          event_name,
          payload,
          options
        )

      {:error, {:invalid_github_input, field}} ->
        refused(conn, field)

      {:error, _reason} ->
        Ingress.InboundHTTP.respond(conn, 503, %{"error" => "temporarily_unavailable"})
    end
  end

  defp admit_event(conn, binding, delivery_ref, event_ref, event_name, payload, options) do
    admit_generic_event(
      conn,
      binding,
      delivery_ref,
      event_ref,
      event_name,
      payload,
      options
    )
  end

  defp route_lifecycle_outcome(
         conn,
         binding,
         delivery_ref,
         event_ref,
         event_name,
         payload,
         options,
         :ignored
       ) do
    admit_generic_event(
      conn,
      binding,
      delivery_ref,
      event_ref,
      event_name,
      payload,
      options
    )
  end

  defp route_lifecycle_outcome(
         conn,
         _binding,
         _delivery_ref,
         _event_ref,
         _event_name,
         _payload,
         _confirmations,
         outcome
       ),
       do: Ingress.InboundHTTP.respond(conn, 202, %{"status" => Atom.to_string(outcome)})

  defp admit_generic_event(
         conn,
         binding,
         delivery_ref,
         event_ref,
         event_name,
         payload,
         options
       ) do
    event = %{
      delivery_ref: delivery_ref,
      event_name: event_name,
      event_ref: event_ref,
      payload: payload
    }

    with :ok <- Binding.authorize_payload(binding, payload),
         :ok <- GitHub.IssueIndex.signal(binding, event_name, payload, options.repository_access),
         :ok <- GitHubActions.offer_issue_actions(binding, event_name, payload),
         :ok <- authorize_repository_actor(event_name, binding, payload, options),
         {:ok, input} <- Ingress.Adapters.normalize("github", event, binding) do
      confirm_or_record(conn, input, binding, options)
    else
      {:error, :actor_not_authorized} ->
        case Ingress.Adapters.normalize("github", event, binding) do
          {:ok, input} -> denied_request(conn, binding, input, options)
          {:error, _reason} -> Ingress.InboundHTTP.respond(conn, 200, %{"status" => "ignored"})
        end

      {:error, {:invalid_github_input, field}} ->
        refused(conn, field)

      {:error, {:invalid_input, field}} ->
        refused(conn, field)

      {:error, {:invalid_input, field, _reason}} ->
        refused(conn, field)

      {:error, {:github_input_ignored, _reason}} ->
        Ingress.InboundHTTP.respond(conn, 200, %{"status" => "ignored"})

      {:error, {:input_conflict, _details}} ->
        Ingress.InboundHTTP.respond(conn, 409, %{"error" => "event_conflict"})

      {:error, _reason} ->
        Ingress.InboundHTTP.respond(conn, 503, %{"error" => "temporarily_unavailable"})
    end
  end

  defp authorize_repository_actor(event_name, binding, payload, options)
       when event_name in @conversation_events,
       do: options.repository_access.(binding, payload)

  defp authorize_repository_actor(_event_name, _binding, _payload, _options), do: :ok

  # Someone asking needs write access to the repository, whatever carried the
  # ask. Comments and reviews were checked on arrival; an issue or a pull
  # request is checked here, including edits and standing rules triggered by
  # human activity. CI and publication signals have their own admission paths.
  defp authorize_engagement(
         reason,
         %{actor: %{kind: kind}, content: %{"event_name" => event_name, "payload" => payload}},
         binding,
         options
       )
       when (reason in [:mention, :continuation, :review_request] or
               (reason in [:revision, :standing_rule] and
                  (kind == :user or event_name in ["issues", "pull_request"]))) and
              event_name not in @conversation_events,
       do: options.repository_access.(binding, payload)

  defp authorize_engagement(_reason, _input, _binding, _options), do: :ok

  defp offer_reply_or_record(conn, input, binding, options) do
    case options.push_offer_reply.(input, binding) do
      {:ok, enriched} ->
        record_engaged(conn, enriched, binding, options, {:yes, :push_offer_reply})

      :none ->
        observe_and_record(conn, input, binding, options)

      {:error, reason} ->
        route_record_error(conn, reason)
    end
  end

  defp observe_and_record(conn, input, binding, options) do
    case Publication.Followups.observe_github_feedback(input) do
      {:ok, subscription} -> record_or_subscribe(conn, input, binding, subscription, options)
      {:error, reason} -> route_record_error(conn, reason)
    end
  end

  defp confirm_or_record(conn, input, binding, options) do
    case Confirmations.apply(input, options.confirmations) do
      {:ok, :not_confirmation} ->
        offer_reply_or_record(conn, input, binding, options)

      {:ok, %{"status" => status} = confirmation} ->
        result = options.request_feedback.(binding, input, {:confirmation, status})
        feedback_response(conn, result, %{"confirmation" => confirmation, "status" => status})

      {:error, _reason} ->
        Ingress.InboundHTTP.respond(conn, 503, %{"error" => "temporarily_unavailable"})
    end
  end

  defp record_or_subscribe(conn, input, binding, :unmatched, options) do
    notice = GitHub.Input.timeline_notice(input.content)

    if notice && not Behaviors.standing_match?(input) do
      case Events.record_timeline_notice(input, notice) do
        {:ok, _receipt} ->
          Ingress.InboundHTTP.respond(conn, 200, %{
            "status" => "recorded",
            "reason" => "pull_request_update"
          })

        {:error, reason} ->
          route_record_error(conn, reason)
      end
    else
      record_engagement(conn, input, binding, options)
    end
  end

  defp record_or_subscribe(conn, _input, _binding, %{event: event, status: status}, _options) do
    Ingress.InboundHTTP.respond(conn, 202, %{
      "publication_event_ref" => event.ref,
      "status" => Atom.to_string(status)
    })
  end

  defp record_engagement(conn, input, binding, options) do
    case GitHub.ReviewFollowup.request(input, binding, options.outstanding_review) do
      {:ok, review} ->
        record_engaged(conn, review, binding, options, {:yes, :review_request})

      :none ->
        engagement = Engagement.reason(input, binding, options.bot_login, options.review_reply)
        record_review_reply(conn, input, binding, options, engagement)

      {:error, reason} ->
        route_record_error(conn, reason)
    end
  end

  # A reply to the reviewer's own request cannot accept a finding from Ryker.
  defp record_review_reply(conn, input, binding, options, {:same_reviewer, parent}) do
    enriched = Ingress.Input.with_review_parent(input, parent)
    record_engaged(conn, enriched, binding, options, {:yes, :reply})
  end

  defp record_review_reply(conn, input, binding, options, {:yes, :reply} = engagement) do
    case ReviewFollowup.reply_request(input, binding, options) do
      :covered ->
        Ingress.InboundHTTP.respond(conn, 200, %{
          "status" => "ignored",
          "reason" => "covered_by_review"
        })

      {:ok, review} ->
        record_engaged(conn, review, binding, options, {:yes, :review_request})

      :none ->
        record_engaged(conn, input, binding, options, engagement)

      {:error, reason} ->
        route_record_error(conn, reason)
    end
  end

  defp record_review_reply(conn, input, binding, options, engagement),
    do: record_engaged(conn, input, binding, options, engagement)

  defp record_engaged(conn, input, binding, options, engagement) do
    with {:yes, reason} <- engagement,
         :ok <- authorize_engagement(reason, input, binding, options) do
      {review_input, coalesced?} = ReviewFollowup.coalesce(input, reason)

      record_request(conn, binding, review_input, options,
        one_input_per_revision: coalesced?,
        engagement_receipt: %{"reason" => Atom.to_string(reason)},
        revision_ties: :receipt_order,
        work_profile: Engagement.work_profile(reason, input, binding, options.bot_login)
      )
    else
      :metadata ->
        Ingress.InboundHTTP.respond(conn, 200, %{
          "status" => "ignored",
          "reason" => "no_request_or_rule"
        })

      {:error, :actor_not_authorized} ->
        denied_request(conn, binding, input, options)

      {:error, _reason} ->
        Ingress.InboundHTTP.respond(conn, 503, %{"error" => "temporarily_unavailable"})
    end
  end

  defp record_request(conn, binding, input, options, settings) do
    label? = Labels.review_request?(input.content["event_name"], input.content["payload"])
    revision? = Keyword.fetch!(settings, :one_input_per_revision)

    case input.content["payload"]["pull_request"] do
      %{"number" => number, "head" => %{"sha" => head}}
      when label? and revision? ->
        record_review_label(conn, binding, input, options, settings, number, head)

      _other ->
        respond_to_record(conn, binding, input, options, Ingress.Inbox.record(input, settings))
    end
  end

  defp record_review_label(conn, binding, input, options, settings, number, head) do
    case options.review_verdict.(binding, number, head) do
      {:ok, %{"commit_id" => ^head}} ->
        feedback = consume_review_label(binding, input, options)
        feedback_response(conn, feedback, %{"status" => "already_reviewed"})

      :not_found ->
        respond_to_record(
          conn,
          binding,
          input,
          options,
          ReviewFollowup.record_label(input, settings, options.receipt)
        )

      :stale_head ->
        feedback = options.request_feedback.(binding, input, {:review_stale, head})
        feedback_response(conn, feedback, %{"status" => "stale_head"})

      :closed ->
        Ingress.InboundHTTP.respond(conn, 200, %{"status" => "ignored", "reason" => "pull_closed"})

      {:error, reason} ->
        route_record_error(conn, reason)
    end
  end

  defp respond_to_record(conn, binding, input, options, {:ok, %{status: :rearmed} = receipt}) do
    feedback = consume_review_label(binding, input, options)

    response = %{
      "input_ref" => Ingress.Inbox.ref(receipt.entry),
      "status" => "rearmed",
      "reason" => "review_rearmed"
    }

    # The retry is already committed. A failed label update must not make GitHub retry the work.
    response =
      if feedback == :ok, do: response, else: Map.put(response, "feedback", "label_update_failed")

    Ingress.InboundHTTP.respond(conn, 202, response)
  end

  defp respond_to_record(conn, binding, input, options, {:ok, receipt}) do
    feedback = consume_review_label(binding, input, options)

    feedback_response(conn, feedback, %{
      "input_ref" => Ingress.Inbox.ref(receipt.entry),
      "status" => Atom.to_string(receipt.status)
    })
  end

  defp respond_to_record(conn, _binding, _input, _options, {:error, reason}),
    do: route_record_error(conn, reason)

  # The working label and the native review already show progress and the outcome.
  defp consume_review_label(binding, input, options) do
    if Labels.review_request?(input.content["event_name"], input.content["payload"]),
      do: options.request_feedback.(binding, input, :review_requested),
      else: :ok
  end

  defp denied_request(conn, binding, input, options) do
    :ok = Ingress.Inbox.withdraw_github_request(input)
    role = Confirmations.required_repository_role(input.content["payload"])

    result =
      with true <- Engagement.explicit_request?(input, binding, options.bot_login),
           {:ok, :send} <- Events.reserve_denial(binding, input) do
        rejection =
          if GitHub.ReviewResolutions.acceptance_reply?(input.content["payload"]),
            do: :review_acceptance,
            else: role

        options.request_feedback.(binding, input, {:denied, rejection})
      else
        false -> :ok
        {:ok, :skip} -> :ok
        {:error, reason} -> {:error, reason}
      end

    case result do
      :ok ->
        Ingress.InboundHTTP.respond(conn, 200, %{
          "reason" => "repository_#{role}_access_required",
          "status" => "ignored"
        })

      {:error, _reason} ->
        unavailable_feedback(conn)
    end
  end

  defp feedback_response(conn, :ok, response),
    do: Ingress.InboundHTTP.respond(conn, 202, response)

  defp feedback_response(conn, {:error, _reason}, _response), do: unavailable_feedback(conn)

  defp unavailable_feedback(conn),
    do: Ingress.InboundHTTP.respond(conn, 503, %{"error" => "temporarily_unavailable"})

  defp unconfigured_request_feedback(_binding, _input, _outcome),
    do: {:error, :github_request_feedback_not_configured}

  defp route_record_error(conn, {:invalid_input, field}), do: refused(conn, field)
  defp route_record_error(conn, {:invalid_input, field, _reason}), do: refused(conn, field)

  defp route_record_error(conn, {:input_conflict, _details}),
    do: Ingress.InboundHTTP.respond(conn, 409, %{"error" => "event_conflict"})

  defp route_record_error(conn, _reason),
    do: Ingress.InboundHTTP.respond(conn, 503, %{"error" => "temporarily_unavailable"})

  defp valid_binding_entry?({name, %Binding{name: name}}) when is_binary(name), do: true
  defp valid_binding_entry?(_entry), do: false

  defp binding_index!(bindings) do
    Enum.reduce(bindings, %{}, fn {_name, binding}, index ->
      key = {binding.installation_id, binding.repository_id}

      case Map.fetch(index, key) do
        :error -> Map.put(index, key, binding)
        {:ok, _duplicate} -> raise ArgumentError, "GitHub bindings must have unique identities"
      end
    end)
  end

  defp binding_for_payload(index, %{
         "installation" => %{"id" => installation_id},
         "repository" => %{"id" => repository_id}
       })
       when is_integer(installation_id) and is_integer(repository_id) do
    case Map.fetch(index, {installation_id, repository_id}) do
      {:ok, binding} -> {:ok, binding}
      :error -> {:error, :binding}
    end
  end

  defp binding_for_payload(_index, _payload), do: {:error, :binding}

  defp authenticated_event_ref(body) do
    digest = Crypto.sha256_hex(body)
    "github-body:#{digest}"
  end

  defp disposition(%Plug.Conn{status: 200}), do: "metadata"
  defp disposition(%Plug.Conn{status: 202}), do: "routed"
  defp disposition(%Plug.Conn{}), do: "failed"

  # From the document sent, never the sent body: under Bandit, which serves
  # GitHub's real deliveries, a sent response keeps no body.
  defp response_reason(conn) do
    case Ingress.InboundHTTP.response(conn) do
      %{"reason" => reason} when is_binary(reason) -> reason
      %{"error" => reason} when is_binary(reason) -> reason
      _other -> nil
    end
  end

  # The check that refused a delivery, so its record and GitHub's delivery log
  # say why. Two pushes refused on the tenant install (2026-10-13) said only
  # "invalid_event".
  defp refused(conn, field) do
    reason = if is_atom(field) or is_binary(field), do: to_string(field), else: "input"
    Ingress.InboundHTTP.respond(conn, 400, %{"error" => "invalid_event", "reason" => reason})
  end

  defp unconfigured_repository_access(_binding, _payload),
    do: {:error, {:github_repository_access_unavailable, :not_configured}}

  defp unconfigured_review_reply(_binding, _payload),
    do: {:error, {:github_review_reply_unavailable, :not_configured}}
end
