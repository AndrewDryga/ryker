defmodule Ryker.GitHub.Renderer do
  @moduledoc """
  Host-owned Markdown projection for typed records delivered to GitHub.

  The projection preserves each durable question, wait, or offer in readable
  Markdown; the evidence and findings an answer rests on stay in Ryker. Confirmable inert offers carry a host-owned textual
  command; governed Emisar and publication approvals stay on their existing
  authoritative surfaces.
  """
  alias Ryker.Emisar
  alias Ryker.Records
  alias Ryker.Schedules

  @maximum_records 64
  @investigation_kinds ~w(evidence coverage finding progress goal goal_state alert_assessment guidance_result)
  @offer_kinds ~w(task_offer publication_offer schedule_offer automation_change_offer memory_offer preference_offer guidance_offer standing_assignment_offer)
  @confirmable_offer_kinds ~w(automation_change_offer memory_offer preference_offer guidance_offer standing_assignment_offer)

  @spec render(map(), String.t() | nil) :: {:ok, String.t()} | {:error, term()}
  def render(document, offer_base \\ nil)

  def render(%{"emisar_approval_statuses" => [_first | _rest] = statuses} = document, _offer_base)
      when map_size(document) == 1 do
    prepared = Enum.map(statuses, &Emisar.ApprovalStatus.prepare/1)

    if Enum.all?(prepared, &match?({:ok, _status}, &1)) do
      body =
        Enum.map_join(prepared, "\n\n---\n\n", fn {:ok, status} -> status_markdown(status) end)

      which = if length(statuses) == 1, do: "this action", else: "these actions"
      {:ok, body <> "\n\nGitHub cannot approve #{which}."}
    else
      {:error, {:invalid_github_render, :emisar_approval_statuses}}
    end
  end

  def render(%{"message" => message} = document, _offer_base)
      when is_binary(message) and map_size(document) == 1,
      do: {:ok, message}

  def render(%{"message" => message, "records" => records} = document, offer_base)
      when is_binary(message) and map_size(document) == 2 and is_list(records) and
             length(records) <= @maximum_records do
    with {:ok, sections} <- render_records(records, offer_base) do
      {:ok, Enum.join([message | sections], "\n\n")}
    end
  end

  def render(_document, _offer_base), do: {:error, {:invalid_github_render, :document}}

  # The same review Slack reports, in Markdown: current status first, then the
  # decisions oldest first. A run no human reviewed states nothing here.
  defp review_markdown(status) do
    case Emisar.ApprovalStatus.review_summary(status) do
      nil ->
        ""

      %{summary: summary, history: history} ->
        Enum.map_join([summary | history], "\n", &("\n" <> escape(&1))) <> "\n"
    end
  end

  defp error_markdown(%{"remote_error" => error}) when is_binary(error),
    do: "\n\n**Error:** #{escape(error)}"

  defp error_markdown(_status), do: ""

  defp render_records(records, offer_base) do
    Enum.reduce_while(records, {:ok, []}, fn record, {:ok, rendered} ->
      case render_record(record, offer_base) do
        {:ok, ""} -> {:cont, {:ok, rendered}}
        {:ok, section} -> {:cont, {:ok, rendered ++ [section]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp render_record(
         %{"kind" => kind, "payload" => payload, "ref" => ref, "status" => status} = record,
         offer_base
       )
       when map_size(record) == 4 and is_binary(kind) and is_map(payload) and is_binary(ref) and
              status in ["open", "confirmed"] do
    payload = Records.Record.public_payload(kind, payload)

    case Records.RecordPayload.prepare(kind, payload, ref) do
      {:ok, %{payload: prepared}} -> record_markdown(kind, prepared, ref, status, offer_base)
      _invalid -> {:error, {:invalid_github_render, :record}}
    end
  end

  defp render_record(_record, _offer_base), do: {:error, {:invalid_github_render, :record}}

  defp record_markdown(
         "task_offer",
         %{"kind" => "engineering"} = payload,
         ref,
         "open",
         offer_base
       ) do
    repository = if payload["repository"], do: " in `#{escape(payload["repository"])}`", else: ""

    control =
      case offer_base do
        nil ->
          confirmation(ref)

        base ->
          "\n\n[**Review and start task**](#{base}/#{URI.encode(ref, &URI.char_unreserved?/1)})\n\nReview the exact brief, then approve it with your GitHub account. Opening the link starts no work."
      end

    {:ok,
     "### Proposed engineering task\n\n**#{escape(payload["title"])}**#{repository}#{control}"}
  end

  defp record_markdown(kind, payload, ref, status, _offer_base),
    do: record_markdown(kind, payload, ref, status)

  defp record_markdown("emisar_approval", payload, _ref, "open") do
    {:ok,
     """
     ### Approval required in Emisar

     `#{escape(payload["action_id"])}` is paused before execution on `#{escape(Emisar.ApprovalStatus.runner_name(payload["runner_ref"]))}`. Pack: `#{escape(Emisar.ApprovalStatus.pack_name(payload["pack_ref"]))}`. Expires: `#{escape(payload["expires_at"])}`.

     [Open approval](#{payload["approval_url"]}). GitHub cannot approve this action.
     """
     |> String.trim()}
  end

  defp record_markdown("input_request", payload, _ref, "open") do
    reply =
      case payload["choices"] do
        [] -> "Reply in this thread with your answer."
        _choices -> "Reply in this thread with one of these or your own answer."
      end

    # The reply asks the question; this adds only the answers and how to give one (Andrew,
    # 2026-10-04, of a question asked twice: "in the reply").
    {:ok,
     [
       payload["choices"] |> Enum.map_join("\n", &"- #{escape(&1)}"),
       reply
     ]
     |> Enum.reject(&(&1 == ""))
     |> Enum.join("\n\n")}
  end

  defp record_markdown("event_wait", %{"deadline_at" => nil}, _ref, "open"), do: {:ok, ""}

  defp record_markdown("event_wait", payload, _ref, "open") do
    {:ok,
     """
     ### Waiting for an external event

     #{escape(payload["verification"])}

     Deadline: `#{escape(payload["deadline_at"])}`
     """
     |> String.trim()}
  end

  # What an answer rests on stays in Ryker, as it always has on Slack. Printed under a pull
  # request reply, "Evidence — citation:47ef…" and "Finding — explained" read as machinery, not a
  # teammate (Andrew, 2026-09-30, on emisar#87). They are still validated above.
  defp record_markdown(kind, _payload, _ref, _status) when kind in @investigation_kinds,
    do: {:ok, ""}

  defp record_markdown("task_offer", payload, _ref, "open") do
    repository = if payload["repository"], do: " in `#{escape(payload["repository"])}`", else: ""

    {:ok,
     "### Proposed #{escape(payload["kind"])} task\n\n**#{escape(payload["title"])}**#{repository}\n\nStarting it requires an explicit operator confirmation in a supported Ryker control surface."}
  end

  defp record_markdown("publication_offer", payload, _ref, "open") do
    {:ok,
     "### Publication review offered\n\n**#{escape(payload["title"])}**\n\nNo branch or pull request is published until an operator reviews the committed workspace."}
  end

  # How often is the recurrence a confirmation saves, in the words every
  # surface uses; the title and task are the model's and may say otherwise.
  defp record_markdown("schedule_offer", payload, ref, "open") do
    cadence = Schedules.ScheduleCadence.describe(payload["recurrence"], payload["timezone"])

    {:ok,
     "### Schedule offered\n\n**#{escape(payload["title"])}**\n\nWhen: #{escape(cadence)}\n\nThis is an inert offer.#{confirmation(ref)}"}
  end

  defp record_markdown(kind, payload, ref, "open") when kind in @confirmable_offer_kinds do
    title = payload["summary"] || payload["subject"] || payload["key"] || payload["task"] || kind

    {:ok,
     "**Ryker offer — #{escape(title)}:** This durable behavior remains inert.#{confirmation(ref)}"}
  end

  defp record_markdown(kind, _payload, _ref, "open") when kind in @offer_kinds,
    do: {:error, {:invalid_github_render, :record}}

  defp record_markdown(_kind, _payload, _ref, _status),
    do: {:error, {:invalid_github_render, :record}}

  defp confirmation(ref) do
    "\n\nTo confirm this offer, reply in this discussion with:\n\n`/ryker confirm #{escape(ref)}`\n\nAnyone with Maintain or Admin access to this repository can confirm. Repeating the command is safe."
  end

  defp escape(value) when is_binary(value) do
    value
    |> String.replace("\\", "\\\\")
    |> String.replace("`", "\\`")
    |> String.replace("[", "\\[")
    |> String.replace("]", "\\]")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
  end

  defp status_markdown(status) do
    run =
      if status["run_url"],
        do: "[Open run](#{status["run_url"]})",
        else: "Run: `#{escape(status["run_id"])}`"

    """
    ### Governed action — #{escape(Emisar.ApprovalStatus.label(status["status"]))}

    `#{escape(status["action_id"])}` on `#{escape(Emisar.ApprovalStatus.runner_name(status["runner_ref"]))}`. Pack: `#{escape(Emisar.ApprovalStatus.pack_name(status["pack_ref"]))}`.
    #{review_markdown(status)}
    #{run} · [Open approval](#{status["approval_url"]})#{error_markdown(status)}
    """
    |> String.trim()
  end
end
