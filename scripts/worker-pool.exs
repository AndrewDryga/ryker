defmodule Ryker.WorkerPool do
  @moduledoc """
  Worker pool custody and qualification. The selected controller image runs this
  process without a Docker socket, network or host mounts. Its shell caller owns
  the Compose commands and atomically persists the version-3 manifest.
  """
  @pool "ryker-pool"
  @workspace "ryker-compose"
  @actor "operator:worker-pool"
  @image ~r/\Aryker-coop:[0-9a-f]{8}-[0-9a-f]{8}\z/
  @volumes ~w(ryker-worker_state ryker-worker_config ryker-worker_docker ryker-worker_socket)

  def serve(state \\ nil) do
    case IO.read(:stdio, :line) do
      :eof ->
        :ok

      {:error, _} ->
        System.halt(1)

      line ->
        next =
          try do
            [action | encoded] = line |> String.trim_trailing("\n") |> String.split("\t")
            {updated, output} = command(state, action, Enum.map(encoded, &Base.decode64!/1))
            IO.puts("ok:" <> Base.encode64(output))
            updated
          rescue
            error in RuntimeError ->
              IO.puts("error:" <> Base.encode64(error.message))
              state

            _error ->
              IO.puts("error:" <> Base.encode64("invalid worker pool response or state"))
              state
          end

        serve(next)
    end
  end

  def command(_, "open", [raw, repository, context, endpoint, daemon, digest]) do
    selector = if context == "", do: nil, else: context

    identity = %{
      "version" => 3,
      "repository" => repository,
      "worker" => @pool,
      "workspace" => @workspace,
      "context" => selector,
      "controller_context" => selector,
      "controller_endpoint" => endpoint,
      "daemon" => daemon,
      "configuration" => digest
    }

    state =
      if raw == "" do
        Map.merge(identity, %{"phase" => "creating", "owner" => random_id()})
      else
        saved = JSON.decode!(raw)
        # The only recipe change for existing pools is the CLI spelling in a Compose error.
        # Keep every custody field and continue to reject any other configuration change.
        saved =
          case {saved["configuration"], digest} do
            {"2836a6252cd9deba76d699f58cc03b9a94c9c973924e95eec709de73189dd485",
             "ff80a085543eaca2b235e788b2bfe502c0ac381b23f9039d057098dd6e392713"} ->
              Map.put(saved, "configuration", digest)

            _ ->
              saved
          end

        ensure!(
          Map.take(saved, Map.keys(identity)) == identity,
          "worker pool identity, Docker engine, checkout or configuration changed"
        )

        ensure!(
          saved["phase"] in ~w(creating qualified activating active) and
            is_binary(saved["owner"]) and saved["owner"] != "",
          "invalid worker pool custody"
        )

        saved
      end

    {state, ""}
  end

  def command(state, "state", []), do: {state, JSON.encode!(state)}

  def command(state, "get", [key]) when key in ~w(owner image phase upgrade_image),
    do: {state, Map.get(state, key) || ""}

  def command(state, "pins", []) do
    pins =
      for key <- ~w(image previous_image upgrade_image), Map.has_key?(state, key), do: state[key]

    ensure!(pins != [] and Enum.all?(pins, &valid_image?/1), "unreadable pool image pins")
    {state, Enum.join(pins, "\n")}
  end

  def command(state, "volumes", [raw | names]) do
    records = JSON.decode!(raw)

    ensure!(
      names != [] and Enum.all?(names, &(&1 in @volumes)) and
        Enum.sort(Enum.map(records, & &1["Name"])) == Enum.sort(names) and
        Enum.all?(records, fn record ->
          record["Driver"] == "local" and record["Options"] in [nil, %{}] and
            get_in(record, ["Labels", "io.ryker.worker-pool.owner"]) == state["owner"]
        end),
      "worker volumes belong to another installation"
    )

    {state, ""}
  end

  def command(state, "enroll", []) do
    decision =
      cond do
        (state["token_expires_at"] || 0) > System.system_time(:second) + 30 -> "reuse"
        state["phase"] == "active" -> "active"
        true -> "held"
      end

    {state, decision}
  end

  def command(state, "token-issued", [expires_at]) do
    timestamp = utc!(expires_at)

    {Map.put(state, "token_expires_at", DateTime.to_unix(timestamp, :microsecond) / 1_000_000),
     ""}
  end

  def command(state, "enrolled", []), do: {Map.delete(state, "token_expires_at"), ""}

  def command(state, "worker", [""]), do: {state, "null"}

  def command(state, "worker", [raw]) do
    worker = JSON.decode!(raw)
    capacity = JSON.decode!(worker["capacity"] || "{}")
    capabilities = JSON.decode!(worker["capabilities"] || "[]")

    ensure!(
      is_map(capacity) and is_list(capabilities),
      "worker capacity or capabilities have an invalid stored shape"
    )

    worker = worker |> Map.put("capacity", capacity) |> Map.put("capabilities", capabilities)

    worker =
      Enum.reduce(~w(admission_stopped_at drain_requested_at), worker, fn key, acc ->
        if acc[key], do: Map.update!(acc, key, &(utc!(&1) |> DateTime.to_iso8601())), else: acc
      end)

    {state, JSON.encode!(worker)}
  end

  def command(state, "eligible", [raw, hold]) do
    worker = JSON.decode!(raw)
    {state, if(qualified?(worker, hold == "held"), do: "yes", else: "no")}
  end

  def command(state, "accounts", [accounts]),
    do: {state, Enum.join(missing_accounts(accounts), ", ")}

  def command(state, "status", [worker, accounts]) do
    status =
      state
      |> Map.take(~w(worker context phase image))
      |> Map.merge(%{
        "model_accounts_needed" => missing_accounts(accounts),
        "controller" => JSON.decode!(worker)
      })

    {state, JSON.encode!(status)}
  end

  def command(state, "initial-image", [image]), do: {put_image!(state, "image", image), ""}
  def command(state, "qualified", []), do: {Map.put(state, "phase", "qualified"), ""}

  def command(%{"phase" => "qualified"} = state, "activate-intent", [raw]) do
    worker = JSON.decode!(raw)

    ensure!(
      worker["admission_stopped_by"] == @actor and is_binary(worker["admission_stopped_at"]),
      "another operator owns the pool's admission hold"
    )

    {Map.merge(state, %{
       "phase" => "activating",
       "activation_hold" => worker["admission_stopped_at"]
     }), ""}
  end

  def command(%{"phase" => phase} = state, "activate-intent", [_])
      when phase in ["activating", "active"],
      do: {state, ""}

  def command(_, "activate-intent", [_]),
    do: raise("qualify the worker before activating its admission")

  def command(%{"phase" => "active"} = state, "activation-release", [_]), do: {state, ""}

  def command(state, "activation-release", [raw]) do
    worker = JSON.decode!(raw)
    hold = state["activation_hold"]

    statement =
      if worker["admission_stopped_at"] do
        ensure!(
          worker["admission_stopped_by"] == @actor and
            same_time?(hold, worker["admission_stopped_at"]),
          "another operator owns the pool's admission hold"
        )

        hold
      else
        ""
      end

    {state, statement}
  end

  def command(state, "activated", []), do: {Map.put(state, "phase", "active"), ""}
  def command(state, "retained", []), do: {Map.put(state, "retained_admission_stopped", true), ""}

  def command(state, "drain-intent", []) do
    receipt = %{"actor" => "operator:worker-upgrade:pool:" <> random_id()}
    {Map.put_new(state, "upgrade_drain", receipt), ""}
  end

  def command(state, "drain-present", []),
    do: {state, if(state["upgrade_drain"], do: "yes", else: "no")}

  def command(state, "drain-request", [raw]) do
    worker = JSON.decode!(raw) || %{}
    receipt = state["upgrade_drain"]
    actor = receipt["actor"]

    ensure!(
      is_binary(actor) and
        Regex.match?(~r/\Aoperator:worker-upgrade:pool:[A-Za-z0-9._:-]+\z/, actor),
      "invalid pool drain owner"
    )

    expression =
      cond do
        worker["drain_requested_at"] ->
          match_drain!(receipt, worker)
          ""

        receipt["at"] ->
          raise "pool upgrade drain was released; recover its receipt"

        true ->
          actor
      end

    {state, expression}
  end

  def command(state, "drained", [raw, result]) do
    receipt = state["upgrade_drain"]

    at =
      if result == "" do
        worker = JSON.decode!(raw)
        match_drain!(receipt, worker)
        worker["drain_requested_at"]
      else
        response = JSON.decode!(result)
        ensure!(response["status"] == "draining", "another operation already drained the pool")
        response["drain_requested_at"]
      end

    utc!(at)
    {put_in(state, ["upgrade_drain", "at"], at), ""}
  end

  def command(state, "drain-release", [raw]) do
    worker = JSON.decode!(raw)
    ensure!(is_map(worker), "pool worker custody is unavailable")
    receipt = state["upgrade_drain"]

    expression =
      if worker["drain_requested_at"] do
        match_drain!(receipt, worker)
        Enum.join([receipt["actor"], receipt["at"] || worker["drain_requested_at"]], "\t")
      else
        ""
      end

    {state, expression}
  end

  def command(state, "resumed", []), do: {Map.delete(state, "upgrade_drain"), ""}
  def command(state, "replacement", [image]), do: {put_image!(state, "upgrade_image", image), ""}

  def command(state, "pin", [image, previous]) do
    next = state |> put_image!("image", image) |> Map.delete("upgrade_image")
    {if(previous == image, do: next, else: put_image!(next, "previous_image", previous)), ""}
  end

  def command(state, "maintained", [raw]) do
    warning =
      if state["phase"] == "active" and not qualified?(JSON.decode!(raw), false),
        do: "pool worker is not reporting fresh eligible capacity"

    updated =
      Map.put(state, "maintenance", %{
        "at" => System.system_time(:second),
        "worker_error" => warning
      })

    {updated, warning || ""}
  end

  defp match_drain!(receipt, worker) do
    ensure!(
      worker["drain_requested_by"] == receipt["actor"] and
        (is_nil(receipt["at"]) or same_time?(receipt["at"], worker["drain_requested_at"])),
      "another operator owns the pool's drain"
    )
  end

  defp qualified?(worker, hold) when is_map(worker) do
    capacity = worker["capacity"] || %{}

    worker["state"] == "eligible" and worker["protocol"] == "2" and
      worker["workspace"] == @workspace and
      is_number(worker["age"]) and worker["age"] >= 0 and worker["age"] < 60 and
      is_nil(worker["drain_requested_at"]) and
      (not hold or is_binary(worker["admission_stopped_at"])) and
      capacity["state"] == "eligible" and
      Enum.all?(~w(session_slots_free turn_slots_free workspace_slots_free), fn key ->
        is_integer(capacity[key]) and capacity[key] > 0
      end) and
      Enum.all?(~w(controller-tools model-proxy), fn name ->
        %{"name" => name, "version" => "1"} in (worker["capabilities"] || [])
      end)
  end

  defp qualified?(_, _), do: false

  defp missing_accounts(raw) do
    accounts = JSON.decode!(raw)

    ensure!(
      is_map(accounts) and map_size(accounts) > 0 and
        Enum.all?(accounts, fn {account, status} ->
          is_map(status) and
            Regex.match?(~r/\A(?:codex|claude)@[a-z0-9][a-z0-9_-]{0,63}\z/, account)
        end),
      "pool workspace has no valid model account configuration"
    )

    for({name, status} <- accounts, status["state"] != "configured", do: name) |> Enum.sort()
  end

  defp utc!(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, time, _} ->
        time

      {:error, :missing_offset} ->
        {:ok, naive} = NaiveDateTime.from_iso8601(value)
        DateTime.from_naive!(naive, "Etc/UTC")

      _ ->
        raise "invalid worker receipt timestamp"
    end
  end

  defp same_time?(a, b), do: DateTime.compare(utc!(a), utc!(b)) == :eq
  defp valid_image?(image), do: is_binary(image) and Regex.match?(@image, image)

  defp put_image!(state, key, image) do
    ensure!(valid_image?(image), "worker image is not a pinned build")
    Map.put(state, key, image)
  end

  defp random_id, do: :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
  defp ensure!(true, _), do: :ok
  defp ensure!(false, message), do: raise(message)
end
