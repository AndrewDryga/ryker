defmodule Ryker.ControlPlane.MemoryReviewAction do
  @moduledoc "Signed-in staff confirmations for one revision-checked memory change."
  import Plug.Conn
  alias Ryker.ControlPlane.{Actor, Assets, CSRF}
  alias Ryker.{Crypto, Memories}

  def call(%{assigns: %{viewer: %{login: login, via: _via} = viewer}} = conn, path, secret)
      when is_binary(login) do
    handle(conn, path, secret, Actor.of(viewer))
  end

  def call(conn, _path, _secret), do: result(conn, {:error, :forbidden})

  defp handle(%{method: "GET"}, [], _secret, _actor) do
    {:page,
     """
     <div id="operator-reviewed-memory"></div>
     <noscript>Enable JavaScript to preview a reviewed memory file.</noscript>
     <script type="module" src="#{Assets.path("operator-reviewed-memory.mjs")}"></script>
     """}
  end

  defp handle(%{method: "GET"} = conn, ["receipts", digest], secret, actor) do
    response =
      with {:ok, r} <- Memories.memory_review_receipt(digest) do
        {:ok, Map.put(r, "token", token(secret, actor, "undo", digest))}
      end

    result(conn, response)
  end

  defp handle(%{method: "POST"} = conn, ["receipts", digest, "undo"], secret, actor) do
    {conn, fields} = form(conn)

    response =
      with %{"_token" => given} when map_size(fields) == 1 <- fields,
           :ok <- signed(secret, actor, "undo", digest, given) do
        Memories.undo_memory_review(digest, actor)
      else
        {:error, reason} -> {:error, reason}
        _invalid -> {:error, :invalid}
      end

    result(conn, response)
  end

  defp handle(conn, [action, id | tail], secret, actor) when length(tail) <= 1 do
    case Memories.memory_review_operation(action, id, List.first(tail)) do
      {:ok, op} -> operate(conn, op, secret, actor)
      _ -> result(conn, {:error, :invalid})
    end
  end

  defp handle(conn, _path, _secret, _actor), do: result(conn, {:error, :not_found})

  defp operate(%{method: "GET"} = conn, op, secret, actor) do
    response =
      with {:ok, p} <- Memories.preview_memory_review(op) do
        {:ok, Map.put(p, :token, token(secret, actor, path(op), p.digest))}
      end

    result(conn, response)
  end

  defp operate(%{method: "POST"} = conn, op, secret, actor) do
    {conn, fields} = form(conn)

    response =
      with %{"_token" => given, "digest" => digest} when map_size(fields) == 2 <- fields,
           :ok <- signed(secret, actor, path(op), digest, given) do
        Memories.apply_memory_review(op, digest, actor)
      else
        {:error, reason} -> {:error, reason}
        _invalid -> {:error, :invalid}
      end

    result(conn, response)
  end

  defp operate(conn, _, _, _), do: result(conn, {:error, :method})

  defp path(op), do: Enum.join([op.action, op.id, op.target], "/")

  defp token(secret, actor, op, digest),
    do: CSRF.token(secret, "review-memory:" <> op <> ":" <> digest, actor)

  defp signed(secret, actor, op, digest, given) do
    if Crypto.sha256_hex?(digest) and
         CSRF.valid?(secret, "review-memory:" <> op <> ":" <> digest, actor, given),
       do: :ok,
       else: {:error, :forbidden}
  end

  defp urlencoded?(type) do
    [media_type | _parameters] = String.split(type, ";", parts: 2)
    String.trim(media_type) == "application/x-www-form-urlencoded"
  end

  defp form(conn) do
    with [type] <- get_req_header(conn, "content-type"),
         true <- urlencoded?(type),
         {:ok, body, conn} <- read_body(conn, length: 2048) do
      {conn, decode_form(body)}
    else
      {:more, _chunk, conn} -> {conn, nil}
      _invalid -> {conn, nil}
    end
  end

  defp decode_form(body) do
    pairs = Enum.to_list(URI.query_decoder(body))
    fields = Map.new(pairs)
    if map_size(fields) == length(pairs), do: fields
  rescue
    ArgumentError -> nil
  end

  defp result(conn, {:ok, data}), do: json(conn, 200, data)

  defp result(conn, {:error, reason}) do
    status =
      Map.fetch!(%{invalid: 400, forbidden: 403, not_found: 404, method: 405, stale: 409}, reason)

    json(conn, status, %{error: reason})
  end

  defp json(conn, status, value) do
    conn
    |> put_resp_content_type("application/json")
    |> put_resp_header("cache-control", "private, no-store")
    |> send_resp(status, Jason.encode!(value))
  end
end
