defmodule Convergence.Repo.Migrations.AddMinimumClientSchemaVersionToSyncSchemaManifests do
  use Ecto.Migration

  def change do
    alter table(:sync_schema_manifests) do
      add :minimum_client_schema_version, :bigint
    end

    create constraint(:sync_schema_manifests, :minimum_client_schema_version_valid,
             check: "minimum_client_schema_version BETWEEN 1 AND version"
           )
  end
end
