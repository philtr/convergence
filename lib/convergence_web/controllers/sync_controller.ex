defmodule ConvergenceWeb.SyncController do
  use ConvergenceWeb, :controller

  alias Convergence.Sync.Datasets
  alias ConvergenceWeb.SyncRequest

  def index(conn, _params) do
    case Datasets.list(scope(conn)) do
      {:ok, datasets} -> json(conn, %{datasets: datasets})
      {:error, reason} -> SyncRequest.error(conn, reason)
    end
  end

  def create(conn, _params) do
    reply(conn, Datasets.create(scope(conn), conn.body_params), 201)
  end

  def pull(conn, %{"dataset_id" => id}) do
    reply(conn, Datasets.pull(scope(conn), id, conn.query_params))
  end

  def push(conn, %{"dataset_id" => id}) do
    reply(conn, Datasets.push(scope(conn), id, conn.body_params))
  end

  def delete(conn, %{"dataset_id" => id}) do
    reply(conn, Datasets.delete(scope(conn), id), 204)
  end

  def invite(conn, %{"dataset_id" => id}) do
    reply(conn, Datasets.invite(scope(conn), id, conn.body_params), 201)
  end

  def invitations(conn, _params) do
    list_reply(conn, Datasets.invitations(scope(conn)), :invitations)
  end

  def dataset_invitations(conn, %{"dataset_id" => id}) do
    list_reply(conn, Datasets.dataset_invitations(scope(conn), id), :invitations)
  end

  def accept(conn, %{"invitation_id" => invite_id}) do
    reply(conn, Datasets.accept(scope(conn), invite_id))
  end

  def revoke(conn, %{"dataset_id" => id, "invitation_id" => invite_id}) do
    reply(conn, Datasets.revoke(scope(conn), id, invite_id), 204)
  end

  def members(conn, %{"dataset_id" => id}) do
    list_reply(conn, Datasets.members(scope(conn), id), :members)
  end

  def update_member(conn, %{"dataset_id" => id, "user_id" => user_id}) do
    reply(conn, Datasets.update_member(scope(conn), id, user_id, conn.body_params))
  end

  def remove_member(conn, %{"dataset_id" => id, "user_id" => user_id}) do
    reply(conn, Datasets.remove_member(scope(conn), id, user_id), 204)
  end

  defp list_reply(conn, {:ok, values}, key), do: json(conn, %{key => values})
  defp list_reply(conn, {:error, reason}, _key), do: SyncRequest.error(conn, reason)

  defp reply(conn, result, status \\ 200)
  defp reply(conn, {:ok, _}, 204), do: send_resp(conn, 204, "")
  defp reply(conn, {:ok, payload}, status), do: conn |> put_status(status) |> json(payload)

  defp reply(conn, {:error, {:schema_upgrade_required, versions}}, _status) do
    payload =
      Map.merge(versions, %{
        error: "schema_upgrade_required",
        message: "Update this app to keep syncing this dataset."
      })

    conn |> put_status(:conflict) |> json(payload)
  end

  defp reply(conn, {:error, reason}, _status), do: SyncRequest.error(conn, reason)

  defp scope(conn), do: conn.assigns.sync_scope
end
