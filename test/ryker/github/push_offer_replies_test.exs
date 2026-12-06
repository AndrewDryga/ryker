defmodule Ryker.GitHub.PushOfferRepliesTest do
  use ExUnit.Case, async: true
  alias Ryker.GitHub.{Client, PushOfferReplies}
  alias Ryker.Ingress.Input
  alias Ryker.StateTools.ToolVisibility

  # A finished fix once stayed on the worker because there was no local check.
  test "a maintainer's own new PR comment carries the exact question into model work" do
    text = "Sure, " <> String.duplicate("context ", 550) <> "actually wait for the test"
    input = comment(text)

    offer = %{
      id: Ecto.UUID.generate(),
      comment_id: 43,
      question: String.duplicate("An attempted repair. ", 100) <> "Push this commit for CI?"
    }

    assert {:ok, annotated} =
             PushOfferReplies.attach(
               input,
               github_binding(),
               fn name, repo, pr, at, reply_id ->
                 assert {name, repo, pr, at, reply_id} ==
                          {"main", 10, 7, ~U[2026-10-01 12:00:01Z], 44}

                 {:ok, offer}
               end,
               fn ^offer, reply ->
                 assert reply.text == input.content["payload"]["comment"]["body"]
                 {:ok, []}
               end
             )

    assert annotated.content["push_offer"]["id"] == offer.id
    assert annotated.content["push_offer"]["question"] == offer.question
    model = Input.model_document(annotated)
    assert model["content"]["text"] == text
    assert model["content"]["push_offer"]["question"] == offer.question
    assert annotated.content["payload"] == input.content["payload"]
  end

  test "edits, bot messages, and comments with a different author never answer an offer" do
    input = comment("Yes")
    never = fn _, _, _, _, _ -> flunk("untrusted input consulted an offer") end

    assert PushOfferReplies.attach(comment("> yes please push"), github_binding(), never, nil) ==
             :none

    assert PushOfferReplies.attach(%{input | event_kind: :edit}, github_binding(), never, nil) ==
             :none

    assert PushOfferReplies.attach(
             put_in(input.content["payload"]["comment"]["user"]["id"], 99),
             github_binding(),
             never,
             nil
           ) == :none

    assert PushOfferReplies.attach(
             %{input | actor: %{kind: :bot, ref: "bot"}},
             github_binding(),
             never,
             nil
           ) ==
             :none
  end

  test "a delayed reply cannot acquire a newer question" do
    unavailable = fn _, _, _, _, _ -> {:error, :offer_unavailable} end
    assert PushOfferReplies.attach(comment("Yes"), github_binding(), unavailable, nil) == :none
  end

  defmodule Comments do
    def request(pages, :get, path, nil, _) do
      %{path: resource, query: query} = URI.parse(path)
      page = query |> URI.decode_query() |> Map.fetch!("page") |> String.to_integer()
      {:ok, %{status: 200, body: Map.get(pages, {resource, page}, [])}}
    end
  end

  test "an intervening question is preserved and an edited or deleted answer is unusable" do
    input = comment("Sure")
    raw = input.content["payload"]["comment"]

    offer = %{
      id: Ecto.UUID.generate(),
      comment_id: 40,
      offered_at: ~U[2026-10-01 12:00:00Z],
      question: "Push for CI?"
    }

    intervening = %{
      "id" => 42,
      "body" => "Should I update the docs?",
      "created_at" => "2026-10-01T12:00:00Z",
      "user" => %{"login" => "writer"}
    }

    comments_path = "/repos/octo/example/issues/7/comments"
    reviews_path = "/repos/octo/example/pulls/7/reviews"
    inline_path = "/repos/octo/example/pulls/7/comments"

    attach = fn pages ->
      {:ok, client} = Client.new(http: pages, requester: Comments)

      PushOfferReplies.attach(input, github_binding(), fn _, _, _, _, _ -> {:ok, offer} end, fn o,
                                                                                                r ->
        Client.PushReplyDiscussion.read(client, "octo/example", o, r)
      end)
    end

    pages = %{{comments_path, 1} => [intervening, raw]}
    assert {:ok, annotated} = attach.(pages)

    assert annotated.content["push_offer"]["intervening_comments"] == [
             %{"author" => "writer", "body" => "Should I update the docs?", "kind" => "comment"}
           ]

    assert attach.(%{
             {comments_path, 1} => [
               intervening,
               put_in(raw["updated_at"], "2026-10-01T12:00:04Z")
             ]
           }) == :none

    assert attach.(%{{comments_path, 1} => [intervening]}) == :none

    assert attach.(%{{comments_path, 1} => [intervening, put_in(raw["user"]["id"], 117)]}) ==
             :none

    review = Map.merge(intervening, %{"id" => 1001, "submitted_at" => "2026-10-01T12:00:01Z"})
    inline = %{intervening | "id" => 3, "body" => "Does this also need a changelog?"}

    assert {:ok, captured} =
             attach.(
               Map.merge(pages, %{{reviews_path, 1} => [review], {inline_path, 1} => [inline]})
             )

    assert [
             %{"kind" => "comment"},
             %{"kind" => "inline"},
             %{"kind" => "review", "ordering_uncertain" => true}
           ] = captured.content["push_offer"]["intervening_comments"]

    withdrawn = %{raw | "id" => 99, "body" => "Actually wait"}
    full_page = [%{intervening | "id" => 1} |> List.duplicate(99), [raw]] |> List.flatten()
    assert attach.(%{{comments_path, 1} => full_page, {comments_path, 2} => [withdrawn]}) == :none
    later_review = %{review | "submitted_at" => "2026-10-01T12:00:04Z", "user" => raw["user"]}
    assert attach.(Map.put(pages, {reviews_path, 1}, [later_review])) == :none

    long = %{intervening | "body" => String.duplicate("word ", 100)}

    assert {:ok, shortened} =
             attach.(Map.put(pages, {reviews_path, 1}, List.duplicate(review, 5)))

    assert [%{"earlier_comments_omitted" => true} | _] =
             shortened.content["push_offer"]["intervening_comments"]

    assert {:ok, shortened} = attach.(%{{comments_path, 1} => [long, raw]})
    assert [%{"truncated" => true}] = shortened.content["push_offer"]["intervening_comments"]
  end

  test "the offer-answer operation is scoped to GitHub, explicitly mutating and requires a current offer" do
    assert ToolVisibility.visible?("answer_github_push_offer", "github", :live)
    refute ToolVisibility.visible?("answer_github_push_offer", "github", :shadow)
    refute ToolVisibility.visible?("answer_github_push_offer", "slack", :live)
    refute ToolVisibility.discoverable?("answer_github_push_offer", %{active_events: []})
  end

  defp github_binding, do: %{name: "main", repository_id: 10}

  defp comment(body) do
    actor = %{"id" => 70, "login" => "reviewer", "type" => "User"}
    timestamp = "2026-10-01T12:00:01Z"

    struct(Input,
      occurred_at: ~U[2026-10-01 12:00:01Z],
      source: %{kind: "github", ref: "main"},
      actor: %{kind: :user, ref: "github-user:70"},
      event_kind: :message,
      content: %{
        "event_name" => "issue_comment",
        "payload" => %{
          "action" => "created",
          "issue" => %{"state" => "open", "number" => 7, "pull_request" => %{}},
          "sender" => actor,
          "comment" => %{
            "user" => actor,
            "id" => 44,
            "body" => body,
            "created_at" => timestamp,
            "updated_at" => timestamp
          }
        }
      }
    )
  end
end
