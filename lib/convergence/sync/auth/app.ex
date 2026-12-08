defmodule Convergence.Sync.Auth.App do
  @moduledoc false

  use Ecto.Schema

  import Ecto.Changeset

  @primary_key {:id, :string, autogenerate: false}
  @timestamps_opts [type: :utc_datetime]
  schema "sync_apps" do
    field :display_name, :string
    field :apple_app_id_prefix, :string
    field :bundle_id, :string
    timestamps()
  end

  def changeset(app, attrs, require_identity?) do
    changeset =
      app
      |> cast(attrs, [:id, :display_name, :apple_app_id_prefix, :bundle_id])
      |> validate_required([:id, :display_name])
      |> validate_format(:id, ~r/\A[a-z0-9][a-z0-9_-]{0,63}\z/)
      |> validate_length(:display_name, max: 120, count: :bytes)
      |> validate_format(:display_name, ~r/\A[^\x00-\x1F\x7F]+\z/)
      |> unique_constraint(:id, name: :sync_apps_pkey)

    if require_identity? or not is_nil(get_field(changeset, :apple_app_id_prefix)) or
         not is_nil(get_field(changeset, :bundle_id)) do
      validate_identity(changeset)
    else
      changeset
    end
  end

  def identity_changeset(app, prefix, bundle_id) do
    app
    |> cast(%{apple_app_id_prefix: prefix, bundle_id: bundle_id}, [
      :apple_app_id_prefix,
      :bundle_id
    ])
    |> validate_identity()
  end

  defp validate_identity(changeset) do
    changeset
    |> validate_required([:apple_app_id_prefix, :bundle_id])
    |> validate_length(:bundle_id, max: 255, count: :bytes)
    |> validate_format(:bundle_id, ~r/\A[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\z/)
    |> validate_format(:apple_app_id_prefix, ~r/\A[A-Z0-9]{10}\z/)
    |> unique_constraint([:apple_app_id_prefix, :bundle_id])
  end
end
