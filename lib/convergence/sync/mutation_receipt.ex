defmodule Convergence.Sync.MutationReceipt do
  @moduledoc false
  use Ecto.Schema

  @primary_key false
  schema "sync_mutation_receipts" do
    field :dataset_key, :binary_id, primary_key: true
    field :user_id, :binary_id, primary_key: true
    field :mutation_id, :binary_id, primary_key: true
    field :request_hash, :binary
    field :result, :map
  end
end
