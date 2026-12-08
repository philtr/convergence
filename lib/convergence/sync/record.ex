defmodule Convergence.Sync.Record do
  @moduledoc false
  use Ecto.Schema

  @primary_key false
  schema "sync_records" do
    field :dataset_key, :binary_id, primary_key: true
    field :collection, :string, primary_key: true
    field :record_id, :binary_id, primary_key: true
    field :revision, :integer
    field :deleted, :boolean, default: false
    field :data, :map
  end
end
