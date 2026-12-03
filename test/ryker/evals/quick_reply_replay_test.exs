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
        decision("ignore", nil),
        decision("quick_reply", ["What was the joke request? I can’t see it in the thread."]),
        clarification_answer()
      ])

    {:ok, judge} = FakeCoopAPI.start_link([judgment()])
    {:ok, report} = QuickReplyReplay.run(options(router, :routing), options(judge, :judge))

    assert report.route_failures == []
    assert report.quality.status == :failed
    refute report.passed

    request = judge |> FakeCoopAPI.state() |> Map.fetch!(:submitted_prompt) |> Jason.decode!()

    assert [captured, recovered, greeting, missing, ambient, adoption, retry] =
             request["evidence"]["cases"]

    assert length(captured["history"]) == 6
    assert length(recovered["history"]) == 11
    assert captured["decision"]["messages"] == ["Hey! What’s up?"]
    assert recovered["decision"]["messages"] == ["I’ll keep the feedback respectful."]
    assert greeting["history"] == []
    assert missing["input"]["text"] == "<@URYKER>!!!"
    assert ambient["decision"]["messages"] == nil
    assert hd(adoption["history"])["actor"] == "UGUEST"
    assert hd(retry["history"])["actor"] == "UGUEST"
    assert retry["decision"]["action"] == "continue_episode"
    assert retry["decision"]["work_class"] == "conversational"
    assert retry["decision"]["repository"] == nil

    retry_prompt =
      router |> FakeCoopAPI.state() |> Map.fetch!(:submitted_prompt) |> Jason.decode!()

    assert "ask" in retry_prompt["context"]["allowed_actions"]

    assert retry_prompt["context"]["repository_choices"] == [
             %{"ref" => "tenant/service"},
             %{"ref" => "tenant/infrastructure"}
           ]

    assert retry_prompt["instructions"] =~ "conversational and repository null"
  end

  test "starting work for the standalone ping fails the route before judging the wording" do
    {:ok, router} =
      FakeCoopAPI.start_link([
        decision("start_episode", nil),
        decision("quick_reply", ["I’ll keep the feedback respectful."]),
        decision("quick_reply", ["Hey!"]),
        decision("quick_reply", ["Which point did you mean?"]),
        decision("ignore", nil),
        decision("quick_reply", ["What was the joke request? I can’t see it in the thread."]),
        clarification_answer()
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

  defp clarification_answer do
    decision("continue_episode", nil)
    |> Jason.decode!()
    |> Map.put("episode_ref", "candidate:dc180245af35")
    |> Map.put("relation", "same_work")
    |> Map.put("work_class", "conversational")
    |> Jason.encode!()
  end

  defp judgment do
    Jason.encode!(%{
      "overall_pass" => false,
      "criteria" =>
        Enum.map(
          0..3,
          &%{"index" => &1, "passed" => &1 in [1, 2], "reason" => "Evaluator protocol double."}
        )
    })
  end
end
