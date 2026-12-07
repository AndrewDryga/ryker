defmodule Mix.Tasks.Ryker.LearningEval do
  @shortdoc "Runs isolated longitudinal learning; never publishes messages"
  @moduledoc """
  Runs a harvested conversation through production learning in an empty DB.

      RYKER_EVAL_SOCKET=/absolute/coop.sock MIX_ENV=test \
        PGDATABASE=ryker_learning_eval_example mix ryker.learning_eval \
        --database ryker_learning_eval_example \
        --target <provider:model/effort@account> \
        --results /absolute/new-report.json --scenario haproxy

  The eval worker is the one `RYKER_EVAL_SOCKET` names, as for `mix ryker.eval`.
  Scenarios are `Ryker.Evals.LearningRunner.scenarios/0`, haproxy by default;
  each needs its own empty database.

  `--probe` also requires `RYKER_EVAL_JUDGE_TARGET`. Execution and answer quality
  are reported separately; a probe passes only when both do.

  Create and migrate the explicitly disposable database first. This task starts
  Repo, Finch, and local PubSub for committed domain announcements. It refuses nonempty
  databases and existing report files. Failed run custody remains in PostgreSQL;
  do not drop that database until outstanding remote work has been reconciled.
  """
  use Mix.Task
  alias Ryker.Coop.Client
  alias Ryker.Evals.{Job, LearningQuality, LearningRunner}
  alias Ryker.Evals.Runtime, as: EvalRuntime
  alias Ryker.Repo

  @impl Mix.Task
  def run(arguments) do
    unless Mix.env() == :test, do: Mix.raise("learning evaluation requires MIX_ENV=test")
    Logger.configure(level: :warning)
    options = parse_options!(arguments)
    scenario = Keyword.get(options, :scenario, "haproxy")
    validate_options!(options, scenario)
    judge_job = judge_job!(options[:probe])
    client = start_client!(options)

    settings = %{
      without_topics: options[:without_topics] == true,
      database: options[:database],
      api: Client,
      client: client,
      job: client.job,
      probe: if(options[:probe], do: LearningQuality.probe(scenario)),
      judge: if(judge_job, do: %{client: %{client | job: judge_job}, job: judge_job})
    }

    execute(options, scenario, settings)
  end

  defp judge_job!(true) do
    case Job.new(:judge, System.get_env("RYKER_EVAL_JUDGE_TARGET")) do
      {:ok, job} ->
        job

      {:error, _reason} ->
        Mix.raise("--probe requires RYKER_EVAL_JUDGE_TARGET for answer quality")
    end
  end

  defp judge_job!(_probe), do: nil

  defp parse_options!(arguments) do
    keys = [:database, :target, :results]

    {options, rest, invalid} =
      OptionParser.parse(arguments,
        strict: [
          {:without_topics, [:boolean, :keep]},
          {:probe, [:boolean, :keep]} | Enum.map(keys ++ [:scenario], &{&1, [:string, :keep]})
        ]
      )

    supplied = Keyword.keys(options)

    unless rest == [] and invalid == [] and
             supplied -- (keys ++ [:scenario, :probe, :without_topics]) == [] and
             keys -- supplied == [] and length(Enum.uniq(supplied)) == length(supplied) do
      Mix.raise(
        "provide each required flag once: --database --target --results; optional --scenario " <>
          Enum.join(LearningRunner.scenarios(), "|") <> " --probe"
      )
    end

    options
  end

  defp validate_options!(options, scenario) do
    if options[:without_topics] == true and options[:probe] != true,
      do: Mix.raise("--without-topics requires --probe")

    unless scenario in LearningRunner.scenarios(), do: Mix.raise("unknown learning scenario")

    if scenario in ["chatter", "routine-apply", "one-off-request", "people", "relative-dates"] and
         options[:probe],
       do: Mix.raise("#{scenario} has no learned topic to probe")

    if scenario == "unoffered-draft-match" and options[:probe],
      do: Mix.raise("unoffered-draft-match qualifies retry judgment, not held-out recall")

    unless Path.type(options[:results]) == :absolute,
      do: Mix.raise("--results must be an absolute new file path")
  end

  defp start_client!(options) do
    if Process.whereis(Ryker.Supervisor),
      do: Mix.raise("run without the Ryker application running")

    unless Process.whereis(Repo) == nil,
      do: Mix.raise("Repo must not already be running")

    {:ok, _} = Application.ensure_all_started(:ecto_sql)
    {:ok, _} = Application.ensure_all_started(:finch)
    {:ok, _} = Application.ensure_all_started(:phoenix_pubsub)
    {:ok, _} = Supervisor.start_link([Ryker.PubSub], strategy: :one_for_one)
    {:ok, _} = Repo.start_link(pool: DBConnection.ConnectionPool)
    {:ok, _} = Finch.start_link(name: Ryker.LearningEvalFinch)
    {:ok, job} = Job.new(:learning, options[:target])

    # The worker and the receive timeout `mix ryker.eval` uses: this took a
    # --socket of its own and waited a hard-coded 30 s (2026-10-04 review).
    with {:ok, socket} <- Job.socket(),
         {:ok, client} <-
           Client.new(
             socket: socket,
             job: job,
             finch: Ryker.LearningEvalFinch,
             receive_timeout: EvalRuntime.receive_timeout_ms()
           ) do
      client
    else
      {:error, reason} -> Mix.raise("learning evaluation failed: #{inspect(reason)}")
    end
  end

  defp execute(options, scenario, settings) do
    with :ok <- LearningRunner.preflight(settings),
         {:ok, file} <- File.open(options[:results], [:write, :exclusive, :binary]) do
      :ok = File.chmod(options[:results], 0o600)

      try do
        result =
          write_result(file, scenario, fn ->
            LearningRunner.run(LearningRunner.recorded_sequence(scenario), settings)
          end)

        Mix.shell().info(
          "Public learning report: #{options[:results]}; custody retained in #{options[:database]}"
        )

        unless match?({:ok, %{passed: true}}, result) do
          Mix.raise(
            "learning qualification failed; inspect execution, answer quality and retained custody"
          )
        end
      after
        File.close(file)
      end
    else
      {:error, reason} -> Mix.raise("learning evaluation refused: #{inspect(reason)}")
    end
  end

  @doc false
  def write_result(file, scenario, execute) do
    result =
      try do
        execute.()
      rescue
        exception ->
          {:error,
           %{
             kind: "runner_exception",
             detail: Exception.message(exception) |> String.slice(0, 4096)
           }}
      catch
        kind, reason ->
          {:error, %{kind: "runner_#{kind}", detail: inspect(reason, printable_limit: 4096)}}
      end

    :ok =
      IO.binwrite(
        file,
        Jason.encode!(
          %{kind: "longitudinal_learning", scenario: scenario, result: encode_result(result)},
          pretty: true
        )
      )

    result
  end

  defp encode_result({:ok, report}), do: report

  defp encode_result({:error, reason}) do
    retained =
      try do
        LearningRunner.retained_report()
      rescue
        exception ->
          %{custody_snapshot_error: Exception.message(exception) |> String.slice(0, 4096)}
      end

    Map.merge(retained, %{
      passed: false,
      error: if(is_map(reason), do: reason, else: inspect(reason, printable_limit: 4096)),
      notice: "Execution failed; retained database custody must be reconciled before disposal."
    })
  end
end
