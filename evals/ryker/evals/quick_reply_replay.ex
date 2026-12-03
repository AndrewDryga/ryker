defmodule Ryker.Evals.QuickReplyReplay do
  @moduledoc """
  Evaluates short replies using pseudonymized Slack exchanges. Each turn sees
  only its recorded or restored history. The evaluator checks the selected
  route and sends the actual reply text to the existing quality judge.
  """
  alias Ryker.Admission.Decision
  alias Ryker.CanonicalJSON
  alias Ryker.Evals.{CoopRunner, RoutingReplayCase, WorldJudgeCase}
  alias Ryker.Maps

  @fixture "testdata/admission/quick-replies/thread-follow-ups.json"
  @actions [:start_episode, :continue_episode, :reply, :ask, :quick_reply, :react, :ignore]

  @doc "Runs the fixture on the selected routing and judge targets."
  def run(routing, judge) do
    with {:ok, bytes} <- File.read(@fixture),
         {:ok, corpus} <- Jason.decode(bytes) do
      cases = Enum.map(corpus["cases"], &run_case(&1, corpus, routing))
      failures = for %{id: id, passed: false} <- cases, do: id

      report = %{
        provenance: corpus["provenance"],
        cases: cases,
        route_failures: failures
      }

      assess(report, corpus["rubric"], judge)
    end
  end

  defp assess(%{route_failures: [], cases: cases} = report, rubric, judge) do
    with {:ok, evaluation} <- WorldJudgeCase.quick_replies(judge_evidence(cases), rubric) do
      quality = CoopRunner.run_case(evaluation, judge)
      {:ok, Map.merge(report, %{quality: quality, passed: clean_pass?(quality)})}
    end
  end

  defp assess(report, _rubric, _judge),
    do: {:ok, Map.merge(report, %{quality: %{status: :unrun}, passed: false})}

  defp judge_evidence(cases) do
    Enum.map(cases, fn test ->
      test
      |> Map.take([:id, :input, :history])
      |> Map.put(:decision, test.result.decision)
    end)
  end

  defp run_case(test, corpus, routing) do
    id = test["id"]
    input = test["input"]
    history = history(test, corpus)
    context = context(test, corpus, history)
    choices = Enum.map(Map.get(context, "repository_choices", []), & &1["ref"])

    expected = %{
      "action" => test["action"],
      "episode_ref" => test["episode_ref"],
      "relation" => Map.get(test, "relation", "unrelated")
    }

    {:ok, replay} =
      RoutingReplayCase.new(%{
        "labels" => %{"example_id" => id},
        "messages" => [
          %{"role" => "user", "content" => CanonicalJSON.encode!(%{"context" => context})},
          %{"role" => "assistant", "content" => CanonicalJSON.encode!(expected)}
        ],
        "output_schema" => Decision.json_schema(@actions, :any, false, choices)
      })

    replay = RoutingReplayCase.capture_messages(replay)
    started = System.monotonic_time(:millisecond)
    result = CoopRunner.run_case(replay, routing)

    %{
      id: id,
      input: input,
      history: history,
      observed_baseline: test["baseline"],
      expected_action: test["action"],
      result: result,
      wall_ms: System.monotonic_time(:millisecond) - started,
      passed: route_pass?(result, test)
    }
  end

  defp history(%{"history" => "captured"}, corpus), do: corpus["captured"]

  defp history(%{"history" => "recovered"}, corpus),
    do: Enum.sort_by(corpus["captured"] ++ corpus["recovered"], & &1["at"])

  defp history(%{"history" => "ambient", "input" => %{"at" => cutoff}}, corpus),
    do: Enum.filter(corpus["captured"], &(&1["at"] < cutoff))

  defp history(%{"history" => messages}, _corpus) when is_list(messages), do: messages

  defp history(_test, _corpus), do: []

  defp context(%{"history" => variant, "input" => input} = test, corpus, history) do
    manifest = %{"cutoff" => input["at"], "requested" => 20, "included" => length(history)}

    manifest =
      case variant do
        "none" -> manifest
        "missing" -> Map.put(manifest, "root", "unavailable")
        _thread -> Map.put(manifest, "root", "deduplicated")
      end

    %{
      "input" => %{
        "actor" => %{"kind" => "user", "ref" => input["actor"]},
        "content" => %{"text" => input["text"]},
        "event_kind" => "message",
        "occurred_at" => input["at"],
        "source" => %{"kind" => "slack", "ref" => "TEVAL"}
      },
      "slack_addressing" => %{"audience" => input["audience"], "ryker_user_ref" => "URYKER"},
      "allowed_actions" => Enum.map(@actions, &Atom.to_string/1),
      "conversation_context" => %{"messages" => history},
      "context_manifest" => manifest,
      "candidates" =>
        Map.get(
          test,
          "candidates",
          if(variant in ~w(captured recovered), do: [corpus["candidate"]], else: [])
        )
    }
    |> Maps.put_present("repository_choices", test["repository_choices"])
  end

  defp route_pass?(
         %{reason: :routing_changed, cleanup_error: nil, decision: %{"action" => "react"}},
         %{"action" => "ignore"}
       ),
       do: true

  defp route_pass?(result, %{"work_class" => class}) do
    clean_pass?(result) and
      match?(%{"work_class" => ^class, "repository" => nil}, result.decision)
  end

  defp route_pass?(result, _expected), do: clean_pass?(result)

  defp clean_pass?(%{status: :passed, cleanup_error: nil}), do: true
  defp clean_pass?(_result), do: false
end
