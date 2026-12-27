defmodule Ryker.ControlPlane.OperatorAPI do
  @moduledoc """
  Machine operations on the guarded listener. No cookie, forwarded identity or
  form route grants this authority. Every response in this namespace halts.
  """
  @behaviour Plug
  import Plug.Conn
  alias Ryker.{CanonicalJSON, Config, Crypto, InspectionRedactor}
  alias Ryker.Flywheel
  alias Ryker.Operator
  alias Ryker.Secret

  @max_bytes 32_768

  @impl Plug
  def init(options), do: options

  @impl Plug
  def call(%{path_info: ["operator", "v1", operation], method: "POST"} = conn, _options) do
    config = Config.get_env(:operator_api, [])

    with {:ok, role} <- authenticate(conn, config),
         :ok <- Operator.API.authorize(operation, role),
         {:ok, arguments, conn} <- request(conn),
         {:ok, result} <- Operator.API.execute(operation, arguments, config[:operator]) do
      safe =
        result
        |> Flywheel.Protocol.document()
        |> InspectionRedactor.redact(InspectionRedactor.current_secrets())

      send_result(conn, 200, safe)
    else
      {:error, :unauthorized} -> refuse(conn, 401, :unauthorized)
      {:error, :forbidden} -> refuse(conn, 403, :forbidden)
      {:error, :invalid_request} -> refuse(conn, 400, :invalid_request)
      {:error, :not_found} -> refuse(conn, 404, :not_found)
      {:error, :unavailable} -> refuse(conn, 503, :unavailable)
      {:error, reason} when is_atom(reason) -> refuse(conn, 409, reason)
      _error -> refuse(conn, 409, :operation_refused)
    end
  rescue
    # Exceptions can contain database diagnostics or sensitive configuration.
    _error -> refuse(conn, 503, :unavailable)
  end

  def call(%{path_info: ["operator", "v1" | _rest]} = conn, _options),
    do: refuse(conn, 404, :not_found)

  def call(conn, _options), do: conn

  defp authenticate(conn, config) do
    with ["Bearer " <> presented] <- get_req_header(conn, "authorization"),
         true <- Crypto.sha256_hex?(presented),
         [role] <- matching_roles(config, presented) do
      {:ok, role}
    else
      _invalid -> {:error, :unauthorized}
    end
  end

  defp matching_roles(config, presented) do
    for {role, %Secret{} = secret} <- config,
        token = Secret.reveal(secret),
        Crypto.sha256_hex?(token),
        Plug.Crypto.secure_compare(token, presented),
        do: role
  end

  defp request(conn) do
    with "" <- conn.query_string,
         [] <- get_req_header(conn, "origin"),
         ["application/json"] <- get_req_header(conn, "content-type"),
         {:ok, body, conn} <- read_body(conn, length: @max_bytes, read_timeout: 5_000),
         # Keep duplicate keys visible until strict encoding rejects them, even in findings.
         {:ok, ordered} <- Jason.decode(body, objects: :ordered_objects),
         {:ok, unique} <- Jason.encode(ordered, maps: :strict),
         {:ok, %{} = data} <- Jason.decode(unique),
         :ok <- CanonicalJSON.validate(data, max_bytes: @max_bytes) do
      {:ok, data, conn}
    else
      _invalid -> {:error, :invalid_request}
    end
  end

  defp refuse(conn, status, reason), do: send_result(conn, status, %{error: reason})

  defp send_result(conn, status, result) do
    content = Jason.encode!(result)

    if byte_size(content) <= @max_bytes do
      conn |> put_resp_content_type("application/json") |> send_resp(status, content) |> halt()
    else
      refuse(conn, 413, :result_too_large)
    end
  end
end
