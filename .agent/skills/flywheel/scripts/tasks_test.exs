Code.require_file("tasks.exs", __DIR__)
ExUnit.start()

defmodule Ryker.FlywheelTasksTest do
  use ExUnit.Case, async: true
  alias Ryker.FlywheelTasks

  setup %{tmp_dir: root} do
    proposal =
      Map.new(
        ~w(title example benefit verification baseline change tradeoffs),
        &{&1, "A useful improvement"}
      )

    finding = %{
      "id" => "finding-one",
      "owner" => "both",
      "task_id" => nil,
      "proposal" => proposal,
      "history" => [%{"action" => "select", "run_id" => "run"}]
    }

    {:ok, store} = Agent.start_link(fn -> %{finding: finding, creates: 0, links: 0} end)

    request = fn _, doc ->
      case doc["action"] do
        "heartbeat" ->
          if doc["lease_ref"] != "lease", do: raise("flywheel_lease_lost")

        "report" ->
          %{"findings" => %{"ready" => [Agent.get(store, & &1.finding)], "in_progress" => []}}

        "decide" ->
          Agent.update(store, fn state ->
            %{
              state
              | finding: Map.put(state.finding, "task_id", doc["task_id"]),
                links: state.links + 1
            }
          end)
      end
    end

    create = fn _, queue, [_, "--context", body | _] ->
      n = Agent.get_and_update(store, &{&1.creates + 1, %{&1 | creates: &1.creates + 1}})
      directory = Path.join([queue, "00_todo", "improve-#{n}"])
      File.mkdir_p!(directory)
      File.write!(Path.join(directory, "task.md"), body)
    end

    %{
      run: fn -> FlywheelTasks.synchronize(root, "run", "lease", request, create) end,
      request: request,
      create: create,
      store: store
    }
  end

  @moduletag :tmp_dir
  test "a retry after creation links exactly one task even after it changes queue state", ctx do
    interrupted = fn root, doc ->
      if doc["action"] == "decide",
        do: raise("connection lost after creation"),
        else: ctx.request.(root, doc)
    end

    assert_raise RuntimeError, ~r/connection lost/, fn ->
      FlywheelTasks.synchronize(ctx.tmp_dir, "run", "lease", interrupted, ctx.create)
    end

    queue = Path.join(ctx.tmp_dir, ".agent/tasks")
    File.mkdir_p!(Path.join(queue, "10_in_progress"))

    File.rename!(
      Path.join(queue, "00_todo/improve-1"),
      Path.join(queue, "10_in_progress/improve-1")
    )

    assert [%{"state" => "10_in_progress"}] = first = ctx.run.()
    assert first == ctx.run.()
    assert %{creates: 1, links: 1} = Agent.get(ctx.store, & &1)
  end

  test "only this run's current lease, selection and owner can create a task", ctx do
    assert_raise RuntimeError, "flywheel_lease_lost", fn ->
      FlywheelTasks.synchronize(ctx.tmp_dir, "run", "old", ctx.request, ctx.create)
    end

    assert FlywheelTasks.synchronize(ctx.tmp_dir, "later", "lease", ctx.request, ctx.create) == []
    Agent.update(ctx.store, &put_in(&1, [:finding, "owner"], "user"))
    assert_raise RuntimeError, ~r/user-only/, ctx.run
    assert Agent.get(ctx.store, & &1.creates) == 0
  end

  test "a new cycle preserves its earlier task and reconciles the replacement once", ctx do
    [first] = ctx.run.()
    queue = Path.join(ctx.tmp_dir, ".agent/tasks")
    archive = Path.join(queue, "99_done")
    File.mkdir_p!(archive)
    old = Path.join(archive, first["task_id"])
    File.rename!(Path.join([queue, "00_todo", first["task_id"]]), old)

    Agent.update(ctx.store, fn state ->
      finding =
        state.finding
        |> Map.put("task_id", nil)
        |> Map.update!(
          "history",
          &(&1 ++ [%{"action" => "ship"}, %{"action" => "select", "run_id" => "run"}])
        )

      %{state | finding: finding}
    end)

    [second] = ctx.run.()
    assert [second] == ctx.run.()
    assert File.exists?(old)
    assert first["task_id"] != second["task_id"]
    assert Agent.get(ctx.store, & &1.creates) == 2
  end

  test "ambiguous or missing queue identity refuses a replacement", ctx do
    [first] = ctx.run.()
    old = Path.join([ctx.tmp_dir, ".agent/tasks/00_todo", first["task_id"]])
    copy = old <> "-copy"
    File.cp_r!(old, copy)
    assert_raise RuntimeError, ~r/Several tasks/, ctx.run
    File.rm_rf!(copy)
    File.rm_rf!(old)
    assert_raise RuntimeError, ~r/linked task is missing/, ctx.run
    assert Agent.get(ctx.store, & &1.creates) == 1
  end
end
