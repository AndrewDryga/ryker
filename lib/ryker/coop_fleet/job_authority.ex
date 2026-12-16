defmodule Ryker.CoopFleet.JobAuthority do
  @moduledoc "Freezes controller settings and exact sources before a session can be placed."
  alias Ryker.CanonicalJSON
  alias Ryker.Config
  alias Ryker.CoopFleet.{Command, JobSetup, JobSpec, JobTemplates, ManagedSources}
  alias Ryker.CoopFleet.Placement
  alias Ryker.CoopFleet.PresetCatalog
  alias Ryker.GitHub
  alias Ryker.{Repo, Settings}
  alias Ryker.Work

  @identity ~w(id execution_kind generation create_generation external_ref policy policy_digest authority_digest repository_ref repository_context repository_source publication_target environment_ref workspace_task)a

  def ensure_pinned(
        session,
        source_root,
        prepare \\ &ManagedSources.prepare/3,
        reader \\ setup_reader()
      )

  def ensure_pinned(
        %Work.Session{worker_job_document: nil, worker_job_digest: nil} = session,
        root,
        prepare,
        reader
      ) do
    # Ref resolution can take minutes. Neither a session row nor Settings is
    # locked while Git talks to the source host.
    with :ok <- unplaced(session),
         {:ok, snapshot} <- Settings.fetch(),
         {:ok, refs} <- companion_refs(session),
         {:ok, purpose} <- purpose(snapshot, session, refs),
         {:ok, source, companions} <- sources(snapshot, session, refs, root, prepare),
         job = document(session, snapshot.work, purpose, source, companions),
         {:ok, job} <- with_preset(job, snapshot.work),
         {:ok, job} <- with_setup(job, snapshot, reader),
         job = prepare_runtime(job),
         {:ok, digest} <- JobSpec.digest(job) do
      pin(session, snapshot.installation.revision, job, digest)
    end
  end

  def ensure_pinned(%Work.Session{} = session, root, prepare, reader) do
    with {:ok, session} <- validate(session),
         {:ok, session} <- refresh_sources(session, root, prepare, reader) do
      prepare_unplaced_runtime(session)
    end
  end

  # Keep a full test box. Equal memory shares gave a five-service suite
  # only 939 MiB and it failed even with a single test process. The services
  # share the second container's allowance, within each operator cap.
  defp budget_stack(%{"runtime" => %{"max_services" => n}} = job) when n in 2..64 do
    limits = JobTemplates.resources(true)
    box = job["resources"]["memory_bytes"]
    service = min(box, div(limits["memory_bytes"], n))

    job
    |> update_in(["resources", "cpu_millis"], &min(&1, div(2 * limits["cpu_millis"], n + 1)))
    |> update_in(["runtime", "service_memory_bytes"], &min(&1 || service, service))
  end

  defp budget_stack(job), do: job

  defp prepare_runtime(job), do: job |> budget_stack() |> JobSetup.with_review_tools()

  defp prepare_unplaced_runtime(%{worker_job_document: job} = session) do
    case prepare_runtime(job) do
      ^job -> {:ok, session}
      prepared -> repin(session, prepared)
    end
  end

  defp with_preset(%{"preset_name" => name} = job, work) do
    with {:ok, recipe} <-
           PresetCatalog.resolve(
             name,
             work.presets,
             work.model_accounts,
             job["repository_read_only"]
           ),
         do: {:ok, job |> Map.delete("preset_name") |> Map.merge(recipe)}
  end

  defp with_preset(job, _work), do: {:ok, job}

  defp setup_reader, do: Config.get_env(:job_setup_reader, GitHub.RepositoryFiles)

  # Keep the box selectors tied to the original working copy. The gate
  # comes from the authenticated default branch, which can be well ahead
  # of an old PR's merge base. Neither comes from untrusted proposed changes.
  defp with_setup(job, snapshot, reader, runtime? \\ true)

  defp with_setup(
         %{"repository_read_only" => false, "source" => %{} = source} = job,
         snapshot,
         reader,
         runtime?
       ) do
    ref = source["repository_ref"]
    repository = Enum.find(snapshot.repositories, &(&1.ref == ref))
    binding = Enum.find(snapshot.github_bindings, &(&1.repository_ref == ref))

    with %{} <- repository,
         %{} <- binding,
         {:ok, setup} <-
           JobSetup.resolve(
             binding,
             repository,
             source["binding"]["base_commit"],
             reader,
             runtime?
           ),
         {:ok, check} <- current_check(setup, binding, repository, source["binding"], reader) do
      {:ok, job |> Map.delete("runtime") |> Map.merge(setup) |> Map.put("check", check)}
    else
      {:error, {:coop_worker_project_setup_refused, path, reason}} ->
        {:error, {:coop_worker_project_setup_refused, path, reason}}

      _unavailable ->
        {:error, :coop_worker_source_unavailable}
    end
  end

  defp with_setup(job, _snapshot, _reader, _runtime?), do: {:ok, job}

  defp current_check(setup, binding, repository, source, reader) do
    if source["default_commit"] == source["base_commit"] do
      {:ok, setup["check"]}
    else
      with {:ok, current} <-
             JobSetup.resolve(binding, repository, source["default_commit"], reader, false),
           do: {:ok, current["check"]}
    end
  end

  # A session's job is pinned once, and a replacement copies its predecessor's,
  # so each companion repository stayed at the commit its default branch had
  # when the task began. Until Coop 11.2.0-4 the worker refused a frozen source
  # whose branch had moved since, unless it still held its copy: a task woken
  # the next day by review feedback on its pull request failed eight times on
  # companions that had simply advanced (2026-09-28). The worker now takes a
  # commit still in its branch's history, and refuses only one a force push
  # rewrote away. Companions are read-only context, so before a session is
  # created each is resolved again and a changed one is pinned anew. So is the
  # repository of a conversation, a session that reads its default branch
  # outside a task's workspace: nothing restores its old workspace, so a
  # conversation picked up again works from the code as it is now
  # (2026-10-14). A task's own source stays as it began; its checkpoint holds
  # the tree it was taken from.
  defp refresh_sources(
         %Work.Session{worker_job_document: %{} = job} = session,
         root,
         prepare,
         reader
       ) do
    if conversation?(session, job) or match?([_ | _], job["companions"]),
      do: refresh_job(session, job, root, prepare, reader),
      else: {:ok, session}
  end

  defp refresh_job(session, job, root, prepare, reader) do
    with :ok <- uncreated(session),
         {:ok, snapshot} <- Settings.fetch(),
         source = current_source(snapshot, session, job, root, prepare),
         {:ok, companions} <- current_companions(snapshot, job["companions"], root, prepare),
         refreshed = %{job | "source" => source, "companions" => companions},
         {:ok, refreshed} <- rechecked(refreshed, job, snapshot, reader) do
      if refreshed == job, do: {:ok, session}, else: repin(session, refreshed)
    else
      # A placed session keeps the job the worker was already asked with.
      {:error, :coop_worker_job_requires_new_session} -> {:ok, session}
      {:error, reason} -> {:error, reason}
    end
  end

  defp conversation?(%Work.Session{workspace_task: nil} = session, %{"source" => %{}}) do
    session.repository_source in [nil, Work.RepositorySource.default()]
  end

  defp conversation?(_session, _job), do: false

  # A repository that can't be read now keeps the source the job froze, as it
  # did before conversations followed their branch.
  defp current_source(snapshot, session, %{"source" => pinned} = job, root, prepare) do
    with true <- conversation?(session, job),
         {:ok, current} <-
           source(
             snapshot,
             Work.RepositoryContext.working_copy(session),
             session.repository_source,
             root,
             prepare
           ),
         false <- commits(current) == commits(pinned) do
      current
    else
      _unchanged_or_unreadable -> pinned
    end
  end

  defp current_companions(_snapshot, [], _root, _prepare), do: {:ok, []}

  defp current_companions(snapshot, pinned, root, prepare) do
    with {:ok, current} <- companions(snapshot, Enum.map(pinned, & &1["name"]), root, prepare) do
      if Enum.map(current, &source_commits/1) == Enum.map(pinned, &source_commits/1),
        do: {:ok, pinned},
        else: {:ok, current}
    end
  end

  # The setup belongs to the job's base commit, so a source pinned anew is
  # resolved anew. Changing companion sources cannot change primary authority.
  # An older job without runtime authority can refresh only its check.
  defp rechecked(%{"source" => same} = job, %{"source" => same}, _snapshot, _reader),
    do: {:ok, job}

  defp rechecked(job, pinned, snapshot, reader),
    do: with_setup(job, snapshot, reader, Map.has_key?(pinned, "runtime"))

  defp source_commits(%{"source" => source}), do: commits(source)

  defp commits(%{"binding" => binding}) do
    Map.take(
      binding,
      ~w(default_ref default_commit selected_ref selected_commit base_commit admitted_tree)
    )
  end

  defp repin(original, job) do
    with {:ok, digest} <- JobSpec.digest(job),
         do: Repo.transaction(fn -> repin_locked(original, job, digest) end)
  end

  defp repin_locked(original, job, digest) do
    session =
      original.id
      |> Work.Session.Query.by_id()
      |> Work.Session.Query.lock_for_update()
      |> Repo.peek()

    cond do
      is_nil(session) or Map.take(session, @identity) != Map.take(original, @identity) or
          session.worker_job_digest != original.worker_job_digest ->
        Repo.rollback(:coop_worker_job_identity_changed)

      uncreated(session) != :ok ->
        session

      runtime_changed?(job, session.worker_job_document) and not unstarted?(session) ->
        session

      true ->
        session |> Work.Session.Changeset.pin_worker_job(job, digest) |> Repo.update!()
    end
  end

  defp runtime_changed?(job, frozen) do
    job["check"] != frozen["check"] or job["resources"] != frozen["resources"] or
      get_in(job, ["runtime", "service_memory_bytes"]) !=
        get_in(frozen, ["runtime", "service_memory_bytes"])
  end

  # No worker holds a copy of the job of a session none of whose creates got
  # anywhere: the placements its failed creates took do not bind it. That was
  # the woken task's case, placed eight times and created none.
  defp uncreated(%Work.Session{coop_session_id: nil, cleanup_status: :active} = session) do
    live = Repo.exists?(Command.Query.live_creates(session.id))

    if live, do: {:error, :coop_worker_job_requires_new_session}, else: :ok
  end

  defp uncreated(_session), do: {:error, :coop_worker_job_requires_new_session}

  def validate(%Work.Session{worker_job_document: %{} = job, worker_job_digest: digest} = session) do
    with {:ok, ^digest} <- JobSpec.digest(job),
         true <- job["job_ref"] == session.external_ref,
         {:ok, refs} <- companion_refs(session),
         true <- Enum.map(job["companions"], & &1["source"]["repository_ref"]) == refs,
         true <- source_matches?(job["source"], session) do
      {:ok, session}
    else
      _invalid -> {:error, {:coop_fleet_authority_mismatch, :worker_job}}
    end
  end

  def validate(_session), do: {:error, {:coop_fleet_authority_mismatch, :worker_job}}

  @doc """
  The same authority without the companion repositories Ryker no longer has.

  A replacement keeps its predecessor's authority, but a repository removed
  from Ryker since can grant no source any more: every new session for that
  work asked the worker to fetch it and failed (2026-09-28). A replacement
  may narrow its authority this way; it never widens it, and its primary
  repository is never dropped. Settings that cannot be read say nothing about
  which repositories went away, so they are an error, never a reason to drop
  every companion.
  """
  @spec without_removed_repositories(map()) :: {:ok, map()} | {:error, term()}
  def without_removed_repositories(
        %{worker_job_document: %{"companions" => [_ | _] = companions} = job} = authority
      ) do
    with {:ok, available} <- available_repositories() do
      kept = Enum.filter(companions, &MapSet.member?(available, &1["source"]["repository_ref"]))

      if length(kept) == length(companions) do
        {:ok, authority}
      else
        narrowed = Map.put(job, "companions", kept)
        narrow(authority, narrowed, available)
      end
    end
  end

  def without_removed_repositories(authority), do: {:ok, authority}

  defp narrow(authority, job, available) do
    with {:ok, digest} <- JobSpec.digest(job) do
      {:ok,
       %{authority | worker_job_document: job, worker_job_digest: digest}
       |> Map.update(:repository_context, nil, &available_context(&1, available))}
    end
  end

  defp available_context(%{"read_only_repositories" => refs} = context, available),
    do: %{context | "read_only_repositories" => Enum.filter(refs, &MapSet.member?(available, &1))}

  defp available_context(context, _available), do: context

  @doc """
  Whether the session's frozen job names a companion repository Ryker no longer
  has. Settings that cannot be read leave the session as it is.
  """
  @spec removed_repositories?(Work.Session.t()) :: boolean()
  def removed_repositories?(%Work.Session{
        worker_job_document: %{"companions" => [_ | _] = companions}
      }) do
    case available_repositories() do
      {:ok, available} ->
        not Enum.all?(companions, &MapSet.member?(available, &1["source"]["repository_ref"]))

      {:error, _reason} ->
        false
    end
  end

  def removed_repositories?(_session), do: false

  defp available_repositories do
    case Settings.fetch() do
      {:ok, snapshot} ->
        bound = MapSet.new(snapshot.github_bindings, & &1.repository_ref)

        available =
          for repository <- snapshot.repositories,
              repository.github_access == :available and MapSet.member?(bound, repository.ref),
              into: MapSet.new(),
              do: repository.ref

        {:ok, available}

      {:error, reason} ->
        {:error, {:settings_unavailable, reason}}
    end
  end

  @doc """
  The session as its create preparation left it, for the caller that ran the
  preparation: the same execution identity, and the job `ensure_pinned/3`
  may just have pinned anew for its companions. A receipt is checked against
  the job its caller holds (`exact_receipt/2`), so the caller that prepared
  the create adopts the new job first; the woken task's first created session
  was closed as "session_authority" because it had not (2026-09-28).
  """
  @spec prepared(Work.Session.t()) :: {:ok, Work.Session.t()} | {:error, term()}
  def prepared(%Work.Session{id: id} = expected_session) when is_binary(id) do
    case Repo.fetch(Work.Session.Query.by_id(id)) do
      {:ok, %Work.Session{} = saved_session} ->
        cond do
          Map.take(saved_session, @identity) != Map.take(expected_session, @identity) ->
            {:error, {:coop_fleet_authority_mismatch, :worker_job}}

          # A session Coop runs directly holds no worker job, so there is
          # nothing to adopt. Validating one anyway failed every such create
          # before its first turn: each eval world ran no model (2026-09-29).
          is_nil(saved_session.worker_job_document) and
              is_nil(expected_session.worker_job_document) ->
            {:ok, expected_session}

          true ->
            validate(saved_session)
        end

      {:error, :not_found} ->
        {:error, {:coop_fleet_authority_mismatch, :worker_job}}
    end
  end

  # Create preparation pins after callers take their claim snapshot. Reload only the
  # same execution identity; an already-pinned caller may never adopt another job.
  def exact_receipt(%Work.Session{id: id} = expected_session, remote)
      when is_binary(id) and is_map(remote) do
    with {:ok, session} <- stored_session(expected_session),
         {:ok, session} <- validate(session),
         true <- remote["external_ref"] == Work.Session.coop_task_ref(session),
         true <- remote["job_ref"] == session.external_ref,
         true <- remote["job_digest"] == session.worker_job_digest do
      :ok
    else
      _mismatch -> {:error, {:coop_protocol_error, :session_authority}}
    end
  end

  def exact_receipt(_expected, _remote),
    do: {:error, {:coop_protocol_error, :session_authority}}

  # Old bound sessions can be inspected and destroyed, never resumed under new
  # authority. Closing and removing a session run nothing under its grant, so
  # the worker need only hold this session's exact job, whatever version it was
  # frozen in. Checking it as a job Ryker would grant today refused every
  # cleanup of a session created before version 2 (2026-10-04).
  def exact_cleanup_receipt(%Work.Session{id: id} = expected_session, remote)
      when is_binary(id) and is_map(remote) do
    with {:ok, session} <- stored_session(expected_session),
         true <- cleanup_receipt?(session, remote) do
      :ok
    else
      _mismatch -> {:error, {:coop_protocol_error, :session_authority}}
    end
  end

  def exact_cleanup_receipt(_expected, _remote),
    do: {:error, {:coop_protocol_error, :session_authority}}

  defp cleanup_receipt?(
         %Work.Session{worker_job_document: nil, worker_job_digest: nil} = session,
         remote
       ) do
    is_binary(session.coop_session_id) and remote["id"] == session.coop_session_id and
      remote["external_ref"] == Work.Session.coop_task_ref(session)
  end

  defp cleanup_receipt?(%Work.Session{worker_job_document: %{} = job} = session, remote) do
    CanonicalJSON.worker_digest(job) == session.worker_job_digest and
      remote["external_ref"] == Work.Session.coop_task_ref(session) and
      remote["job_ref"] == session.external_ref and
      remote["job_digest"] == session.worker_job_digest
  end

  defp cleanup_receipt?(_session, _remote), do: false

  defp stored_session(expected) do
    case Repo.fetch(Work.Session.Query.by_id(expected.id)) do
      {:ok, %Work.Session{} = saved_session} ->
        if Map.take(saved_session, @identity) == Map.take(expected, @identity) and
             (is_nil(expected.worker_job_digest) or
                expected.worker_job_digest == saved_session.worker_job_digest),
           do: {:ok, saved_session},
           else: {:error, :coop_worker_job_identity_changed}

      {:error, :not_found} ->
        {:error, :coop_worker_job_identity_changed}
    end
  end

  defp source_matches?(nil, %Work.Session{repository_ref: nil, repository_source: nil}), do: true

  defp source_matches?(%{} = source, session) do
    source["repository_ref"] == Work.RepositoryContext.working_copy(session) and
      source["binding"]["requested"] ==
        (session.repository_source || Work.RepositorySource.default())
  end

  defp source_matches?(_source, _session), do: false

  # A job checks out its working copy, which is the session's own repository
  # unless the session only reads one mounted beside it
  # (`Ryker.Work.RepositoryContext`).
  defp purpose(snapshot, session, companions) do
    working_copy = Work.RepositoryContext.working_copy(session)
    repositories = if working_copy, do: [working_copy | companions], else: []

    bindings =
      Enum.filter(JobTemplates.from_settings(snapshot), fn binding ->
        binding.policy_name == session.policy and binding.policy_digest == session.policy_digest and
          (is_nil(session.authority_digest) or
             binding.authority_digest == session.authority_digest) and
          binding_scope_matches?(binding, session, repositories, snapshot)
      end)

    case bindings do
      [%{purpose: purpose}] -> {:ok, purpose}
      _unavailable -> {:error, :coop_worker_job_settings_unavailable}
    end
  end

  defp binding_scope_matches?(binding, session, repositories, snapshot) do
    (scope_matches?(binding, session) and binding.repositories == repositories) or
      environment_repository_scope?(binding, session, repositories, snapshot)
  end

  # Installation policies for incidents and schedules select execution rules.
  # Their repository context must match the pinned environment before any
  # source is resolved; mounting it never widens the policy's write authority.
  defp environment_repository_scope?(
         %{purpose: purpose, scope_kind: :installation},
         %{repository_context: context, environment_ref: environment_ref} = session,
         repositories,
         snapshot
       )
       when purpose in [:incident, :schedule_read_only, :schedule_governed] do
    case {Work.RepositoryContext.working_copy(session), context, environment_ref} do
      {nil, _context, _environment_ref} ->
        false

      {ref, nil, nil} ->
        purpose == :incident and repositories == [ref]

      {ref, nil, environment_ref} ->
        environment_source_scope?(snapshot, environment_ref, ref, repositories, false)

      {ref, %{"context_ref" => ^environment_ref}, environment_ref} ->
        environment_source_scope?(snapshot, environment_ref, ref, repositories, true)

      _other ->
        false
    end
  end

  defp environment_repository_scope?(_binding, _session, _repositories, _snapshot), do: false

  defp environment_source_scope?(snapshot, environment_ref, primary, repositories, context?) do
    case Settings.environment(snapshot, environment_ref) do
      %Settings.Environment{} = environment ->
        refs = Settings.Environment.repository_refs(environment)

        primary in Settings.Environment.writable_refs(environment) and
          if context?,
            do: repositories == [primary | List.delete(refs, primary)],
            else: refs == [primary] and repositories == [primary]

      nil ->
        false
    end
  end

  defp scope_matches?(%{scope_kind: :environment} = binding, session) do
    binding.scope_ref == session.environment_ref and
      binding.repository_ref == Work.RepositoryContext.working_copy(session)
  end

  defp scope_matches?(%{scope_kind: :repository} = binding, session),
    do: binding.scope_ref == Work.RepositoryContext.working_copy(session)

  defp scope_matches?(%{scope_kind: :installation}, session),
    do: is_nil(Work.RepositoryContext.working_copy(session))

  defp companion_refs(session) do
    case Work.RepositoryContext.restore(session.repository_context, session.repository_ref) do
      {:ok, nil} -> {:ok, []}
      {:ok, context} -> {:ok, context.read_only_repositories}
      _invalid -> {:error, :coop_worker_job_settings_unavailable}
    end
  end

  defp source(_snapshot, nil, nil, _root, _prepare), do: {:ok, nil}

  defp source(snapshot, ref, requested, root, prepare) when is_binary(ref) do
    with %{github_repository: repository, github_access: :available} <-
           Enum.find(snapshot.repositories, &(&1.ref == ref)),
         %{repository_id: id} <- Enum.find(snapshot.github_bindings, &(&1.repository_ref == ref)),
         {:ok, %{source: source}} <- prepare.(root, ref, requested),
         true <-
           source["repository_ref"] == ref and source["github_repository"] == repository and
             source["github_repository_id"] == id,
         true <- source["binding"]["requested"] == (requested || Work.RepositorySource.default()) do
      {:ok, source}
    else
      {:error, {:coop_worker_source_refused, repository, submodule}} ->
        {:error, {:coop_worker_source_refused, repository, submodule}}

      {:error, {:coop_worker_source_unresolved, repository, path}} ->
        {:error, {:coop_worker_source_unresolved, repository, path}}

      _unavailable ->
        {:error, :coop_worker_source_unavailable}
    end
  end

  defp source(_snapshot, _ref, _requested, _root, _prepare),
    do: {:error, :coop_worker_source_unavailable}

  # Each repository is fetched from GitHub into its own mirror before the
  # session can be created. One after another, a new session in an environment
  # of four repositories waited about 11 s for them (Slack as Andrew,
  # 2026-10-09); they are independent, so they are prepared at once. The task's
  # own repository answers first, then each companion in order, as before.
  defp sources(snapshot, session, refs, root, prepare) do
    own =
      Task.async(fn ->
        source(
          snapshot,
          Work.RepositoryContext.working_copy(session),
          session.repository_source,
          root,
          prepare
        )
      end)

    companions = companions(snapshot, refs, root, prepare)

    case {Task.await(own, :infinity), companions} do
      {{:ok, source}, {:ok, companions}} -> {:ok, source, companions}
      {{:ok, _source}, error} -> error
      {error, _companions} -> error
    end
  end

  # A read-only repository is refused in its own words: what to change is the
  # environment that lists it, not the repository the task works on.
  defp companions(snapshot, refs, root, prepare) do
    refs
    |> Task.async_stream(&{&1, source(snapshot, &1, nil, root, prepare)},
      max_concurrency: max(length(refs), 1),
      ordered: true,
      timeout: :infinity
    )
    |> Enum.reduce_while({:ok, []}, fn {:ok, {ref, result}}, {:ok, sources} ->
      case result do
        {:ok, source} ->
          {:cont, {:ok, sources ++ [%{"name" => ref, "source" => source}]}}

        {:error, {:coop_worker_source_refused, repository, submodule}} ->
          {:halt, {:error, {:coop_worker_companion_refused, repository, submodule}}}

        {:error, {:coop_worker_source_unresolved, repository, path}} ->
          {:halt, {:error, {:coop_worker_companion_unresolved, repository, path}}}

        error ->
          {:halt, error}
      end
    end)
  end

  defp document(session, work, purpose, source, companions) do
    work
    |> JobTemplates.execution(purpose, not is_nil(source))
    |> Map.put("resources", JobTemplates.resources(not is_nil(source)))
    |> with_operator_input(session)
    |> Map.merge(%{
      "version" => 2,
      "job_ref" => session.external_ref,
      "source" => source,
      "companions" => companions
    })
  end

  # Only a local job receipt can narrow a contributor's per-container caps.
  # Task text and repository configuration cannot change a worker's reservation.
  defp with_operator_input(job, %{
         episode_id: episode,
         workspace_task: %{"offer_ref" => "operator-fleet-job:" <> id}
       }) do
    case Repo.peek(Ryker.Operator.FleetJob.Query.by_episode(episode)) do
      %{id: ^id, resources: requested, workspace_input: input} ->
        job
        |> update_in(
          ["resources"],
          &Map.merge(&1, requested || %{}, fn _key, cap, value -> min(cap, value) end)
        )
        |> Ryker.Maps.put_present("workspace_input", input)

      _default ->
        job
    end
  end

  defp with_operator_input(job, _session), do: job

  defp pin(original, revision, job, digest) do
    Repo.transaction(fn ->
      # Settings writers update this row in the same transaction as their
      # changes. A shared lock holds the checked revision through the pin.
      installation =
        Settings.Installation.Query.all()
        |> Settings.Installation.Query.lock_for_share()
        |> Repo.peek()

      session =
        original.id
        |> Work.Session.Query.by_id()
        |> Work.Session.Query.lock_for_update()
        |> Repo.peek()

      unless session && Map.take(session, @identity) == Map.take(original, @identity),
        do: Repo.rollback(:coop_worker_job_identity_changed)

      pin_locked(session, installation, revision, job, digest)
    end)
  end

  defp pin_locked(
         %Work.Session{worker_job_document: nil, worker_job_digest: nil} = session,
         installation,
         revision,
         job,
         digest
       ) do
    unless installation && installation.revision == revision,
      do: Repo.rollback(:coop_worker_job_settings_changed)

    case unplaced(session) do
      :ok -> session |> Work.Session.Changeset.pin_worker_job(job, digest) |> Repo.update!()
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp pin_locked(session, _installation, _revision, _job, _digest) do
    case validate(session) do
      {:ok, pinned} -> pinned
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp unplaced(session) do
    if unstarted?(session), do: :ok, else: {:error, :coop_worker_job_requires_new_session}
  end

  @doc """
  Whether no worker ever took the session: it was never placed, so no worker
  holds its job and nothing ran under its authority.
  """
  @spec unstarted?(Work.Session.t()) :: boolean()
  def unstarted?(%Work.Session{coop_session_id: nil, cleanup_status: :active} = session),
    do: not Repo.exists?(Placement.Query.by_session_id(session.id))

  def unstarted?(_session), do: false
end
