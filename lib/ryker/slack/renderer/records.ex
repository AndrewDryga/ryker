defmodule Ryker.Slack.Renderer.Records do
  @moduledoc """
  Renders the durable records attached to a reply: offers awaiting a human
  decision, questions and their answers, event waits, publication reviews and
  the source links evidence records earned.

  Interactive controls come only from validated records, so model output can
  never invent an action id, a button value or a confirmation flow.
  """
  import Ryker.Slack.Renderer.Blocks
  import Ryker.Slack.Renderer.Fields
  alias Ryker.Delivery
  alias Ryker.InspectionRedactor
  alias Ryker.Maps
  alias Ryker.Publication
  alias Ryker.Records
  alias Ryker.Reference
  alias Ryker.Slack
  alias Ryker.Slack.Renderer.{EmisarReview, MonitoringFooter, Offers, SavedEntityCard}
  alias Ryker.Slack.ReplyRecords
  alias Ryker.Text
  alias Ryker.UTCDateTime
  alias Ryker.Wording

  @maximum_records 64
  # Investigation records render nothing; at most this many of the rest may
  # present on one reply.
  @maximum_presented_records 20
  # Slack bounds a context element at 3,000 characters, and one source link has
  # to fit in it beside the "Sources · " prefix.
  @maximum_context_characters 3_000
  @maximum_source_link_characters 2_980
  @reference ~r/\A(?:record|publication):[A-Za-z0-9_.:-]{1,240}\z/
  @investigation_kinds ~w(evidence coverage finding progress goal goal_state alert_assessment guidance_result)
  @confirmation_kinds ~w(automation_change_offer guidance_offer memory_offer preference_offer schedule_offer standing_assignment_offer)
  # Every open offer renders from its prepared payload alone; the Slack post
  # offer is the exception because the host adds the landed message's URL.
  @offer_kinds ~w(task_offer publication_offer) ++ @confirmation_kinds
  # A bounded page of flagged files, each path shortened on its own line.
  @findings_shown 5
  @maximum_finding_path 120

  @spec validate(term()) :: :ok | {:error, term()}
  def validate(values) when is_list(values) and length(values) <= @maximum_records do
    presented = Enum.count(values, &(is_map(&1) and &1["kind"] not in @investigation_kinds))

    if presented <= @maximum_presented_records,
      do: :ok,
      else: {:error, {:invalid_slack_render, :records}}
  end

  def validate(_values), do: {:error, {:invalid_slack_render, :records}}

  @spec render([map()], :interactive | :read_only) :: {:ok, [map()]} | {:error, term()}
  def render(records, mode \\ :interactive)

  # Validation runs under the turn locks. Recheck every payload against
  # the same snapshot, then forget it before rendering another reply.
  def render([_, _ | _] = records, mode),
    do: InspectionRedactor.with_configured_secrets(fn -> render_records(records, mode) end)

  def render(records, mode), do: render_records(records, mode)

  defp render_records(records, mode) do
    result =
      records
      |> Enum.chunk_by(&open_approval?/1)
      |> render_each(&render_chunk(&1, mode))

    with {:ok, blocks} <- result do
      blocks = blocks ++ source_blocks(records)
      {:ok, if(mode == :read_only, do: read_only_blocks(blocks), else: blocks)}
    end
  end

  @doc "Answered-question receipts for accessible text, after `render/1` validates the records."
  @spec question_receipts([map()]) :: String.t()
  def question_receipts(records) do
    receipts =
      for %{"kind" => "input_request", "status" => "answered"} = record <- records do
        presentation = Map.get(record, "presentation", %{})
        answered_question_text(presentation)
      end

    Enum.join(receipts, "\n")
  end

  @doc "Current host monitoring receipts for the accessible notification text."
  def monitoring_receipts(records) do
    records
    |> Enum.flat_map(fn
      %{"kind" => "event_wait", "presentation" => %{"monitoring" => status}} ->
        [MonitoringFooter.text(status, false)]

      _ ->
        []
    end)
    |> Enum.join("\n")
  end

  # Each item's blocks in order, or the first refusal.
  defp render_each(items, render) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, blocks} ->
      case render.(item) do
        {:ok, rendered} -> {:cont, {:ok, blocks ++ rendered}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp open_approval?(%{"kind" => "emisar_approval", "status" => "open"} = record),
    do: map_size(record) == 4

  defp open_approval?(_record), do: false

  # Approvals asked for together are shown together, so the ones that share
  # their action are one card (`EmisarReview`).
  defp render_chunk([first | _rest] = chunk, mode) do
    if open_approval?(first) do
      with {:ok, approvals} <- prepared_approvals(chunk),
           do: {:ok, EmisarReview.approval_blocks(approvals)}
    else
      render_each(chunk, &render_record_mode(&1, mode))
    end
  end

  defp render_record_mode(record, mode) do
    with {:ok, blocks} <- render_record(record) do
      case {mode, record} do
        {:read_only, %{"kind" => "input_request", "status" => "open", "payload" => payload}} ->
          choices =
            Enum.map(payload["choices"], &%{"type" => "section", "text" => plain_text(&1)})

          {:ok, choices}

        _ ->
          {:ok, blocks}
      end
    end
  end

  defp read_only_blocks(blocks) do
    blocks
    |> Enum.reject(&(&1["type"] in ["actions", "input"]))
    |> Enum.map(&Map.delete(&1, "accessory"))
  end

  defp prepared_approvals(records) do
    Enum.reduce_while(records, {:ok, []}, fn %{"payload" => payload, "ref" => ref}, {:ok, done} ->
      with :ok <- reference(ref),
           {:ok, %{payload: prepared}} <-
             Records.RecordPayload.prepare("emisar_approval", payload, ref) do
        {:cont, {:ok, done ++ [{ref, prepared}]}}
      else
        _invalid -> {:halt, {:error, {:invalid_slack_render, :record}}}
      end
    end)
  end

  defp render_record(
         %{"kind" => "evidence", "presentation" => %{"source_url" => url} = meta} = record
       )
       when map_size(record) == 5 and map_size(meta) == 1 do
    if ReplyRecords.safe_url?(url),
      do: record |> Map.delete("presentation") |> render_record(),
      else: {:error, {:invalid_slack_render, :record}}
  end

  # The host adds the next scheduled check it already knows; without it the
  # wait's own matcher says when the next check is.
  defp render_record(
         %{"kind" => "event_wait", "presentation" => %{"monitoring" => status} = meta} = record
       )
       when map_size(record) == 5 and map_size(meta) == 1 do
    base = record |> Map.delete("presentation") |> event_wait(nil)

    with {:ok, _} <- base,
         do: MonitoringFooter.render(status)
  end

  defp render_record(
         %{"kind" => "event_wait", "presentation" => %{"next_check_at" => at} = meta} = record
       )
       when map_size(record) == 5 and map_size(meta) == 1 and is_binary(at) do
    case UTCDateTime.parse(at) do
      {:ok, _time} -> record |> Map.delete("presentation") |> event_wait(at)
      _invalid -> {:error, {:invalid_slack_render, :record}}
    end
  end

  defp render_record(%{"kind" => "event_wait"} = record) when map_size(record) == 4,
    do: event_wait(record, nil)

  defp render_record(%{"kind" => kind} = record)
       when kind in ["publication_review", "publication_result"] do
    case Publication.Card.prepare_record(record) do
      {:ok, payload} -> {:ok, publication_blocks(kind, record["ref"], payload)}
      _invalid -> {:error, {:invalid_slack_render, :record}}
    end
  end

  # A confirmed offer keeps the saved entity's full detail and its exact
  # removal control on the message; the host attaches the entity projection
  # because the offer payload alone no longer describes what was saved.
  defp render_record(
         %{
           "kind" => kind,
           "payload" => payload,
           "presentation" => %{"entity" => entity} = presentation,
           "ref" => ref,
           "status" => "confirmed"
         } = record
       )
       when map_size(record) == 5 and map_size(presentation) == 1 and
              kind in @confirmation_kinds do
    with :ok <- reference(ref),
         {:ok, _prepared} <- Records.RecordPayload.prepare(kind, payload, ref),
         :ok <- SavedEntityCard.validate(entity) do
      {:ok, SavedEntityCard.blocks(entity)}
    else
      _invalid -> {:error, {:invalid_slack_render, :record}}
    end
  end

  # Once retention has removed what a confirmed offer saved, the offer says so:
  # it rendered as nothing, and the whole reply it sat in could never be
  # repainted again (2026-10-04 review).
  defp render_record(
         %{"kind" => kind, "payload" => payload, "ref" => ref, "status" => "confirmed"} = record
       )
       when map_size(record) == 4 and kind in @confirmation_kinds do
    with :ok <- reference(ref),
         {:ok, %{payload: prepared}} <- Records.RecordPayload.prepare(kind, payload, ref) do
      {:ok,
       [context("*#{escape(saved_name(kind, prepared))}* was saved and has since been removed.")]}
    else
      _invalid -> {:error, {:invalid_slack_render, :record}}
    end
  end

  # The host adds the repository GitHub knows to a task offer, so the card and
  # its Start dialog name it as people do.
  defp render_record(
         %{
           "kind" => "task_offer",
           "payload" => payload,
           "presentation" => presentation,
           "ref" => ref,
           "status" => "open"
         } = record
       )
       when map_size(record) == 5 do
    with :ok <- reference(ref),
         :ok <- Offers.task_offer_presentation(presentation),
         {:ok, %{payload: prepared}} <- Records.RecordPayload.prepare("task_offer", payload, ref) do
      {:ok, Offers.task_offer_blocks(ref, prepared, presentation)}
    else
      _invalid -> {:error, {:invalid_slack_render, :record}}
    end
  end

  # The host adds the repository GitHub knows to a schedule offer, so the
  # access its runs get names it as people do.
  defp render_record(
         %{
           "kind" => "schedule_offer",
           "payload" => payload,
           "presentation" => presentation,
           "ref" => ref,
           "status" => "open"
         } = record
       )
       when map_size(record) == 5 do
    with :ok <- reference(ref),
         :ok <- Offers.schedule_offer_presentation(presentation),
         {:ok, %{payload: prepared}} <-
           Records.RecordPayload.prepare("schedule_offer", payload, ref) do
      {:ok, Offers.schedule_offer_blocks(ref, prepared, presentation)}
    else
      _invalid -> {:error, {:invalid_slack_render, :record}}
    end
  end

  defp render_record(
         %{"kind" => kind, "payload" => payload, "ref" => ref, "status" => "open"} = record
       )
       when map_size(record) == 4 and kind in @offer_kinds do
    with :ok <- reference(ref),
         {:ok, %{payload: prepared}} <- Records.RecordPayload.prepare(kind, payload, ref) do
      {:ok, Offers.blocks(kind, ref, prepared)}
    else
      _invalid -> {:error, {:invalid_slack_render, :record}}
    end
  end

  defp render_record(
         %{
           "kind" => "task_offer",
           "payload" => payload,
           "ref" => ref,
           "status" => "confirmed"
         } = record
       )
       when map_size(record) in [4, 5] do
    presentation = Map.get(record, "presentation", %{})

    with :ok <- reference(ref),
         :ok <- Offers.task_offer_presentation(presentation),
         {:ok, %{payload: prepared}} <- Records.RecordPayload.prepare("task_offer", payload, ref) do
      {:ok, Offers.confirmed_task_offer(prepared, presentation)}
    else
      _invalid -> {:error, {:invalid_slack_render, :record}}
    end
  end

  defp render_record(
         %{
           "kind" => "slack_post_offer",
           "payload" => payload,
           "ref" => ref,
           "status" => status
         } = record
       )
       when map_size(record) in [4, 5] and status in ["open", "confirmed"] do
    # The host adds `message_url` once the post has actually landed; it is the
    # one key on this card the model never authored.
    url = Map.get(record, "message_url")

    with true <- Map.keys(record) -- ~w(kind payload ref status message_url) == [],
         :ok <- reference(ref),
         :ok <- optional_https_url(url),
         {:ok, %{payload: prepared}} <-
           Records.RecordPayload.prepare("slack_post_offer", payload, ref) do
      prepared = Map.put(prepared, "message_url", url)
      {:ok, Offers.slack_post_offer(ref, prepared, status)}
    else
      _invalid -> {:error, {:invalid_slack_render, :record}}
    end
  end

  defp render_record(
         %{"kind" => kind, "payload" => payload, "ref" => ref, "status" => status} = record
       )
       when map_size(record) == 4 and kind in @investigation_kinds and
              status in ["open", "confirmed", "superseded", "dismissed"] do
    payload = Records.Record.public_payload(kind, payload)

    with :ok <- reference(ref),
         {:ok, _prepared} <- Records.RecordPayload.prepare(kind, payload, ref) do
      {:ok, []}
    else
      _invalid -> {:error, {:invalid_slack_render, :record}}
    end
  end

  defp render_record(
         %{
           "kind" => "input_request",
           "payload" => payload,
           "ref" => ref,
           "status" => status
         } = record
       )
       when map_size(record) in [4, 5] and
              status in ["open", "answered", "dismissed", "superseded"] do
    presentation = Map.get(record, "presentation", %{})

    with :ok <- reference(ref),
         :ok <- question_presentation(presentation, status),
         {:ok, %{payload: prepared}} <-
           Records.RecordPayload.prepare("input_request", payload, ref) do
      if status == "open" do
        {:ok, input_request_blocks(ref, prepared)}
      else
        {:ok,
         [question_status(status, presentation)] ++ remembered_blocks(presentation["memory"])}
      end
    else
      _invalid -> {:error, {:invalid_slack_render, :record}}
    end
  end

  defp render_record(_record), do: {:error, {:invalid_slack_render, :record}}

  defp event_wait(%{"payload" => payload, "ref" => ref, "status" => status}, next_check)
       when status in ["open", "answered", "superseded", "dismissed"] do
    with :ok <- reference(ref),
         {:ok, %{payload: prepared}} <- Records.RecordPayload.prepare("event_wait", payload, ref) do
      {:ok, if(status == "open", do: event_wait_blocks(prepared, next_check), else: [])}
    else
      _invalid -> {:error, {:invalid_slack_render, :record}}
    end
  end

  defp event_wait(_record, _next_check), do: {:error, {:invalid_slack_render, :record}}

  # The card says whether the change is going anywhere and, when it is not, why
  # and what the reader can do. It printed "Gate: `failed` · Rebase: `clean`",
  # the candidate tree and "Blocked by: gate_failed" instead (#test,
  # 2026-09-28): Coop's enums, an internal hash and a raw code.
  defp publication_blocks("publication_review", ref, payload) do
    detail =
      section(
        compact_lines([
          "*#{escape(payload["title"])}*",
          "Repository: `#{escape(payload["repository"])}`"
        ])
      )

    cond do
      payload["draft_authorized"] ->
        [detail, section("I'm opening the draft pull request for this candidate now.")]

      payload["publishable"] ->
        [
          detail,
          actions(
            ref,
            button(
              "ryker_publish_draft",
              "Publish draft PR",
              ref,
              "primary",
              "Publish reviewed draft PR",
              "Open a draft pull request from this reviewed change? Merging and deploying stay separate decisions.",
              "Publish draft"
            )
          )
        ]

      true ->
        # Every publication comes from a confirmed task, whose card carries the
        # recovery controls; a correction the reader asks for is checked again when
        # its turn completes.
        [
          detail,
          section(refusal(payload)),
          section(
            "Reply in this thread to ask me to fix it, and I'll check the new change when I'm done. To check this same change again, use *Review latest state* on the task card, or *Discard candidate* to stop publishing it."
          )
        ]
    end
  end

  defp publication_blocks("publication_result", ref, payload) do
    summary =
      compact_lines([
        "*Draft pull request published · #{escape(payload["title"])}*",
        "Repository: `#{escape(payload["repository"])}`",
        "PR: #{escape(payload["pull_request_url"])}",
        "Commit: `#{payload["commit_sha"]}`"
      ])

    open =
      "ryker_open_publication"
      |> url_button("Open PR", ref, payload["pull_request_url"])
      |> maybe_button_style("primary")

    [section(summary), actions(ref, [open])]
  end

  defp refusal(payload) do
    causes =
      Publication.Review.refusal(%{
        "gate" => payload["gate"],
        "not_publishable_reasons" => payload["reasons"],
        "policy_findings" => payload["policy_findings"],
        "rebase" => payload["rebase"]
      })

    case causes do
      [] ->
        "No cause was recorded."

      causes ->
        compact_lines(
          Enum.map(causes, &Wording.sentence/1) ++ flagged_files(payload["policy_findings"])
        )
    end
  end

  # The findings clause comes last, so the files it counts follow it.
  defp flagged_files(findings) do
    findings = Publication.Review.findings(findings)
    lines = findings |> Enum.take(@findings_shown) |> Enum.map(&flagged_file/1)

    if length(findings) > @findings_shown,
      do: lines ++ ["Showing #{@findings_shown} of #{length(findings)} issues."],
      else: lines
  end

  # A path is shown only as code. A backtick would end that span early and let
  # the rest of a name the change chose read as Slack formatting.
  defp flagged_file({path, problem}) do
    if String.contains?(path, "`"),
      do: flagged_file(:unrecognized),
      else: "• `#{escape(Text.shorten(path, @maximum_finding_path))}` #{escape(problem)}."
  end

  defp flagged_file(:unrecognized), do: "• An issue I can't describe."

  # The reply asks the question, so the card under it adds only what the reply cannot: the
  # answer controls (Andrew, 2026-10-04, of a question asked in both: "in the reply"). A
  # question answered in the thread adds nothing.
  defp input_request_blocks(_ref, %{"choices" => []}), do: []

  defp input_request_blocks(ref, %{"choices" => choices}) do
    {details, options} = question_options(ref, choices)
    details ++ question_controls(ref, options)
  end

  defp question_options(ref, choices) do
    numbered? = Enum.any?(choices, &(String.length(&1) > maximum_button_characters()))

    options =
      choices
      |> Enum.with_index()
      |> Enum.map(fn {choice, index} ->
        label = if numbered?, do: "Option #{index + 1}", else: choice
        %{"text" => plain_text(label), "value" => "#{ref}|#{index}"}
      end)

    details =
      if numbered? do
        text =
          choices
          |> Enum.with_index(1)
          |> Enum.map_join("\n\n", fn {choice, index} -> "Option #{index}\n#{choice}" end)

        [%{"type" => "section", "text" => plain_text(text)}]
      else
        []
      end

    {details, options}
  end

  defp question_controls(ref, options) when length(options) <= 5 do
    elements =
      options
      |> Enum.with_index()
      |> Enum.map(fn {option, index} ->
        Map.merge(option, %{"type" => "button", "action_id" => "ryker_answer_input_#{index}"})
      end)

    [%{"block_id" => ref, "elements" => elements, "type" => "actions"}]
  end

  defp question_controls(ref, options) do
    [
      %{
        "type" => "actions",
        "block_id" => ref,
        "elements" => [
          %{
            "type" => "radio_buttons",
            "action_id" => "ryker_question_choice",
            "options" => options
          }
        ]
      },
      %{
        "type" => "actions",
        "block_id" => "#{ref}:submit",
        "elements" => [
          %{
            "type" => "button",
            "action_id" => "ryker_submit_input",
            "text" => plain_text("Submit answer"),
            "value" => ref
          }
        ]
      },
      context("Choose one, then submit. You can also reply in this thread.")
    ]
  end

  defp question_status("answered", %{"answer" => %{"user_ref" => user, "choice" => choice}}) do
    author =
      if user do
        user = String.replace_prefix(user, "slack:user:", "")
        "Answered by #{mention(user)}"
      else
        "Answered · Person not recorded"
      end

    detail = answer_detail(choice)

    %{
      "type" => "context",
      "elements" => [
        %{"type" => "mrkdwn", "text" => author},
        plain_text(detail)
      ]
    }
  end

  defp question_status(status, _presentation), do: context(question_status(status))

  defp question_status("answered"), do: "Answered · Answer details unavailable"
  defp question_status("dismissed"), do: "Question closed"
  defp question_status("superseded"), do: "Replaced by a newer question"

  defp answered_question_text(%{
         "answer" => %{"user_ref" => user, "user_name" => name, "choice" => choice}
       }) do
    name = name || "Slack user"
    author = if user, do: "Answered · #{escape(name)}", else: "Answered · Person not recorded"
    detail = choice |> answer_detail() |> escape()
    author <> " " <> detail
  end

  defp answered_question_text(_presentation), do: question_status("answered")

  defp answer_detail(choice) when is_binary(choice), do: ~s(· Selected "#{choice}")
  defp answer_detail(nil), do: "· Replied in thread"

  defp event_wait_blocks(%{"deadline_at" => nil}, _next_check), do: []

  # A wait for a set time says when it is due; its deadline is the host's own
  # bound on it, which read "Monitoring deadline" under "in 2 minutes" (2026-10-10).
  defp event_wait_blocks(%{"event_matcher" => %{"type" => "at", "at" => at}}, _next_check)
       when is_binary(at),
       do: [context("Next check #{slack_date(at)}")]

  defp event_wait_blocks(%{"deadline_at" => deadline, "event_matcher" => matcher}, next_check) do
    next_check = next_check || scheduled_check(matcher)

    text =
      [
        earlier_check?(next_check, deadline) && "Next check #{slack_date(next_check)}",
        "Watching until #{slack_date(deadline)}"
      ]
      |> Enum.filter(&is_binary/1)
      |> Enum.join(" · ")

    [context(text)]
  end

  defp scheduled_check(%{"type" => "source_event"} = matcher), do: matcher["poll_after"]
  defp scheduled_check(%{"type" => "at"} = matcher), do: matcher["at"]
  defp scheduled_check(_matcher), do: nil

  defp earlier_check?(nil, _deadline), do: false

  defp earlier_check?(at, deadline) do
    {:ok, at} = UTCDateTime.parse(at)
    {:ok, deadline} = UTCDateTime.parse(deadline)
    DateTime.compare(at, deadline) == :lt
  end

  defp source_blocks(records) do
    evidence =
      Enum.filter(records, &(&1["kind"] == "evidence" and &1["status"] in ["open", "confirmed"]))

    superseded =
      evidence
      |> Enum.flat_map(&(get_in(&1, ["payload", "supersedes"]) || []))
      |> MapSet.new()

    evidence
    |> Enum.reject(&MapSet.member?(superseded, &1["ref"]))
    |> Enum.flat_map(&source_link/1)
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
    |> Enum.chunk_while("Sources", &source_chunk/2, fn
      "Sources" -> {:cont, []}
      text -> {:cont, text, []}
    end)
    |> Enum.map(&context/1)
  end

  defp source_chunk(link, text) do
    next = text <> " · " <> link

    if String.length(next) <= @maximum_context_characters,
      do: {:cont, next},
      else: {:cont, text, "Sources · " <> link}
  end

  defp source_link(%{"payload" => payload} = record) do
    # Only the host-resolved receipt may become a link; the record's own source_id
    # is the model's claim about a destination, not proof that a tool returned it.
    url = get_in(record, ["presentation", "source_url"])
    label = payload["target"] || payload["source_name"]
    label = if label == payload["source_id"], do: "Source", else: label
    link = if ReplyRecords.safe_url?(url), do: link(url, label)

    if link && String.length(link) <= @maximum_source_link_characters,
      do: [{url, link}],
      else: []
  end

  defp reference(value) do
    if is_binary(value) and Regex.match?(@reference, value),
      do: :ok,
      else: {:error, {:invalid_slack_render, :record}}
  end

  defp question_presentation(presentation, status) do
    with true <- Maps.only_keys?(presentation, ~w(answer memory)),
         memory = Map.delete(presentation, "answer"),
         :ok <- remembered_presentation(memory),
         :ok <- answer_presentation(presentation["answer"], status) do
      :ok
    else
      _invalid -> {:error, :invalid_question_presentation}
    end
  end

  defp answer_presentation(nil, _status), do: :ok

  defp answer_presentation(
         %{"user_ref" => user, "user_name" => name, "choice" => choice} = answer,
         "answered"
       )
       when map_size(answer) == 3 do
    if (is_nil(user) or Slack.person_ref?(user)) and
         (is_nil(name) or Reference.text?(name, 120)) and
         (is_nil(choice) or Reference.text?(choice, 240)),
       do: :ok,
       else: {:error, :invalid_answer_presentation}
  end

  defp answer_presentation(_answer, _status), do: {:error, :invalid_answer_presentation}

  # The host knows whether the answer was saved, so what was remembered comes
  # from its receipt, not from prose a reader cannot check. It is a receipt,
  # never a control.
  defp remembered_presentation(presentation) when map_size(presentation) == 0, do: :ok

  defp remembered_presentation(
         %{
           "memory" =>
             %{"applicability" => applicability, "subject" => subject, "value" => value} = memory
         } = presentation
       )
       when map_size(presentation) == 1 and map_size(memory) == 3 and is_binary(applicability) and
              is_binary(subject) and is_binary(value),
       do: :ok

  defp remembered_presentation(_presentation), do: {:error, :invalid_remembered_presentation}

  defp remembered_blocks(nil), do: []

  defp remembered_blocks(%{
         "applicability" => applicability,
         "subject" => subject,
         "value" => value
       }),
       do: [
         section(
           "✓ Remembered *#{escape(subject)}* as `#{escape(value)}` for #{escape(applicability)}."
         )
       ]

  # What a confirmed offer saved, by the name its card gave it.
  defp saved_name("automation_change_offer", payload) do
    get_in(payload, ["after", "title"]) || get_in(payload, ["before", "title"]) ||
      "The automation change"
  end

  defp saved_name(kind, %{"title" => title})
       when kind in ~w(schedule_offer standing_assignment_offer),
       do: title

  defp saved_name(kind, %{"subject" => subject}) when kind in ~w(guidance_offer memory_offer),
    do: subject

  defp saved_name("preference_offer", %{"key" => key}), do: Delivery.OfferWords.humanize(key)
end
