defmodule Ryker.GitHub.ReviewFindingsTest do
  use ExUnit.Case, async: true
  alias Ryker.GitHub.ReviewFindings

  # Four findings on one review repeated their severity in the bold headline.
  # Follow-up checks depend on the host's exact prefix even when the author adds one.
  test "a native finding has one severity and keeps the emphasis on its headline" do
    title = "An older upload can reach the provider without ever passing the upload check."
    evidence = "The legacy importer creates ready rows with no moderation result."
    body = "**Blocking — #{title}** #{evidence}"
    comment = %{"severity" => "blocking", "body" => body, "line" => 12}

    assert ReviewFindings.label(comment) == %{
             "body" => "**Blocking** — **#{title}** #{evidence}",
             "line" => 12
           }

    title =
      "Putting back an approved photo can restore its thumbnail while the film opens on a different picture."

    comment = %{"severity" => "suggestion", "body" => "**Suggestion — #{title}**"}
    assert ReviewFindings.label(comment) == %{"body" => "**Suggestion** — **#{title}**"}
  end

  test "the structured severity wins and only an explicit leading label is removed" do
    for label <- ["Blocking —", "**Blocking** —", "**Blocking:**", "Suggestion:"] do
      comment = %{"severity" => "suggestion", "body" => "#{label} Same as acme/api#7"}

      assert ReviewFindings.label(comment) == %{
               "body" => "**Suggestion** — Same as acme/api#\u200B7"
             }
    end

    body = "Blocking calls should not run on the main thread."
    comment = %{"severity" => "blocking", "body" => body}
    assert ReviewFindings.label(comment) == %{"body" => "**Blocking** — #{body}"}
  end

  test "changing reactions does not change the approved comment version" do
    review = review()
    snapshot = ReviewFindings.snapshot(review)
    selected = put_in(review.findings, Enum.map(review.findings, &Map.put(&1, "selected", true)))
    assert ReviewFindings.snapshot(selected) == snapshot
    assert {:ok, [finding]} = ReviewFindings.select(selected, snapshot, ["thread-one"])
    refute Map.has_key?(finding, "selected")
  end

  test "empty, unknown and changed findings never become a fix request" do
    review = review()
    snapshot = ReviewFindings.snapshot(review)
    assert ReviewFindings.select(review, snapshot, []) == {:error, :empty_selection}

    assert ReviewFindings.select(review, snapshot, ["another-thread"]) ==
             {:error, :invalid_selection}

    changed = put_in(review.pull["headRefOid"], String.duplicate("b", 40))
    assert ReviewFindings.select(changed, snapshot, ["thread-one"]) == {:error, :review_changed}
    changed = %{review | findings: [Map.put(hd(review.findings), "body", "Edited finding")]}
    assert ReviewFindings.select(changed, snapshot, ["thread-one"]) == {:error, :review_changed}
    changed = put_in(review.pull["headRefName"], "another-branch")
    assert ReviewFindings.select(changed, snapshot, ["thread-one"]) == {:error, :review_changed}
  end

  defp review do
    %{
      binding: "widget-app",
      app_actor_id: 4321,
      installation_id: 41,
      number: 42,
      pull: %{"headRefOid" => String.duplicate("a", 40)},
      findings: [
        %{
          "thread_id" => "thread-one",
          "body" => "The empty value is not handled.",
          "updated_at" => "2026-11-17T12:00:00Z",
          "selected" => false
        }
      ]
    }
  end
end
