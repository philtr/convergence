defmodule ConvergenceWeb.SyncAuthController do
  use ConvergenceWeb, :controller

  alias Convergence.Sync.Auth
  alias ConvergenceWeb.SyncRequest

  def challenge(conn, _params) do
    reply(conn, Auth.challenge(conn.body_params["app_id"], ip(conn)), 201)
  end

  def attest(conn, _params) do
    reply(conn, Auth.attest(conn.body_params["app_id"], conn.body_params), 204)
  end

  def request_code(conn, _params) do
    body = conn.body_params

    result =
      with app_id when is_binary(app_id) <- body["app_id"],
           email when is_binary(email) <- body["email"],
           {:ok, proof} <- SyncRequest.proof(conn, "") do
        Auth.request_code(app_id, email, ip(conn), proof)
      else
        {:error, _} = error -> error
        _ -> {:error, :invalid_request}
      end

    reply(conn, result, 202)
  end

  def verify_code(conn, _params) do
    body = conn.body_params

    result =
      with app_id when is_binary(app_id) <- body["app_id"],
           id when is_binary(id) <- body["id"],
           code when is_binary(code) <- body["code"],
           {:ok, proof} <- SyncRequest.proof(conn, code) do
        Auth.verify_code(app_id, id, code, proof)
      else
        {:error, _} = error -> error
        _ -> {:error, :invalid_request}
      end

    reply(conn, result, 200)
  end

  def refresh(conn, _params) do
    token_reply(conn, &Auth.refresh/2, 200)
  end

  def revoke(conn, _params) do
    token_reply(conn, &Auth.revoke/2, 204)
  end

  defp token_reply(conn, action, status) do
    result =
      with token when is_binary(token) <- conn.body_params["refresh_token"],
           {:ok, proof} <- SyncRequest.proof(conn, token) do
        action.(token, proof)
      else
        {:error, _} = error -> error
        _ -> {:error, :invalid_request}
      end

    reply(conn, result, status)
  end

  defp reply(conn, :ok, 204), do: send_resp(conn, 204, "")
  defp reply(conn, {:ok, payload}, status), do: conn |> put_status(status) |> json(payload)
  defp reply(conn, {:error, reason}, _status), do: SyncRequest.error(conn, reason)

  defp ip(conn), do: conn.remote_ip |> :inet.ntoa() |> to_string()
end
