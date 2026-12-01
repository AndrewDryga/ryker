defmodule Ryker.Evals.QuickReplyReplayTest do
  use ExUnit.Case, async: true
  alias Ryker.Evals.{Job, QuickReplyReplay}
  alias Ryker.TestSupport.FakeCoopAPI

  test "the same routing action can still fail because of the reply people would read" do
    {:ok, router} =
      FakeCoopAPI.start_link([
        decision("quick_reply", ["Hey! What’s up?"]),
        decision("quick_reply", ["I’ll keep the feedback respectful."]),
        decision("quick_reply", ["Hey!"]),
        decision("quick_reply", ["Which point did you mean?"]),
        decision("ignore", nil)
      ])

    {:ok, judge} = FakeCoopAPI.start_link([judgment()])
    {:ok, report} = QuickReplyReplay.run(options(router, :routing), options(judge, :judge))

    assert report.route_failures == []
    assert report.quality.status == :failed
    refute report.passed

    request = judge |> FakeCoopAPI.state() |> Map.fetch!(:submitted_prompt) |> Jason.decode!()
    assert [captured, recovered, greeting, missing, ambient] = request["evidence"]["cases"]

    assert length(captured["history"]) == 6
    assert length(recovered["history"]) == 11
    assert captured["decision"]["messages"] == ["Hey! What’s up?"]
    assert recovered["decision"]["messages"] == ["I’ll keep the feedback respectful."]
    assert greeting["history"] == []
    assert missing["input"]["text"] == "<@URYKER>!!!"
    assert ambient["decision"]["messages"] == nil
  end

  test "starting work for the standalone ping fails the route before judging the wording" do
    {:ok, router} =
      FakeCoopAPI.start_link([
        decision("start_episode", nil),
        decision("quick_reply", ["I’ll keep the feedback respectful."]),
        decision("quick_reply", ["Hey!"]),
        decision("quick_reply", ["Which point did you mean?"]),
        decision("ignore", nil)
      ])

    assert {:ok,
            %{route_failures: ["captured-context"], quality: %{status: :unrun}, passed: false}} =
             QuickReplyReplay.run(options(router, :routing), [])
  end

  defp options(client, role) do
    {:ok, job} = Job.new(role, "codex:fixture/low@eval")

    [
      api: FakeCoopAPI,
      client: client,
      job: job,
      max_polls: 10,
      poll_interval_ms: 0,
      sleep: fn 0 -> :ok end
    ]
  end

  defp decision(action, messages) do
    Jason.encode!(%{
      "action" => action,
      "episode_ref" => nil,
      "messages" => messages,
      "reactions" => nil,
      "relation" => "unrelated",
      "reason" => "Evaluator protocol double.",
      "repository" => nil,
      "repository_source" => nil,
      "work_class" => if(action == "start_episode", do: "standard")
    })
  end

  defp judgment do
    Jason.encode!(%{
      "overall_pass" => false,
      "criteria" =>
        Enum.map(
          0..2,
          &%{"index" => &1, "passed" => &1 != 0, "reason" => "Evaluator protocol double."}
        )
    })
  end
end
