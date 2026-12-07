defmodule Ryker.Learning.ProviderReceiptTest do
  use ExUnit.Case, async: true
  alias Ryker.Ingress.Inbox.Entry
  alias Ryker.Learning.ProviderReceipt

  test "free-form machine reports need corroboration while an authored decision remains eligible" do
    report =
      "The worker reports that the rollout policy currently allows zero unavailable instances."

    slack = %Entry{source_kind: "slack", actor_kind: :bot, content: %{"text" => report}}

    github = %Entry{
      source_kind: "github",
      actor_kind: :bot,
      content: %{
        "event_name" => "issue_comment",
        "payload" => %{"action" => "created", "comment" => %{"body" => report}}
      }
    }

    hook = %Entry{
      source_kind: "webhook",
      actor_kind: :system,
      content: %{"payload" => %{"summary" => report}}
    }

    for source <- [slack, github, hook], do: refute(ProviderReceipt.independent?(source))

    assert ProviderReceipt.independent?(%{
             slack
             | actor_kind: :user,
               content: %{
                 "text" =>
                   "We chose this policy to keep the single active replica serving during replacement."
               }
           })
  end

  test "a bare pointer supplies no lesson regardless of who pasted it or where it points" do
    url = "https://git.example.test/team/payments/pull/32"
    link = %{"type" => "link", "url" => url}

    block = %{
      "type" => "rich_text",
      "elements" => [%{"type" => "rich_text_section", "elements" => [link]}]
    }

    slack = %Entry{
      source_kind: "slack",
      actor_kind: :user,
      content: %{"text" => "<#{url}>", "blocks" => [block]}
    }

    github = %Entry{
      source_kind: "github",
      content: %{
        "event_name" => "issue_comment",
        "payload" => %{"action" => "created", "comment" => %{"body" => url}}
      }
    }

    webhook = %Entry{
      source_kind: "webhook",
      content: %{"event_type" => nil, "payload" => %{"url" => url}}
    }

    for entry <- [slack, github, webhook], do: assert(ProviderReceipt.only?(entry))

    refute ProviderReceipt.only?(%{
             slack
             | content: Map.put(slack.content, "text", "<#{url}|The charge must be idempotent>")
           })

    refute ProviderReceipt.only?(%{
             github
             | content:
                 put_in(
                   github.content,
                   ["payload", "comment", "body"],
                   "We must keep the idempotency key across retries: #{url}"
                 )
           })

    refute ProviderReceipt.only?(%{
             webhook
             | content:
                 put_in(
                   webhook.content,
                   ["payload", "reason"],
                   "Duplicate charges occurred without this check."
                 )
           })

    refute ProviderReceipt.only?(%{
             slack
             | content: Map.put(slack.content, "files", [%{"name" => "diagnosis"}])
           })
  end

  test "a standalone routine provider receipt supplies history without starting learning" do
    body =
      "testdata/slack/terraform-deployment-lifecycles.json"
      |> File.read!()
      |> Jason.decode!()
      |> Map.fetch!("controls")
      |> List.last()

    receipt = %Entry{
      source_kind: "slack",
      actor_kind: :bot,
      actor_ref: body["bot_id"],
      content: body
    }

    assert ProviderReceipt.only?(receipt)

    refute ProviderReceipt.only?(%{
             receipt
             | content: Map.put(body, "text", "The customer requires a manual release.")
           })

    refute ProviderReceipt.only?(%{
             receipt
             | content:
                 put_in(body, ["attachments", Access.at(1), "fields"], [%{"value" => "diagnosis"}])
           })

    refute ProviderReceipt.only?(%{receipt | actor_kind: :user})
  end
end
