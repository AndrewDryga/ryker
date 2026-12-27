defmodule Ryker.Operator.API.Review do
  @moduledoc """
  One local source per suggestion pass. Only a pass opened through this API
  by this installation operator may be continued here. A CLI resume rotates
  the lease, invalidating the API's binding. Neither lease nor binding leaves
  this process.
  """
  alias Ryker.{AdvisoryLock, Crypto}
  alias Ryker.Flywheel
  alias Ryker.InspectionRedactor
  alias Ryker.Operator.API.Page
  alias Ryker.Repo

  def catalog,
    do: Map.take(Flywheel.Sources.catalog(), [:local, :improvement_kinds, :coverage, :semantics])

  def report(page) do
    secrets = InspectionRedactor.current_secrets()

    runs =
      Flywheel.Run.Query.all()
      |> Page.recent(page, ~w(id starts_at ends_at mode status progress)a)

    findings =
      Flywheel.Finding.Query.all()
      |> Page.recent(
        page,
        ~w(id key run_id status kind owner revisit_at shipped_at deployed_version proposal outcome task_id)a,
        :updated_at
      )

    %{
      runs: Map.update!(runs, :items, &Enum.map(&1, fn run -> summary(run, secrets) end)),
      findings:
        Map.update!(
          findings,
          :items,
          &Enum.map(&1, fn finding -> finding_summary(finding, secrets) end)
        )
    }
  end

  def execute("flywheel_start", args, actor) do
    if args["source"] in Flywheel.Sources.catalog().local do
      Repo.transaction(fn ->
        AdvisoryLock.hold!("ryker:flywheel")

        request = %{
          "mode" => "suggest",
          "request_ref" => "operator-api:" <> args["request_ref"],
          "sources" => [args["source"]],
          "from" => args["from"],
          "until" => args["until"],
          "policy" => %{
            "max_tasks" => 1,
            "max_cost_usd" => "20.00",
            "allowed_kinds" => Flywheel.Protocol.kinds()
          }
        }

        start_request(request, actor)
        |> summary()
      end)
    else
      {:error, :invalid_request}
    end
  end

  def execute(operation, args, actor) do
    Repo.transaction(fn ->
      AdvisoryLock.hold!("ryker:flywheel")

      run =
        Flywheel.Run.Query.by_id(args["run_id"])
        |> Flywheel.Run.Query.lock_for_update()
        |> Repo.peek()

      source = owned_source!(run, actor)

      if operation == "flywheel_resume" do
        Flywheel.Runs.resume(run.id, run.lease_ref)
        |> Repo.unwrap_or_rollback()
        |> bind(actor)
        |> summary()
      else
        Flywheel.Runs.with_run(run.id, run.lease_ref, &apply_request(operation, args, &1, source))
        |> Repo.unwrap_or_rollback()
      end
    end)
  end

  defp start_request(request, actor) do
    case Repo.fetch(Flywheel.Run.Query.by_request_ref(request["request_ref"])) do
      {:ok, existing} ->
        owned_source!(existing, actor)

        request
        |> Map.put("lease_ref", existing.lease_ref)
        |> Flywheel.Runs.start()
        |> Repo.unwrap_or_rollback()

      {:error, :not_found} ->
        request |> Flywheel.Runs.start() |> Repo.unwrap_or_rollback() |> bind(actor)
    end
  end

  defp bind(run, actor) do
    [source] = Map.keys(run.progress)
    binding = %{"actor" => actor, "fingerprint" => Crypto.sha256_hex(run.lease_ref)}
    Flywheel.Runs.renew(run, %{progress: put_in(run.progress, [source, "operator_api"], binding)})
  end

  defp owned_source!(%Flywheel.Run{mode: :suggest} = run, actor) do
    with [{source, progress}] <- Map.to_list(run.progress),
         %{"actor" => ^actor, "fingerprint" => hash} <- progress["operator_api"],
         true <- hash == Crypto.sha256_hex(run.lease_ref) do
      source
    else
      _other -> Repo.rollback(:not_found)
    end
  end

  defp owned_source!(_other, _actor), do: Repo.rollback(:not_found)

  defp apply_request("flywheel_collect", _args, run, source) do
    page = Flywheel.Sources.page(source, run.progress[source], Page.size())
    result = Flywheel.Runs.stage(run, source, page)
    records = Enum.map(result.page["records"], &inventory(&1, source))

    %{
      run: summary(result.run),
      digest: result.digest,
      records: records,
      last_page: page["complete"],
      coverage: page["coverage"] || "complete",
      limitation: page["limitation"],
      previously_reviewed: result.previously_reviewed
    }
  end

  defp apply_request("flywheel_review", args, run, source) do
    result = Flywheel.Runs.review(run, source, args["digest"], args["findings"])

    %{
      run: summary(result.run),
      findings: Enum.map(result.findings, & &1.id),
      replayed: Map.get(result, :replayed, false)
    }
  end

  defp apply_request("flywheel_gap", args, run, source) do
    Flywheel.Runs.gap(run, source, args["status"], args["reason"], false) |> summary()
  end

  defp apply_request("flywheel_outcome", args, run, _source) do
    run |> Flywheel.Findings.transition(args["finding_id"], "outcome", args) |> finding_summary()
  end

  defp apply_request("flywheel_finish", _args, run, _source),
    do: run |> Flywheel.Runs.finish() |> summary()

  # Bodies and free-form analysis stay on the controller. Identities still
  # address the complete source version whose inventory was collected.
  defp inventory(record, source) do
    data = Map.drop(record["data"], ~w(analysis key))
    record |> Map.put("data", data) |> Map.put("source", source)
  end

  defp summary(run, secrets \\ nil) do
    sources =
      Enum.map(run.progress, fn {source, progress} ->
        %{
          source: source,
          status: progress["status"],
          reviewed: progress["reviewed"],
          reason: short(progress["reason"], secrets),
          pending_review: is_map(progress["pending"])
        }
      end)

    %{
      run_id: run.id,
      from: run.starts_at,
      until: run.ends_at,
      mode: run.mode,
      status: run.status,
      sources: Enum.take(sources, 10),
      omitted_sources: max(length(sources) - 10, 0)
    }
  end

  defp finding_summary(finding, secrets \\ nil) do
    finding
    |> Map.take(~w(id run_id status kind owner revisit_at shipped_at deployed_version task_id)a)
    |> Map.merge(%{
      slug: finding.key,
      title: short(finding.proposal["title"], secrets),
      baseline: short(finding.proposal["baseline"], secrets),
      verification: short(finding.proposal["verification"], secrets),
      verdict: get_in(finding.outcome, ["verdict"])
    })
  end

  # A credential spanning the cut would no longer match the final output redactor.
  defp short(nil, _secrets), do: nil
  defp short(value, _secrets) when byte_size(value) <= 240, do: value

  defp short(value, secrets) do
    value
    |> InspectionRedactor.redact(secrets || InspectionRedactor.current_secrets())
    |> Ryker.Text.cut(240)
  end
end
