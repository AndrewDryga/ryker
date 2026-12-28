defmodule Ryker.StateTools.CallLog do
  @moduledoc """
  What Ryker received and answered for each call to its own state tools.

  Coop's worker keeps tool arguments and error output on the worker: its
  narration of a call names the server and the tool, and of a failure only
  its status. Ryker serves these tools itself, so it keeps the one account a
  timeline can show of why a call was refused: the arguments, bounded and
  redacted the way retained activity is, and the error the model read back.
  The records go when their turn's bodies expire.
  """
  alias Ryker.Emisar
  alias Ryker.Repo
  alias Ryker.StateTools.CallRecord
  alias Ryker.Work

  @maximum_listed 5_000

  @doc """
  Keeps one answered call. Recording is best effort and never changes the
  answer: a call without an active Work turn, or a write that fails, is
  simply not kept.
  """
  @spec record(term(), term(), term(), tuple(), DateTime.t()) :: :ok
  def record(%{turn: %{id: turn_id}} = binding, tool, arguments, result, called_at)
      when is_binary(turn_id) and is_binary(tool) and byte_size(tool) in 1..256 do
    {result, inline_sources} = dispatch_sources(binding, tool, arguments, result)

    {status, error} =
      case logged(result) do
        {:ok, _answer} -> {"completed", nil}
        {:error, error} -> {"failed", Work.Activity.sanitize_evidence(error)}
      end

    terminal = terminal_run(binding, tool, arguments, result)

    sources =
      inline_sources ||
        Ryker.StateTools.DiagnosticSources.from_result(tool, arguments, result, terminal)

    record = %CallRecord{
      turn_id: turn_id,
      tool: tool,
      status: status,
      arguments: if(is_nil(arguments), do: nil, else: Work.Activity.sanitize_evidence(arguments)),
      error: error,
      github_review: github_review(binding, tool, arguments, result),
      emisar_run: terminal,
      diagnostic_sources: sources,
      called_at: called_at
    }

    # The timeline hears of the call once its record is committed.
    _kept =
      Repo.transaction(fn ->
        Work.Custody.broadcast_turn_updated(turn_id)
        Repo.insert!(%{record | answered_at: Repo.now!()})
      end)

    :ok
  rescue
    error ->
      Ryker.Rescued.log("State tool call log", error, __STACKTRACE__)
      :ok
  end

  def record(_binding, _tool, _arguments, _result, _called_at), do: :ok

  defp dispatch_sources(
         %{session: %{emisar_rpc_url: origin}},
         "run_action",
         args,
         {:emisar, result, operation}
       ) do
    {{:emisar, result},
     Ryker.StateTools.DiagnosticSources.inline_run(args, result, operation, origin)}
  end

  defp dispatch_sources(_binding, _tool, _args, {:emisar, result, _operation}),
    do: {{:emisar, result}, nil}

  defp dispatch_sources(_binding, _tool, _args, result), do: {result, nil}

  defp logged({:emisar, %{"isError" => true} = result}),
    do: {:error, result["structuredContent"] || "emisar_error"}

  defp logged({:emisar, result}), do: {:ok, result}
  defp logged(answer), do: answer

  # Only a governed response returned through this proxy is a receipt. Tool
  # arguments, model-authored evidence and an incomplete output page are not.
  defp terminal_run(
         %{session: %{emisar_rpc_url: url}},
         "wait_for_run",
         %{"run_id" => id} = arguments,
         {:emisar,
          %{
            "isError" => false,
            "structuredContent" => %{"ok" => true, "run" => %{"run_id" => id} = run} = structured
          }}
       )
       when is_binary(url) do
    with true <- Emisar.RunState.terminal?(run["status"]),
         true <- is_nil(arguments["cursor"]) and is_nil(run["next"]),
         true <- run["truncated_stdout"] != true and run["truncated_stderr"] != true,
         {:ok, state} <- Emisar.Client.run_state(structured, url) do
      state |> Map.from_struct() |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)
    else
      _incomplete -> nil
    end
  end

  defp terminal_run(_binding, _tool, _arguments, _result), do: nil

  # A model-authored review URL or tool argument is not a delivery receipt.
  # Keep the ID returned by the authenticated submit, bound to where it went.
  defp github_review(
         %{
           episode: %{
             destination_transport: "github",
             destination_conversation_ref: conversation,
             destination_thread_ref: thread
           }
         },
         "submit_github_review",
         %{"number" => number, "head_sha" => head},
         {:ok, result}
       ) do
    target = %{
      "conversation_ref" => conversation,
      "thread_ref" => thread,
      "number" => number,
      "head_sha" => head
    }

    case result do
      %{"review_id" => id, "commit_id" => ^head} when is_integer(id) and id > 0 ->
        Map.merge(target, Map.take(result, ~w(review_id dismissed_review_id status)))

      %{"dismissed_review_id" => id, "verified_head" => ^head, "status" => "dismissed"}
      when is_integer(id) and id > 0 ->
        Map.merge(target, Map.take(result, ~w(dismissed_review_id status)))

      _ ->
        nil
    end
  end

  defp github_review(_binding, _tool, _arguments, _answer), do: nil

  @doc "The native review GitHub accepted for the selected request before Work accepted its reply."
  def fetch_submitted_github_review(turn, target) do
    turn
    |> CallRecord.Query.submitted_github_review(target)
    |> Repo.fetch()
  end

  @doc "Whether GitHub returned a decision for this review before the candidate was staged."
  def review_verdict?(%{candidate_attempt: nil}, _target, _prior_id, _input_ref), do: false

  def review_verdict?(turn, target, prior_id, input_ref) do
    turn
    |> CallRecord.Query.review_verdict(target, prior_id, input_ref)
    |> Repo.exists?()
  end

  @doc "Recent same-pin handles for a fresh read. A prior receipt never proves the new observation."
  def prior_run_ids(
        %Work.Session{
          emisar_connection_ref: connection,
          emisar_account_ref: account,
          emisar_rpc_url: origin
        } = session
      )
      when is_binary(connection) and is_binary(account) and is_binary(origin) do
    session
    |> CallRecord.Query.prior_run_ids(32)
    |> Repo.all()
    |> Enum.flat_map(&run_ids(&1, origin))
    |> Enum.uniq()
    |> Enum.take(8)
  end

  def prior_run_ids(_session), do: []

  defp run_ids({"wait_for_run", %{"run_id" => id, "status" => status}, _}, _origin)
       when is_binary(id) and byte_size(id) in 1..200,
       do: if(Emisar.RunState.terminal?(status), do: [id], else: [])

  # Only DiagnosticSources.inline_run records sources for run_action. It
  # requires a complete success under the exact governed operation.
  defp run_ids({"run_action", nil, urls}, origin),
    do: for(url <- urls, id = Emisar.Client.run_id_from_url(url, origin), do: id)

  defp run_ids(_, _), do: []

  @doc "Exact terminal runs returned to this turn before its frozen candidate."
  @spec observed_emisar_runs(Ecto.UUID.t(), pos_integer(), String.t()) :: [map()]
  def observed_emisar_runs(turn_id, attempt, connection_ref) do
    turn_id
    |> CallRecord.Query.observed_emisar_runs(attempt, connection_ref)
    |> Repo.all()
  end

  @doc """
  The calls this episode's turns received at or after `since`, oldest first,
  while their turns still keep their bodies.
  """
  @spec list_for_episode(Ecto.UUID.t(), DateTime.t() | nil) :: [CallRecord.t()]
  def list_for_episode(episode_id, since \\ nil)

  def list_for_episode(episode_id, since) when is_binary(episode_id) do
    query = CallRecord.Query.latest_by_episode_id(episode_id, @maximum_listed)
    query = if since, do: CallRecord.Query.called_since(query, since), else: query
    query |> Repo.all() |> Enum.reverse()
  end

  def list_for_episode(_episode_id, _since), do: []
end
