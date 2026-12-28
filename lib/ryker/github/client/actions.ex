defmodule Ryker.GitHub.Client.Actions do
  @moduledoc """
  GitHub Actions workflow runs, one exact attempt at a time: read the attempt
  and its bounded jobs and failed-job log excerpts, rerun its failed jobs, or cancel it.

  A rerun or cancel names the attempt it was decided on, and is refused when a
  newer attempt has started or the run is no longer in a state the action
  applies to, so a decision is never carried out against a run nobody saw.
  """
  alias Ryker.Crypto
  alias Ryker.GitHub
  alias Ryker.GitHub.Client.{Fields, JobLog, Transport}
  alias Ryker.LookupCache

  @maximum_log_jobs 3
  @jobs_ttl_ms 15 * 60 * 1_000
  @maximum_cached_bytes 64 * 1_024
  @maximum_summary_bytes 8 * 1_024

  def read_ci_attempt(client, repository, run_id, attempt) do
    with :ok <- Fields.target(repository, run_id),
         :ok <- Fields.positive_id(attempt),
         {:ok, run_response} <-
           Transport.request(
             client,
             :get,
             "/repos/#{repository}/actions/runs/#{run_id}/attempts/#{attempt}",
             nil
           ),
         {:ok, run} <- ci_run(run_response, repository, run_id, attempt),
         {:ok, jobs} <- attempt_jobs(client, repository, run_id, run) do
      {:ok,
       %{
         "attempt" => attempt,
         "artifacts_path" => "/repos/#{repository}/actions/runs/#{run_id}/artifacts",
         "jobs" => failed_job_logs(client, repository, jobs),
         "repository" => repository,
         "run" => cite_success(run, repository, run_id, run["head_sha"]),
         "run_id" => run_id
       }}
    end
  end

  # A successful run has no failure log to quote. Give the model one
  # unambiguous line from the fields GitHub confirmed, tied to its own link.
  defp cite_success(%{"status" => "completed", "conclusion" => "success"} = run, repo, id, sha) do
    if run["url"] == "#{GitHub.repository_url(repo)}/actions/runs/#{id}" do
      line = "#{repo}@#{sha} run #{id} attempt #{run["attempt"]} completed successfully"
      Map.merge(run, %{"source_ref" => run["url"], "source_excerpt" => line})
    else
      run
    end
  end

  defp cite_success(run, _repo, _id, _sha), do: run

  # The exact attempt has already been authorized and read on this request.
  # Share only a complete page of terminal jobs. A rerun has another attempt,
  # and logs have separate access and availability checks on every read.
  defp attempt_jobs(client, repository, id, run) do
    key = jobs_key(scope(client), repository, id, run)
    fetch = fn -> fetch_jobs(client, repository, id, run, key) end

    with :miss <- LookupCache.get(__MODULE__, key),
         true <- run["status"] == "completed" do
      # Concurrent reviews of the same release may arrive together. A slow
      # reader cannot indefinitely hold up a second independently authorized read.
      case :global.trans({{__MODULE__, key}, self()}, fetch, [node()], 4) do
        :aborted -> fetch.()
        result -> result
      end
    else
      false -> fetch.()
      hit -> hit
    end
  end

  # The client includes the API origin and the installation-bound token
  # provider. Keep a fingerprint, never the provider, in the shared table.
  defp scope(client), do: Crypto.sha256(:erlang.term_to_binary(client))

  defp jobs_key(scope, repository, id, run) do
    {scope, repository, id, run["attempt"], run["head_sha"], run["status"], run["conclusion"]}
  end

  defp fetch_jobs(client, repository, id, run, key) do
    with :miss <- LookupCache.get(__MODULE__, key),
         path =
           "/repos/#{repository}/actions/runs/#{id}/attempts/#{run["attempt"]}/jobs?per_page=100",
         {:ok, response} <- Transport.request(client, :get, path, nil),
         {:ok, jobs} <- ci_jobs(response, repository) do
      if shareable?(id, run, response.body, jobs) do
        LookupCache.put(__MODULE__, key, jobs, @jobs_ttl_ms)
      end

      {:ok, jobs}
    end
  end

  defp shareable?(
         id,
         %{
           "status" => "completed",
           "attempt" => attempt,
           "head_sha" => sha,
           "conclusion" => outcome
         },
         %{"jobs" => raw, "total_count" => total},
         jobs
       )
       when is_binary(outcome) and total > 0 and total == length(raw) do
    Enum.all?(raw, fn job ->
      Map.get(job, "run_id", id) == id and Map.get(job, "run_attempt", attempt) == attempt and
        job["head_sha"] == sha and job["status"] == "completed" and is_binary(job["conclusion"])
    end) and :erlang.external_size(jobs) <= @maximum_cached_bytes
  end

  defp shareable?(_id, _run, _body, _jobs), do: false

  defp failed_job_logs(client, repository, jobs) do
    {jobs, _read} =
      Enum.map_reduce(jobs, 0, fn job, read ->
        cond do
          job["status"] != "completed" or
              job["conclusion"] not in ~w(failure timed_out action_required) ->
            {job, read}

          read >= @maximum_log_jobs ->
            {Map.put(job, "log", %{"state" => "omitted", "reason" => "job_limit"}), read}

          true ->
            log = JobLog.read(client, repository, job["id"])
            {Map.put(job, "log", log), read + 1}
        end
      end)

    jobs
  end

  @doc """
  The workflow runs GitHub reports for one exact commit, newest first and at
  most thirty, each with the id and latest attempt `read_ci_attempt/4` takes.
  An empty list is GitHub's own answer that nothing ran for that commit. A
  task that knew its pull request's head but no run id could not look its CI
  up at all (F10, 2026-10-12).
  """
  def find_ci_runs(client, repository, head_sha) do
    with :ok <- Fields.repository(repository),
         :ok <- Fields.sha(head_sha),
         {:ok, response} <-
           Transport.request(
             client,
             :get,
             "/repos/#{repository}/actions/runs?head_sha=#{head_sha}&per_page=30",
             nil
           ),
         {:ok, runs, total} <- ci_runs(response, repository, head_sha) do
      {:ok,
       %{
         "head_sha" => head_sha,
         "repository" => repository,
         "runs" => summaries(client, repository, head_sha, runs),
         "total_count" => total
       }}
    end
  end

  # A fresh listing proves which attempt belongs to this commit now. Add
  # complete summaries only, keeping all runs even when no more jobs fit.
  defp summaries(client, repository, sha, runs) do
    scope = scope(client)

    {runs, _remaining} =
      Enum.map_reduce(runs, @maximum_summary_bytes, fn run, remaining ->
        run = cite_success(run, repository, run["run_id"], sha)
        key = jobs_key(scope, repository, run["run_id"], Map.put(run, "head_sha", sha))

        with {:ok, jobs} <- LookupCache.get(__MODULE__, key),
             summary = Enum.map(jobs, &Map.take(&1, ~w(name status conclusion url))),
             bytes = byte_size(Jason.encode!(summary)),
             true <- bytes <= remaining do
          {Map.put(run, "completed_jobs", summary), remaining - bytes}
        else
          _ -> {run, remaining}
        end
      end)

    runs
  end

  def rerun_failed_ci(client, repository, run_id, attempt) do
    with {:ok, current} <- current_ci_attempt(client, repository, run_id, attempt),
         true <- current["status"] == "completed",
         {:ok, response} <-
           Transport.request(
             client,
             :post,
             "/repos/#{repository}/actions/runs/#{run_id}/rerun-failed-jobs",
             %{}
           ) do
      case response do
        %{status: 201} ->
          {:ok,
           %{
             "previous_attempt" => attempt,
             "requested_attempt" => attempt + 1,
             "run_id" => run_id,
             "status" => "queued"
           }}

        other ->
          Transport.error(other)
      end
    else
      false -> {:error, {:github_action_unavailable, :run_not_completed}}
      {:error, reason} -> {:error, reason}
    end
  end

  def cancel_ci(client, repository, run_id, attempt) do
    with {:ok, current} <- current_ci_attempt(client, repository, run_id, attempt),
         true <- current["status"] in ~w(queued in_progress pending requested waiting),
         {:ok, response} <-
           Transport.request(
             client,
             :post,
             "/repos/#{repository}/actions/runs/#{run_id}/cancel",
             %{}
           ) do
      case response do
        %{status: 202} ->
          {:ok, %{"attempt" => attempt, "run_id" => run_id, "status" => "cancelling"}}

        other ->
          Transport.error(other)
      end
    else
      false -> {:error, {:github_action_unavailable, :run_not_active}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp current_ci_attempt(client, repository, run_id, attempt) do
    with :ok <- Fields.target(repository, run_id),
         :ok <- Fields.positive_id(attempt),
         {:ok, response} <-
           Transport.request(client, :get, "/repos/#{repository}/actions/runs/#{run_id}", nil) do
      case response do
        %{body: %{"run_attempt" => ^attempt}, status: 200} ->
          ci_run(response, repository, run_id, attempt)

        %{body: %{"run_attempt" => current}, status: 200}
        when is_integer(current) and current > 0 ->
          {:error, {:github_action_unavailable, :stale_attempt}}

        other ->
          ci_run(other, repository, run_id, attempt)
      end
    end
  end

  defp ci_run(
         %{
           body: %{
             "conclusion" => conclusion,
             "head_sha" => head_sha,
             "html_url" => url,
             "id" => run_id,
             "repository" => %{"full_name" => repository},
             "run_attempt" => attempt,
             "status" => status
           },
           status: 200
         },
         repository,
         run_id,
         attempt
       )
       when status in ~w(queued in_progress completed pending requested waiting) do
    with :ok <- Fields.sha(head_sha),
         :ok <- Fields.context_url(url),
         true <- is_nil(conclusion) or is_binary(conclusion) do
      {:ok,
       %{
         "attempt" => attempt,
         "conclusion" => conclusion,
         "head_sha" => head_sha,
         "status" => status,
         "url" => url
       }}
    else
      _invalid -> {:error, {:github_protocol_error, :workflow_run}}
    end
  end

  defp ci_run(%{status: 200}, _repository, _run_id, _attempt),
    do: {:error, {:github_protocol_error, :workflow_run}}

  defp ci_run(response, _repository, _run_id, _attempt), do: Transport.error(response)

  defp ci_runs(
         %{body: %{"total_count" => total, "workflow_runs" => runs}, status: 200},
         repository,
         head_sha
       )
       when is_integer(total) and total >= 0 and is_list(runs) and length(runs) <= 30 do
    Enum.reduce_while(runs, {:ok, [], total}, fn run, {:ok, found, total} ->
      case listed_run(run, repository, head_sha) do
        {:ok, listed} -> {:cont, {:ok, found ++ [listed], total}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp ci_runs(%{status: 200}, _repository, _head_sha),
    do: {:error, {:github_protocol_error, :workflow_runs}}

  defp ci_runs(response, _repository, _head_sha), do: Transport.error(response)

  # A run listed for another commit is GitHub answering a different question.
  defp listed_run(
         %{
           "conclusion" => conclusion,
           "head_sha" => head_sha,
           "html_url" => url,
           "id" => run_id,
           "name" => name,
           "repository" => %{"full_name" => repository},
           "run_attempt" => attempt,
           "status" => status
         } = run,
         repository,
         head_sha
       )
       when is_integer(run_id) and run_id > 0 and is_integer(attempt) and attempt > 0 and
              status in ~w(queued in_progress completed pending requested waiting) do
    with :ok <- Fields.context_url(url),
         true <- is_nil(conclusion) or is_binary(conclusion),
         true <- is_binary(name) and byte_size(name) in 1..500 do
      {:ok,
       %{
         "attempt" => attempt,
         "conclusion" => conclusion,
         "event" => if(is_binary(run["event"]), do: run["event"]),
         "name" => name,
         "run_id" => run_id,
         "status" => status,
         "updated_at" => if(is_binary(run["updated_at"]), do: run["updated_at"]),
         "url" => url
       }}
    else
      _invalid -> {:error, {:github_protocol_error, :workflow_run}}
    end
  end

  defp listed_run(_run, _repository, _head_sha),
    do: {:error, {:github_protocol_error, :workflow_run}}

  defp ci_jobs(%{body: %{"jobs" => jobs, "total_count" => total}, status: 200}, repository)
       when is_list(jobs) and is_integer(total) and total >= 0 and total <= 100 do
    jobs
    |> Enum.reduce_while({:ok, []}, fn job, {:ok, prepared} ->
      case ci_job(job, repository) do
        {:ok, result} -> {:cont, {:ok, [result | prepared]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, prepared} -> {:ok, Enum.reverse(prepared)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp ci_jobs(%{status: 200}, _repository),
    do: {:error, {:github_protocol_error, :workflow_jobs}}

  defp ci_jobs(response, _repository), do: Transport.error(response)

  defp ci_job(
         %{
           "completed_at" => completed_at,
           "conclusion" => conclusion,
           "head_sha" => head_sha,
           "html_url" => url,
           "id" => id,
           "name" => name,
           "started_at" => started_at,
           "status" => status,
           "steps" => steps
         },
         repository
       )
       when is_integer(id) and id > 0 and is_binary(name) and is_list(steps) and
              status in ~w(queued in_progress completed pending requested waiting) do
    with :ok <- Fields.sha(head_sha),
         :ok <- Fields.context_url(url),
         true <- is_nil(conclusion) or is_binary(conclusion) do
      {:ok,
       %{
         "annotations_path" => "/repos/#{repository}/check-runs/#{id}/annotations",
         "completed_at" => completed_at,
         "conclusion" => conclusion,
         "id" => id,
         "logs_path" => "/repos/#{repository}/actions/jobs/#{id}/logs",
         "name" => name,
         "started_at" => started_at,
         "status" => status,
         "steps" => Enum.take(steps, 100),
         "url" => url
       }}
    else
      _invalid -> {:error, {:github_protocol_error, :workflow_job}}
    end
  end

  defp ci_job(_job, _repository), do: {:error, {:github_protocol_error, :workflow_job}}
end
