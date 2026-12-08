defmodule Convergence.Repo.Migrations.CreateSyncAgentGrants do
  use Ecto.Migration

  def change do
    create table(:sync_agent_grants, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :dataset_key, references(:sync_datasets, column: :key, type: :binary_id), null: false
      add :issuer_id, references(:sync_users, type: :binary_id), null: false
      add :name, :text, null: false
      add :token_hash, :binary, null: false
      add :allow_delete, :boolean, default: false, null: false
      add :expires_at, :utc_datetime, null: false
      add :last_used_at, :utc_datetime
      add :revoked_at, :utc_datetime
    end

    create unique_index(:sync_agent_grants, [:token_hash])
    create index(:sync_agent_grants, [:dataset_key, :issuer_id])

    create table(:sync_agent_mutation_receipts, primary_key: false) do
      add :grant_id, references(:sync_agent_grants, type: :binary_id), primary_key: true
      add :mutation_id, :binary_id, primary_key: true
      add :request_hash, :binary, null: false
      add :result, :map, null: false
      add :applied_at, :utc_datetime
      add :operation, :text
      add :collection, :text
      add :record_id, :binary_id
      add :revision, :bigint
    end

    create index(:sync_agent_mutation_receipts, [:grant_id, :revision],
             where: "revision IS NOT NULL"
           )
  end
end
