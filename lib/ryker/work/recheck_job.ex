defmodule Ryker.Work.RecheckJob do
  @moduledoc "A fresh observation copies only a valid frozen job, with fewer rights."
  alias Ryker.CoopFleet
  alias Ryker.Repo
  alias Ryker.Work.Custody.Sessions
  alias Ryker.Work.{Session, Turn}

  @egress %{"mode" => "filtered", "rules" => [], "export_destinations" => false}

  # Placement must check the new filtered job, even if its predecessor ran
  # on an open network with a project runtime and a preset.
  def available?(
        %Session{worker_job_document: %{"model_credentials" => "controller"} = job} = session,
        %CoopFleet.Client{bridge: CoopFleet.Bridge} = client
      ) do
    CoopFleet.Client.accepts_session?(client, %{session | worker_job_document: restrict(job)})
  end

  def available?(%Session{worker_job_document: %{"model_credentials" => "controller"}}, _),
    do: false

  def available?(_, _), do: true

  @doc "A direct transfer preserves the source requests, account and policy."
  def follows?(session, prior) do
    prior.episode_id == session.episode_id and prior.generation + 1 == session.generation and
      eligible(prior) == :ok and match?({:ok, _}, CoopFleet.JobAuthority.validate(prior)) and
      restricted?(session) and authority(session) == authority(prior)
  end

  # Dispatch can refresh default-branch bindings before a worker accepts the
  # job. Compare the authority after verifying each full job and digest.
  # Keep explicit selectors, GitHub identities and submodules intact.
  defp authority(session) do
    job =
      session.worker_job_document
      |> restrict()
      |> Map.delete("job_ref")
      |> update_in(["source"], &source_request/1)
      |> update_in(["companions", Access.all(), "source"], &source_request/1)

    %{Sessions.session_authority(session) | worker_job_document: job, worker_job_digest: nil}
  end

  defp source_request(%{"binding" => %{"kind" => "default"} = binding} = source),
    do: %{source | "binding" => Map.take(binding, ~w(version kind requested remote_identity))}

  defp source_request(source), do: source

  @doc "Rotate under the owner lock. Invalid or missing pins roll the entire transfer back."
  def rotate(session) do
    with ^session <- Repo.peek(Session.Query.latest_of_episode(session.episode_id)),
         {:ok, session} <- CoopFleet.JobAuthority.validate(session),
         :ok <- eligible(session),
         false <- refused?(session),
         job = restrict(session.worker_job_document),
         {:ok, digest} <- CoopFleet.JobSpec.digest(job),
         authority = %{
           Sessions.session_authority(session)
           | worker_job_document: job,
             worker_job_digest: digest
         },
         {:ok, next} <-
           Sessions.insert_session(session.episode_id, session.generation + 1, authority),
         true <- restricted?(next) do
      :ok
    else
      _ -> {:error, :invalid_recheck_job}
    end
  end

  @doc "Verify the digest and all restrictions again on the job about to run."
  def restricted?(%Session{} = session) do
    job = session.worker_job_document

    eligible(session) == :ok and match?({:ok, _}, CoopFleet.JobAuthority.validate(session)) and
      restrict(job) == job
  end

  def restricted?(_), do: false

  # Leave the next owner intact while the worker cannot create a filtered
  # session. A different policy is independent and the hold expires.
  defp refused?(%Session{policy: policy, policy_digest: digest})
       when is_binary(policy) and is_binary(digest) do
    Repo.exists?(
      Turn.Query.recent_recheck_refusal(policy, digest, DateTime.add(Repo.now!(), -3600))
    )
  end

  defp refused?(_), do: true

  defp eligible(%Session{
         execution_kind: :work,
         workspace_task: nil,
         publication_target: nil,
         worker_job_document: %{} = job
       }) do
    if Map.has_key?(job, "workspace_input"), do: :invalid, else: :ok
  end

  defp eligible(_), do: :invalid

  defp restrict(job) do
    job
    |> Map.drop(["runtime", "preset"])
    |> Map.merge(%{
      "repository_read_only" => true,
      "egress" => @egress,
      "check" => CoopFleet.JobSetup.no_check(),
      "environment" => %{}
    })
  end
end
