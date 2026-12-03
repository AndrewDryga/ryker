defmodule Ryker.Publication.Dispatcher do
  @moduledoc """
  Claims and advances one durable publication phase.

  A failure never erases an approved publication or abandons an ambiguous
  external mutation. Custody is released with bounded PostgreSQL-timed backoff
  so a later claimant reconciles the same review, delivery, or draft request.
  The one answer no retry can change, a review session that closed for good,
  ends the publication with that reason instead.
  """
  alias Ryker.Backoff
  alias Ryker.ErrorDetail
  alias Ryker.Publication.{Custody, Executor}
  alias Ryker.Reference

  @spec run_once(keyword()) ::
          {:ok,
           :idle
           | {:executed, map()}
           | {:deferred, term()}
           | {:discarded, term()}
           | {:lease_lost, term()}}
          | {:error, term()}
  def run_once(options) do
    with {:ok, settings} <- settings(options),
         {:ok, claim} <- Custody.claim_next(settings.worker_ref, settings.lease_seconds) do
      execute(claim, settings)
    end
  end

  defp execute(nil, _settings), do: {:ok, :idle}

  defp execute(claim, settings) do
    executor_options =
      settings.executor_options
      |> Keyword.put(:lease_seconds, settings.lease_seconds)

    claim
    |> settings.executor.run(executor_options)
    |> release_claim(claim, settings)
  end

  defp release_claim({:ok, result}, _claim, _settings), do: {:ok, {:executed, result}}

  defp release_claim(
         {:error, {:publication_review_session_closed, _state} = reason},
         claim,
         _settings
       ),
       do: discard(claim, reason)

  defp release_claim(
         {:error, {:coop_session_replacement_required, session_id, _generation} = reason},
         claim,
         _settings
       )
       when session_id == claim.session.id and claim.publication.status == :review_pending,
       do: discard(claim, reason)

  defp release_claim(
         {:error, {:coop_error, 404, "session_not_found", _detail} = reason},
         claim,
         _settings
       )
       when claim.publication.status == :review_pending,
       do: discard(claim, reason)

  # Another claimant or a discard has ended this lease.
  defp release_claim({:error, :publication_lease_lost = reason}, _claim, _settings),
    do: {:ok, {:lease_lost, reason}}

  defp release_claim({:error, reason}, claim, settings) do
    delay =
      Backoff.delay(
        claim.publication.attempt_count,
        settings.retry_base_seconds,
        settings.retry_max_seconds
      )

    {code, detail} = describe(reason)

    case Custody.defer(claim.publication.ref, claim.lease_ref, delay, code, detail) do
      {:ok, _publication} ->
        {:ok, {:deferred, reason}}

      {:error, defer_reason} ->
        {:error, {:publication_dispatch_failed, reason, defer_reason}}
    end
  end

  # The change lives only in the worker session that made it, and a closed
  # session never reopens. Deferring asked the same closed session again every
  # minute, forever, each time for a worker command and a publishing slot.
  defp discard(claim, reason) do
    case Custody.discard_unreviewable(
           claim.publication.ref,
           claim.lease_ref,
           :review_session_closed
         ) do
      {:ok, _publication} -> {:ok, {:discarded, reason}}
      {:error, discard_reason} -> {:error, {:publication_dispatch_failed, reason, discard_reason}}
    end
  end

  # A conflict is named by what it conflicted on.
  defp describe({:publication_conflict, atom, _receipt} = reason) when is_atom(atom),
    do: {Atom.to_string(atom), ErrorDetail.detail(reason)}

  defp describe(reason), do: ErrorDetail.describe(reason, :publication_failed)

  defp settings(options) when is_list(options) do
    allowed = [
      :executor,
      :executor_options,
      :lease_seconds,
      :retry_base_seconds,
      :retry_max_seconds,
      :worker_ref
    ]

    if Keyword.keyword?(options) and Enum.uniq(Keyword.keys(options)) == Keyword.keys(options) and
         Keyword.keys(options) -- allowed == [] do
      validate_settings(%{
        executor: Keyword.get(options, :executor, Executor),
        executor_options: Keyword.get(options, :executor_options, []),
        lease_seconds: Keyword.get(options, :lease_seconds, 60),
        retry_base_seconds: Keyword.get(options, :retry_base_seconds, 1),
        retry_max_seconds: Keyword.get(options, :retry_max_seconds, 60),
        worker_ref: Keyword.fetch!(options, :worker_ref)
      })
    else
      {:error, {:invalid_publication_dispatcher, :options}}
    end
  rescue
    KeyError -> {:error, {:invalid_publication_dispatcher, :options}}
  end

  defp settings(_options), do: {:error, {:invalid_publication_dispatcher, :options}}

  defp validate_settings(settings) do
    with true <- is_atom(settings.executor),
         true <-
           is_list(settings.executor_options) and Keyword.keyword?(settings.executor_options),
         true <- positive?(settings.lease_seconds),
         true <- positive?(settings.retry_base_seconds),
         true <- Backoff.valid?(settings.retry_base_seconds, settings.retry_max_seconds),
         true <- Reference.valid?(settings.worker_ref) do
      {:ok, settings}
    else
      false -> {:error, {:invalid_publication_dispatcher, :settings}}
    end
  end

  defp positive?(value), do: is_integer(value) and value > 0
end
