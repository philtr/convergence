defmodule Convergence.Sync.Auth.EmailCode do
  @moduledoc false

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: false}
  schema "sync_email_codes" do
    field :app_id, :string
    field :device_id, :binary_id
    field :email, :string, redact: true
    field :digest, :binary, redact: true
    field :attempts, :integer, default: 0
    field :expires_at, :utc_datetime
  end
end
