defmodule Convergence.Repo.Migrations.CreateSyncDatasets do
  use Ecto.Migration

  def change do
    create table(:sync_datasets, primary_key: false) do
      add :key, :binary_id, primary_key: true
      add :app_id, references(:sync_apps, type: :text), null: false
      add :id, :binary_id, null: false

      add :private_owner_id, references(:sync_users, type: :binary_id, with: [app_id: :app_id])
      add :creator_id, references(:sync_users, type: :binary_id, with: [app_id: :app_id])
      add :creation_hash, :binary
      add :root_collection, :text
      add :root_record_id, :binary_id
      add :cursor, :bigint, null: false, default: 0
      add :archived_at, :utc_datetime
    end

    create unique_index(:sync_datasets, [:app_id, :id])
    create unique_index(:sync_datasets, [:app_id, :private_owner_id])

    create table(:sync_records, primary_key: false) do
      add :dataset_key, references(:sync_datasets, column: :key, type: :binary_id),
        primary_key: true

      add :collection, :text, primary_key: true
      add :record_id, :binary_id, primary_key: true
      add :revision, :bigint, null: false
      add :deleted, :boolean, null: false, default: false
      add :data, :map
    end

    create unique_index(:sync_records, [:dataset_key, :revision])

    create table(:sync_mutation_receipts, primary_key: false) do
      add :dataset_key, references(:sync_datasets, column: :key, type: :binary_id),
        primary_key: true

      add :user_id, references(:sync_users, type: :binary_id), primary_key: true
      add :mutation_id, :binary_id, primary_key: true
      add :request_hash, :binary, null: false
      add :result, :map, null: false
    end

    create table(:sync_memberships, primary_key: false) do
      add :dataset_key, references(:sync_datasets, column: :key, type: :binary_id),
        primary_key: true

      add :user_id, references(:sync_users, type: :binary_id), primary_key: true
      add :role, :text, null: false
    end

    create index(:sync_memberships, [:user_id])

    create table(:sync_invitations, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :dataset_key, references(:sync_datasets, column: :key, type: :binary_id), null: false
      add :email, :text, null: false
      add :role, :text, null: false
      add :expires_at, :utc_datetime, null: false
      add :accepted_at, :utc_datetime
      add :revoked_at, :utc_datetime
    end

    create index(:sync_invitations, [:email])
    create index(:sync_invitations, [:dataset_key])
  end
end
