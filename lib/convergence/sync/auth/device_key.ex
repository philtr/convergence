defmodule Convergence.Sync.Auth.DeviceKey do
  @moduledoc false

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @timestamps_opts [type: :utc_datetime]
  schema "sync_device_keys" do
    field :app_id, :string
    field :key_id, :binary
    field :public_key, :binary
    field :mode, Ecto.Enum, values: [:development, :production]
    field :counter, :integer, default: 0
    timestamps()
  end
end
