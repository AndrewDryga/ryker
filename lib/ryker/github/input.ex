defmodule Ryker.GitHub.Input do
  @moduledoc """
  Converts one authenticated GitHub App webhook into canonical ingress.

  The trusted binding fixes installation and repository authority. The signed
  event may select only an item and thread inside that repository.
  """
  @behaviour Ryker.Ingress.Adapter
  alias Ryker.CanonicalJSON
  alias Ryker.GitHub.{Binding, Labels, Payload}
  alias Ryker.Ingress
  alias Ryker.Maps
  alias Ryker.Reference

  @event_fields [:delivery_ref, :event_name, :event_ref, :payload]
  # The input's content holds 48 KiB; the delivery reference, up to 1 KiB, and
  # the event name take the rest.
  @payload_budget 48_000
  @reaction_names ~w(+1 -1 confused eyes heart hooray laugh rocket)
  @revision_tie_slots 1_000
  @revision_action_ranks %{message: 0, edit: 1, delete: 2}
  @actions %{
    "issue_comment" => %{"created" => :message, "deleted" => :delete, "edited" => :edit},
    "pull_request_review" => %{
      "dismissed" => :delete,
      "edited" => :edit,
      "submitted" => :message
    },
    "pull_request_review_comment" => %{
      "created" => :message,
      "deleted" => :delete,
      "edited" => :edit
    }
  }
  @repository_event_actions %{
    "check_run" => ~w(created rerequested completed requested_action),
    "check_suite" => ~w(completed requested rerequested),
    "deployment" => ~w(created),
    "deployment_status" => ~w(created),
    "pull_request_review_thread" => ~w(resolved unresolved),
    "release" => ~w(created edited deleted prereleased published released unpublished),
    "workflow_job" => ~w(queued in_progress completed waiting),
    "workflow_run" => ~w(requested in_progress completed)
  }
  @actionless_repository_events ~w(push status)
  @lifecycle_actions %{
    "issues" => %{
      "assigned" => 1,
      "closed" => 2,
      "deleted" => 2,
      "demilestoned" => 1,
      "edited" => 1,
      "labeled" => 1,
      "locked" => 1,
      "milestoned" => 1,
      "opened" => 0,
      "pinned" => 1,
      "reopened" => 1,
      "transferred" => 2,
      "typed" => 1,
      "unassigned" => 1,
      "unlabeled" => 1,
      "unlocked" => 1,
      "unpinned" => 1,
      "untyped" => 1
    },
    "pull_request" => %{
      "assigned" => 1,
      "auto_merge_disabled" => 1,
      "auto_merge_enabled" => 1,
      "closed" => 2,
      "converted_to_draft" => 1,
      "demilestoned" => 1,
      "dequeued" => 1,
      "edited" => 1,
      "enqueued" => 1,
      "labeled" => 1,
      "locked" => 1,
      "milestoned" => 1,
      "opened" => 0,
      "ready_for_review" => 1,
      "reopened" => 1,
      "review_request_removed" => 1,
      "review_requested" => 1,
      "synchronize" => 1,
      "unassigned" => 1,
      "unlabeled" => 1,
      "unlocked" => 1,
      "unmilestoned" => 1
    }
  }

  @impl Ryker.Ingress.Adapter
  def source_kind, do: "github"

  @impl Ryker.Ingress.Adapter
  def normalize(event, %Binding{} = binding) do
    with :ok <- exact_event(event),
         :ok <- valid_delivery(event.delivery_ref),
         :ok <- valid_delivery(event.event_ref),
         {:ok, event_action} <- event_kind(event.event_name, event.payload),
         :ok <- Binding.authorize_payload(binding, event.payload),
         {:ok, details} <- event_details(event.event_name, event.payload, event_action),
         {:ok, actor} <- actor(event.payload, binding),
         :ok <- says_something(event.event_name, details.item),
         {:ok, occurred_at} <- occurred_at(details.item) do
      event = review_label_event(event)
      details = review_label_details(event, details)
      build_input(event, binding, details, actor, occurred_at)
    end
  end

  def normalize(_event, _binding), do: {:error, {:invalid_github_input, :binding}}

  @doc """
  The words a person wrote in one GitHub input, as `normalize/2` keeps its
  webhook: the body of the comment, review, issue or pull request it
  carries, the first there is. Nil when it carries none, such as a review
  submitted without a word.
  """
  @spec body(term()) :: String.t() | nil
  def body(%{"request" => request}) when is_binary(request), do: request

  def body(%{"payload" => %{} = payload}) do
    # The event's own item, never the one beside it: a review submitted
    # without a word read as its pull request's description (PR #2,
    # 2026-09-28), on the Timeline and wherever else its words were read.
    case Enum.find(~w(comment review issue pull_request), &is_map(payload[&1])) do
      nil -> nil
      item -> item_body(payload[item])
    end
  end

  def body(_content), do: nil

  @doc "The open PR addressed by a human comment or new inline thread, from the signed event."
  @spec commented_pull(Ingress.Input.t()) :: map() | nil
  def commented_pull(%Ingress.Input{actor: %{kind: :user}, event_kind: kind, content: content})
      when kind in [:message, :edit, :delete] do
    case content do
      %{
        "event_name" => "issue_comment",
        "payload" => %{
          "issue" => %{"pull_request" => %{}, "state" => "open"} = pull
        }
      } ->
        pull

      %{
        "event_name" => "pull_request_review_comment",
        "payload" => %{
          "pull_request" => %{"state" => "open"} = pull,
          "comment" => comment
        }
      } ->
        if is_nil(comment["in_reply_to_id"]), do: pull

      _other ->
        nil
    end
  end

  def commented_pull(_input), do: nil

  @doc "Whether this event explicitly requests a review from the configured bot."
  @spec review_requested?(String.t(), map(), Binding.t()) :: boolean()
  def review_requested?(
        "pull_request",
        %{
          "action" => "review_requested",
          "requested_reviewer" => %{"id" => id, "type" => "Bot"}
        },
        %Binding{ryker_actor_id: id}
      ),
      do: true

  def review_requested?(event_name, payload, _binding),
    do: Labels.review_request?(event_name, payload)

  # Reports may also ask for action, even without a question mark.
  @discussion ~r/
    [?@] |
    \b(?:ryker|please|disagree|however|but|(?:can|could|would|will|should|did|do)\s+you)\b |
    (?:[.!:]\s+|\n)\s*
    (?:is|are|does|do|did|would|should|could|can|why|when|where|who|how|what|which|
    make|create|open|take|check|review|re-?review|confirm|verify|fix|explain|update|test|run|rerun|add)\b
  /iux

  @doc "A short acknowledgment or a report about the current commit in an inline reply."
  def fix_report?(%{
        "event_name" => "pull_request_review_comment",
        "payload" => %{
          "action" => "created",
          "comment" => %{"body" => body, "in_reply_to_id" => parent},
          "pull_request" => %{"state" => "open", "head" => %{"sha" => head}}
        }
      })
      when is_binary(body) and is_integer(parent) and parent > 0 do
    Ryker.GitObject.id?(head) and not Regex.match?(@discussion, body) and
      reports_fix?(String.trim(body), head)
  end

  def fix_report?(_content), do: false

  defp reports_fix?(body, head) do
    pattern = ~r/\A(?:fixed|done|addressed|resolved) in `?([0-9a-f]{7,40})`?(?:[.\s]|\z)/i

    case Regex.run(pattern, body, capture: :all_but_first) do
      [commit] ->
        String.starts_with?(head, String.downcase(commit))

      nil ->
        Regex.match?(~r/\A(?:fixed|done|addressed|resolved)[.!]?\z/i, body) or
          confirms_review?(body, head)
    end
  end

  defp confirms_review?(body, head) do
    Regex.match?(~r/\Aas (?:you|your (?:last |previous )?review) (?:confirmed|verified)\b/i, body) and
      Enum.any?(Regex.scan(~r/\b[0-9a-f]{7,40}\b/i, body), fn [commit] ->
        String.starts_with?(head, String.downcase(commit))
      end)
  end

  @doc "Whether this human-authored GitHub change can be handled without a public reply."
  def passive_review_update?(%{"request" => _}), do: false
  def passive_review_update?(%{"prior_review_id" => _}), do: false

  def passive_review_update?(%{
        "event_name" => "pull_request_review_thread",
        "payload" => %{"action" => "resolved"}
      }),
      do: true

  def passive_review_update?(content), do: fix_report?(content)

  @doc "A description update that accompanies a resolution on the same reviewed revision."
  def description_update_head(
        %{
          "event_name" => "pull_request",
          "payload" => %{
            "action" => "edited",
            "changes" => %{"body" => _} = changes,
            "pull_request" => %{"body" => body}
          }
        } = content
      )
      when is_binary(body) and map_size(changes) == 1 do
    unless Map.has_key?(content, "request") or Map.has_key?(content, "prior_review_id") or
             Regex.match?(~r/@|\?|\bplease\b/iu, body),
           do: review_head(content)
  end

  def description_update_head(_content), do: nil

  def review_head(%{
        "payload" => %{
          "repository" => %{"id" => repo},
          "pull_request" => %{"number" => number, "head" => %{"sha" => sha}}
        }
      })
      when is_integer(repo) and is_integer(number) and is_binary(sha), do: {repo, number, sha}

  def review_head(_content), do: nil

  @doc "A GitHub review decision whose contents do not ask for more work."
  def review_notice?(%{
        "event_name" => "pull_request_review",
        "payload" => %{"action" => "dismissed"}
      }),
      do: true

  def review_notice?(%{
        "event_name" => "pull_request_review",
        "payload" => %{
          "action" => "submitted",
          "review" => %{"state" => "approved"} = review
        }
      }),
      do: String.trim(item_body(review) || "") == ""

  def review_notice?(_content), do: false

  @doc "Only the facts retained on a PR timeline, excluding the review body and PR description."
  def timeline_notice(%{"event_name" => event_name, "payload" => payload} = content) do
    cond do
      review_notice?(content) or (event_name == "pull_request" and payload["action"] == "closed") ->
        notice_fields(payload, payload["pull_request"])

      event_name in ~w(check_run check_suite workflow_run) and payload["action"] == "completed" ->
        check_notice(payload, payload[event_name])

      true ->
        nil
    end
  end

  def timeline_notice(_content), do: nil

  defp check_notice(
         payload,
         %{"pull_requests" => [%{"number" => number} = pr], "conclusion" => result} = check
       )
       when is_integer(number) and is_binary(result) do
    notice_fields(payload, pr)
    |> Map.put("check", Map.take(check, ~w(name conclusion head_sha html_url)))
  end

  defp check_notice(_payload, _check), do: nil

  defp notice_fields(payload, pr) do
    %{
      "action" => payload["action"],
      "review" => Map.take(payload["review"] || %{}, ~w(id state commit_id html_url)),
      "pull_request" => Map.take(pr, ~w(number merged html_url)),
      "repository" => Map.take(payload["repository"] || %{}, ~w(full_name)),
      "sender" => Map.take(payload["sender"] || %{}, ~w(login))
    }
  end

  def notice_title(%{"check" => %{"conclusion" => "success"}}), do: "Check passed"
  def notice_title(%{"check" => %{"conclusion" => "failure"}}), do: "Check failed"
  def notice_title(%{"check" => %{}}), do: "Check completed"
  def notice_title(%{"action" => "dismissed"}), do: "Review dismissed"

  def notice_title(%{"action" => "closed", "pull_request" => %{"merged" => true}}),
    do: "Pull request merged"

  def notice_title(%{"action" => "closed"}), do: "Pull request closed"
  def notice_title(_approval), do: "Pull request approved"

  @doc "The actor, PR and revision GitHub named in a review or close notice."
  def notice_summary(%{
        "check" => %{"conclusion" => result} = check,
        "pull_request" => %{"number" => number}
      }) do
    "#{check["name"] || "GitHub checks"} reported #{result} for PR ##{number}."
  end

  def notice_summary(payload) do
    actor = get_in(payload, ["sender", "login"]) || "GitHub"
    number = get_in(payload, ["pull_request", "number"])

    verb =
      case payload do
        %{"action" => "dismissed"} -> "dismissed the review on"
        %{"action" => "closed", "pull_request" => %{"merged" => true}} -> "merged"
        %{"action" => "closed"} -> "closed"
        _review -> "approved"
      end

    commit = get_in(payload, ["review", "commit_id"])
    revision = if is_binary(commit), do: " at " <> String.slice(commit, 0, 7), else: ""
    "#{actor} #{verb} PR ##{number}#{revision}."
  end

  defp item_body(%{"body" => body}) when is_binary(body), do: body
  defp item_body(_item), do: nil

  defp build_input(event, binding, details, actor, occurred_at) do
    case Payload.fit(event.payload, @payload_budget) do
      {:ok, payload} -> input(%{event | payload: payload}, binding, details, actor, occurred_at)
      {:error, :too_large} -> {:error, {:invalid_github_input, :payload_too_large}}
    end
  end

  defp input(event, binding, details, actor, occurred_at) do
    Ingress.Input.new(%{
      actor: actor,
      content: content(event, binding),
      destination: %{
        conversation_ref: "github:#{binding.name}:repository:#{binding.repository_id}",
        thread_ref: thread_ref(binding, details),
        transport: "github"
      },
      event_kind: details.event_kind,
      event_ref: event.event_ref,
      native_input_id: native_input_id(binding, details),
      occurred_at: occurred_at,
      occurred_at_source: :source,
      revision: revision(occurred_at, details.revision_rank),
      source: %{kind: "github", ref: binding.name},
      source_capabilities: source_capabilities(details),
      source_item_ref: "github:#{details.item_kind}:#{details.item_id}"
    })
  end

  # The delivery poller reencodes the authenticated payload. Identity follows
  # its contents, so a different JSON encoding cannot start another review.
  defp review_label_event(event) do
    if Labels.review_request?(event.event_name, event.payload),
      do: %{event | event_ref: "github-label:" <> CanonicalJSON.digest(event.payload)},
      else: event
  end

  # A later signed label event is a new ask, not a revision of the PR body.
  # The delivery header is unsigned: replaying a captured body with another
  # header must retain the same identity. Keep the source payload unchanged.
  defp review_label_details(event, details) do
    if Labels.review_request?(event.event_name, event.payload) do
      %{
        details
        | event_kind: :message,
          item_kind: "pull_request_label",
          item_id: event.event_ref
      }
    else
      details
    end
  end

  defp content(event, binding) do
    content = %{
      "delivery_ref" => event.delivery_ref,
      "event_name" => event.event_name,
      "payload" => event.payload
    }

    if review_requested?(event.event_name, event.payload, binding) do
      can_approve =
        "approve" in binding.action_grants and
          get_in(event.payload, ["pull_request", "user", "id"]) != binding.ryker_actor_id

      clean = if can_approve, do: "approve", else: "comment"

      request =
        "Review this pull request. On the first pass, check all affected paths, including retries and fallbacks, before posting. If Ryker reviewed an older commit, focus on the changes and verify outstanding blockers. Publish one short verdict with submit_github_review, grouping related cases in one inline finding. Use request_changes for blockers and #{clean} when the reviewed head is ready."

      content = Map.put(content, "request", request)
      if can_approve, do: Map.put(content, "prior_review_id", nil), else: content
    else
      content
    end
  end

  # GitHub submits a review around every line comment. One without words decides nothing and
  # says nothing its comments do not, which arrive on their own; emisar#87's timeline showed it
  # as a message of its own (2026-09-30). An approval or a request for changes is its state.
  defp says_something("pull_request_review", %{"state" => "commented"} = review) do
    if is_binary(review["body"]) and String.trim(review["body"]) != "",
      do: :ok,
      else: {:error, {:github_input_ignored, :wordless_review}}
  end

  defp says_something(_event_name, _item), do: :ok

  defp exact_event(%{} = event) do
    if Maps.exact_keys?(event, @event_fields),
      do: :ok,
      else: {:error, {:invalid_github_input, :fields}}
  end

  defp exact_event(_event), do: {:error, {:invalid_github_input, :fields}}

  defp valid_delivery(value) do
    if Reference.valid?(value), do: :ok, else: {:error, {:invalid_github_input, :delivery_ref}}
  end

  defp event_kind(event_name, %{"action" => action}) when is_binary(action) do
    cond do
      actions = @actions[event_name] ->
        action_kind(actions, action)

      actions = @lifecycle_actions[event_name] ->
        lifecycle_kind(actions, action)

      actions = @repository_event_actions[event_name] ->
        repository_kind(actions, action)

      true ->
        {:error, {:invalid_github_input, :event}}
    end
  end

  defp event_kind(event_name, _payload) when event_name in @actionless_repository_events,
    do: {:ok, %{event_kind: :event, revision_rank: 1}}

  defp event_kind(event_name, _payload)
       when is_map_key(@actions, event_name) or is_map_key(@lifecycle_actions, event_name),
       do: {:error, {:invalid_github_input, :action}}

  defp event_kind(_event_name, _payload), do: {:error, {:invalid_github_input, :event}}

  defp action_kind(actions, action) do
    case Map.fetch(actions, action) do
      {:ok, event_kind} ->
        {:ok,
         %{
           event_kind: event_kind,
           revision_rank: Map.fetch!(@revision_action_ranks, event_kind)
         }}

      :error ->
        {:error, {:invalid_github_input, :action}}
    end
  end

  defp lifecycle_kind(actions, action) do
    case Map.fetch(actions, action) do
      {:ok, rank} -> {:ok, %{event_kind: :event, revision_rank: rank}}
      :error -> {:error, {:invalid_github_input, :action}}
    end
  end

  defp repository_kind(actions, action) do
    if action in actions,
      do: {:ok, %{event_kind: :event, revision_rank: 1}},
      else: {:error, {:invalid_github_input, :action}}
  end

  defp event_details("issue_comment", payload, event_action) do
    with %{"comment" => %{"id" => item_id} = item, "issue" => %{"number" => number} = issue} <-
           payload,
         true <- positive_id?(item_id) and positive_id?(number) do
      {:ok,
       %{
         event_kind: event_action.event_kind,
         item: item,
         item_id: item_id,
         item_kind: "issue_comment",
         subject_kind: if(Map.has_key?(issue, "pull_request"), do: "pull", else: "issue"),
         subject_number: number,
         thread_root_id: nil,
         revision_rank: event_action.revision_rank
       }}
    else
      _invalid -> {:error, {:invalid_github_input, :item}}
    end
  end

  defp event_details("pull_request_review", payload, event_action) do
    with %{
           "pull_request" => %{"number" => number},
           "review" => %{"id" => item_id} = item
         } <- payload,
         true <- positive_id?(item_id) and positive_id?(number) do
      {:ok,
       %{
         event_kind: event_action.event_kind,
         item: item,
         item_id: item_id,
         item_kind: "pull_request_review",
         subject_kind: "pull",
         subject_number: number,
         thread_root_id: nil,
         revision_rank: event_action.revision_rank
       }}
    else
      _invalid -> {:error, {:invalid_github_input, :item}}
    end
  end

  defp event_details("pull_request_review_comment", payload, event_action) do
    with %{
           "comment" => %{"id" => item_id} = item,
           "pull_request" => %{"number" => number}
         } <- payload,
         true <- positive_id?(item_id) and positive_id?(number),
         root_id <- Map.get(item, "in_reply_to_id") || item_id,
         true <- positive_id?(root_id) do
      {:ok,
       %{
         event_kind: event_action.event_kind,
         item: item,
         item_id: item_id,
         item_kind: "pull_request_review_comment",
         subject_kind: "pull",
         subject_number: number,
         thread_root_id: root_id,
         revision_rank: event_action.revision_rank
       }}
    else
      _invalid -> {:error, {:invalid_github_input, :item}}
    end
  end

  defp event_details("issues", payload, event_action) do
    with %{"issue" => %{"id" => item_id, "number" => number} = item} <- payload,
         true <- positive_id?(item_id) and positive_id?(number) do
      {:ok,
       %{
         event_kind: event_action.event_kind,
         item: item,
         item_id: item_id,
         item_kind: "issue",
         revision_rank: event_action.revision_rank,
         subject_kind: "issue",
         subject_number: number,
         thread_root_id: nil
       }}
    else
      _invalid -> {:error, {:invalid_github_input, :item}}
    end
  end

  defp event_details("pull_request", payload, event_action) do
    with %{"pull_request" => %{"id" => item_id, "number" => number} = item} <- payload,
         true <- positive_id?(item_id) and positive_id?(number) do
      {:ok,
       %{
         event_kind: event_action.event_kind,
         item: item,
         item_id: item_id,
         item_kind: "pull_request",
         revision_rank: event_action.revision_rank,
         subject_kind: "pull",
         subject_number: number,
         thread_root_id: nil
       }}
    else
      _invalid -> {:error, {:invalid_github_input, :item}}
    end
  end

  defp event_details(event_name, payload, event_action)
       when event_name in @actionless_repository_events or
              is_map_key(@repository_event_actions, event_name) do
    with {:ok, item_kind, item} <- repository_event_item(event_name, payload),
         {:ok, item_id} <- repository_event_id(event_name, item, payload),
         {:ok, subject_kind, subject_number} <- repository_event_subject(payload) do
      {:ok,
       %{
         event_kind: event_action.event_kind,
         item: item,
         item_id: item_id,
         item_kind: item_kind,
         revision_rank: event_action.revision_rank,
         subject_kind: subject_kind,
         subject_number: subject_number,
         thread_root_id: nil
       }}
    else
      _invalid -> {:error, {:invalid_github_input, :item}}
    end
  end

  defp actor(
         %{"sender" => %{"id" => id, "type" => type}},
         %Binding{ryker_actor_id: id}
       )
       when is_integer(id) and id > 0 and is_binary(type),
       do: {:error, {:github_input_ignored, :self_authored}}

  defp actor(
         %{"sender" => %{"id" => id, "type" => type}},
         %Binding{}
       )
       when is_integer(id) and id > 0 and is_binary(type) do
    kind = if type == "Bot", do: :bot, else: :user
    {:ok, %{kind: kind, ref: "github-user:#{id}"}}
  end

  defp actor(_payload, _binding), do: {:error, {:invalid_github_input, :actor}}

  # The first of these an item carries dates it. A check run has no updated_at or created_at,
  # and its completed_at stays null until it finishes: one that has just started is dated by its
  # start. Until 2026-09-30 every `check_run created` delivery was refused as invalid (141 since
  # the 28th).
  @occurred_at_fields ~w(updated_at submitted_at completed_at published_at created_at timestamp started_at)

  # A push's head commit is dated in its committer's own offset, where GitHub's other times are
  # UTC: read as UTC or nothing, 880 pushes from people outside UTC were refused (2026-10-13).
  defp occurred_at(item) do
    value = Enum.find_value(@occurred_at_fields, &item[&1])

    case DateTime.from_iso8601(value || "") do
      {:ok, datetime, _offset} -> {:ok, datetime}
      _invalid -> {:error, {:invalid_github_input, :occurred_at}}
    end
  end

  # GitHub can deliver webhooks out of order and can retain one timestamp across
  # edits. Keep create/edit/delete in disjoint semantic bands, then let the
  # Inbox allocate receipt-order ties only inside the exact action band.
  defp revision(occurred_at, action_rank) do
    DateTime.to_unix(occurred_at, :millisecond) *
      (@revision_tie_slots * map_size(@revision_action_ranks)) +
      action_rank * @revision_tie_slots
  end

  defp thread_ref(binding, %{subject_number: number, thread_root_id: root_id})
       when is_integer(root_id),
       do: "github:#{binding.name}:pull:#{number}:review-thread:#{root_id}"

  defp thread_ref(binding, details),
    do: "github:#{binding.name}:#{details.subject_kind}:#{details.subject_number}"

  defp native_input_id(binding, details) do
    digest = CanonicalJSON.digest([binding.name, details.item_kind, details.item_id])
    "github-item:#{digest}"
  end

  defp repository_event_item("check_run", %{"check_run" => item}), do: {:ok, "check_run", item}

  defp repository_event_item("check_suite", %{"check_suite" => item}),
    do: {:ok, "check_suite", item}

  defp repository_event_item("workflow_run", %{"workflow_run" => item}),
    do: {:ok, "workflow_run", item}

  defp repository_event_item("workflow_job", %{"workflow_job" => item}),
    do: {:ok, "workflow_job", item}

  defp repository_event_item("release", %{"release" => item}), do: {:ok, "release", item}
  defp repository_event_item("deployment", %{"deployment" => item}), do: {:ok, "deployment", item}

  defp repository_event_item(
         "pull_request_review_thread",
         %{"pull_request" => pull_request, "thread" => thread}
       ) do
    item = Map.put_new(thread, "updated_at", pull_request["updated_at"])
    {:ok, "pull_request_review_thread", item}
  end

  defp repository_event_item("deployment_status", %{"deployment_status" => item}),
    do: {:ok, "deployment_status", item}

  defp repository_event_item("push", %{"head_commit" => %{} = item}), do: {:ok, "push", item}

  defp repository_event_item("push", %{"repository" => %{} = repository} = payload) do
    item = %{
      "id" => payload["after"],
      "timestamp" => epoch_timestamp(repository["pushed_at"])
    }

    {:ok, "push", item}
  end

  defp repository_event_item("status", %{} = payload) do
    {:ok, "status", %{"id" => payload["sha"], "updated_at" => payload["updated_at"]}}
  end

  defp repository_event_item(_event, _payload), do: :error

  defp repository_event_id(_event, %{"id" => id}, _payload)
       when (is_integer(id) and id > 0) or (is_binary(id) and byte_size(id) in 1..256),
       do: {:ok, id}

  defp repository_event_id("push", _item, %{"after" => sha}) when is_binary(sha), do: {:ok, sha}
  defp repository_event_id("status", _item, %{"sha" => sha}) when is_binary(sha), do: {:ok, sha}

  defp repository_event_id(
         "pull_request_review_thread",
         %{"node_id" => node_id},
         _payload
       )
       when is_binary(node_id) and byte_size(node_id) in 1..256,
       do: {:ok, node_id}

  defp repository_event_id(_event, _item, _payload), do: :error

  defp repository_event_subject(%{"pull_request" => %{"number" => number}})
       when is_integer(number) and number > 0,
       do: {:ok, "pull", number}

  defp repository_event_subject(%{"check_run" => %{"pull_requests" => [pull | _]}}),
    do: pull_subject(pull)

  defp repository_event_subject(%{"check_suite" => %{"pull_requests" => [pull | _]}}),
    do: pull_subject(pull)

  defp repository_event_subject(%{"workflow_run" => %{"pull_requests" => [pull | _]}}),
    do: pull_subject(pull)

  defp repository_event_subject(%{"repository" => %{"id" => id}})
       when is_integer(id) and id > 0,
       do: {:ok, "repository", id}

  defp repository_event_subject(_payload), do: :error

  defp pull_subject(%{"number" => number}) when is_integer(number) and number > 0,
    do: {:ok, "pull", number}

  defp pull_subject(_pull), do: :error

  defp epoch_timestamp(seconds) when is_integer(seconds) and seconds > 0,
    do: seconds |> DateTime.from_unix!() |> DateTime.to_iso8601()

  defp epoch_timestamp(_seconds), do: nil

  defp source_capabilities(%{event_kind: event_kind, item_kind: item_kind})
       when event_kind != :delete and
              item_kind in ["issue_comment", "pull_request_review_comment"] do
    %{"react" => %{"emoji_names" => @reaction_names}}
  end

  defp source_capabilities(_details), do: %{}

  defp positive_id?(value),
    do: is_integer(value) and value > 0 and value <= 9_223_372_036_854_775_807
end
