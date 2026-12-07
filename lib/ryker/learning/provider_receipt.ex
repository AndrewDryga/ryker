defmodule Ryker.Learning.ProviderReceipt do
  @moduledoc "Source pointers and provider receipts whose complete content contributes no team lesson."
  alias Ryker.Ingress
  alias Ryker.Learning.EmptyChat
  alias Ryker.Maps

  @slack_fields ~w(attachments blocks files slack_event_kind subtype text app_id bot_id)
  @run_fields ~w(id ts color fallback title title_link text pretext footer footer_icon author_name author_icon)
  @state_fields ~w(id ts color fallback title author_name author_icon)
  @states ["Created", "Planning", "Applied", "Planned and Finished"]
  @description ~r/\A(?:CI apply — [a-f0-9]{7,64} — GitHub [0-9]+\/[0-9]+|\S+ [a-f0-9]{7,64} \(@[^,\s)]+, gh run [0-9]+\))\z/
  @plain_url ~r/\Ahttps?:\/\/[^\s<>|]+\z/u

  # Only the recorded machine template. Unknown attachments, blocks, files,
  # human text and custom run descriptions can carry an actual diagnosis.
  def only?(%Ingress.Inbox.Entry{
        source_kind: "slack",
        actor_kind: actor,
        actor_ref: sender,
        content: %{"text" => "", "subtype" => "bot_message", "attachments" => [run, state]} = body
      }) do
    authored_by_bot?(actor, sender, body) and slack_body?(body, ~w(blocks files)) and
      Maps.only_keys?(run, @run_fields) and Maps.only_keys?(state, @state_fields) and
      terraform_receipt?(run, state)
  end

  # A link is a pointer even when a person pasted it. A caption, a file or a
  # differently labelled Slack link might explain a decision and stays eligible.
  def only?(%Ingress.Inbox.Entry{source_kind: "slack", content: %{"text" => text} = body}) do
    slack_body?(body, ~w(attachments files)) and bare_link?(text) and
      link_blocks?(body["blocks"], text)
  end

  def only?(%Ingress.Inbox.Entry{
        source_kind: "webhook",
        content: %{"event_type" => nil, "payload" => payload}
      }) do
    case payload do
      %{"url" => link} when map_size(payload) == 1 -> bare_link?(link)
      other -> bare_link?(other)
    end
  end

  def only?(%Ingress.Inbox.Entry{
        source_kind: "github",
        content: %{"event_name" => event, "payload" => payload} = body
      }) do
    is_nil(body["request"]) and github_receipt?(event, payload)
  end

  def only?(_entry), do: false

  @doc "Whether this cited source can support a topic without a separate corroborating source."
  def independent?(%Ingress.Inbox.Entry{} = entry) do
    not only?(entry) and not EmptyChat.message?(entry) and not generated_prose?(entry)
  end

  # A free-form bot summary reports what another system said or did. Its
  # author's identity is host-owned. A team's decision needs someone's own
  # contribution or separately reported structured evidence. Preserve the
  # original, including when a human later cites it in a useful correction.
  defp generated_prose?(%{actor_kind: actor}) when actor not in [:app, :bot, :system], do: false

  defp generated_prose?(%{source_kind: "slack", content: %{"text" => text} = body})
       when is_binary(text) do
    Enum.all?(~w(attachments files), &(body[&1] in [nil, []]))
  end

  defp generated_prose?(%{source_kind: "github", content: %{"event_name" => event}}) do
    event in ~w(issue_comment pull_request_review_comment pull_request_review issues pull_request)
  end

  defp generated_prose?(%{source_kind: "webhook", content: %{"payload" => payload}}) do
    is_binary(payload) or
      (is_map(payload) and Maps.only_keys?(payload, ~w(text body summary message url)))
  end

  defp generated_prose?(_entry), do: false

  defp github_receipt?(event, %{"action" => "completed"} = payload)
       when event in ["check_suite", "workflow_job"] do
    get_in(payload, [event, "conclusion"]) == "success"
  end

  # The authored body of a new comment is the contribution. The rest of the
  # GitHub envelope identifies the repository, thread, author and parent issue.
  defp github_receipt?("issue_comment", %{"action" => "created", "comment" => %{"body" => body}}),
    do: bare_link?(body)

  defp github_receipt?(_event, _payload), do: false

  defp authored_by_bot?(:app, sender, %{"app_id" => sender}) when is_binary(sender), do: true
  defp authored_by_bot?(:bot, sender, %{"bot_id" => sender}) when is_binary(sender), do: true
  defp authored_by_bot?(_actor, _sender, _body), do: false

  defp slack_body?(body, empty_keys) do
    Maps.only_keys?(body, @slack_fields) and Enum.all?(empty_keys, &(body[&1] in [nil, []]))
  end

  defp bare_link?("<" <> _ = text) do
    case Regex.run(~r/\A<(https?:\/\/[^\s<>|]+)(?:\|\1)?>\z/u, text) do
      [_, url] -> bare_link?(url)
      _other -> false
    end
  end

  defp bare_link?(text) when is_binary(text) do
    Regex.match?(@plain_url, text) and URI.parse(text).host not in [nil, ""]
  end

  defp bare_link?(_other), do: false

  defp link_blocks?(blocks, _text) when blocks in [nil, []], do: true

  defp link_blocks?(
         [
           %{
             "type" => "rich_text",
             "elements" => [
               %{
                 "type" => "rich_text_section",
                 "elements" => [%{"type" => "link", "url" => url} = link]
               } = section
             ]
           } = block
         ],
         text
       ) do
    Maps.only_keys?(block, ~w(type block_id elements)) and
      Maps.only_keys?(section, ~w(type elements)) and Maps.only_keys?(link, ~w(type url)) and
      text in [url, "<#{url}>", "<#{url}|#{url}>"]
  end

  defp link_blocks?(_blocks, _text), do: false

  defp terraform_receipt?(
         %{
           "title" => "Run run-" <> id = title,
           "text" => description,
           "title_link" => link,
           "footer" => "HCP Terraform"
         } = run,
         %{"title" => "Run " <> status} = state
       )
       when is_binary(description) and is_binary(link) do
    status in @states and Regex.match?(@description, description) and
      run["fallback"] == title and state["fallback"] == title <> " - Run " <> status and
      valid_workspace?(URI.parse(link), id, run["pretext"])
  end

  defp terraform_receipt?(_run, _state), do: false

  defp valid_workspace?(
         %URI{
           scheme: "https",
           host: "app.terraform.io",
           path: path,
           query: nil,
           fragment: nil,
           userinfo: nil
         },
         id,
         pretext
       )
       when is_binary(path) do
    case String.split(path, "/") do
      ["", "app", org, workspace, "runs", run] ->
        run == "run-" <> id and
          pretext ==
            "Run notification for <https://app.terraform.io/app/#{org}/#{workspace}|#{org}/#{workspace}>"

      _other ->
        false
    end
  end

  defp valid_workspace?(_uri, _id, _pretext), do: false
end
