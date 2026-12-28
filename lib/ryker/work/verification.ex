defmodule Ryker.Work.Verification do
  @moduledoc """
  A first pass for routine deployments. A pinned policy may only follow its
  opening bot report and Ryker's own timers. Escalation is a custody transfer,
  never a final result or a new admission.
  """
  alias Ryker.Episodes
  alias Ryker.GitHub
  alias Ryker.Records
  alias Ryker.Repo
  alias Ryker.StateTools
  alias Ryker.Work.Recheck

  @escalate {:error, :work_verification_escalated}

  def continue?(%{owner_ref: "turn:recheck:" <> _}, _pin), do: true

  def continue?(
        %{queued_input_refs: [], active_input_refs: [_], owner_ref: opening},
        %{"opening" => opening}
      ),
      do: true

  def continue?(%{queued_input_refs: [], owner_ref: "turn:event-wait:" <> _} = episode, _pin) do
    events =
      episode.id
      |> Episodes.Event.Query.by_episode_id()
      |> Episodes.Event.Query.admitted_inputs(episode.active_input_refs)
      |> Repo.all()

    events != [] and length(events) == length(episode.active_input_refs) and
      Enum.all?(events, &timer?(&1.payload["payload"]))
  end

  def continue?(_, _), do: false

  def timer?(%{
        "source" => %{"kind" => "system", "ref" => "ryker"},
        "content" => %{"kind" => kind, "event_wait_ref" => ref}
      })
      when is_binary(ref) and kind in ~w(timer_due poll_fallback_due deadline_elapsed), do: true

  def timer?(_input), do: false

  def put_context(metadata, %{session: %{verification: %{} = pin}, turn: turn}) do
    if Recheck.recheck?(turn.turn_ref) do
      metadata
    else
      stage = if pin["opening"] == turn.turn_ref, do: "initial", else: "follow_up"
      Map.put(metadata, "verification", %{"kind" => pin["kind"], "stage" => stage})
    end
  end

  def put_context(metadata, _), do: metadata

  def contract(%{mode: :live} = contract, %{"verification" => %{}}) do
    schema =
      update_in(
        contract.output_schema,
        ["properties", "outcome", "properties", "state", "enum"],
        &["investigate" | &1]
      )

    %{contract | output_schema: schema}
  end

  def contract(contract, _context), do: contract

  # Intercept before final validation. A verifier never asks the operator for
  # missing evidence or stops on a blocker before the full investigator tries.
  def check_candidate(%{session: %{verification: %{}}, turn: turn}) do
    with false <- Recheck.recheck?(turn.turn_ref),
         {:ok, %{"outcome" => %{"state" => state}}} <- Jason.decode(turn.candidate),
         true <- state in ~w(investigate blocked waiting_for_input) do
      @escalate
    else
      _ -> :ok
    end
  end

  def check_candidate(_), do: :ok

  def validate(%{session: %{verification: %{}}, turn: turn} = claim, final) do
    case {Recheck.recheck?(turn.turn_ref), check_evidence(claim, final)} do
      {true, @escalate} when final.record_refs != [] -> {:error, :work_recheck_unresolved}
      {true, _} -> :ok
      {false, result} -> result
    end
  end

  def validate(_, _), do: :ok

  defp check_evidence(claim, final) do
    # The cited set may also contain wait, goal and guidance refs. Only
    # evidence can prove a result. A contradiction cannot be hidden by
    # omitting it from the final selection.
    rows = claim.episode.id |> Records.Record.Query.current_evidence() |> Repo.all()
    current = Enum.filter(rows, &(&1.turn_id == claim.turn.id))
    cited = Enum.filter(rows, &(&1.ref in final.record_refs))

    cond do
      Enum.any?(current, &(&1.payload["relation"] == "contradicts")) -> @escalate
      final.state == :waiting_for_event and final.delivery == :none -> :ok
      not Enum.all?(cited, &supports?(&1, claim.turn.id)) -> @escalate
      proven?(claim, cited) -> :ok
      true -> @escalate
    end
  end

  defp supports?(row, turn_id) do
    row.turn_id == turn_id and row.payload["relation"] == "supports" and
      Records.DiagnosticEvidence.observed?(row)
  end

  defp proven?(_, []), do: false

  defp proven?(
         %{
           session: %{verification: %{"kind" => "deployment_readiness", "opening" => ref}},
           turn: %{turn_ref: ref} = turn
         },
         rows
       ) do
    # A verified successful sibling at the same SHA cannot prove readiness.
    with [%{"current" => true, "content" => %{"content" => content}} | _] <-
           get_in(turn.submission, ["context", "inputs", "items"]),
         {repo, sha, run} <- readiness_target(content) do
      Enum.any?(rows, fn row ->
        row.payload["source_id"] == run and
          StateTools.DiagnosticSources.successful_ci?(row, repo, sha)
      end)
    else
      _ -> false
    end
  end

  defp proven?(claim, rows) do
    sources =
      for {tool, run, hashes} <-
            Repo.all(StateTools.CallRecord.Query.runtime_sources(claim.turn.id)),
          tool == "run_action" or run["status"] == "success",
          do: hashes

    Enum.any?(rows, fn row ->
      digest = row.payload["source_excerpt_digest"]

      is_binary(digest) and
        Enum.any?(sources, &(digest in Map.get(&1, row.payload["source_id"], [])))
    end)
  end

  # Avoid starting a second model at all when the first could never
  # establish the identity. Recheck against the exact frozen Work input.
  def eligible?("deployment_readiness", content), do: readiness_target(content) != nil
  def eligible?(_, _), do: true

  defp readiness_target(content) do
    origin = Regex.escape(GitHub.web_url())
    text = Jason.encode!(content)

    with [repo] <- matches(~r{#{origin}/([a-zA-Z0-9_.-]+/[a-zA-Z0-9_.-]+)}, text),
         [sha] <- matches(~r/\b([0-9a-f]{40})\b/, text),
         [run] <-
           matches(~r{(#{origin}/[a-zA-Z0-9_.-]+/[a-zA-Z0-9_.-]+/actions/runs/[0-9]+)\b}, text) do
      {repo, sha, run}
    else
      _ -> nil
    end
  end

  defp matches(pattern, text) do
    pattern |> Regex.scan(text, capture: :all_but_first) |> List.flatten() |> Enum.uniq()
  end
end
