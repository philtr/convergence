defmodule Convergence.Sync.Membership do
  @moduledoc false
  use Ecto.Schema

  @primary_key false
  schema "sync_memberships" do
    field :dataset_key, :binary_id, primary_key: true
    field :user_id, :binary_id, primary_key: true
    field :role, :string
  end
end
