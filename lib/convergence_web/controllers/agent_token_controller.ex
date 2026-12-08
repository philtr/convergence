defmodule ConvergenceWeb.AgentTokenController do
  use ConvergenceWeb, :controller

  alias Convergence.Sync.AgentGrants
  alias ConvergenceWeb.SyncRequest

  def index(conn, %{"dataset_id" => dataset_id}) do
    case AgentGrants.list(conn.assigns.sync_scope, dataset_id) do
      {:ok, tokens} -> json(conn, %{tokens: tokens})
      {:error, reason} -> SyncRequest.error(conn, reason)
    end
  end

  def create(conn, %{"dataset_id" => dataset_id}) do
    case AgentGrants.create(conn.assigns.sync_scope, dataset_id, conn.body_params) do
      {:ok, token} -> conn |> put_status(201) |> json(token)
      {:error, reason} -> SyncRequest.error(conn, reason)
    end
  end

  def revoke(conn, %{"dataset_id" => dataset_id, "token_id" => token_id}) do
    case AgentGrants.revoke(conn.assigns.sync_scope, dataset_id, token_id) do
      {:ok, _} -> send_resp(conn, 204, "")
      {:error, reason} -> SyncRequest.error(conn, reason)
    end
  end

  def audit(conn, %{"dataset_id" => dataset_id, "token_id" => token_id}) do
    case AgentGrants.audit(conn.assigns.sync_scope, dataset_id, token_id, conn.query_params) do
      {:ok, page} -> json(conn, page)
      {:error, reason} -> SyncRequest.error(conn, reason)
    end
  end
end
