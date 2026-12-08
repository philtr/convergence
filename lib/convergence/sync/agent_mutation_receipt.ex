defmodule Convergence.Sync.AgentMutationReceipt do
  @moduledoc false
  use Ecto.Schema

  @primary_key false
  schema "sync_agent_mutation_receipts" do
    field :grant_id, :binary_id, primary_key: true
    field :mutation_id, :binary_id, primary_key: true
    field :request_hash, :binary
    field :result, :map, redact: true
    field :applied_at, :utc_datetime
    field :operation, :string
    field :collection, :string
    field :record_id, :binary_id
    field :revision, :integer
  end
end
