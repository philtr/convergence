defmodule Convergence.Sync.Invitation do
  @moduledoc false
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  schema "sync_invitations" do
    field :dataset_key, :binary_id
    field :email, :string
    field :role, :string
    field :expires_at, :utc_datetime
    field :accepted_at, :utc_datetime
    field :revoked_at, :utc_datetime
  end
end
