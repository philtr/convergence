defmodule ConvergenceWeb.SyncSchemaController do
  use ConvergenceWeb, :controller

  alias Convergence.Sync.SchemaManifests
  alias ConvergenceWeb.SyncRequest

  def show(conn, %{"dataset_id" => id}) do
    reply(conn, SchemaManifests.get(conn.assigns.sync_scope, id))
  end

  def publish(conn, %{"dataset_id" => id}) do
    reply(conn, SchemaManifests.publish(conn.assigns.sync_scope, id, conn.body_params))
  end

  defp reply(conn, {:ok, manifest}), do: json(conn, %{manifest: manifest})

  defp reply(conn, {:error, {:invalid_manifest, details}}) do
    conn |> put_status(422) |> json(%{error: "invalid_manifest", details: details})
  end

  defp reply(conn, {:error, reason}), do: SyncRequest.error(conn, reason)
end
