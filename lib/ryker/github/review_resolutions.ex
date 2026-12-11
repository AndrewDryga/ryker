defmodule Ryker.GitHub.ReviewResolutions do
  @moduledoc "Reconciles fixed findings and maintainers' accepted limits before a native verdict."
  alias Ryker.GitHub
  alias Ryker.GitHub.Client.{ReviewThreads, Transport}
  alias Ryker.GitHub.{InertText, RepositoryAccess, ReviewFindings}

  @accept_prefix "/ryker accept finding "

  @doc "Recognizes an explicit acceptance reply so ingress can require Maintain access."
  def acceptance_reply?(%{
        "action" => "created",
        "comment" => %{"in_reply_to_id" => id, "body" => @accept_prefix <> _}
      })
      when is_integer(id) and id > 0,
      do: true

  def acceptance_reply?(_payload), do: false

  def apply(_configured, %{event: event, resolved_findings: []}, _turn)
      when event in ["comment", "request_changes"],
      do: {:ok, []}

  def apply(configured, arguments, turn) do
    with :ok <- checked_head(arguments, turn),
         {:ok, findings} <-
           ReviewFindings.for_followup(configured, arguments.number, arguments.head_sha),
         {:ok, updates} <- prepare(configured, arguments, findings),
         :ok <- remaining_blockers(arguments, findings, updates) do
      resolve(configured, arguments, updates)
    end
  end

  defp checked_head(%{resolved_findings: []}, _turn), do: :ok

  defp checked_head(%{head_sha: head}, %{submission: submission}) do
    if get_in(submission || %{}, ["context", "workspace", "source", "selected_commit"]) == head,
      do: :ok,
      else: {:error, :review_head_unverified}
  end

  defp checked_head(_arguments, _turn), do: {:error, :review_head_unverified}

  defp prepare(configured, arguments, findings) do
    by_id = Map.new(findings, &{&1["comment_id"], &1})

    Enum.reduce_while(arguments.resolved_findings, {:ok, []}, fn update, {:ok, prepared} ->
      with {:ok, finding} <- Map.fetch(by_id, update["comment_id"]),
           {:ok, proof} <- proof(configured, arguments.number, finding, update) do
        {:cont, {:ok, [{finding, proof} | prepared]}}
      else
        :error -> {:halt, {:error, :review_changed}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp proof(configured, number, finding, %{"acceptance_comment_id" => id}) do
    repository = configured.repository_full_name
    root_id = finding["comment_id"]
    subject = "#{GitHub.api_url()}repos/#{repository}/pulls/#{number}"

    with {:ok,
          %{
            status: 200,
            body: %{
              "id" => ^id,
              "in_reply_to_id" => ^root_id,
              "pull_request_url" => ^subject,
              "user" => %{"type" => "User", "id" => actor, "login" => login},
              "updated_at" => timestamp,
              "body" => @accept_prefix <> reason
            }
          }} <-
           Transport.request(
             configured.client,
             :get,
             "/repos/#{repository}/pulls/comments/#{id}",
             nil
           ),
         reason <- String.trim(reason),
         true <- byte_size(reason) in 1..1_000 and current_acceptance?(timestamp, finding),
         :ok <-
           RepositoryAccess.authorize(
             configured.trusted_binding,
             %{"sender" => %{"type" => "User", "id" => actor, "login" => login}},
             configured.access_http,
             requester: configured.client.requester,
             minimum_role: :maintain
           ) do
      {:ok,
       %{
         "resolution" => "accepted_limit",
         "acceptance_comment_id" => id,
         "reason" => InertText.inert(reason)
       }}
    else
      _unverified -> {:error, :review_acceptance_unverified}
    end
  end

  defp proof(_configured, _number, _finding, %{"verification" => verification}),
    do: {:ok, %{"resolution" => "fixed", "verification" => verification}}

  defp current_acceptance?(timestamp, finding) when is_binary(timestamp) do
    with {:ok, accepted, _offset} <- DateTime.from_iso8601(timestamp),
         {:ok, root, _offset} <- DateTime.from_iso8601(finding["updated_at"]) do
      DateTime.compare(accepted, root) in [:eq, :gt]
    else
      _invalid -> false
    end
  end

  defp current_acceptance?(_timestamp, _finding), do: false

  defp remaining_blockers(%{event: event}, _findings, _updates)
       when is_binary(event) and event != "approve",
       do: :ok

  defp remaining_blockers(_arguments, findings, updates) do
    resolved_ids = MapSet.new(updates, fn {finding, _proof} -> finding["comment_id"] end)

    if Enum.any?(findings, fn finding ->
         finding["blocking"] and not finding["resolved"] and
           not MapSet.member?(resolved_ids, finding["comment_id"])
       end),
       do: {:error, :review_blockers_open},
       else: :ok
  end

  defp resolve(configured, arguments, updates) do
    Enum.reduce_while(updates, {:ok, []}, fn {finding, proof}, {:ok, resolutions} ->
      case ReviewThreads.resolve_followup(
             configured,
             arguments.number,
             arguments.head_sha,
             finding
           ) do
        {:ok, receipt} ->
          result =
            receipt
            |> Map.merge(proof)
            |> Map.put("comment_id", finding["comment_id"])
            |> Map.put("blocking_review_id", finding["blocking_review_id"])

          {:cont, {:ok, [result | resolutions]}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end
end
