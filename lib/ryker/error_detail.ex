defmodule Ryker.ErrorDetail do
  @moduledoc """
  What a lane keeps and logs about a failure: a code, the reason's leading
  atom, and the reason as bounded text with its secrets taken out.

  A remote reason carries what the provider said, which can quote a request
  with its credentials, so the text is redacted the way an inspected artifact
  is (`Ryker.InspectionRedactor.redact/2`). The reasons were stored in
  `last_error_detail` and logged raw, and nine lanes each had their own copy of
  the bound (2026-10-04 review).
  """
  alias Ryker.InspectionRedactor

  @maximum_bytes 4_096
  @marker "..."
  @origin_prefix "Ryker failure origin "

  @doc "Keep the code that drives recovery and record the operation that returned it."
  def at({:error, reason}, module, operation),
    do: {:error, {:failure_at, module, operation, reason}}

  def at(result, _module, _operation), do: result

  @doc "A safe crash location without argument values or exception contents."
  def crash_site(stacktrace) do
    entries =
      Enum.flat_map(stacktrace, fn
        {module, function, arity, location} when is_atom(module) and is_atom(function) ->
          [Exception.format_stacktrace_entry({module, function, arity_value(arity), location})]

        _ ->
          []
      end)

    Enum.find(entries, List.first(entries), &String.contains?(&1, "Ryker."))
  end

  defp arity_value(args) when is_list(args), do: length(args)
  defp arity_value(arity), do: arity

  @doc "The code and the detail of `reason`; `fallback` is the code of a reason without a leading atom."
  @spec describe(term(), atom()) :: {String.t(), String.t()}
  def describe(reason, fallback) when is_atom(fallback),
    do: {code(reason, fallback), detail(reason)}

  @doc "The reason's leading atom as text, or `fallback`'s."
  @spec code(term(), atom()) :: String.t()
  def code({:failure_at, _module, _operation, reason}, fallback), do: code(reason, fallback)

  def code(reason, _fallback) when is_atom(reason) and not is_nil(reason),
    do: Atom.to_string(reason)

  def code(reason, _fallback)
      when is_tuple(reason) and tuple_size(reason) > 0 and is_atom(elem(reason, 0)) and
             not is_nil(elem(reason, 0)),
      do: Atom.to_string(elem(reason, 0))

  def code(_reason, fallback) when is_atom(fallback), do: Atom.to_string(fallback)

  @doc "The reason inspected, redacted and cut to at most 4 KiB."
  @spec detail(term()) :: String.t()
  def detail(reason) do
    inspected = inspect(reported_reason(reason), limit: 20, printable_limit: 3_500, width: 120)

    (origin_header(reason) <> inspected)
    |> InspectionRedactor.redact(InspectionRedactor.configured_secrets())
    |> bound()
  end

  defp reported_reason({:failure_at, _module, _operation, reason}), do: reason
  defp reported_reason(reason), do: reason

  defp origin_header(reason) do
    case saved_origin(reason) do
      {module, check, facts} when is_atom(module) and is_atom(check) and is_map(facts) ->
        fields =
          facts
          |> Map.take([
            :input_id,
            :source_id,
            :knowledge_id,
            :episode_id,
            :session_id,
            :saved_revision,
            :current_revision,
            :version,
            :saved_generation,
            :current_generation,
            :location
          ])
          |> Map.put(:module, Atom.to_string(module))
          |> Map.put(:check, Atom.to_string(check))

        @origin_prefix <> Jason.encode!(fields) <> "\n"

      _ ->
        ""
    end
  end

  defp saved_origin({:work_knowledge_context_stale, {module, check}, facts}),
    do: {module, check, facts}

  defp saved_origin({:admission_rejected, :context_stale, {module, check}, facts}),
    do: {module, check, facts}

  defp saved_origin({:failure_at, module, check, _reason}), do: {module, check, %{}}

  defp saved_origin({:work_host_exception, _exception, site}),
    do: {Ryker.Work.Dispatcher, :executor_exception, %{location: site}}

  defp saved_origin({:work_completion_blocked, _receipt, reason}), do: saved_origin(reason)
  defp saved_origin({:work_retry_exhausted, reason}), do: saved_origin(reason)
  defp saved_origin(_reason), do: nil

  @doc "Text cut to at most 4 KiB on a character boundary, ending in `...` when cut."
  @spec bound(String.t()) :: String.t()
  def bound(text) when byte_size(text) <= @maximum_bytes, do: text

  def bound(text),
    do: String.byte_slice(text, 0, @maximum_bytes - byte_size(@marker)) <> @marker
end
