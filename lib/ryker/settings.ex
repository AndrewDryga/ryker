defmodule Ryker.Settings do
  @moduledoc """
  Typed durable product settings behind one installation identity.

  Every domain row is edited through the same write path: the caller is the
  authenticated local settings boundary, the expected global revision must
  match under a transaction lock, the typed changeset must validate as a whole,
  a normalized no-op costs nothing, and every real change records an edit
  receipt with a content fingerprint. A failed database read is never an
  absent setting: only a missing installation row means "not initialized".
  """
  alias Ryker.Accounting
  alias Ryker.AdvisoryLock
  alias Ryker.CanonicalJSON
  alias Ryker.CoopFleet
  alias Ryker.Crypto
  alias Ryker.Emisar
  alias Ryker.Repo
  alias Ryker.Settings.{Edit, EmisarConnection}
  alias Ryker.Settings.Environment
  alias Ryker.Settings.{EnvironmentRepository, GitHub, GitHubBinding}
  alias Ryker.Settings.{Installation, Learning}
  alias Ryker.Settings.PricingRate
  alias Ryker.Settings.{Publication, Report}
  alias Ryker.Settings.Repository
  alias Ryker.Settings.{Retention, RetentionImpact}
  alias Ryker.Settings.{Validation, WebhookSource}
  alias Ryker.Slack
  alias Ryker.Work

  @actor "control-plane:local"
  # How a person signs in to the console (`Ryker.ControlPlane.Actor`): with a link from Slack,
  # the host or an invite, or through Tailscale Serve or Cloudflare Access.
  @console_sign_ins ~w(slack_operator invite owner tailscale cloudflare)
  @lock_tag "ryker-settings"
  @day 86_400
  # Keeping routing or work examples for training is off until a person turns it on.
  @retention_defaults %{
    operational_data_seconds: 30 * @day,
    conversation_memory_seconds: 90 * @day,
    closed_work_seconds: 30 * @day,
    episode_history_seconds: 30 * @day,
    audit_data_seconds: 30 * @day,
    routing_examples_enabled: false,
    routing_examples_seconds: 365 * @day,
    work_examples_enabled: false,
    work_examples_seconds: 365 * @day
  }
  @retention_fields Map.keys(@retention_defaults)
  @application_failures [:assembly_failed, :runtime_start_failed]
  # What a preset's form writes (`put_work_preset/3`).
  @preset_fields [:name, :edits, :lead, :lead_prompt, :roles]
  # Each kind of item a list of settings holds: the snapshot list it is in,
  # the field that names it, and the changeset module that writes it.
  @items %{
    EmisarConnection => {:emisar_connections, :ref, EmisarConnection.Changeset},
    Environment => {:environments, :ref, Environment.Changeset},
    GitHubBinding => {:github_bindings, :name, GitHubBinding.Changeset},
    PricingRate => {:pricing_rates, :id, PricingRate.Changeset},
    Repository => {:repositories, :ref, Repository.Changeset},
    WebhookSource => {:webhook_sources, :name, WebhookSource.Changeset}
  }
  @type snapshot :: %{
          installation: Installation.t(),
          retention: Retention.t(),
          slack: __MODULE__.Slack.t(),
          work: __MODULE__.Work.t(),
          github: GitHub.t(),
          publication: Publication.t(),
          emisar_connections: [EmisarConnection.t()],
          report: Report.t(),
          learning: Learning.t(),
          repositories: [Repository.t()],
          environments: [Environment.t()],
          github_bindings: [GitHubBinding.t()],
          webhook_sources: [WebhookSource.t()],
          pricing_rates: [PricingRate.t()]
        }

  @typedoc """
  What a settings write answers: the snapshot after it, or why it changed
  nothing. `:settings_forbidden` names an actor who may not change settings,
  `{:invalid_settings, errors}` a value or reference the change refused,
  `{:settings_conflict, snapshot}` settings saved past `expected_revision`
  (with what is current), and `:settings_not_initialized` an installation
  never set up. `expected_revision` is the revision the change was made
  against, or `:current` for one that cannot conflict.
  """
  @type write_result ::
          {:ok, snapshot()}
          | {:error,
             :settings_forbidden
             | :settings_not_initialized
             | {:invalid_settings, keyword()}
             | {:settings_conflict, snapshot()}
             | term()}

  @typedoc "The revision a change was made against, or `:current`."
  @type revision :: non_neg_integer() | :current

  @doc "The retention limits a new installation starts with, in seconds by field."
  @spec retention_defaults() :: map()
  def retention_defaults, do: @retention_defaults

  @doc """
  Runs several settings writes as one change.

  The writes `operation` makes commit together or not at all, and the runtime
  hears the saved revision once, after the commit (`subscribe/0`).
  `operation` returns `{:ok, value}` or `{:error, reason}`; an error rolls
  every write back.
  """
  @spec atomically((-> {:ok, term()} | {:error, term()})) :: {:ok, term()} | {:error, term()}
  def atomically(operation) when is_function(operation, 0) do
    Repo.transaction(fn ->
      case operation.() do
        {:ok, value} -> value
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  @doc "Fence a settings-dependent write against configuration changes until its transaction commits."
  @spec synchronize_in_transaction() :: :ok | {:error, term()}
  def synchronize_in_transaction do
    if Repo.in_transaction?(),
      do: AdvisoryLock.hold(@lock_tag, :shared),
      else: {:error, :settings_transaction_required}
  end

  @doc """
  The current consistent snapshot, or an explicit not-initialized error.

  The snapshot is fourteen reads, each seeing whatever had committed before
  it: a fetch during an import could return the binding without its
  repository, and the runtime built from it ran without GitHub (2026-10-04
  review). Every write moves the revision, so a read that finds it unchanged
  at the end saw no write land in between. One that finds it moved reads again
  under the settings lock, shared, which waits for a write in flight and lets
  none start until it is done.
  """
  @spec fetch() :: {:ok, snapshot()} | {:error, :settings_not_initialized}
  def fetch do
    case read() do
      {:ok, snapshot} ->
        if moved?(snapshot.installation), do: read_locked(), else: {:ok, snapshot}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp read do
    case Repo.fetch(Installation.Query.all()) do
      {:ok, installation} -> {:ok, load(installation)}
      {:error, :not_found} -> {:error, :settings_not_initialized}
    end
  end

  defp moved?(%Installation{revision: revision}),
    do: Repo.one(Installation.Query.select_revision()) != revision

  defp read_locked do
    {:ok, fetched} =
      Repo.transaction(fn ->
        AdvisoryLock.hold!(@lock_tag, :shared)
        read()
      end)

    fetched
  end

  @doc "The current settings snapshot; raises when there are none (`fetch/0`)."
  @spec fetch!() :: snapshot()
  def fetch! do
    case fetch() do
      {:ok, snapshot} -> snapshot
      {:error, reason} -> raise ArgumentError, "settings unavailable: #{inspect(reason)}"
    end
  end

  @doc """
  The enrolled worker workspace Work runs in, or nil when none is selected.

  The recovery surfaces ask this once per blocked row; loading the whole
  settings snapshot for one string would make a failures page pay fourteen
  queries a row for it.
  """
  @spec worker_workspace_ref() :: String.t() | nil
  def worker_workspace_ref, do: Repo.one(__MODULE__.Work.Query.select_workspace_ref())

  @doc """
  The GitHub API the installation's App talks to.

  Every repository file Ryker reads asks this; it read the whole settings
  snapshot for this one string on each file (2026-10-04 review).
  """
  @spec github_api_url() :: String.t()
  def github_api_url, do: Repo.one(GitHub.Query.select_api_url()) || %GitHub{}.api_url

  @doc "Procedures enabled for the installation or the Work session’s environment."
  @spec enabled_skills(String.t() | nil) :: [map()]
  def enabled_skills(environment_ref) do
    case Repo.one(__MODULE__.Work.Query.skill_selections(environment_ref)) do
      {installed, global, local} ->
        names = global ++ (local || [])
        Enum.filter(Ryker.Skills.catalog(installed), &(&1["name"] in names))

      nil ->
        []
    end
  end

  @doc "The default environment of a settings snapshot, or nil when none is chosen."
  @spec default_environment(snapshot()) :: Environment.t() | nil
  def default_environment(snapshot), do: Enum.find(snapshot.environments, & &1.is_default)

  @doc """
  Whether `value` names an adapter as settings name one: a GitHub binding, a
  webhook source or a transport (`Validation.adapter_name_pattern/0`).
  """
  @spec adapter_name?(term()) :: boolean()
  def adapter_name?(value),
    do: is_binary(value) and Regex.match?(Validation.adapter_name_pattern(), value)

  @doc "The ref of a settings snapshot's default environment, or nil when none is chosen."
  @spec default_environment_ref(snapshot()) :: String.t() | nil
  def default_environment_ref(snapshot) do
    case default_environment(snapshot) do
      %Environment{ref: ref} -> ref
      nil -> nil
    end
  end

  @doc "The environment `ref` names in a settings snapshot, or nil."
  @spec environment(snapshot(), String.t() | nil) :: Environment.t() | nil
  def environment(snapshot, ref), do: find_item(snapshot, Environment, ref)

  @doc """
  The configured name and description of the pinned environment, for model
  context. Labels do not add repositories, credentials or mutation authority.
  An absent environment stays absent; this never substitutes the default.
  """
  @spec model_environment(String.t() | nil) :: map() | nil
  def model_environment(nil), do: nil

  def model_environment(ref) when is_binary(ref) do
    case Repo.peek(Environment.Query.by_ref(ref)) do
      %Environment{ref: ref, display_name: name, description: description} ->
        %{"ref" => ref, "name" => name, "description" => description}
        |> Map.reject(fn {_key, value} -> is_nil(value) end)

      nil ->
        nil
    end
  end

  @doc """
  The repositories work pinned to `repository_ref` in the environment `ref`
  may change: its own, and any other its environment lets it write.
  """
  @spec writable_repositories(snapshot(), String.t() | nil, String.t() | nil) :: [String.t()]
  def writable_repositories(snapshot, ref, repository_ref) do
    writable =
      case is_binary(ref) && environment(snapshot, ref) do
        %Environment{} = environment -> Environment.writable_refs(environment)
        _none -> []
      end

    [repository_ref | writable] |> Enum.reject(&is_nil/1) |> Enum.uniq()
  end

  @doc """
  The environment GitHub events for a repository run in.

  The first environment (by ref) whose default repository it is, else the
  first that may change it, else the first that holds it, else nil: the
  repository then runs on its own.
  """
  @spec environment_for_repository([Environment.t()], String.t()) :: Environment.t() | nil
  def environment_for_repository(environments, repository_ref) do
    ordered = Enum.sort_by(environments, & &1.ref)

    Enum.find(ordered, &(List.first(Environment.repository_refs(&1)) == repository_ref)) ||
      Enum.find(ordered, &(repository_ref in Environment.writable_refs(&1))) ||
      Enum.find(ordered, &(repository_ref in Environment.repository_refs(&1)))
  end

  @doc "Creates the single installation identity and typed defaults exactly once."
  def initialize(actor_ref) do
    with :ok <- authorize(actor_ref) do
      transaction(fn -> initialize_locked(actor_ref) end)
    end
  end

  defp initialize_locked(actor_ref) do
    # The lock fences simultaneous first saves so they agree on one identity.
    lock!()

    case Repo.fetch(Installation.Query.all()) do
      {:ok, %Installation{} = installation} -> load(installation)
      {:error, :not_found} -> insert_installation!(generate_host_ref(), actor_ref)
    end
  end

  @doc """
  Whether the newest revision is a person's save, from the control plane or
  from Slack, rather than GitHub's webhook or repository setup recording its
  progress. Only a person's save is announced as being applied: setup writes a
  revision per step, and announcing each one blinked a notice on every
  settings page for as long as setup ran.
  """
  @spec saved_by_person?(snapshot()) :: boolean()
  def saved_by_person?(%{installation: %{saved_by: saved_by}}), do: person?(saved_by)

  defp person?(@actor), do: true
  defp person?("control-plane:" <> person), do: console_person?(person)
  defp person?("slack:user:" <> _user_ref), do: true
  defp person?(_system), do: false

  # `<sign-in>:<login>`: someone signed in to the console.
  defp console_person?(person) do
    case String.split(person, ":", parts: 2) do
      [sign_in, login] when sign_in in @console_sign_ins -> byte_size(login) in 1..200
      _other -> false
    end
  end

  @doc """
  Whether the runtime has applied the snapshot's revision: `:applied`,
  `:pending`, or `{:failed, code}` with the reason it could not.
  """
  @spec application_status(snapshot()) :: :pending | :applied | {:failed, atom()}
  def application_status(%{installation: installation}) do
    cond do
      is_binary(installation.failure_code) ->
        {:failed, String.to_existing_atom(installation.failure_code)}

      installation.applied_revision == installation.revision ->
        :applied

      true ->
        :pending
    end
  end

  @doc "Records the outcome of applying exactly the current revision to the runtime."
  def record_application(revision, result) when is_integer(revision) and revision > 0 do
    with {:ok, failure_code} <- application_result(result),
         {:ok, :ok} <- transaction(fn -> record_application_locked(revision, failure_code) end) do
      broadcast_settings_applied(revision)
    end
  end

  def record_application(_revision, _result), do: {:error, :invalid_settings_application_result}

  defp record_application_locked(revision, failure_code) do
    lock!()

    case Repo.fetch(Installation.Query.all()) do
      {:error, :not_found} ->
        Repo.rollback(:settings_not_initialized)

      {:ok, %Installation{revision: ^revision} = installation} ->
        changes =
          if failure_code,
            do: %{failure_code: Atom.to_string(failure_code)},
            else: %{applied_revision: revision, failure_code: nil}

        installation |> Ecto.Changeset.change(changes) |> Repo.update!()
        :ok

      {:ok, %Installation{}} ->
        Repo.rollback(:settings_revision_changed)
    end
  end

  defp application_result(:ok), do: {:ok, nil}

  defp application_result({:error, code}) when code in @application_failures,
    do: {:ok, code}

  defp application_result(_result), do: {:error, :invalid_settings_application_result}

  # Retention -----------------------------------------------------------------

  @doc """
  What saving these retention limits would do, without saving them:
  `{:ok, %{proposed, shortened_fields, impact, confirmation, current_revision}}`.
  A save that shortens a limit must carry `confirmation` (`save_retention/4`).
  """
  @spec preview_retention(map(), revision()) :: {:ok, map()} | {:error, term()}
  def preview_retention(attributes, expected_revision) do
    with {:ok, attributes} <- Validation.attributes(attributes, @retention_fields) do
      transaction(fn -> retention_preview(current!(expected_revision), attributes) end)
    end
  end

  defp retention_preview(snapshot, attributes) do
    proposed = retention_target!(snapshot.retention, attributes)

    %{
      confirmation: retention_confirmation(proposed, snapshot.installation.revision),
      current_revision: snapshot.installation.revision,
      impact: RetentionImpact.estimate(snapshot.retention, proposed),
      proposed: proposed,
      shortened_fields: shortened_fields(snapshot.retention, proposed)
    }
  end

  @doc """
  Saves the retention limits. One that shortens a limit needs the
  `confirmation` its preview gave (`preview_retention/2`), or answers
  `{:error, :retention_impact_confirmation_required}`; otherwise
  `t:write_result/0`.
  """
  @spec save_retention(map(), revision(), String.t(), String.t() | nil) :: write_result()
  def save_retention(attributes, expected_revision, actor_ref, confirmation \\ nil) do
    with :ok <- authorize(actor_ref),
         {:ok, attributes} <- Validation.attributes(attributes, @retention_fields) do
      save(:retention, expected_revision, actor_ref, fn snapshot ->
        retention_change(
          snapshot,
          retention_target!(snapshot.retention, attributes),
          confirmation
        )
      end)
    end
  end

  defp retention_change(snapshot, proposed, confirmation) do
    shortened = shortened_fields(snapshot.retention, proposed)

    cond do
      proposed == Map.take(snapshot.retention, @retention_fields) ->
        :unchanged

      shortened != [] and
          confirmation != retention_confirmation(proposed, snapshot.installation.revision) ->
        Repo.rollback(:retention_impact_confirmation_required)

      true ->
        snapshot.retention |> Ecto.Changeset.change(proposed) |> Repo.update!()
        {:changed, proposed}
    end
  end

  defp retention_target!(current, attributes) do
    proposed = current |> Map.take(@retention_fields) |> Map.merge(attributes)

    case Validation.retention(proposed) do
      {:ok, values} -> values
      {:error, reason} -> Repo.rollback({:invalid_settings, reason})
    end
  end

  defp shortened_fields(current, proposed) do
    @retention_fields
    |> Enum.filter(&shortened?(&1, current, proposed))
    |> Enum.sort()
  end

  # Turning off keeping routing or work examples deletes the ones kept, so it
  # asks first, like a shorter limit. While none are kept, a shorter limit for
  # them deletes nothing and asks nothing.
  defp shortened?(:routing_examples_enabled, current, proposed),
    do: current.routing_examples_enabled and not proposed.routing_examples_enabled

  defp shortened?(:routing_examples_seconds, current, proposed) do
    current.routing_examples_enabled and
      proposed.routing_examples_seconds < current.routing_examples_seconds
  end

  defp shortened?(:work_examples_enabled, current, proposed),
    do: current.work_examples_enabled and not proposed.work_examples_enabled

  defp shortened?(:work_examples_seconds, current, proposed) do
    current.work_examples_enabled and
      proposed.work_examples_seconds < current.work_examples_seconds
  end

  defp shortened?(field, current, proposed),
    do: Map.fetch!(proposed, field) < Map.fetch!(current, field)

  defp retention_confirmation(proposed, revision) do
    CanonicalJSON.digest(%{"revision" => revision, "retention" => stringify(proposed)})
  end

  # Singleton domains ---------------------------------------------------------

  @doc """
  Saves the Slack settings: the workspace and bot, operators, room naming and
  default participation. Returns `t:write_result/0`.
  """
  @spec save_slack(map(), revision(), String.t()) :: write_result()
  def save_slack(attributes, expected_revision, actor_ref) do
    save_singleton(:slack, __MODULE__.Slack.Changeset, attributes, expected_revision, actor_ref)
  end

  @doc """
  Saves the GitHub App settings: the App, its API address and whether new
  repositories are added. Returns `t:write_result/0`.
  """
  @spec save_github(map(), revision(), String.t()) :: write_result()
  def save_github(attributes, expected_revision, actor_ref),
    do: save_singleton(:github, GitHub.Changeset, attributes, expected_revision, actor_ref)

  @doc """
  Saves whether tasks publish draft pull requests, and their branch prefix.
  Returns `t:write_result/0`.
  """
  @spec save_publication(map(), revision(), String.t()) :: write_result()
  def save_publication(attributes, expected_revision, actor_ref) do
    save_singleton(:publication, Publication.Changeset, attributes, expected_revision, actor_ref)
  end

  @doc "Saves the day, time and time zone shared by weekly reports."
  @spec save_report(map(), revision(), String.t()) :: write_result()
  def save_report(attributes, expected_revision, actor_ref),
    do: save_singleton(:report, Report.Changeset, attributes, expected_revision, actor_ref)

  @doc "Saves one Work environment's weekly report destination."
  def save_environment_report(ref, attributes, expected_revision, actor_ref) do
    with :ok <- authorize(actor_ref),
         {:ok, attributes} <-
           Validation.attributes(attributes, Environment.Changeset.weekly_report_fields()) do
      save(:environments, expected_revision, actor_ref, fn snapshot ->
        current = environment(snapshot, ref) || Repo.rollback(:settings_item_not_found)

        channel =
          Map.get(attributes, :weekly_report_channel_ref, current.weekly_report_channel_ref)

        workspace = snapshot.slack.workspace_ref
        joined = snapshot.slack.enabled and report_channel_joined?(workspace, channel)

        changeset =
          Environment.Changeset.update_weekly_report(current, attributes, workspace, joined)

        write_changeset(current, changeset)
      end)
    end
  end

  @doc "Pins the settings version during the final creation of a report."
  def lock_weekly_report_configuration do
    lock!()
  end

  defp report_channel_joined?(workspace, channel)
       when is_binary(workspace) and is_binary(channel) and byte_size(channel) > 0 do
    workspace
    |> Slack.ChannelMembership.Query.by_channel(channel)
    |> Slack.ChannelMembership.Query.joined_internal()
    |> Repo.exists?()
  end

  defp report_channel_joined?(_workspace, _channel), do: false

  @doc "Saves whether Ryker learns from conversations. Returns `t:write_result/0`."
  @spec save_learning(map(), revision(), String.t()) :: write_result()
  def save_learning(attributes, expected_revision, actor_ref),
    do: save_singleton(:learning, Learning.Changeset, attributes, expected_revision, actor_ref)

  @doc """
  Saves the Work settings: model accounts, ready routing sessions and local
  routing. Returns `t:write_result/0`.
  """
  @spec save_work(map(), revision(), String.t()) :: write_result()
  def save_work(attributes, expected_revision, actor_ref) do
    with :ok <- authorize(actor_ref),
         {:ok, attributes} <-
           Validation.attributes(attributes, __MODULE__.Work.Changeset.fields()) do
      save(:work, expected_revision, actor_ref, fn snapshot ->
        changeset = __MODULE__.Work.Changeset.update(snapshot.work, attributes, snapshot)
        write_changeset(snapshot.work, validate_work_presets(changeset))
      end)
    end
  end

  @doc "Install the exact skill a console operator previewed, or update it from the same GitHub file."
  @spec install_skill(map(), revision(), String.t()) :: write_result()
  def install_skill(skill, revision, actor) do
    update_skill_catalog(revision, actor, &Ryker.Skills.install(&1, skill))
  end

  @doc "Save a local edition of a skill under its stable name."
  def edit_skill(name, document, revision, actor) do
    update_skill_catalog(revision, actor, &Ryker.Skills.edit(&1, name, document))
  end

  defp update_skill_catalog(revision, actor, update) do
    with :ok <- authorize(actor) do
      save(:work, revision, actor, &apply_skill_update(&1.work, update))
    end
  end

  defp apply_skill_update(work, update) do
    case update.(work.installed_skills) do
      {:ok, installed} -> write_installed_skills(work, installed)
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  @doc "Remove a skill once every scope has stopped selecting it."
  @spec remove_skill(String.t(), revision(), String.t()) :: write_result()
  def remove_skill(name, revision, actor) do
    with :ok <- authorize(actor) do
      save(:work, revision, actor, &remove_unused_skill(&1, name))
    end
  end

  defp remove_unused_skill(snapshot, name) do
    environments =
      for env <- snapshot.environments, name in env.enabled_skills, do: env.display_name

    scopes =
      if name in snapshot.work.enabled_skills,
        do: ["installation-wide" | environments],
        else: environments

    cond do
      Ryker.Skills.bundled?(name) ->
        Repo.rollback(:bundled_skill)

      name not in Ryker.Skills.names(snapshot.work.installed_skills) ->
        Repo.rollback(:unknown_skill)

      scopes != [] ->
        Repo.rollback({:skill_in_use, scopes})

      true ->
        write_installed_skills(
          snapshot.work,
          Map.delete(snapshot.work.installed_skills, name)
        )
    end
  end

  defp write_installed_skills(work, installed) do
    write_changeset(work, __MODULE__.Work.Changeset.install_skills(work, installed))
  end

  @doc """
  Adds a preset built under Settings › Models › Presets, or saves over the
  saved one `edits` names. A saved preset keeps its name, and a new one may
  not take a saved one's. Returns `t:write_result/0`.
  """
  @spec put_work_preset(map(), revision(), String.t()) :: write_result()
  def put_work_preset(attributes, expected_revision, actor_ref) do
    with :ok <- authorize(actor_ref),
         {:ok, attributes} <- Validation.attributes(attributes, @preset_fields) do
      save(:work, expected_revision, actor_ref, &put_preset(&1, attributes))
    end
  end

  defp put_preset(snapshot, attributes) do
    presets = snapshot.work.presets || %{}
    edits = Map.get(attributes, :edits)
    attributes = if edits, do: Map.put(attributes, :name, edits), else: attributes
    name = Map.get(attributes, :name)

    if is_nil(edits) and is_map_key(presets, name),
      do: Repo.rollback({:invalid_settings, [name: :already_bound]})

    case CoopFleet.PresetCatalog.build(attributes, snapshot.work.model_accounts) do
      {:ok, recipe} -> write_presets(snapshot, Map.put(presets, name, recipe))
      {:error, errors} -> Repo.rollback({:invalid_settings, errors})
    end
  end

  @doc """
  Removes a saved preset. One that code reviews or code changes run stays,
  refused as `{:presets, :in_use}`. Returns `t:write_result/0`.
  """
  @spec delete_work_preset(String.t(), revision(), String.t()) :: write_result()
  def delete_work_preset(name, expected_revision, actor_ref) do
    with :ok <- authorize(actor_ref) do
      save(:work, expected_revision, actor_ref, &delete_preset(&1, name))
    end
  end

  defp delete_preset(snapshot, name) do
    presets = snapshot.work.presets || %{}

    if is_map_key(presets, name),
      do: write_presets(snapshot, Map.delete(presets, name)),
      else: Repo.rollback({:invalid_settings, [name: :unknown]})
  end

  # A preset is saved with the rest of the Work settings, so code reviews and
  # code changes are checked against what it becomes. What that leaves them
  # unable to run is said at the part of the preset to change.
  defp write_presets(snapshot, presets) do
    changeset =
      snapshot.work
      |> __MODULE__.Work.Changeset.update(%{presets: presets}, snapshot)
      |> validate_work_presets()

    case Validation.errors(changeset) do
      [] -> write_changeset(snapshot.work, changeset)
      errors -> Repo.rollback({:invalid_settings, Enum.map(errors, &preset_error/1)})
    end
  end

  # Code reviews can't change files, so a preset they run keeps every role read-only.
  defp preset_error({:code_review_preset, :invalid}), do: {:roles, :read_only}
  defp preset_error({:presets, :length}), do: {:name, :length}
  defp preset_error(error), do: error

  defp validate_work_presets(changeset) do
    accounts = Ecto.Changeset.get_field(changeset, :model_accounts)
    presets = Ecto.Changeset.get_field(changeset, :presets)

    results =
      for field <- [:contributor_preset, :code_review_preset],
          Enum.any?([field, :model_accounts, :presets], &Map.has_key?(changeset.changes, &1)),
          name = Ecto.Changeset.get_field(changeset, field),
          is_binary(name) do
        read_only = field == :code_review_preset
        {field, CoopFleet.PresetCatalog.resolve(name, presets, accounts, read_only)}
      end

    __MODULE__.Work.Changeset.check_presets(changeset, results)
  end

  @doc """
  Sets the installation-wide participation default from a Slack operator command.

  The Slack surface has no editor draft to protect, so it writes against the
  revision it reads under the same lock; the authorization check is the operator
  membership saved in these settings, never the Slack payload's own claim.
  Returns `t:write_result/0`.
  """
  @spec save_default_participation(:mentions | :proactive | :shadow, String.t()) ::
          write_result()
  def save_default_participation(value, actor_ref)
      when value in [:mentions, :proactive, :shadow] do
    with :ok <- authorize(actor_ref) do
      save(:slack, :current, actor_ref, fn snapshot ->
        write_changeset(
          snapshot.slack,
          __MODULE__.Slack.Changeset.update(
            snapshot.slack,
            %{default_participation: value},
            snapshot
          )
        )
      end)
    end
  end

  def save_default_participation(_value, _actor_ref),
    do: {:error, {:invalid_settings, [{:default_participation, :inclusion}]}}

  defp save_singleton(domain, section, attributes, expected_revision, actor_ref) do
    with :ok <- authorize(actor_ref),
         {:ok, attributes} <- Validation.attributes(attributes, section.fields()) do
      save(domain, expected_revision, actor_ref, fn snapshot ->
        current = Map.fetch!(snapshot, domain)
        write_changeset(current, section.update(current, attributes, snapshot))
      end)
    end
  end

  defp write_changeset(current, changeset) do
    cond do
      not changeset.valid? ->
        Repo.rollback({:invalid_settings, Validation.errors(changeset)})

      current && changeset.changes == %{} ->
        :unchanged

      current ->
        {:changed, changeset |> Repo.update!() |> stringify()}

      true ->
        {:changed, changeset |> Repo.insert!() |> stringify()}
    end
  end

  # Collections ---------------------------------------------------------------

  @doc """
  The GitHub owner/name of the repository Ryker added as `ref`, the name people
  know it by, or nil once it is no longer added (Andrew, 2026-09-28: "why repo
  name is andrewdryga-emisar while it's andrewdryga/emisar?").
  """
  @spec github_repository(String.t()) :: String.t() | nil
  def github_repository(ref) when is_binary(ref) do
    ref
    |> Repository.Query.by_ref()
    |> Repository.Query.select_github_repositories()
    |> Repo.one()
  end

  @doc """
  The name people know a repository by: its GitHub owner/name, or the ref Ryker
  keeps once it is no longer added; nil when there is no repository.
  """
  @spec repository_name(String.t() | nil) :: String.t() | nil
  def repository_name(nil), do: nil
  def repository_name(ref) when is_binary(ref), do: github_repository(ref) || ref

  @doc "Adds a repository, or edits the one with its ref. Returns `t:write_result/0`."
  @spec put_repository(map(), revision(), String.t()) :: write_result()
  def put_repository(attributes, expected_revision, actor_ref),
    do: put_item(:repositories, Repository, attributes, expected_revision, actor_ref)

  @doc """
  Saves a change to a repository that is still added, at whatever revision
  the settings are at: a step of Ryker's own, such as setup, never conflicts
  with a person's save. A removed repository stays removed
  (`{:error, :repository_removed}`); otherwise `t:write_result/0`.
  """
  @spec update_repository(String.t(), map(), String.t()) :: write_result()
  def update_repository(ref, attributes, actor_ref) when is_binary(ref) do
    with :ok <- authorize(actor_ref),
         attributes = Map.put(attributes, :ref, ref),
         {:ok, attributes} <- Validation.attributes(attributes, Repository.Changeset.fields()) do
      save(:repositories, :current, actor_ref, &update_found_repository(&1, ref, attributes))
    end
  end

  defp update_found_repository(snapshot, ref, attributes) do
    case find_item(snapshot, Repository, ref) do
      nil ->
        Repo.rollback(:repository_removed)

      current ->
        write_changeset(current, Repository.Changeset.update(current, attributes, snapshot))
    end
  end

  @doc """
  Removes a repository. Its requests, usage and learned topics keep its ref,
  so the name it was known by is kept (`removed_repository_names`) and they
  still read owner/repo. Returns `t:write_result/0`.
  """
  @spec delete_repository(String.t(), revision(), String.t()) :: write_result()
  def delete_repository(ref, expected_revision, actor_ref) do
    with :ok <- authorize(actor_ref) do
      save(:repositories, expected_revision, actor_ref, fn snapshot ->
        repository = find_item(snapshot, Repository, ref)
        deleted = delete_found(Repository, repository, snapshot)
        keep_removed_name!(repository)
        deleted
      end)
    end
  end

  defp keep_removed_name!(%Repository{ref: ref} = repository) do
    case Enum.find(
           [repository.github_repository, repository.display_name],
           &(&1 not in [nil, ""])
         ) do
      nil ->
        :ok

      name ->
        Repo.insert_all(
          "removed_repository_names",
          [%{ref: ref, name: name, inserted_at: DateTime.utc_now()}],
          on_conflict: {:replace, [:name, :inserted_at]},
          conflict_target: :ref
        )

        :ok
    end
  end

  @doc """
  Creates or edits one environment.

  `repositories` lists its repository refs, the default first, and `access`
  maps a repository ref to `:read_write`, which a task may change, or
  `:read_only`, which work only reads; see `Ryker.Settings.Environment`.
  Making an environment the default takes the default from whichever
  environment had it, in the same revision. Returns `t:write_result/0`.
  """
  @spec put_environment(map(), revision(), String.t()) :: write_result()
  def put_environment(attributes, expected_revision, actor_ref),
    do: put_item(:environments, Environment, attributes, expected_revision, actor_ref)

  @doc """
  Removes an environment no Slack channel or webhook source selects. Returns
  `t:write_result/0`.
  """
  @spec delete_environment(String.t(), revision(), String.t()) :: write_result()
  def delete_environment(ref, expected_revision, actor_ref),
    do: delete_item(:environments, Environment, ref, expected_revision, actor_ref)

  @doc "Adds an Emisar connection, or edits the one with its ref. Returns `t:write_result/0`."
  @spec put_emisar_connection(map(), revision(), String.t()) :: write_result()
  def put_emisar_connection(attributes, expected_revision, actor_ref),
    do: put_item(:emisar, EmisarConnection, attributes, expected_revision, actor_ref)

  @doc """
  Removes an Emisar connection nothing still names, and its token with it,
  in one change. Returns `t:write_result/0`.
  """
  @spec delete_emisar_connection(String.t(), revision(), String.t()) :: write_result()
  def delete_emisar_connection(ref, expected_revision, actor_ref) do
    atomically(fn ->
      with {:ok, snapshot} <-
             delete_item(:emisar, EmisarConnection, ref, expected_revision, actor_ref),
           :ok <- Ryker.Credentials.delete(:emisar, ref, actor_ref),
           do: {:ok, snapshot}
    end)
  end

  @doc "Adds a GitHub binding, or edits the one with its name. Returns `t:write_result/0`."
  @spec put_github_binding(map(), revision(), String.t()) :: write_result()
  def put_github_binding(attributes, expected_revision, actor_ref),
    do: put_item(:github, GitHubBinding, attributes, expected_revision, actor_ref)

  @doc "Removes a GitHub binding. Returns `t:write_result/0`."
  @spec delete_github_binding(String.t(), revision(), String.t()) :: write_result()
  def delete_github_binding(name, expected_revision, actor_ref),
    do: delete_item(:github, GitHubBinding, name, expected_revision, actor_ref)

  @doc "Adds a webhook source, or edits the one with its name. Returns `t:write_result/0`."
  @spec put_webhook_source(map(), revision(), String.t()) :: write_result()
  def put_webhook_source(attributes, expected_revision, actor_ref),
    do: put_item(:webhooks, WebhookSource, attributes, expected_revision, actor_ref)

  @doc "Removes a webhook source. Returns `t:write_result/0`."
  @spec delete_webhook_source(String.t(), revision(), String.t()) :: write_result()
  def delete_webhook_source(name, expected_revision, actor_ref),
    do: delete_item(:webhooks, WebhookSource, name, expected_revision, actor_ref)

  @doc "Adds a model price, or edits the one with its id. Returns `t:write_result/0`."
  @spec put_pricing_rate(map(), revision(), String.t()) :: write_result()
  def put_pricing_rate(attributes, expected_revision, actor_ref),
    do: put_item(:pricing, PricingRate, attributes, expected_revision, actor_ref)

  @doc "Removes a model price. Returns `t:write_result/0`."
  @spec delete_pricing_rate(String.t(), revision(), String.t()) :: write_result()
  def delete_pricing_rate(id, expected_revision, actor_ref),
    do: delete_item(:pricing, PricingRate, id, expected_revision, actor_ref)

  defp put_item(domain, schema, attributes, expected_revision, actor_ref) do
    {_collection, key, section} = Map.fetch!(@items, schema)

    with :ok <- authorize(actor_ref),
         {:ok, attributes} <- Validation.attributes(attributes, section.fields()) do
      save(domain, expected_revision, actor_ref, fn snapshot ->
        current = find_item(snapshot, schema, Map.get(attributes, key))
        write_item(current, item_changeset(section, current, attributes, snapshot))
      end)
    end
  end

  defp item_changeset(Environment.Changeset, nil, %{ref: ref} = attributes, snapshot) do
    if is_binary(ref) and Repo.exists?(Environment.Query.retained_report_history(ref)) do
      Repo.rollback({:invalid_settings, [ref: :retained_history]})
    end

    Environment.Changeset.insert(attributes, snapshot)
  end

  defp item_changeset(section, nil, attributes, snapshot),
    do: section.insert(attributes, snapshot)

  defp item_changeset(section, current, attributes, snapshot),
    do: section.update(current, attributes, snapshot)

  defp find_item(snapshot, schema, value) do
    {collection, key, _section} = Map.fetch!(@items, schema)
    Enum.find(Map.fetch!(snapshot, collection), &(Map.fetch!(&1, key) == value))
  end

  defp item_key(schema), do: @items |> Map.fetch!(schema) |> elem(1)

  # An environment's repositories are rows of their own, written beside it.
  defp write_item(current, %Ecto.Changeset{data: %Environment{}} = changeset),
    do: write_environment(current, changeset)

  defp write_item(current, changeset), do: write_changeset(current, changeset)

  defp write_environment(current, changeset) do
    cond do
      not changeset.valid? ->
        Repo.rollback({:invalid_settings, Validation.errors(changeset)})

      current && changeset.changes == %{} ->
        :unchanged

      true ->
        now = DateTime.utc_now()
        ref = Ecto.Changeset.get_field(changeset, :ref)

        # The partial unique index allows one default, so the previous one
        # yields before this row claims it.
        if Ecto.Changeset.get_change(changeset, :is_default) == true do
          Repo.update_all(Environment.Query.other_defaults(ref),
            set: [is_default: false, updated_at: now]
          )
        end

        changeset = Ecto.Changeset.force_change(changeset, :updated_at, now)

        environment =
          if current,
            do: Repo.update!(changeset),
            else: changeset |> Ecto.Changeset.force_change(:inserted_at, now) |> Repo.insert!()

        rows = replace_environment_repositories!(current, changeset)

        {:changed,
         environment
         |> Map.take(Environment.Changeset.fields() -- [:repositories, :access])
         |> Map.put(:repositories, Enum.map(rows, &elem(&1, 0)))
         |> Map.put(:access, Map.new(rows))
         |> stringify()}
    end
  end

  # The environment's repositories as saved now, the default first:
  # [{ref, access}].
  defp replace_environment_repositories!(current, changeset) do
    ref = Ecto.Changeset.get_field(changeset, :ref)

    case Ecto.Changeset.fetch_change(changeset, :repository_rows) do
      {:ok, rows} ->
        Repo.delete_all(EnvironmentRepository.Query.by_environment(ref))

        entries =
          for {{repository_ref, access}, position} <- Enum.with_index(rows) do
            %{
              access: access,
              environment_ref: ref,
              position: position,
              repository_ref: repository_ref
            }
          end

        Repo.insert_all(EnvironmentRepository, entries)

        rows

      :error ->
        if current,
          do: Enum.map(current.repositories, &{&1.repository_ref, &1.access}),
          else: []
    end
  end

  defp delete_item(domain, schema, value, expected_revision, actor_ref) do
    with :ok <- authorize(actor_ref) do
      save(domain, expected_revision, actor_ref, fn snapshot ->
        delete_found(schema, find_item(snapshot, schema, value), snapshot)
      end)
    end
  end

  defp delete_found(schema, nil, _snapshot),
    do: Repo.rollback({:invalid_settings, [{item_key(schema), :unknown}]})

  defp delete_found(schema, item, snapshot) do
    case deletable(item, snapshot) do
      :ok -> :ok
      {:error, reason} -> Repo.rollback({:invalid_settings, reason})
    end

    Repo.delete!(item)
    {:changed, %{"deleted" => stringify(Map.fetch!(item, item_key(schema)))}}
  end

  @doc """
  Whether `item` may be deleted from `snapshot`: `:ok`, or the error naming
  what still uses it. A repository an environment or a GitHub binding names
  stays; so does an environment a Slack channel or a webhook source selects,
  and an Emisar connection an environment, a session not discarded or an
  approval names.
  """
  @spec deletable(struct(), map()) :: :ok | {:error, keyword()}
  def deletable(%Repository{ref: ref}, snapshot) do
    referenced =
      Enum.any?(snapshot.environments, &(ref in Environment.repository_refs(&1))) or
        Enum.any?(snapshot.github_bindings, &(&1.repository_ref == ref))

    if referenced, do: {:error, [{:ref, :referenced}]}, else: :ok
  end

  def deletable(%Environment{ref: ref}, snapshot) do
    channels = ref |> Environment.Query.selecting_channels() |> Repo.aggregate(:count)
    webhook_sources = Enum.count(snapshot.webhook_sources, &(&1.environment_ref == ref))

    if channels + webhook_sources == 0,
      do: :ok,
      else:
        {:error, [ref: {:referenced, %{channels: channels, webhook_sources: webhook_sources}}]}
  end

  def deletable(%EmisarConnection{ref: ref}, snapshot) do
    environments = Enum.count(snapshot.environments, &(&1.emisar_connection_ref == ref))
    sessions = ref |> Work.Session.Query.using_emisar_connection() |> Repo.aggregate(:count)
    approvals = ref |> Emisar.Approval.Query.by_connection() |> Repo.aggregate(:count)

    if environments + sessions + approvals == 0 do
      :ok
    else
      {:error,
       [
         ref:
           {:referenced, %{approvals: approvals, environments: environments, sessions: sessions}}
       ]}
    end
  end

  def deletable(_item, _snapshot), do: :ok

  # Shared write path ---------------------------------------------------------

  defp save(domain, expected_revision, actor_ref, operation) do
    with :ok <- expected(expected_revision) do
      transaction(fn -> save_locked(domain, expected_revision, actor_ref, operation) end)
    end
  end

  defp save_locked(domain, expected_revision, actor_ref, operation) do
    snapshot = current!(expected_revision)

    case operation.(snapshot) do
      :unchanged ->
        snapshot

      {:changed, values} ->
        record_edit!(snapshot.installation, domain, actor_ref, values)
        fetch!()
    end
  end

  defp expected(:current), do: :ok
  defp expected(revision), do: Validation.revision(revision)

  defp current!(:current) do
    lock!()

    case Repo.fetch(Installation.Query.all()) do
      {:error, :not_found} -> Repo.rollback(:settings_not_initialized)
      {:ok, %Installation{} = installation} -> load(installation)
    end
  end

  defp current!(expected_revision) do
    lock!()

    case Repo.fetch(Installation.Query.all()) do
      {:error, :not_found} ->
        Repo.rollback(:settings_not_initialized)

      {:ok, %Installation{revision: ^expected_revision} = installation} ->
        load(installation)

      {:ok, %Installation{} = installation} ->
        Repo.rollback({:settings_conflict, load(installation)})
    end
  end

  defp record_edit!(installation, domain, actor_ref, values) do
    now = DateTime.utc_now()
    revision = installation.revision + 1

    installation
    |> Ecto.Changeset.change(%{
      revision: revision,
      failure_code: nil,
      saved_by: actor_ref,
      saved_at: now
    })
    |> Repo.update!()

    Repo.insert!(%Edit{
      domain: domain,
      revision: revision,
      actor_ref: actor_ref,
      fingerprint:
        CanonicalJSON.digest(%{
          "domain" => Atom.to_string(domain),
          "values" => stringify(values)
        }),
      inserted_at: now
    })
  end

  defp insert_installation!(host_ref, actor_ref) do
    now = DateTime.utc_now()

    Repo.insert!(%Installation{
      host_ref: host_ref,
      revision: 1,
      applied_revision: 0,
      saved_by: actor_ref,
      saved_at: now,
      inserted_at: now
    })

    Repo.insert!(struct!(%Retention{id: host_ref}, @retention_defaults))

    for schema <- [__MODULE__.Slack, GitHub, Publication, Report, Learning, __MODULE__.Work] do
      Repo.insert!(struct!(schema, id: host_ref))
    end

    prices =
      Enum.map(
        Accounting.Pricing.settings_defaults(),
        &Map.merge(&1, %{id: Repo.generate_id(), revision: 1, inserted_at: now})
      )

    Repo.insert_all(PricingRate, prices,
      on_conflict: :nothing,
      conflict_target: [:execution_target, :effective_from]
    )

    Repo.insert!(%Edit{
      domain: :installation,
      revision: 1,
      actor_ref: actor_ref,
      fingerprint: CanonicalJSON.digest(%{"host_ref" => host_ref}),
      inserted_at: now
    })

    fetch!()
  end

  defp load(%Installation{host_ref: host_ref} = installation) do
    %{
      installation: installation,
      retention: Repo.fetch!(Retention.Query.by_id(host_ref)),
      slack: Repo.fetch!(__MODULE__.Slack.Query.by_id(host_ref)),
      github: Repo.fetch!(GitHub.Query.by_id(host_ref)),
      publication: Repo.fetch!(Publication.Query.by_id(host_ref)),
      emisar_connections:
        Repo.all(EmisarConnection.Query.ordered_by_ref(EmisarConnection.Query.all())),
      report: Repo.fetch!(Report.Query.by_id(host_ref)),
      learning: Repo.fetch!(Learning.Query.by_id(host_ref)),
      work: Repo.fetch!(__MODULE__.Work.Query.by_id(host_ref)),
      repositories: Repo.all(Repository.Query.ordered_by_ref(Repository.Query.all())),
      environments:
        Environment.Query.all()
        |> Environment.Query.ordered_by_ref()
        |> Environment.Query.with_preloaded_repositories()
        |> Repo.all(),
      github_bindings: Repo.all(GitHubBinding.Query.ordered_by_name(GitHubBinding.Query.all())),
      webhook_sources: Repo.all(WebhookSource.Query.ordered_by_name(WebhookSource.Query.all())),
      pricing_rates: Repo.all(PricingRate.Query.ordered_by_target(PricingRate.Query.all()))
    }
  end

  defp generate_host_ref do
    "installation:" <> Crypto.random_hex(32)
  end

  defp lock!, do: AdvisoryLock.hold!(@lock_tag)

  # A committed write is announced after the outermost commit, so a subscriber
  # that reads the revision it heard about finds it. A no-op save announces
  # the revision it left in place; the owner answers that with :unchanged.
  defp transaction(operation) do
    case Repo.transaction(operation) do
      {:ok, %{installation: %Installation{}} = snapshot} ->
        broadcast_settings_saved()
        {:ok, snapshot}

      {:ok, result} ->
        {:ok, result}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # -- PubSub ------------------------------------------------------------------

  @doc """
  Delivers `{:settings_saved, revision}` to the caller after every committed
  write, the revision current once it committed.

  The runtime owner applies a revision when it hears of one. Without this a
  save reached the database and nothing else: it sat pending until the next
  restart, while the settings page said the runtime would pick it up. Several
  writes committed together (`atomically/1`, or any transaction they share)
  are heard once.
  """
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe, do: Ryker.PubSub.subscribe(saves_topic())

  @doc "Stops the announcements `subscribe/0` started."
  def unsubscribe, do: Ryker.PubSub.unsubscribe(saves_topic())

  @doc """
  Delivers `{:settings_applied, revision}` after the runtime records applying
  a saved revision, or failing to (`record_application/2`), so a page that
  says whether the running system has caught up can say it again.
  """
  @spec subscribe_application() :: :ok | {:error, term()}
  def subscribe_application, do: Ryker.PubSub.subscribe(application_topic())

  @doc "Stops the announcements `subscribe_application/0` started."
  def unsubscribe_application, do: Ryker.PubSub.unsubscribe(application_topic())

  defp saves_topic, do: "settings"
  defp application_topic, do: "settings:application"

  # One capture however many writes the transaction made, so the commit is
  # announced once, with the revision it left.
  defp broadcast_settings_saved, do: Repo.after_commit(&broadcast_saved_revision/0)

  defp broadcast_saved_revision do
    case Repo.fetch(Installation.Query.select_revision()) do
      {:ok, revision} when is_integer(revision) ->
        Ryker.PubSub.broadcast(saves_topic(), {:settings_saved, revision})

      {:error, :not_found} ->
        :ok
    end
  end

  defp broadcast_settings_applied(revision) do
    Repo.after_commit(fn ->
      Ryker.PubSub.broadcast(application_topic(), {:settings_applied, revision})
    end)
  end

  # Anyone signed in to the console may change settings (`Ryker.ControlPlane.SignInGate`), and
  # the local console of a release before sign-in. A Slack actor is trusted only when the saved
  # settings let that person manage Ryker: chosen by name, or an admin of the saved workspace
  # while admins may (`Ryker.Slack.Operators`). The payload's own claim of who sent it is never
  # the grant.
  defp authorize(@actor), do: :ok

  defp authorize("control-plane:" <> person) do
    if console_person?(person), do: :ok, else: {:error, :settings_forbidden}
  end

  defp authorize("github:webhook"), do: :ok
  defp authorize("github:onboarding"), do: :ok

  defp authorize("slack:user:" <> user_ref) when byte_size(user_ref) in 1..255 do
    with {:ok, %__MODULE__.Slack{} = saved} <- Repo.fetch(__MODULE__.Slack.Query.all()),
         operators =
           Slack.Operators.new(
             saved.operators,
             saved.workspace_admins_manage,
             saved.workspace_ref
           ),
         true <- Slack.Operators.operator?(operators, user_ref) do
      :ok
    else
      _not_an_operator -> {:error, :settings_forbidden}
    end
  end

  defp authorize(_actor), do: {:error, :settings_forbidden}

  defp stringify(%Decimal{} = value), do: Decimal.to_string(value, :normal)
  defp stringify(%Date{} = value), do: Date.to_iso8601(value)
  defp stringify(%Time{} = value), do: Time.to_iso8601(value)
  defp stringify(%DateTime{} = value), do: DateTime.to_iso8601(value)

  defp stringify(%{__struct__: _} = struct),
    do: struct |> Map.from_struct() |> Map.drop([:__meta__]) |> stringify()

  defp stringify(%{} = map),
    do: Map.new(map, fn {key, value} -> {to_string(key), stringify(value)} end)

  defp stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)

  defp stringify(atom) when is_atom(atom) and not is_nil(atom) and not is_boolean(atom),
    do: Atom.to_string(atom)

  defp stringify(value), do: value

  # -- For the console ---------------------------------------------------------

  @doc "How many model targets one kind of work may save."
  @spec most_work_models() :: pos_integer()
  defdelegate most_work_models(), to: Ryker.Settings.Work, as: :most_models

  @doc "How many model accounts Work may save."
  @spec most_work_accounts() :: pos_integer()
  defdelegate most_work_accounts(), to: Ryker.Settings.Work, as: :most_accounts

  @doc "How many presets Settings › Models may save."
  @spec most_work_presets() :: pos_integer()
  defdelegate most_work_presets(), to: Ryker.Settings.Work, as: :most_presets

  @doc ~s(The account a model target runs on, as `provider@name`: "codex@default".)
  @spec work_account(String.t()) :: String.t()
  defdelegate work_account(target), to: Ryker.Settings.Work, as: :account

  @doc "An environment's repositories, its writable one first."
  defdelegate environment_repositories(environment),
    to: Ryker.Settings.Environment,
    as: :repository_refs

  @doc "An environment's repositories that Work may only read."
  defdelegate environment_read_only_repositories(environment),
    to: Ryker.Settings.Environment,
    as: :read_only_refs
end
