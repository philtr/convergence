defmodule ConvergenceWeb.SyncRequest do
  @moduledoc false

  import Plug.Conn
  import Phoenix.Controller, only: [json: 2]

  alias Convergence.Sync.Auth

  def init(opts), do: opts

  def call(conn, _opts) do
    conn = put_resp_header(conn, "cache-control", "no-store")

    if Application.fetch_env!(:convergence, :sync_enabled) do
      conn
    else
      conn |> error(:not_found) |> halt()
    end
  end

  def authenticate(conn, _opts) do
    with {:ok, token} <- bearer_token(conn),
         {:ok, proof} <- proof(conn, token),
         {:ok, scope} <- Auth.authenticate(token, proof) do
      assign(conn, :sync_scope, scope)
    else
      {:error, reason} -> conn |> error(reason) |> halt()
    end
  end

  def require_json(conn, _opts) do
    case get_req_header(conn, "content-type") do
      [value] ->
        case Plug.Conn.Utils.media_type(value) do
          {:ok, "application", "json", _params} -> conn
          _ -> conn |> error(:unsupported_media_type) |> halt()
        end

      _ ->
        conn |> error(:unsupported_media_type) |> halt()
    end
  end

  def require_empty_body(conn) do
    case Plug.Conn.read_body(conn, length: 1) do
      {:ok, "", conn} -> %{conn | body_params: %{}}
      {_status, _bytes, conn} -> conn |> error(:invalid_request) |> halt()
      {:error, _reason} -> conn |> error(:invalid_request) |> halt()
    end
  end

  def read_body(conn, opts) do
    case Plug.Conn.read_body(conn, opts) do
      {status, bytes, conn} when status in [:ok, :more] ->
        conn =
          case conn.path_info do
            ["api", "v1" | _] ->
              parts = conn.private[:sync_body_parts] || []
              put_private(conn, :sync_body_parts, [bytes | parts])

            _ ->
              conn
          end

        {status, bytes, conn}

      {:error, _reason} = error ->
        error
    end
  end

  def proof(conn, credential) do
    if Application.fetch_env!(:convergence, :sync_app_attest) == :off do
      {:ok, nil}
    else
      with {:ok, key_id} <- proof_header(conn, "x-app-attest-key-id"),
           {:ok, challenge} <- proof_header(conn, "x-app-attest-challenge"),
           {:ok, assertion} <- proof_header(conn, "x-app-attest-assertion") do
        {:ok,
         %{
           key_id: key_id,
           challenge: challenge,
           assertion: assertion,
           request: signed_request(conn, challenge, credential)
         }}
      end
    end
  end

  defp signed_request(conn, challenge, credential) do
    target =
      case conn.query_string do
        "" -> conn.request_path
        query -> conn.request_path <> "?" <> query
      end

    body = Enum.reverse(conn.private[:sync_body_parts] || [])

    Enum.join(["v1", challenge, conn.method, target, digest(body), digest(credential)], "\n")
  end

  defp digest(value), do: :crypto.hash(:sha256, value) |> Base.encode16(case: :lower)

  defp proof_header(conn, name) do
    case get_req_header(conn, name) do
      [value] when value != "" and byte_size(value) <= 8_192 -> {:ok, value}
      _ -> {:error, :invalid_assertion}
    end
  end

  defp bearer_token(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token] when byte_size(token) in 1..128 -> {:ok, token}
      _ -> {:error, :unauthorized}
    end
  end

  def error(conn, reason) do
    status = status(reason)

    conn =
      if status == 401 do
        put_resp_header(conn, "www-authenticate", "Bearer")
      else
        conn
      end

    conn |> put_status(status) |> json(%{error: reason})
  end

  defp status(:unsupported_media_type), do: 415
  defp status(:invalid_request), do: 422
  defp status(:invalid_app), do: 422
  defp status(:payload_too_large), do: 413
  defp status(:not_found), do: 404
  defp status(:forbidden), do: 403

  defp status(reason)
       when reason in [:unauthorized, :invalid_code, :invalid_attestation, :invalid_assertion],
       do: 401

  defp status(reason)
       when reason in [
              :idempotency_conflict,
              :dataset_exists,
              :last_owner,
              :invitation_exists,
              :schema_version_conflict
            ],
       do: 409

  defp status(:invitation_expired), do: 410
  defp status(:rate_limited), do: 429
  defp status(:delivery_failed), do: 503
end
