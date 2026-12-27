defmodule Ryker.Repo do
  @moduledoc """
  The one PostgreSQL repository, and the clock and error classes custody
  compares against.

  Side effects that must not outlive a rollback, such as the announcements
  open pages redraw on (`Ryker.PubSub`), wait for the commit through
  `after_commit/1`. The rule for nesting: a callback registered anywhere
  inside a transaction runs once the outermost transaction this process
  opened commits, and never if it rolls back. Emisar instead refuses a nested
  after-commit and makes the caller hoist it to the outermost transaction;
  Ryker's custody writes join whatever transaction their caller opened, often
  several levels deep, so hoisting would mean threading every announcement
  back up through every custody call, and one forgotten would announce a
  change before it was visible.
  """
  use Ecto.Repo,
    adapter: Ecto.Adapters.Postgres,
    otp_app: :ryker

  require Logger

  @doc """
  Asks every connection for the UTC session time zone and for statements run
  without JIT compilation.

  Every column is `timestamp without time zone` holding UTC, and SQL compares
  them with `now()` and `clock_timestamp()`, which PostgreSQL reads in the
  session's zone, so a server in another zone would shift every lease and
  retention horizon by its offset.

  PostgreSQL compiles a statement once its estimated cost passes a threshold,
  and estimates grow with the history a table keeps. On the tenant install
  the cleanup-eligibility count, asked by every readiness probe, spent 1.19 of
  its 1.22 seconds compiling a read that runs in 19 ms (2026-11-03).
  """
  def init(_context, config) do
    parameters =
      config
      |> Keyword.get(:parameters, [])
      |> Keyword.merge(timezone: "UTC", jit: "off")

    {:ok, Keyword.put(config, :parameters, parameters)}
  end

  # The after-commit queue of the outermost transaction this process has open,
  # newest callback first. Absent outside a transaction Ryker.Repo started.
  @after_commit {__MODULE__, :after_commit}

  @doc """
  Runs `callback` once the outermost transaction this process has open
  commits, and never if it rolls back. Outside a transaction it runs at once.

  This is how a context announces a change (`Ryker.PubSub`): a broadcast made
  inside the transaction would reach a subscriber before the rows it names
  were visible, and survive a rollback that took them away.

  Ryker composes custody in deep transactions: a context's write joins
  whatever transaction its caller opened, and `Ryker.Settings.atomically/1`
  wraps several saves in one. Emisar refuses a nested after-commit and asks
  the caller to hoist it; here that would mean threading every broadcast up
  through every custody call. So a callback registered anywhere inside waits
  for the outermost commit instead. A nested transaction that fails dooms the
  outer one (PostgreSQL turns its COMMIT into a rollback), so nothing
  registered anywhere in it is announced.

  The same callback registered twice before one commit runs once, so a context
  can announce each row it writes without flooding subscribers. A callback
  that raises is logged and skipped: the transaction has committed, so its
  caller is told so.
  """
  @spec after_commit((-> term())) :: :ok
  def after_commit(callback) when is_function(callback, 0) do
    case Process.get(@after_commit) do
      nil -> run_after_commit([callback])
      # The open transaction's after-commit queue lives with it, as Ecto's own transaction state does.
      # credo:disable-for-next-line Ryker.Checks.NoProcessDictionary
      queue -> Process.put(@after_commit, [callback | queue])
    end

    :ok
  end

  # The keys of the checks that passed in the outermost transaction this
  # process has open. Absent outside a transaction Ryker.Repo started.
  @passed_checks {__MODULE__, :passed_checks}

  @doc """
  Whether `check` passes for every item in `items`. Items whose `key` already
  passed in the outermost transaction this process has open are left out:
  `check` gets the rest, and once it passes their keys are remembered for the
  rest of that transaction. A check that fails runs again when asked again,
  and outside a transaction every call checks every item.

  Only for a check whose pass holds for the rest of the transaction: it locks
  the rows its answer rests on `FOR SHARE` or stronger, the key names whatever
  else the answer depends on, and the transaction itself writes nothing later
  that could make it false.

  On 2026-11-03 one Work briefing quoted six earlier alerts whose sessions had
  seen the same topics: authorization checked 920 topic versions, 176 of them
  distinct, past the 15-second transaction limit on every retry, and the
  tenant install's alerts channel got no answer all night.
  """
  @spec check_once([item], (item -> term()), ([item] -> :ok | {:error, term()})) ::
          :ok | {:error, term()}
        when item: term()
  def check_once(items, key, check)
      when is_list(items) and is_function(key, 1) and is_function(check, 1) do
    case Process.get(@passed_checks) do
      nil ->
        check.(items)

      passed ->
        case Enum.reject(items, &MapSet.member?(passed, key.(&1))) do
          [] -> :ok
          pending -> remember_passes(Enum.map(pending, key), check.(pending))
        end
    end
  end

  defp remember_passes(keys, :ok) do
    # Re-read: the check may have passed nested checks of its own meanwhile.
    case Process.get(@passed_checks) do
      nil ->
        :ok

      passed ->
        # The transaction's bookkeeping, as the after-commit queue is.
        # credo:disable-for-next-line Ryker.Checks.NoProcessDictionary
        Process.put(@passed_checks, Enum.into(keys, passed))
        :ok
    end
  end

  defp remember_passes(_keys, result), do: result

  # Every Repo.transaction/2 runs through transact/2, so this is the one place
  # that sees each transaction open and close.
  @doc "Returns the successful value or rolls back the current transaction with the original error."
  @spec unwrap_or_rollback({:ok, value} | {:error, term()}) :: value when value: term()
  def unwrap_or_rollback({:ok, value}), do: value
  def unwrap_or_rollback({:error, reason}), do: rollback(reason)

  defoverridable transact: 2

  @doc """
  Internal — Ecto's `transact/2`, through which every `Repo.transaction/2`
  runs, wrapped to open and close the after-commit queue
  (`after_commit/1`): callbacks run once the outermost transaction commits,
  and are dropped when it rolls back. The checks passed in it
  (`check_once/3`) are forgotten when it ends either way.
  """
  def transact(fun_or_multi, opts) do
    scope = open_after_commit_scope()

    try do
      super(fun_or_multi, opts)
    catch
      kind, reason ->
        close_after_commit_scope(scope, false)
        :erlang.raise(kind, reason, __STACKTRACE__)
    else
      result ->
        close_after_commit_scope(scope, committed?(result))
        result
    end
  end

  defp open_after_commit_scope do
    case Process.get(@after_commit) do
      nil ->
        # credo:disable-for-next-line Ryker.Checks.NoProcessDictionary
        Process.put(@after_commit, [])
        # Lives and dies with the after-commit queue: bookkeeping of this
        # transaction, never request state.
        # credo:disable-for-next-line Ryker.Checks.NoProcessDictionary
        Process.put(@passed_checks, MapSet.new())
        :outermost

      _queue ->
        :nested
    end
  end

  # Only the outermost transaction commits; a nested one that fails makes the
  # outermost roll back, so its result decides for every callback.
  defp close_after_commit_scope(:nested, _committed?), do: :ok

  defp close_after_commit_scope(:outermost, committed?) do
    Process.delete(@passed_checks)
    queue = Process.delete(@after_commit)
    if committed?, do: queue |> Enum.reverse() |> Enum.uniq() |> run_after_commit()
    :ok
  end

  defp committed?({:ok, _value}), do: true
  defp committed?(_error), do: false

  defp run_after_commit(callbacks) do
    Enum.each(callbacks, fn callback ->
      try do
        callback.()
      rescue
        error ->
          # The commit stands; only its announcement is lost. Never log the
          # exception body: it can carry the payload.
          Logger.error("After-commit callback failed category=#{inspect(error.__struct__)}")
      end
    end)
  end

  @doc """
  The one row `queryable` selects, or nil when there is none: a read where no
  row is itself the answer (a card's current turn, a lock taken only if the
  row is there, a fallback after `||`). A read the caller matches on answers
  through `fetch/2`; a value a query selects stays `one/2`. Raises when more
  than one row matches.
  """
  @spec peek(Ecto.Queryable.t(), keyword()) :: term() | nil
  def peek(queryable, opts \\ []), do: one(queryable, opts)

  @doc """
  The one row `queryable` selects, as `{:ok, row}`, or `{:error, :not_found}`
  when there is none; raises when more than one matches. A row is the schema,
  or what the query's `select` names (a tuple, a map, a single value). The
  query comes from the schema's Query module (`Ryker.Checks.IL02NoRepoGet`).
  """
  @spec fetch(Ecto.Queryable.t(), keyword()) :: {:ok, term()} | {:error, :not_found}
  def fetch(queryable, opts \\ []) do
    case one(queryable, opts) do
      nil -> {:error, :not_found}
      row -> {:ok, row}
    end
  end

  @doc """
  The one row `queryable` selects, when the caller has proved it is there: a
  foreign key it follows, a row it just locked or wrote. Raises
  `Ecto.NoResultsError` without one, as `Repo.one!/2` does; `Repo.one!/2`
  is left for a value a query selects and for aggregates.
  """
  @spec fetch!(Ecto.Queryable.t(), keyword()) :: term()
  def fetch!(queryable, opts \\ []), do: one!(queryable, opts)

  @doc """
  A new row id: a UUIDv7, the kind `use Ryker, :schema` generates, for a row
  whose id is needed before it is written or that `insert_all/3` writes.
  """
  @spec generate_id() :: Ecto.UUID.t()
  def generate_id, do: Ecto.UUID.generate(version: 7, precision: :monotonic)

  @doc """
  The database's own clock at this instant, microsecond precision.

  Custody compares leases, placements and receipts against this rather than
  the VM clock so one writer's fences agree across restarts and hosts.
  """
  @spec now!() :: DateTime.t()
  def now! do
    %{rows: [[%DateTime{} = now]]} = query!("SELECT clock_timestamp()")
    now
  end

  @doc """
  Whether `seconds` have passed since `at` by the database's clock
  (`now!/0`); never, for something that has not started.
  """
  @spec passed?(DateTime.t() | nil, integer()) :: boolean()
  def passed?(nil, _seconds), do: false

  def passed?(%DateTime{} = at, seconds) when is_integer(seconds),
    do: DateTime.compare(DateTime.add(at, seconds, :second), now!()) != :gt

  @doc "`now!/0`, answering why the clock could not be read instead of raising."
  @spec now() :: {:ok, DateTime.t()} | {:error, term()}
  def now do
    case query("SELECT clock_timestamp()") do
      {:ok, %{rows: [[%DateTime{} = now]]}} -> {:ok, now}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Ends any statement of the current transaction that runs past
  `milliseconds`, so a broad search fails rather than holding a worker.
  """
  @spec statement_timeout!(pos_integer()) :: :ok
  # `milliseconds` is a guarded positive integer.
  # sobelow_skip ["SQL.Query"]
  def statement_timeout!(milliseconds) when is_integer(milliseconds) and milliseconds > 0 do
    query!("SET LOCAL statement_timeout = '#{milliseconds}ms'")
    :ok
  end

  @doc "Gives up on any lock the current transaction waits for longer than `milliseconds`."
  @spec lock_timeout!(pos_integer()) :: :ok
  # `milliseconds` is a guarded positive integer.
  # sobelow_skip ["SQL.Query"]
  def lock_timeout!(milliseconds) when is_integer(milliseconds) and milliseconds > 0 do
    query!("SET LOCAL lock_timeout = '#{milliseconds}ms'")
    :ok
  end

  @conflicts [:serialization_failure, :deadlock_detected]
  @exhausted [:query_canceled, :lock_not_available | @conflicts]

  @doc """
  Whether PostgreSQL refused a transaction because a concurrent one won.

  The snapshot it read is stale, and reading again may succeed.
  """
  @spec conflict?(Exception.t()) :: boolean()
  def conflict?(%Postgrex.Error{postgres: %{code: code}}), do: code in @conflicts
  def conflict?(_error), do: false

  @doc """
  Whether a bounded read gave up: its statement or lock timeout ran out, or
  it lost a conflict.
  """
  @spec budget_exhausted?(Exception.t()) :: boolean()
  def budget_exhausted?(%Postgrex.Error{postgres: %{code: code}}), do: code in @exhausted
  def budget_exhausted?(_error), do: false

  @doc "Whether a database interruption can clear when the caller retries its transaction."
  @spec interrupted?(term()) :: boolean()
  def interrupted?(%DBConnection.ConnectionError{}), do: true
  def interrupted?(error), do: budget_exhausted?(error)
end
