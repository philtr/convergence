defmodule Convergence.Sync.Auth.User do
  @moduledoc false

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @timestamps_opts [type: :utc_datetime]
  schema "sync_users" do
    field :app_id, :string
    field :email, :string, redact: true
    timestamps()
  end
end
