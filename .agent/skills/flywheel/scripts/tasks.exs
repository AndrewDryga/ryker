defmodule Ryker.FlywheelTasks do
  @moduledoc "Reconcile a selected finding and cycle with one task in the contributor's existing Coop queue."
  @states ~w(00_todo 10_in_progress 50_blocked 99_done xx_backlog)

  def main([root | argv]) do
    {args, []} = OptionParser.parse!(argv, strict: [run: :string, lease: :string])
    linked = synchronize(root, Keyword.fetch!(args, :run), Keyword.fetch!(args, :lease))
    IO.puts(JSON.encode!(linked))
  rescue
    e in RuntimeError ->
      IO.puts(:stderr, e.message)
      System.halt(1)

    _ ->
      IO.puts(:stderr, "Could not read the flywheel report or local task queue.")
      System.halt(1)
  end

  # The shell entrypoint holds the local tasks.lock across this whole operation.
  def synchronize(root, run, lease, request \\ &request/2, create \\ &create/3) do
    custody = %{"action" => "heartbeat", "run_id" => run, "lease_ref" => lease}
    request.(root, custody)

    %{"findings" => %{"ready" => ready, "in_progress" => in_progress}} =
      request.(root, %{"action" => "report"})

    queue = Path.join(root, ".agent/tasks")

    for finding <- ready ++ in_progress, selected?(finding, run) do
      unless finding["owner"] in ~w(ryker both),
        do: raise("A user-only action cannot enter the agent queue")

      cycle = 1 + Enum.count(finding["history"], &(&1["action"] in ~w(ship close)))
      marker = "flywheel-finding: #{finding["id"]}\nflywheel-cycle: #{cycle}\n"
      existing = locate(queue, marker)

      task =
        cond do
          existing ->
            existing

          finding["task_id"] ->
            raise "The linked task is missing; restore or reconcile it before creating another"

          true ->
            request.(root, custody)
            create.(root, queue, arguments(marker, finding["proposal"]))
            locate(queue, marker) || raise("Coop did not create the expected task")
        end

      id = task |> Path.dirname() |> Path.basename()

      case finding["task_id"] do
        nil ->
          request.(
            root,
            Map.merge(custody, %{
              "action" => "decide",
              "finding_id" => finding["id"],
              "decision" => "link",
              "task_id" => id,
              "note" => "Reconciled the selected task with the local Coop queue"
            })
          )

        ^id ->
          :ok

        _ ->
          raise "The ledger and queue disagree about task identity"
      end

      %{
        "finding_id" => finding["id"],
        "task_id" => id,
        "state" => task |> Path.dirname() |> Path.dirname() |> Path.basename()
      }
    end
  end

  defp selected?(finding, run) do
    last =
      finding["history"]
      |> Enum.reverse()
      |> Enum.find(&(&1["action"] in ~w(select revise dismiss close)))

    match?(%{"action" => "select", "run_id" => ^run}, last)
  end

  defp locate(queue, marker) do
    matches =
      for state <- @states,
          task <- Path.wildcard(Path.join([queue, state, "*", "task.md"])),
          String.contains?(File.read!(task), marker),
          do: task

    case matches do
      [] -> nil
      [one] -> one
      _ -> raise "Several tasks carry this flywheel identity; reconcile them before continuing"
    end
  end

  defp arguments(marker, proposal) do
    [
      "--context",
      marker <> "\n\n" <> proposal["example"] <> "\n\nBenefit: " <> proposal["benefit"],
      "--acceptance",
      proposal["verification"] <> "\n\nBaseline: " <> proposal["baseline"],
      "--approach",
      proposal["change"] <> "\n\nTradeoffs: " <> proposal["tradeoffs"],
      "--subtask",
      "Reproduce the evidence, implement, and run the owning tests.",
      "--subtask",
      "Gate, review, commit, deploy, and record the deployed version in the flywheel.",
      "--subtask",
      "Leave the outcome pending for the later measured comparison."
    ]
    |> then(&["Flywheel: " <> Map.fetch!(proposal, "title") | &1])
  end

  defp create(root, queue, [title | args]) do
    System.cmd("coop", ["tasks", "add", title, "--tasks", queue | args],
      cd: root,
      stderr_to_stdout: true
    )
    |> result!("Coop task")
  end

  defp request(root, document) do
    # Keep the short ledger request out of argv and files. Only the shell builtin
    # writes it. The Docker client inherits ordinary stdin and no extra variable.
    transport = ~S"""
    input=$RYKER_FLYWHEEL_REQUEST
    unset RYKER_FLYWHEEL_REQUEST
    exec 3>&1
    warnings=$(printf '%s' "$input" | ./scripts/flywheel.sh - 2>&1 >&3) || { rc=$?; printf '%s' "$warnings" >&2; exit "$rc"; }
    """

    System.cmd("sh", ["-c", transport],
      cd: root,
      env: [{"RYKER_FLYWHEEL_REQUEST", JSON.encode!(document)}],
      stderr_to_stdout: true
    )
    |> result!("Flywheel ledger")
    |> JSON.decode!()
  end

  defp result!({text, 0}, _operation), do: text

  defp result!({text, code}, operation) do
    # Docker or Coop can echo the request or credentials. Report known ledger
    # refusal codes without forwarding arbitrary subprocess output.
    reason =
      case Regex.run(~r/\bflywheel_[a-z_]{1,64}\b/, text) do
        [reason] -> reason
        _ -> "exit #{code}"
      end

    raise "#{operation} refused: #{reason}"
  end
end
