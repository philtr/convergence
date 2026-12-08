defmodule Convergence.Repo.Migrations.CreateSyncAuth do
  use Ecto.Migration

  def change do
    create table(:sync_apps, primary_key: false) do
      add :id, :text, primary_key: true
      add :display_name, :text, null: false
      add :apple_app_id_prefix, :text
      add :bundle_id, :text
      timestamps(type: :utc_datetime)
    end

    create unique_index(:sync_apps, [:apple_app_id_prefix, :bundle_id])

    create table(:sync_users, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :app_id, references(:sync_apps, type: :text, on_delete: :delete_all), null: false
      add :email, :text, null: false
      timestamps(type: :utc_datetime)
    end

    create unique_index(:sync_users, [:app_id, :email])
    create unique_index(:sync_users, [:app_id, :id])

    create table(:sync_device_keys, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :app_id, references(:sync_apps, type: :text, on_delete: :delete_all), null: false
      add :key_id, :binary, null: false
      add :public_key, :binary, null: false
      add :mode, :text, null: false
      add :counter, :bigint, default: 0, null: false
      timestamps(type: :utc_datetime)
    end

    create unique_index(:sync_device_keys, [:app_id, :key_id])
    create unique_index(:sync_device_keys, [:app_id, :id])

    create table(:sync_auth_challenges, primary_key: false) do
      add :digest, :binary, primary_key: true
      add :app_id, references(:sync_apps, type: :text, on_delete: :delete_all), null: false
      add :expires_at, :utc_datetime, null: false
    end

    create index(:sync_auth_challenges, [:app_id])
    create index(:sync_auth_challenges, [:expires_at])

    create table(:sync_email_codes, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :app_id, references(:sync_apps, type: :text, on_delete: :delete_all), null: false

      add :device_id,
          references(:sync_device_keys,
            type: :uuid,
            with: [app_id: :app_id],
            on_delete: :delete_all
          )

      add :email, :text, null: false
      add :digest, :binary, null: false
      add :attempts, :integer, default: 0, null: false
      add :expires_at, :utc_datetime, null: false
    end

    create index(:sync_email_codes, [:app_id, :device_id])
    create index(:sync_email_codes, [:expires_at])

    create table(:sync_sessions, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :app_id, :text, null: false

      add :user_id,
          references(:sync_users,
            type: :uuid,
            with: [app_id: :app_id],
            on_delete: :delete_all
          ),
          null: false

      add :device_id,
          references(:sync_device_keys,
            type: :uuid,
            with: [app_id: :app_id],
            on_delete: :delete_all
          )

      add :access_digest, :binary, null: false
      add :access_expires_at, :utc_datetime, null: false
      add :expires_at, :utc_datetime, null: false
      add :revoked_at, :utc_datetime
    end

    create unique_index(:sync_sessions, [:access_digest])
    create index(:sync_sessions, [:app_id, :user_id])
    create index(:sync_sessions, [:app_id, :device_id])
    create index(:sync_sessions, [:expires_at])

    create table(:sync_refresh_tokens, primary_key: false) do
      add :digest, :binary, primary_key: true

      add :session_id, references(:sync_sessions, type: :uuid, on_delete: :delete_all),
        null: false

      add :used_at, :utc_datetime
      add :expires_at, :utc_datetime, null: false
    end

    create index(:sync_refresh_tokens, [:session_id])
    create index(:sync_refresh_tokens, [:expires_at])

    create table(:sync_auth_limits, primary_key: false) do
      add :digest, :binary, primary_key: true
      add :count, :integer, null: false
      add :expires_at, :bigint, null: false
    end

    create index(:sync_auth_limits, [:expires_at])
  end
end
