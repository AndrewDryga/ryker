defmodule Ryker.RepositoryKnowledge.Dispatcher do
  @moduledoc """
  One pass of the knowledge queue (`Ryker.RepositoryKnowledge.Custody`):
  lease the next repository due for a step, take that step, and give the
  lease back with what happened.

  The steps are the daily check (the default branch head, and the rules in
  `Ryker.RepositoryKnowledge.Refresh`) and the write: a model turn through
  `Ryker.RepositoryKnowledge.Executor`, or the outline once no model could
  finish a repository none ever wrote. Only a repository that is added, set
  up and still granted is checked or written, and a run already out at Coop
  is followed to its stop whatever became of its repository.

  GitHub is only read. The document is Ryker's own, and the repository's
  knowledge the moment it is written; a RYKER.md the repository holds is one
  more file the model may read.
  """
  alias Ryker.Backoff
  alias Ryker.Coop
  alias Ryker.CoopFleet
  alias Ryker.RepositoryKnowledge.{Custody, Document, Executor, FleetSession, Prompt, Refresh}
  alias Ryker.Settings
  require Logger

  @no_policy_hold_seconds 300
  @worker_hold_seconds 60
  # A cause met again waits this long: a persistent fault cost about 1,440
  # tries a repository a day (2026-10-04 review).
  @repeated_hold_seconds 900
  @permanent [
    {:github_onboarding, :permission},
    {:github_onboarding, :not_found},
    :repository_empty,
    :repository_too_large
  ]

  # How a run ended, as the atom its release records. Never turn a code read
  # back from the database into an atom it names.
  @codes %{
    "output_contract_failed" => :output_contract_failed,
    "invalid_repository_knowledge" => :invalid_repository_knowledge,
    "invalid_repository_knowledge_candidate" => :invalid_repository_knowledge_candidate,
    "repository_knowledge_unusable" => :repository_knowledge_unusable,
    "repository_knowledge_provider_failed" => :repository_knowledge_provider_failed,
    "repository_knowledge_account_unavailable" => :repository_knowledge_account_unavailable,
    "repository_knowledge_network_unavailable" => :repository_knowledge_network_unavailable,
    "repository_knowledge_worker_refused" => :repository_knowledge_worker_refused,
    "repository_knowledge_execution_timeout" => :repository_knowledge_execution_timeout,
    "repository_knowledge_session_not_isolated" => :repository_knowledge_session_not_isolated,
    "repository_knowledge_session_unaddressable" => :repository_knowledge_session_unaddressable,
    "repository_knowledge_attempt_expired" => :repository_knowledge_attempt_expired,
    "repository_knowledge_removed" => :repository_knowledge_removed,
    "repository_knowledge_validation_unconfirmed" => :repository_knowledge_validation_unconfirmed,
    "repository_knowledge_source_refused" => :repository_knowledge_source_refused
  }

  @spec run_once(map()) :: {:ok, atom() | term()} | {:error, term()}
  def run_once(settings) do
    case Settings.fetch() do
      {:ok, snapshot} -> run_once(snapshot, settings)
      {:error, :settings_not_initialized} -> {:ok, :idle}
    end
  end

  defp run_once(snapshot, settings) do
    targets = targets(snapshot)
    refs = Map.keys(targets)
    :ok = Custody.ensure(refs)

    case Custody.claim(settings.worker_ref, settings, refs) do
      {:ok, :idle} ->
        {:ok, :idle}

      {:ok, claim} ->
        step(claim, snapshot, Map.get(targets, claim.entry.repository_ref), settings)

      error ->
        error
    end
  end

  @doc """
  The earliest moment after `since` a repository's step falls due by the
  clock alone, for the worker to sleep until (`Custody.next_due_at/2`).
  """
  @spec next_due_at(DateTime.t()) :: DateTime.t() | nil
  def next_due_at(since) do
    case Settings.fetch() do
      {:ok, snapshot} -> Custody.next_due_at(since, Map.keys(targets(snapshot)))
      {:error, :settings_not_initialized} -> nil
    end
  end

  # Every repository the lane may check and write: added from GitHub, set up,
  # and still granted, with its binding.
  defp targets(snapshot) do
    bindings = Map.new(snapshot.github_bindings, &{&1.repository_ref, &1})

    for repository <- snapshot.repositories,
        repository.github_access == :available and repository.onboarding_state == :ready and
          is_binary(repository.github_repository) and Map.has_key?(bindings, repository.ref),
        into: %{},
        do: {repository.ref, {repository, Map.fetch!(bindings, repository.ref)}}
  end

  defp step(claim, snapshot, target, settings) do
    case Custody.fetch_outstanding(claim.entry.repository_ref) do
      {:ok, run} ->
        execute(claim, run, target, settings)

      {:error, :not_found} when is_nil(target) ->
        # A lease run out on a repository that is no longer set up: given
        # back, and never claimed again while it stays that way.
        Custody.yield(claim, 0)

      {:error, :not_found} ->
        case claim.entry.phase do
          :idle -> check(claim, target, settings)
          :write -> write(claim, snapshot, target, settings)
        end
    end
  end

  # -- The daily check ---------------------------------------------------------------

  defp check(claim, {repository, binding}, settings) do
    remote = settings.remote
    entry = claim.entry

    decision =
      with {:ok, head} <- remote.head(binding, repository) do
        Refresh.decide(
          written(entry),
          head,
          fn -> remote.changes(binding, repository, entry.document_commit, head) end,
          DateTime.utc_now()
        )
      end

    case decision do
      {:error, reason} -> failed(claim, reason, settings, &check_failed/2)
      decision -> Custody.checked(claim, decision)
    end
  end

  defp check_failed(claim, reason), do: Custody.checked(claim, {:failed, reason})

  defp written(entry),
    do: %{commit: entry.document_commit, at: entry.document_at, by: entry.document_by}

  # -- Writing -----------------------------------------------------------------------

  defp write(%{entry: entry} = claim, snapshot, {repository, _binding} = target, settings) do
    # Use the stopped run, not the entry's most recent hold. An outline can
    # temporarily lose GitHub without making the refused account usable.
    reason =
      Map.get(@codes, Custody.last_error_code(entry), :repository_knowledge_retry_exhausted)

    if entry.start_count >= entry.start_limit or
         reason == :repository_knowledge_account_unavailable do
      exhausted(claim, target, settings, reason)
    else
      retry? =
        reason in [
          :output_contract_failed,
          :invalid_repository_knowledge,
          :repository_knowledge_unusable
        ]

      start(claim, policy(snapshot, repository.ref), target, settings, retry?)
    end
  end

  # No read-only policy yet (the source is not pinned), or no worker would
  # take the session: the write waits, says why, and no start is spent.
  defp start(claim, nil, _target, _settings, _retry?) do
    Custody.hold(
      claim,
      "repository_knowledge_policy_unavailable",
      @no_policy_hold_seconds,
      @repeated_hold_seconds
    )
  end

  defp start(claim, policy, {repository, _binding} = target, settings, retry?) do
    if Coop.BackgroundSession.placeable?(
         settings,
         repository.ref,
         policy,
         claim.entry.checked_at || claim.entry.inserted_at
       ),
       do: begin(claim, target, policy, settings, retry?),
       else:
         Custody.hold(
           claim,
           "repository_knowledge_worker_unavailable",
           @worker_hold_seconds,
           @repeated_hold_seconds
         )
  end

  # The repository's knowledge policy: the standard models Work uses for an
  # ordinary task there, the repository mounted read-only, and a network that
  # reaches only the model provider (`Ryker.CoopFleet.JobTemplates`). It ran
  # on the standard Work policy and its open network until 2026-10-08.
  defp policy(snapshot, ref) do
    Enum.find_value(CoopFleet.JobTemplates.from_settings(snapshot), fn binding ->
      if binding.purpose == :knowledge and binding.scope_kind == :repository and
           binding.scope_ref == ref,
         do: %{name: binding.policy_name, digest: binding.policy_digest}
    end)
  end

  defp begin(claim, {repository, binding} = target, policy, settings, retry?) do
    remote = settings.remote

    result =
      with {:ok, head} <- remote.head(binding, repository),
           {:ok, entries} <- remote.tree(binding, repository, head),
           {:ok, history} <- remote.recent_commits(binding, repository, head),
           {:ok, run} <-
             Custody.prepare(
               claim,
               attempt(claim.entry, target, policy, head, entries, history, retry?)
             ),
           do: Custody.begin_execution(claim, run.id)

    case result do
      {:ok, run} -> execute(claim, run, target, settings)
      {:error, :repository_knowledge_lease_lost} -> {:error, :repository_knowledge_lease_lost}
      {:error, reason} -> failed(claim, reason, settings, &Custody.give_up_write/2)
    end
  end

  defp attempt(entry, {repository, binding}, policy, head, entries, history, retry?) do
    tree = Document.tree(entries)

    # What Ryker wrote last is worth keeping in the words it has only when a
    # model wrote it; the outline would only teach the model its gaps.
    kept = if entry.document_by == :model, do: entry.document

    request =
      Prompt.for_tree(
        tree,
        %{
          name: repository.github_repository,
          default_branch: repository.base_branch,
          commit: head,
          recent_commits: history,
          current_document: kept
        },
        retry?
      )

    prompt = Prompt.render(request)

    %{
      commit: head,
      policy: policy.name,
      policy_digest: policy.digest,
      transport: "github",
      conversation_ref: "github:#{binding.name}:repository:#{binding.repository_id}",
      prompt: prompt,
      output_schema: Prompt.output_schema(),
      manifest: %{
        "bytes" => byte_size(prompt),
        "tree_entries" => map_size(tree),
        "recent_commits" => length(request["context"]["recent_commits"]),
        "top_level" => length(request["context"]["top_level"]),
        "key_files" => length(request["context"]["key_files"]),
        "current_document" => is_binary(request["context"]["current_document"]),
        "omitted" => request["context"]["omitted"],
        "reason" => entry.reason
      }
    }
  end

  defp execute(claim, run, target, settings) do
    result =
      with {:ok, _session} <- Custody.with_lease(claim, fn -> FleetSession.ensure(run) end),
           do: Executor.step(claim, run, target, settings)

    case result do
      # The document is the repository's knowledge, and the lease is given
      # back with it.
      {:ok, {:applied, _entry}} ->
        {:ok, :written}

      {:ok, :waiting} ->
        Custody.yield(claim, settings.step_delay_seconds)

      {:ok, :stopped} ->
        stopped = Custody.current(run.id)

        reason = Map.get(@codes, stopped.error_code, :repository_knowledge_execution_failed)

        delay =
          if reason == :repository_knowledge_account_unavailable,
            do: 0,
            else: settings.retry_delay_seconds

        Custody.release(claim, reason, delay)

      {:error, :repository_knowledge_lease_lost} ->
        {:error, :repository_knowledge_lease_lost}

      {:error, reason} ->
        if source_refused?(reason),
          do: refused_source(claim, run, target, settings, reason),
          else: unresolved(claim, run, reason)
    end
  end

  # A submodule Ryker was never given, or one .gitmodules doesn't link to one
  # GitHub repository, refuses every try alike. Retried as a moment's fault,
  # two repositories of one environment tried once a minute all day, 575 times
  # (2026-11-21). The attempt ends, the write waits for the next daily check,
  # and the entry says why.
  defp source_refused?({code, repository, submodule})
       when code in [
              :coop_worker_source_refused,
              :coop_worker_companion_refused,
              :coop_worker_source_unresolved,
              :coop_worker_companion_unresolved
            ],
       do: is_binary(repository) and is_binary(submodule)

  defp source_refused?(_reason), do: false

  # The ended run is stopped at once on Coop's word that its session was never
  # created; a pass that cannot ask yet tries again shortly.
  defp refused_source(claim, run, target, settings, reason) do
    Logger.warning(
      "repository knowledge for #{run.repository_ref} stops until the next daily check: " <>
        inspect(reason, limit: 8, printable_limit: 300)
    )

    with {:ok, ended} <- Custody.end_attempt(claim, run.id, :repository_knowledge_source_refused) do
      case Executor.step(claim, ended, target, settings) do
        {:ok, :stopped} -> Custody.give_up_write(claim, :repository_knowledge_source_refused)
        _not_stopped_yet -> Custody.yield(claim, settings.step_delay_seconds)
      end
    end
  end

  # Coop or GitHub could not be asked, or its answer did not settle the step:
  # nothing is replaced; the same run is asked again, less often each time.
  defp unresolved(claim, run, reason) do
    with {:ok, run} <- Custody.reconciliation_failed(claim, run.id) do
      log_unresolved(run, reason)
      Custody.yield(claim, Backoff.delay(run.reconcile_attempt_count + 1, 1, 60))
    end
  end

  # The first tries and then every tenth, about every ten minutes once the
  # wait is a minute: tenant's tenantcorp/tenant-core retried 456 times on
  # 2026-10-03 and nothing said why.
  defp log_unresolved(run, reason) do
    count = run.reconcile_attempt_count

    if count <= 3 or rem(count, 10) == 0 do
      Logger.warning(
        "repository knowledge for #{run.repository_ref} could not take its next step " <>
          "(try #{count}): " <> inspect(reason, limit: 8, printable_limit: 300)
      )
    end
  end

  # No more starts can help this write. A document a model wrote stays, and
  # the entry says why it was not updated; the outline stands in only where
  # there is nothing better, no document or an earlier outline.
  defp exhausted(claim, {repository, binding}, settings, reason) do
    if claim.entry.document_by == :model do
      Custody.give_up_write(claim, reason)
    else
      case outline(settings.remote, binding, repository) do
        {:ok, {document, head}} -> Custody.store_outline(claim, document, head, reason)
        {:error, failure} -> failed(claim, failure, settings, &Custody.give_up_write/2)
      end
    end
  end

  defp outline(remote, binding, repository) do
    with {:ok, head} <- remote.head(binding, repository),
         {:ok, entries} <- remote.tree(binding, repository, head),
         tree = Document.tree(entries),
         {:ok, readme} <- readme(remote, binding, repository, tree, head),
         do: {:ok, {Document.outline(tree, readme, head, Date.utc_today()), head}}
  end

  # A README Ryker cannot read gives the outline no words, as none would.
  defp readme(remote, binding, repository, tree, head) do
    case Enum.find(["README.md", "README.rst", "README.txt", "README"], &(tree[&1] == :blob)) do
      nil ->
        {:ok, nil}

      path ->
        case remote.read(binding, repository, path, head) do
          {:ok, text} -> {:ok, text(text)}
          {:error, :source_unavailable} -> {:ok, nil}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  # -- Shared ------------------------------------------------------------------------

  # A reason another try would meet again (a permission, the repository or
  # its default branch gone, no commit yet, too many files) ends the step with
  # a sentence and waits for the next check. Anything else, a 5xx, a rate
  # limit, a reply Ryker did not expect or none at all, is tried again
  # shortly.
  defp failed(claim, reason, settings, record) do
    if reason in @permanent,
      do: record.(claim, reason),
      else:
        Custody.hold(
          claim,
          "repository_knowledge_github_unavailable",
          settings.retry_delay_seconds,
          max(settings.retry_delay_seconds, @repeated_hold_seconds)
        )
  end

  defp text(:not_found), do: nil
  defp text(text) when is_binary(text), do: text
end
