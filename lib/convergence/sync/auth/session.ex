defmodule Convergence.Sync.Auth.Session do
  @moduledoc false

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  schema "sync_sessions" do
    field :app_id, :string
    field :user_id, :binary_id
    field :device_id, :binary_id
    field :access_digest, :binary, redact: true
    field :access_expires_at, :utc_datetime
    field :expires_at, :utc_datetime
    field :revoked_at, :utc_datetime
  end
end
