defmodule Ryker.GitHub.ActionLinksTest do
  use ExUnit.Case, async: true
  alias Ryker.GitHub.ActionLinks

  # Five verdicts repeated the same instructions even though both links open a selection page.
  test "review actions fit on one line and point to the exact binding, PR and reviewed head" do
    base = "https://ryker.example/github/actions/review/widget"
    head = String.duplicate("a", 40)
    body = ActionLinks.review("Two findings.", base, 42, head, [%{"body" => "Check input."}])

    assert body ==
             "Two findings.\n\n[Fix all](#{base}/42/#{head}/all) · [Choose fixes (👍)](#{base}/42/#{head}/selected)"

    assert ActionLinks.review("Looks good.", base, 42, head, []) == "Looks good."
    assert ActionLinks.review("One finding.", nil, 42, head, [%{}]) == "One finding."
  end
end
