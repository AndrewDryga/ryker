defmodule Ryker.GitHub.PayloadTest do
  use ExUnit.Case, async: true
  alias Ryker.GitHub.Payload

  # Rebuilding a thousand-element list once per cut made refusal quadratic.
  test "a push larger than the budget even at minimum text size is rejected in one pass" do
    commits = List.duplicate(%{"message" => String.duplicate("a", 1200)}, 1000)
    {:reductions, start} = Process.info(self(), :reductions)
    assert Payload.fit(%{"commits" => commits}, 48_000) == {:error, :too_large}
    {:reductions, finish} = Process.info(self(), :reductions)
    assert finish - start < 4_000_000
  end

  # A push walked every discarded file path before removing its file lists.
  test "discarded paths cost no work per file when reducing a push" do
    commit = %{"message" => "kept", "added" => List.duplicate("path", 20_000)}
    push = %{"commits" => [commit], "head_commit" => commit}
    kept = %{"message" => "kept"}
    {:reductions, start} = Process.info(self(), :reductions)
    assert Payload.fit(push, 48_000) == {:ok, %{"commits" => [kept], "head_commit" => kept}}
    {:reductions, finish} = Process.info(self(), :reductions)
    assert finish - start < 30_000
  end

  # Each long commit message used to make the router sort and encode
  # the entire push again, including every message it had already cut.
  test "many long commit messages are cut in one pass in their original tie order" do
    message = String.duplicate("a", 1200)
    commits = List.duplicate(%{"message" => message}, 40)
    payload = %{"commits" => commits}
    budget = byte_size(Jason.encode!(payload)) - 39 * (1200 - 1024) - 1
    {:reductions, start} = Process.info(self(), :reductions)
    assert {:ok, fitted} = Payload.fit(payload, budget)
    {:reductions, finish} = Process.info(self(), :reductions)
    assert byte_size(Jason.encode!(fitted)) == budget
    assert hd(fitted["commits"])["message"] == Ryker.Text.cut(message, 1024)
    assert List.last(fitted["commits"])["message"] == Ryker.Text.cut(message, 1199)
    assert finish - start < 400_000
  end

  test "escaped characters can finish a cut before the next long field" do
    long = String.duplicate("a", 1024) <> String.duplicate("\n", 100)
    payload = %{"a" => long, "b" => long}
    budget = byte_size(Jason.encode!(payload)) - 150

    assert Payload.fit(payload, budget) ==
             {:ok, %{"a" => Ryker.Text.cut(long, 1024), "b" => long}}
  end

  # A check run's details link leads to the CI provider and its html_url to
  # GitHub's page; only the API link is noise.
  test "only GitHub's API links go, and the links a person follows stay" do
    payload = %{
      "check_run" => %{
        "details_url" => "https://ci.example/runs/7",
        "html_url" => "https://github.com/octo/example/runs/7",
        "url" => "https://api.github.com/repos/octo/example/check-runs/7"
      }
    }

    assert Payload.fit(payload, 48_000) ==
             {:ok,
              %{
                "check_run" => %{
                  "details_url" => "https://ci.example/runs/7",
                  "html_url" => "https://github.com/octo/example/runs/7"
                }
              }}
  end

  # Short text is never cut down to nothing to make room; such a payload is
  # refused instead.
  test "a payload that fits only by cutting short text is refused" do
    payload = Map.new(1..100, &{"field_#{&1}", String.duplicate("x", 1_000)})
    assert Payload.fit(payload, 48_000) == {:error, :too_large}
  end
end
