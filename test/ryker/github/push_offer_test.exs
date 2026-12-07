defmodule Ryker.GitHub.PushOfferTest do
  use ExUnit.Case, async: true
  alias Ryker.Publication.{FixLoop, Publication}
  alias Ryker.Work

  # The third repair used the last retry and its failing command was never captured.
  test "a PR with exhausted repairs keeps the final failed check for the maintainer" do
    publication = %Publication{fix_rounds: 3}

    session = %Work.Session{
      workspace_task: %{},
      publication_target: %{"kind" => "existing_pull_request"}
    }

    assert FixLoop.gate_output_wanted?(publication, session, %{
             "gate" => "failed",
             "not_publishable_reasons" => ["gate_failed"],
             "rebase" => "clean",
             "policy_findings" => []
           })
  end
end

defmodule Ryker.GitHub.PushOfferMessageTest do
  use ExUnit.Case, async: true
  alias Ryker.Fixtures
  alias Ryker.GitHub.PushOffer.Message
  alias Ryker.Publication.Publication

  test "the PR names the failed command, actual repair and last error with credentials removed" do
    review = Fixtures.Publication.harvested_refusal()
    pub = %Publication{body: "Restored the missing check.", review_document: review}

    message =
      Message.question(
        pub,
        "mix test",
        "Assertion failed on line 28\nprivate-value",
        ["Corrected the fixture and reran the failing test."],
        ["private-value"]
      )

    assert message =~ String.slice(review["candidate_head"], 0, 9)
    assert message =~ "mix test failed"
    assert message =~ "Assertion failed on line 28"
    assert message =~ "Corrected the fixture and reran"
    assert message =~ "react 👍"
    refute message =~ "private-value"

    unconfigured =
      Message.question(%{pub | review_document: Map.put(review, "gate", "none")}, "", nil, [], [])

    assert unconfigured =~ "no local check configured"
    refute unconfigured =~ "What I tried"
    refute unconfigured =~ "failed"
  end
end
