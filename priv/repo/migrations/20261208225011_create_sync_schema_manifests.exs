defmodule Convergence.Repo.Migrations.CreateSyncSchemaManifests do
  use Ecto.Migration

  def change do
    create table(:sync_schema_manifests, primary_key: false) do
      add :dataset_key, references(:sync_datasets, column: :key, type: :binary_id),
        primary_key: true

      add :version, :bigint, null: false
      # Keep the JSON number format so publishing the same manifest can be retried.
      add :collections, :json, null: false
    end
  end
end
