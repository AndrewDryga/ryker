defmodule Ryker.Emisar.Client do
  @moduledoc """
  Bounded MCP client for `wait_for_run`, and for `cancel_run` of a run no
  task waits for any more (`Ryker.Emisar.API`).

  Credentials and the exact RPC endpoint come from trusted runtime
  configuration. Run URLs are accepted only from that same HTTPS origin.
  """
  @behaviour Ryker.Emisar.API
  alias Ryker.Adapter
  alias Ryker.Crypto
  alias Ryker.Emisar.{Review, RunState}
  alias Ryker.Maps
  alias Ryker.Reference
  alias Ryker.Text

  @fields [:http, :requester, :rpc_path, :rpc_origin]
  @headers [
    {"accept", "application/json, text/event-stream"},
    {"mcp-protocol-version", "2025-11-25"},
    {"user-agent", "ryker"}
  ]
  @maximum_error_bytes 1_000
  @maximum_reference_bytes 300

  @enforce_keys @fields
  defstruct @fields

  @type t :: %__MODULE__{
          http: term(),
          requester: module(),
          rpc_origin: String.t(),
          rpc_path: String.t()
        }

  @spec new(keyword() | map()) :: {:ok, t()} | {:error, term()}
  def new(attributes) do
    with {:ok, attributes} <- normalize(attributes),
         client <- struct!(__MODULE__, attributes),
         true <- Adapter.implements?(client.requester, request: 5),
         :ok <- origin(client.rpc_origin),
         :ok <- path(client.rpc_path) do
      {:ok, client}
    else
      false -> {:error, {:invalid_emisar_client, :requester}}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def wait_for_run(%__MODULE__{} = client, run_id, wait_seconds)
      when wait_seconds in 0..60 do
    with :ok <- reference(run_id, 200, :run_id),
         {:ok, response} <-
           client.requester.request(
             client.http,
             :post,
             client.rpc_path,
             request_document(run_id, wait_seconds),
             @headers
           ),
         {:ok, structured} <- response_document(response) do
      run_state(structured, client.rpc_origin)
    end
  end

  def wait_for_run(_client, _run_id, _wait_seconds),
    do: {:error, {:invalid_emisar_client, :client}}

  # Emisar answers with the run's summary, the one `wait_for_run` reads, now
  # cancelled, or as it already ended. It refuses a run already sent to a
  # runner (`run_not_cancellable`), which only a console operator can stop.
  @impl true
  def cancel_run(%__MODULE__{} = client, run_id, reason) when is_binary(reason) do
    with :ok <- reference(run_id, 200, :run_id),
         {:ok, response} <-
           client.requester.request(
             client.http,
             :post,
             client.rpc_path,
             cancel_document(run_id, reason),
             @headers
           ),
         {:ok, structured} <- tool_document(response) do
      run_state(structured, client.rpc_origin)
    end
  end

  def cancel_run(_client, _run_id, _reason), do: {:error, {:invalid_emisar_client, :client}}

  @doc "Validates the same bounded run receipt for the monitor and the Work proxy."
  @spec run_state(map(), String.t()) :: {:ok, RunState.t()} | {:error, term()}
  def run_state(%{"ok" => true, "run" => %{} = run}, origin) do
    with :ok <- reference(run["run_id"], 200, :run_id),
         :ok <- reference(run["operation_id"], 200, :operation_id),
         :ok <- reference(run["action_id"], 200, :action_id),
         :ok <- reference(run["pack_ref"], @maximum_reference_bytes, :pack_ref),
         :ok <- reference(run["runner_ref"], @maximum_reference_bytes, :runner_ref),
         true <- RunState.valid_status?(run["status"]),
         {:ok, run_url} <- optional_same_origin_url(run["run_url"], origin),
         {:ok, error_message} <- optional_text(run["error_message"], @maximum_error_bytes),
         {:ok, review} <- review(run["review"]) do
      {:ok,
       %RunState{
         action_id: run["action_id"],
         error_message: error_message,
         operation_id: run["operation_id"],
         pack_ref: run["pack_ref"],
         review: review,
         run_id: run["run_id"],
         run_url: run_url,
         runner_ref: run["runner_ref"],
         status: run["status"]
       }}
    else
      false -> {:error, {:emisar_protocol_error, :status}}
      {:error, reason} -> {:error, reason}
    end
  end

  def run_state(%{"error" => %{"code" => code, "message" => message}, "ok" => false}, _origin)
      when is_binary(code) and is_binary(message),
      do: {:error, {:emisar_tool_error, code, bounded(message, @maximum_error_bytes)}}

  def run_state(_structured, _origin), do: {:error, {:emisar_protocol_error, :run}}

  # Emisar answers a wait at once for a finished run, or when the run changes,
  # or after the wait.
  defp request_document(run_id, wait_seconds) do
    digest = Crypto.sha256_hex(run_id)

    %{
      "id" => "ryker-wait-for-run-#{digest}",
      "jsonrpc" => "2.0",
      "method" => "tools/call",
      "params" => %{
        "arguments" => %{"run_id" => run_id, "timeout" => timeout(wait_seconds)},
        "name" => "wait_for_run"
      }
    }
  end

  defp timeout(0), do: "0"
  defp timeout(seconds), do: "#{seconds}s"

  defp cancel_document(run_id, reason) do
    %{
      "id" => "ryker-cancel-run-#{Crypto.sha256_hex(run_id)}",
      "jsonrpc" => "2.0",
      "method" => "tools/call",
      "params" => %{
        "arguments" => %{"reason" => reason, "run_id" => run_id},
        "name" => "cancel_run"
      }
    }
  end

  # Emisar's refusal is a tool result too: `ok: false` with its error, marked
  # isError (`run_state/2` reads it).
  defp tool_document(%{
         body: %{
           "id" => id,
           "jsonrpc" => "2.0",
           "result" => %{
             "isError" => true,
             "structuredContent" => %{"ok" => false} = structured
           }
         },
         status: 200
       })
       when is_binary(id),
       do: {:ok, structured}

  defp tool_document(response), do: response_document(response)

  defp response_document(%{
         body: %{
           "id" => id,
           "jsonrpc" => "2.0",
           "result" => %{
             "isError" => false,
             "structuredContent" => %{} = structured
           }
         },
         status: 200
       })
       when is_binary(id),
       do: {:ok, structured}

  defp response_document(%{
         body: %{
           "error" => %{"code" => code, "message" => message},
           "jsonrpc" => "2.0"
         },
         status: 200
       })
       when is_integer(code) and is_binary(message),
       do: {:error, {:emisar_rpc_error, code, bounded(message, @maximum_error_bytes)}}

  defp response_document(%{body: body, status: status}) when is_integer(status) and status >= 400,
    do: {:error, {:emisar_http_error, status, bounded(inspect(body), @maximum_error_bytes)}}

  defp response_document(_response), do: {:error, {:emisar_protocol_error, :response}}

  # The review receipt is Emisar's, so a shape this host cannot validate is a
  # protocol error rather than a card rendered from a document nobody checked.
  defp review(value) do
    case Review.prepare(value) do
      {:ok, review} -> {:ok, review}
      {:error, _reason} -> {:error, {:emisar_protocol_error, :review}}
    end
  end

  @doc "Read a retained action run ID only from the pinned portal's HTTPS run URL."
  @spec run_id_from_url(String.t(), String.t()) :: String.t() | nil
  def run_id_from_url(url, origin) do
    with {:ok, url} when is_binary(url) <- optional_same_origin_url(url, origin),
         ["", "app", account, "runs", id] when account != "" <-
           String.split(URI.parse(url).path || "", "/"),
         {:ok, ^id} <- Ecto.UUID.cast(id) do
      id
    else
      _ -> nil
    end
  end

  defp optional_same_origin_url(nil, _origin), do: {:ok, nil}
  defp optional_same_origin_url("", _origin), do: {:ok, nil}

  defp optional_same_origin_url(value, origin) when is_binary(value) do
    with %URI{scheme: "https", host: host, port: port, userinfo: nil, query: nil, fragment: nil} =
           uri <- URI.parse(value),
         true <- is_binary(host) and host != "",
         %URI{scheme: "https", host: expected_host, port: expected_port} <- URI.parse(origin),
         true <-
           String.downcase(host) == String.downcase(expected_host) and
             effective_port(port) == effective_port(expected_port) do
      {:ok, URI.to_string(uri)}
    else
      _invalid -> {:error, {:emisar_protocol_error, :run_url}}
    end
  end

  defp optional_same_origin_url(_value, _origin),
    do: {:error, {:emisar_protocol_error, :run_url}}

  defp optional_text(nil, _maximum), do: {:ok, nil}
  defp optional_text("", _maximum), do: {:ok, nil}

  # A long message is cut: refused, it made the whole run state unreadable,
  # and a watch could never see the run end.
  defp optional_text(value, maximum) when is_binary(value) do
    text = Text.cut(value, maximum)

    case reference(text, maximum, :error_message) do
      :ok -> {:ok, text}
      {:error, reason} -> {:error, reason}
    end
  end

  defp optional_text(_value, _maximum), do: {:error, {:emisar_protocol_error, :error_message}}

  defp normalize(attributes) when is_list(attributes) do
    if Keyword.keyword?(attributes) and
         Enum.uniq(Keyword.keys(attributes)) == Keyword.keys(attributes),
       do: attributes |> Map.new() |> normalize(),
       else: {:error, {:invalid_emisar_client, :fields}}
  end

  defp normalize(%{} = attributes) do
    if Maps.exact_keys?(attributes, @fields),
      do: {:ok, attributes},
      else: {:error, {:invalid_emisar_client, :fields}}
  end

  defp normalize(_attributes), do: {:error, {:invalid_emisar_client, :fields}}

  defp origin(value) when is_binary(value) do
    case URI.parse(value) do
      %URI{scheme: "https", host: host, path: path, userinfo: nil, query: nil, fragment: nil}
      when is_binary(host) and host != "" and path in [nil, ""] ->
        :ok

      _invalid ->
        {:error, {:invalid_emisar_client, :rpc_origin}}
    end
  end

  defp origin(_value), do: {:error, {:invalid_emisar_client, :rpc_origin}}

  defp path(value) do
    if is_binary(value) and String.starts_with?(value, "/") and
         not String.starts_with?(value, "//") and byte_size(value) <= 2_048,
       do: :ok,
       else: {:error, {:invalid_emisar_client, :rpc_path}}
  end

  defp reference(value, maximum, field),
    do: Reference.check(value, field, :emisar_protocol_error, maximum)

  defp effective_port(nil), do: 443
  defp effective_port(port), do: port

  defp bounded(value, maximum) when is_binary(value) do
    if byte_size(value) <= maximum, do: value, else: String.byte_slice(value, 0, maximum)
  end
end
