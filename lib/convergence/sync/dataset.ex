defmodule Convergence.Sync.Dataset do
  @moduledoc false
  use Ecto.Schema

  @primary_key {:key, :binary_id, autogenerate: true}
  schema "sync_datasets" do
    field :app_id, :string
    field :id, :binary_id
    field :private_owner_id, :binary_id
    field :creator_id, :binary_id
    field :creation_hash, :binary
    field :root_collection, :string
    field :root_record_id, :binary_id
    field :cursor, :integer, default: 0
    field :archived_at, :utc_datetime
  end
end
