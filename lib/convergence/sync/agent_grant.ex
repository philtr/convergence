defmodule Convergence.Sync.AgentGrant do
  @moduledoc false
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  schema "sync_agent_grants" do
    field :dataset_key, :binary_id
    field :issuer_id, :binary_id
    field :name, :string
    field :token_hash, :binary, redact: true
    field :allow_delete, :boolean, default: false
    field :expires_at, :utc_datetime
    field :last_used_at, :utc_datetime
    field :revoked_at, :utc_datetime
  end
end
