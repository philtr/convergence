defmodule Convergence.Release do
  @moduledoc false

  alias Convergence.Repo
  alias Convergence.Sync.Auth

  def migrate do
    with_sync_repo(fn repo -> Ecto.Migrator.run(repo, :up, all: true) end)
  end

  def register_app(id, display_name, apple_app_id_prefix \\ nil, bundle_id \\ nil) do
    with_sync_repo(fn _repo ->
      case Auth.register_app(%{
             "id" => id,
             "display_name" => display_name,
             "apple_app_id_prefix" => apple_app_id_prefix,
             "bundle_id" => bundle_id
           }) do
        {:ok, _app} -> :ok
        {:error, reason} -> raise "Sync app registration failed (#{reason})"
      end
    end)
  end

  def configure_apple_identity(id, apple_app_id_prefix, bundle_id) do
    with_sync_repo(fn _repo ->
      case Auth.configure_apple_identity(id, apple_app_id_prefix, bundle_id) do
        {:ok, _app} -> :ok
        {:error, reason} -> raise "Sync app identity setup failed (#{reason})"
      end
    end)
  end

  defp with_sync_repo(fun) do
    Application.load(:convergence)

    unless Application.fetch_env!(:convergence, :sync_enabled) do
      raise "Configure DATABASE_URL before running sync release commands"
    end

    {:ok, result, _apps} = Ecto.Migrator.with_repo(Repo, fun)
    result
  end
end
