defmodule Ryker.Fixtures.Cases do
  @moduledoc "Retained evidence and an accepted final answer for historical case capture tests."
  import Ecto.Query
  alias Ryker.CanonicalJSON
  alias Ryker.Episodes.Episode
  alias Ryker.Fixtures.WorkSessions
  alias Ryker.Memories.Cases
  alias Ryker.Records.Record
  alias Ryker.Repo
  alias Ryker.Work.{Session, Turn}

  @old ~U[2020-01-01 00:00:00.000000Z]
  @cause "Replication stopped when the primary's log volume filled."
  @outcome @cause <> " Reclaiming space allowed the replica to catch up."

  # Exercise the same governed native result recorder the state-tools router calls.
  def read_log!(turn, excerpt, id \\ "logs:fixture") do
    run = %{
      "action_id" => "logs.read",
      "run_id" => id,
      "operation_id" => "op:logs",
      "pack_ref" => "diagnostics",
      "runner_ref" => "test-runner",
      "status" => "success",
      "stdout" => excerpt
    }

    binding = %{turn: turn, session: %{emisar_rpc_url: "https://inspections.example/rpc"}}

    response =
      {:emisar, %{"isError" => false, "structuredContent" => %{"ok" => true, "run" => run}}}

    :ok =
      Ryker.StateTools.CallLog.record(
        binding,
        "wait_for_run",
        %{"run_id" => id},
        response,
        Repo.now!()
      )

    id
  end

  def capture(id) do
    add_resolution(id)
    # Model retained work created before the completion hook, while its sources still exist.
    Repo.update_all(Episode.Query.by_id(id), set: [case_reviewed: false])
    Cases.capture(id)
  end

  def add_resolution(id) do
    ref = "turn:case-fixture:#{id}"

    unless Repo.get_by(Turn, turn_ref: ref, episode_id: id) do
      write_resolution(id, ref)
    end
  end

  defp write_resolution(id, ref) do
    doc = %{"message" => @outcome, "outcome" => %{"record_refs" => ["finding:case:#{id}"]}}

    turn = record_answer!(id, ref, doc)

    excerpt = "WAL write rejected: device has no free space"
    source = read_log!(turn, excerpt)

    evidence =
      add!(turn, "evidence", %{
        "source_id" => source,
        "source_excerpt" => excerpt,
        "claim_id" => "wal",
        "source_name" => "Replica logs",
        "observation" => "The primary rejected WAL writes until space was freed."
      })

    add!(turn, "finding", %{
      "status" => "explained",
      "what" => @cause,
      "cause_evidence" => [evidence.ref]
    })
  end

  def record_answer!(id, ref, doc) do
    session =
      Repo.peek(
        Session.Query.by_episode_id(id)
        |> Session.Query.for_work()
        |> Session.Query.limit_to(1)
      ) || pin!(id)

    result_ref =
      Repo.one!(
        from(e in Ryker.Episodes.Event,
          where: e.episode_id == ^id and e.kind == :result_accepted,
          order_by: [desc: e.sequence],
          limit: 1,
          select: fragment("?::jsonb->>'result_ref'", e.payload)
        )
      )

    Repo.insert!(%Turn{
      episode_id: id,
      session_id: session.id,
      turn_ref: ref,
      status: :settled,
      candidate: "{}",
      candidate_sha256: CanonicalJSON.digest(%{}),
      candidate_attempt: 1,
      validation_intent: %{},
      validation_intent_fingerprint: CanonicalJSON.digest(%{}),
      validation_receipt: ref,
      result_ref: result_ref,
      accepted_at: Repo.now!(),
      continuation: %{"kind" => "complete"},
      delivery_ref: "delivery:#{id}",
      delivery_document: doc,
      delivery_fingerprint: CanonicalJSON.digest(doc),
      external_receipt: %{},
      external_receipt_fingerprint: CanonicalJSON.digest(%{}),
      delivered_at: Repo.now!(),
      inserted_at: @old,
      updated_at: @old
    })
  end

  defp pin!(id) do
    {:ok, session} = WorkSessions.pin_episode(id, "cases", String.duplicate("a", 64))
    session
  end

  defp add!(turn, kind, payload) do
    Repo.insert!(%Record{
      episode_id: turn.episode_id,
      turn_id: turn.id,
      kind: kind,
      ref: "#{kind}:case:#{turn.episode_id}",
      operation_id: "#{kind}:case:#{turn.episode_id}",
      status: :open,
      directly_observed:
        (kind == "evidence" and Ryker.StateTools.DiagnosticSources.observed?(turn.id, payload)) or
          (kind == "finding" and
             Ryker.Records.DiagnosticEvidence.supported?(
               Ryker.Records.DiagnosticEvidence.cited(turn.episode_id, payload["cause_evidence"])
             )),
      payload: payload,
      payload_fingerprint: CanonicalJSON.digest(payload),
      inserted_at: @old,
      updated_at: @old
    })
  end
end
