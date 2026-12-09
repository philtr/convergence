defmodule Convergence.Sync.SchemaManifest do
  @moduledoc false
  use Ecto.Schema

  @primary_key {:dataset_key, :binary_id, autogenerate: false}
  schema "sync_schema_manifests" do
    field :version, :integer
    field :minimum_client_schema_version, :integer
    field :collections, :map
  end
end
