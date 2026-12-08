defmodule Convergence.Sync.Auth.RefreshToken do
  @moduledoc false

  use Ecto.Schema

  @primary_key {:digest, :binary, autogenerate: false}
  schema "sync_refresh_tokens" do
    field :session_id, :binary_id
    field :used_at, :utc_datetime
    field :expires_at, :utc_datetime
  end
end
