defmodule Ryker.Work.FailureCause do
  @moduledoc """
  What a saved work error says went wrong, in the host's own words.

  `Turn.last_error_detail` is an inspected internal term: the enum, the tuple
  and any identifier it carries are the host's bookkeeping, and none of them is
  an answer for a reader. Every operator surface that describes a blocked turn
  asks this module instead, so the recovery brief, the stage ledger and the
  Slack card describe one failure the same way, and a provider's own sentence
  inside the term is unescaped, redacted and bounded exactly once.

  A detail that names nothing returns `nil`: each surface keeps its own generic
  explanation for that, rather than inventing a cause the host does not have.
  """
  alias Ryker.InspectionRedactor

  # The saved error keeps a Coop refusal as the third element of an inspected
  # tuple, wherever the retry ladder nested it. An unterminated literal is a
  # truncated detail, and a half sentence is not a cause.
  @coop_refusal ~r/:coop_operation_failed, "(?:[^"\\]|\\.)*", "((?:[^"\\]|\\.)*)"/
  @coop_uncertain ~r/:coop_operation_uncertain, "(?:[^"\\]|\\.)*", "((?:[^"\\]|\\.)*)"/
  @coop_workspace_refusal ~r/:coop_error,\s*409,\s*"(?:invalid_session_state|idempotency_conflict|session_cleanup_error|budget_exhausted)",\s*"((?:[^"\\]|\\.)*)"/
  # Coop failed on its side, as the failed submit Ryker sent again or as the
  # answer itself when the lookup after it failed too. Read as a refusal, it
  # said the worker "rejected" a turn it had never looked at.
  @coop_internal ~r/(?::coop_operation_failed|:coop_error,\s*5\d\d),\s*"internal_error",\s*"((?:[^"\\]|\\.)*)"/

  # A provider that limits the worker's model account keeps its own sentence,
  # which says whether it is a moment's throttle or a usage cap, and until
  # when. Coop has worded it two ways (recorded 2026-09-09 and 2026-09-26).
  @provider_limit ~r/"provider (?:rate limited the turn|limit prevented the turn): ((?:[^"\\]|\\.)*)"/

  # Coop's words for a provider that could not serve the model for a while: it was at capacity
  # ("provider service unavailable: Selected model is at capacity. Please try a different
  # model.", 2026-10-13), or the worker could not reach it.
  @provider_outage ["provider service unavailable", "provider connection failed"]

  # An agent's adapter answers an exception it did not expect with a bare "Internal error", and
  # Coop names what the exception said after it. The tenant worker's Codex adapter failed ten
  # turns that way in 40 minutes on 2026-10-17 while the host's network was failing, and every
  # message read again later was answered.
  @unexpected_failure "ACP request was rejected: Internal error"
  @missing_rollout ~r/\AACP request was rejected: Internal error: no rollout found for thread id [0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/

  # A repository whose submodule comes from a repository Ryker was never given,
  # as the saved term names both: the task's own or a read-only one from its
  # environment (tenantcorp/tenant-core and skypjack/entt, 2026-10-03).
  @refused_source ~r/\{:coop_worker_(source|companion)_refused, "([A-Za-z0-9._\/-]+)", "([A-Za-z0-9._\/-]+)"\}/

  # A submodule .gitmodules doesn't link to one GitHub repository, as the saved
  # term names the repository and the submodule's path in it. Tasks stopped on
  # one read "couldn't get the repository's code from GitHub", a fetch said to
  # be brief, and the owner asked what was wrong with GitHub (2026-11-21).
  @unresolved_source ~r/\{:coop_worker_(source|companion)_unresolved, "([A-Za-z0-9._\/-]+)", "((?:[^"\\]|\\.)*)"\}/

  @project_setup_refusal ~r/\{:coop_worker_project_setup_refused,\s*"((?:[^"\\]|\\.)*)",\s*:(not_found|invalid_path|invalid_environment|invalid_settings|invalid_yaml)\}/
  @project_setup_reasons %{
    "not_found" => "is missing from the task's source commit",
    "invalid_path" => "does not name a file inside the repository",
    "invalid_environment" => "contains an invalid environment variable or value",
    "invalid_settings" => "contains invalid project options",
    "invalid_yaml" => "is not valid project YAML"
  }

  # Coop's words, on capture and on restore, for a default branch it could not check.
  @default_branch_unchecked "could not be refreshed"

  # The saved error names one of these conditions somewhere in its term, and
  # each says the same thing wherever it nests. `depends` says what a retry
  # depends on, where the generic "the condition named above" would mislead.
  @explained [
    {"provider rejected the request: This content was flagged for possible cybersecurity risk",
     %{
       cause: "The model provider declined the request after a cybersecurity safety check.",
       next_step: "Review the request and the provider decision before retrying.",
       depends: "The provider may decline the same request again."
     }},
    {~s("acp_timeout", "turn deadline exceeded),
     %{
       cause: "The worker reported a deadline before it returned an answer.",
       next_step:
         "Check the last confirmed actions and any delivered reply before resuming the missing work.",
       depends: "Only repeat work that has not already taken effect."
     }},
    {"ACP child closed before its response",
     %{
       cause: "The worker's model process exited before returning an answer.",
       next_step: "Check the last recorded actions before starting a new run."
     }},
    {"work_state_tools_binding_conflict",
     %{
       cause: "The task's saved access no longer matched its worker assignment.",
       next_step: "Check whether the previous worker started the task before running it again."
     }},
    {"{:work_retry_exhausted, :attempts}",
     %{
       cause: "Ryker reached its attempt limit without recording a result.",
       next_step: "Check the task history for completed actions before running it again."
     }},
    {"work_database_unavailable",
     %{
       cause: "Ryker lost access to its database while processing the task.",
       next_step: "Check database health before trying again."
     }},
    {"work_validation_state_changed",
     %{
       cause:
         "The task state changed after Ryker checked the answer, so that answer could no longer be accepted.",
       next_step:
         "Review the saved work, then run the task again to answer from the current state."
     }},
    {"completion_review_no_addressee",
     %{
       cause:
         "Ryker needs access, a fact, or a decision that only a person can provide, but nobody has joined this conversation. The work remains unfinished.",
       next_step:
         "Open the request's completion review for the exact blocker, then join the conversation or resolve it and retry."
     }},
    {"completion_review_budget_exhausted",
     %{
       cause:
         "Ryker could not establish completion within the review limit. It has kept the work unfinished.",
       next_step:
         "Open the request's completion reviews to see the unresolved requirement and attempted next actions."
     }},
    {"Failed to refresh token",
     %{
       cause:
         "The model provider rejected the worker's sign-in, so the call never reached the model.",
       next_step: "Sign the worker in to its model account again, then retry.",
       depends:
         "It works once the worker is signed in to its model account again. Ryker cannot see that from here."
     }},
    # Two tasks stopped on 2026-10-08 after Ryker refused every answer the
    # model gave (no valid answer existed for them, 79759944), and the
    # Failures page said the worker had ended them early.
    {"output_contract_failed",
     %{
       cause:
         "Ryker refused the model's answer three times in a row. Each one broke a rule " <>
           "Ryker checks before it uses an answer.",
       next_step:
         "Run it again. If it stops the same way, the request's page shows what each answer broke.",
       depends: "It works if the model's next answer passes Ryker's checks."
     }},
    # A briefing found stale on a later attempt stopped its task until
    # 82633a80 made it run again from the current one; the tasks it stopped
    # before read "stopped before Ryker could confirm why".
    {"work_knowledge_context_stale",
     %{
       cause: "Ryker could not verify part of the briefing it prepared for the worker.",
       next_step:
         "Open the saved diagnostics. Run the task again once the briefing can be verified.",
       depends: "A new run can proceed if Ryker can verify its briefing."
     }},
    # A question in Slack stopped while the provider's model was at capacity, from about 05:25
    # to 06:10 UTC on 2026-10-13, and its page said the saved error named no cause.
    {"provider service unavailable",
     %{
       cause:
         "The model provider couldn't serve the model, for example because it was at " <>
           "capacity, so the task got no answer.",
       next_step:
         "Ryker already ran it again over about an hour. Run it again once the provider is back.",
       depends: "It works once the provider serves the model again."
     }},
    {"provider connection failed",
     %{
       cause: "The worker couldn't reach the model provider, so the task got no answer.",
       next_step:
         "Ryker already ran it again over about an hour. Run it again once the worker can " <>
           "reach the provider.",
       depends: "It works once the worker can reach the provider again."
     }},
    {@unexpected_failure,
     %{
       cause:
         "The software that runs the model on the worker failed on something it did not " <>
           "expect, so the task got no answer.",
       next_step:
         "Ryker already ran it again over about an hour. Run it again. If it stops the same " <>
           "way, the saved error has what the worker reported.",
       depends: "It works once whatever stopped the model's software passes."
     }},
    # Coop answers 503 when it could not check the job's default branch, which a checkpoint of
    # work rebased onto that branch needs, both to save one and to restore one. Saved under its
    # key, the answer changes only for a new key, which a retry of this task uses.
    {@default_branch_unchecked,
     %{
       cause:
         "The worker couldn't check the repository's default branch just now, which it " <>
           "needs to save or restore this task's working copy.",
       next_step:
         "Try again in a few minutes. If it stops the same way, check that the worker can " <>
           "reach GitHub and that the GitHub App can still read the repository.",
       depends: "It works once the worker can check the default branch again."
     }},
    {"coop_upgrade_required, :checkpoint_upstream",
     %{
       cause:
         "The task's saved working copy was rebased onto a newer commit of the default " <>
           "branch, and the worker holding the task runs a Coop version that can't restore " <>
           "such a copy, so Ryker didn't send it there.",
       next_step:
         "Upgrade Coop on that worker to a release that advertises checkpoint-upstream, " <>
           "then retry this task."
     }},
    {"coop_worker_capacity_unavailable",
     %{
       cause:
         "No eligible worker with available capacity was found, so this task was never placed on one.",
       next_step:
         "Make a worker for this repository available again: enrolled, reporting and not " <>
           "draining. Then retry this task."
     }},
    {"coop_session_replacement_required",
     %{
       cause: "Ryker lost the worker placement for this run before it could continue.",
       next_step: "Check that the worker is connected and can take work before retrying."
     }},
    # Andrew, 2026-10-03, of a tenant task that stopped this way: "I don't see
    # error reason, it's super hard to tell what went wrong for a human".
    {"coop_worker_source_unavailable",
     %{
       cause: "Ryker couldn't get the repository's code from GitHub after repeated attempts.",
       next_step:
         "This is usually brief, for example right after repositories are added. Run the task " <>
           "again. If it stops the same way, check the repository's page and that the GitHub " <>
           "App can still reach it."
     }},
    # A task keeps the settings it was admitted with. The tenant task stopped on
    # tenantcorp/tenant-core could not run again once tenant-core was taken out
    # of its environment (2026-10-03), and its page named no cause.
    {"coop_job_preset",
     %{
       cause: "The selected Coop preset could not be loaded for this job.",
       next_step:
         "Open Settings → Models. Restore the named preset and its model accounts, or choose an available preset for this kind of work."
     }},
    {"coop_worker_job_settings_unavailable",
     %{
       cause:
         "Ryker's settings for this work changed after the task began, for example the " <>
           "repositories in its environment, so it couldn't start as it was set up.",
       next_step:
         "Run the task again. A task that never started picks up the settings as they are now."
     }},
    {"coop_worker_command_timeout",
     %{
       cause: "The worker did not take or finish one of this task's commands in time.",
       next_step:
         "Check that the worker is connected and polling, then retry this task. The command is saved, so the retry picks up the same one."
     }},
    {"work_remote_operation_in_flight",
     %{
       cause:
         "The host still treats an earlier worker operation for this session as unresolved, so it will not start another one.",
       next_step:
         "Confirm on the worker whether that operation finished and let the host reconcile it before retrying."
     }}
  ]

  @doc """
  The cause a saved execution error names and the step that answers it.

  Reading only `last_error_code` answered "no specific cause" to a refusal the
  host was holding word for word, leaving the operator with nothing to do.
  """
  @spec explain(String.t() | nil) ::
          %{
            required(:cause) => String.t(),
            required(:next_step) => String.t(),
            optional(:depends) => String.t()
          }
          | nil
  def explain(detail) when is_binary(detail) do
    cond do
      uncertain = provider_sentence(@coop_uncertain, detail) ->
        %{
          cause: "The worker could not confirm the operation: " <> uncertain,
          next_step:
            "Resolve the condition the worker named; Ryker keeps reconciling the same operation."
        }

      failed = coop_failure(detail) ->
        failed

      refused = refused_source(detail) ->
        refused

      unresolved = unresolved_source(detail) ->
        unresolved

      refused = project_setup_refusal(detail) ->
        refused

      limit = provider_limit(detail) ->
        %{
          cause: "The model provider limited the worker's account: " <> limit,
          next_step:
            "Add credits to the model account the worker signs in with, or sign it in to another account, then retry."
        }

      true ->
        Enum.find_value(@explained, fn {needle, explanation} ->
          String.contains?(detail, needle) && explanation
        end)
    end
  end

  def explain(_detail), do: nil

  @doc "Whether a stored failure identifies an internal worker error without exposing its detail."
  def worker_internal_error?(detail) when is_binary(detail),
    do: Regex.match?(@coop_internal, detail)

  def worker_internal_error?(_detail), do: false

  @doc """
  What a card says of a blocked turn. A person's Stop saves the sentence its
  control wrote for the reader, and the card keeps it. Anything else saved a
  term: the card says the cause and next step `explain/1` names for it, or
  `fallback` when it names none. The task card printed the term whole
  ("coop_error: {:coop_error, 409, …}", 2026-10-09).
  """
  @spec summary(
          %{last_error_code: String.t() | nil, last_error_detail: String.t() | nil},
          String.t()
        ) :: String.t()
  def summary(%{last_error_code: "operator_stop", last_error_detail: detail}, _fallback)
      when is_binary(detail),
      do: detail

  def summary(%{last_error_detail: detail}, fallback) do
    case explain(detail) do
      %{cause: cause, next_step: next_step} -> cause <> "\n" <> next_step
      nil -> fallback
    end
  end

  @doc "The cause `explain/1` names for `detail` in words, or nil when it names none."
  @spec cause(String.t() | nil) :: String.t() | nil
  def cause(detail) do
    case explain(detail) do
      %{cause: cause} -> cause
      nil -> nil
    end
  end

  @doc "Whether Coop reports provider throttling or a usage cap that can reset."
  @spec rate_limited?(String.t() | nil, String.t() | nil) :: boolean()
  def rate_limited?("rate_limited", _detail), do: true

  def rate_limited?(_code, detail) when is_binary(detail) do
    String.contains?(detail, [
      "provider rate limited the turn",
      "provider limit prevented the turn"
    ])
  end

  def rate_limited?(_code, _detail), do: false

  @doc """
  Whether a historical account failure has an operator explanation: the
  provider limited it, or its sign-in no longer works. Dispatchers handle
  limits separately with `rate_limited?/2`, because a quota can reset.
  """
  @spec account_problem?(String.t() | nil) :: boolean()
  def account_problem?(detail) when is_binary(detail),
    do: provider_limit(detail) != nil or String.contains?(detail, "Failed to refresh token")

  def account_problem?(_detail), do: false

  @doc """
  Whether the saved error says the turn failed on something that passes: the
  model provider couldn't serve the model for a while (it was at capacity, or
  the worker couldn't reach it), or the software that runs the model failed on
  something it did not expect. An account problem never passes, whichever of
  those words Coop put before it.
  """
  @spec transient?(String.t() | nil) :: boolean()
  def transient?(detail) when is_binary(detail) do
    String.contains?(detail, [@unexpected_failure | @provider_outage]) and
      not account_problem?(detail)
  end

  def transient?(_detail), do: false

  @doc "A terminal pre-send failure proving that the provider conversation cannot be resumed."
  @spec provider_context_lost?(term()) :: boolean()
  def provider_context_lost?(%{
        "state" => "failed",
        "send_state" => "none",
        "error_code" => "acp_protocol_error",
        "error_detail" => detail
      })
      when is_binary(detail),
      do: Regex.match?(@missing_rollout, detail)

  def provider_context_lost?(_turn), do: false

  # The checkpoint guard's refusal, as the dispatcher records it: a blocked turn
  # carries the code before the term, a deferred one the term alone.
  @checkpoint_unsupported [
    "invalid_work_executor: {:invalid_work_executor, :workspace_checkpoint_api}",
    "{:invalid_work_executor, :workspace_checkpoint_api}"
  ]

  @doc """
  Whether the saved error is the executor refusing repository work on a worker
  connection that cannot save a workspace checkpoint.

  That refusal is a host configuration problem, not a failed task, and every
  surface that says so reads it from here.
  """
  @spec checkpoint_unsupported?(String.t() | nil) :: boolean()
  def checkpoint_unsupported?(detail), do: detail in @checkpoint_unsupported

  @doc "Whether Coop refused a checkpoint save or restore because it could not check the default branch."
  @spec default_branch_unchecked?(String.t() | nil) :: boolean()
  def default_branch_unchecked?(detail),
    do: is_binary(detail) and String.contains?(detail, @default_branch_unchecked)

  @doc "Coop can reject the raw path listing before it counts the files to export."
  @spec checkpoint_limit(term()) :: :paths | :files | nil
  def checkpoint_limit("checkpoint untracked path list exceeds its bound"), do: :paths
  def checkpoint_limit("checkpoint contains too many untracked files"), do: :files
  def checkpoint_limit(_other), do: nil

  @doc "The same workspace repair applies before validation and during a held save."
  @spec checkpoint_repair(String.t() | nil) :: map() | nil
  def checkpoint_repair(detail) when is_binary(detail) do
    detail |> workspace_refusal() |> checkpoint_repair_for()
  end

  def checkpoint_repair(_detail), do: nil

  defp workspace_refusal(detail),
    do: coop_refusal(detail) || provider_sentence(@coop_workspace_refusal, detail)

  defp checkpoint_repair_for(refusal) do
    case checkpoint_limit(refusal) do
      :paths ->
        %{
          cause: "The list of untracked paths is too large to save.",
          next_step:
            "Move only generated scratch files outside the working copy. Keep the original inputs and intended changes.",
          depends:
            "The same working copy cannot be saved until the list of untracked paths is smaller."
        }

      :files ->
        %{
          cause: "The working copy contains too many untracked files to save.",
          next_step:
            "Move generated files outside the working copy only after checking they are scratch files. Keep the original inputs and intended changes.",
          depends: "The same working copy cannot be saved until it has fewer untracked files."
        }

      nil ->
        nil
    end
  end

  defp coop_failure(detail) do
    cond do
      internal = provider_sentence(@coop_internal, detail) ->
        %{
          cause: "The worker's Coop failed with an internal error: " <> internal,
          next_step:
            "Ryker already tried it again. Check the worker's Coop log for the error, then " <>
              "retry this task."
        }

      refusal = workspace_refusal(detail) ->
        checkpoint_repair_for(refusal) ||
          %{
            cause: "The worker rejected the operation: " <> refusal,
            next_step: "Correct the condition the worker named, then retry this task."
          }

      true ->
        nil
    end
  end

  # The refusal is a provider's own sentence inside an inspected tuple, so it is
  # unescaped back out of that literal, then redacted and bounded like any other
  # untrusted text an operator surface displays.
  defp coop_refusal(detail), do: provider_sentence(@coop_refusal, detail)
  defp provider_limit(detail), do: provider_sentence(@provider_limit, detail)

  defp refused_source(detail) do
    case Regex.run(@refused_source, detail, capture: :all_but_first) do
      ["companion", repository, submodule] ->
        %{
          cause:
            "#{repository} is in this task's environment and has a submodule from #{submodule}, " <>
              "which Ryker can't fetch. So the worker couldn't get #{repository}'s code.",
          next_step: "Take #{repository} out of the environment, then run the task again."
        }

      ["source", repository, submodule] ->
        %{
          cause:
            "#{repository} has a submodule from #{submodule}, which Ryker can't fetch. " <>
              "So the worker couldn't get the code.",
          next_step:
            "If #{submodule} belongs to an organization you manage, install the GitHub App " <>
              "there and add the repository to Ryker, then run the task again. Otherwise Ryker " <>
              "can't work on #{repository} yet."
        }

      _other ->
        nil
    end
  end

  defp unresolved_source(detail) do
    case Regex.run(@unresolved_source, detail, capture: :all_but_first) do
      ["companion", repository, escaped] ->
        path = decoded_sentence(escaped)

        %{
          cause:
            "#{repository} is in this task's environment and has a submodule at #{path} that " <>
              ".gitmodules doesn't link to one GitHub repository. Ryker can't fetch that " <>
              "submodule, so the worker couldn't get #{repository}'s code.",
          next_step:
            "Take #{repository} out of the environment, or give #{path} one GitHub URL in the " <>
              ".gitmodules that declares it. Then run the task again."
        }

      ["source", repository, escaped] ->
        path = decoded_sentence(escaped)

        %{
          cause:
            "#{repository} has a submodule at #{path} that .gitmodules doesn't link to one " <>
              "GitHub repository. Ryker can't fetch that submodule, so the worker couldn't " <>
              "get the code.",
          next_step:
            "Give #{path} one GitHub URL in the .gitmodules that declares it, or remove that " <>
              "submodule. Then run the task again."
        }

      nil ->
        nil
    end
  end

  defp project_setup_refusal(detail) do
    case Regex.run(@project_setup_refusal, detail, capture: :all_but_first) do
      [path, reason] ->
        %{
          cause:
            "The project's test setup could not start: #{decoded_sentence(path)} #{@project_setup_reasons[reason]}.",
          next_step:
            "Fix .agent/project.yaml or the file it names, then start a new task so Ryker reads the corrected setup."
        }

      nil ->
        nil
    end
  end

  defp provider_sentence(pattern, detail) do
    case Regex.run(pattern, detail, capture: :all_but_first) do
      [escaped] ->
        decoded_sentence(escaped)

      nil ->
        nil
    end
  end

  defp decoded_sentence(escaped) do
    escaped
    |> Macro.unescape_string()
    |> InspectionRedactor.artifact(max_bytes: 500)
    |> Map.fetch!(:text)
  end
end
