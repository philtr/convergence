defmodule Convergence.Sync.Auth.Challenge do
  @moduledoc false

  use Ecto.Schema

  @primary_key {:digest, :binary, autogenerate: false}
  schema "sync_auth_challenges" do
    field :app_id, :string
    field :expires_at, :utc_datetime
  end
end
