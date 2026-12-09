defmodule Convergence.Sync.SchemaManifests do
  @moduledoc """
  Stores the current schema manifest published by a dataset owner.
  """

  import Ecto.Query

  alias Convergence.Repo
  alias Convergence.Sync.{AgentSchemaValidator, Dataset, Datasets, Record, SchemaManifest}

  @max_version 9_223_372_036_854_775_807
  @max_manifest_bytes 65_536
  @max_collections 50
  @max_metadata_bytes 2_048
  @max_json_depth 48
  @minimum_version_key "minimum_client_schema_version"

  def get(scope, dataset_id) do
    Datasets.with_owner(scope, dataset_id, :read, fn dataset ->
      {:ok, for_dataset(dataset)}
    end)
  end

  def publish(scope, dataset_id, params) do
    Datasets.with_owner(scope, dataset_id, :write, fn dataset ->
      current = Repo.get(SchemaManifest, dataset.key) || %SchemaManifest{dataset_key: dataset.key}

      with {:ok, manifest} <- validate_manifest(params, current.minimum_client_schema_version) do
        store_manifest(current, manifest)
      end
    end)
  end

  @doc false
  def for_dataset(%Dataset{key: dataset_key}) do
    case Repo.get(SchemaManifest, dataset_key) do
      nil -> nil
      manifest -> manifest_json(manifest)
    end
  end

  @doc false
  def require_client_version(%Dataset{key: dataset_key}, client_version) do
    client_version = client_version || 0

    upgrade =
      Repo.one(
        from m in SchemaManifest,
          where:
            m.dataset_key == ^dataset_key and m.minimum_client_schema_version > ^client_version,
          select: %{
            schema_version: m.version,
            minimum_client_schema_version: m.minimum_client_schema_version
          }
      )

    if upgrade, do: {:error, {:schema_upgrade_required, upgrade}}, else: :ok
  end

  @doc false
  def describe(%Dataset{} = dataset, collection) do
    case for_dataset(dataset) do
      manifest when is_nil(collection) ->
        {:ok, %{"manifest" => manifest}}

      %{"collections" => collections} = manifest when is_map_key(collections, collection) ->
        {:ok, %{"manifest" => %{manifest | "collections" => Map.take(collections, [collection])}}}

      _ ->
        {:error, :not_found}
    end
  end

  @doc false
  def validate_write(nil, _mutation, _record), do: :ok
  def validate_write(_manifest, %{deleted: true}, _record), do: :ok

  def validate_write(
        %{"collections" => collections},
        %{collection: collection} = mutation,
        record
      ) do
    case Map.fetch(collections, collection) do
      {:ok, %{"schema" => schema}} ->
        case AgentSchemaValidator.validate_write(schema, mutation.data, live_data(record)) do
          :ok ->
            :ok

          {:error, details} ->
            {:error, {:schema_validation_failed, Map.put(details, :collection, collection)}}
        end

      :error ->
        {:error, {:schema_validation_failed, %{path: "", code: "unknown_collection"}}}
    end
  end

  defp live_data(%Record{deleted: false, data: data}), do: data
  defp live_data(_record), do: nil

  defp store_manifest(current, %{"version" => version, "collections" => collections} = manifest) do
    minimum = Map.get(manifest, @minimum_version_key)
    current_minimum = current.minimum_client_schema_version

    cond do
      current.version == version and current.collections == collections and
          minimum == current_minimum ->
        {:ok, manifest_json(current)}

      current.version != nil and version <= current.version ->
        {:error, :schema_version_conflict}

      current_minimum != nil and minimum < current_minimum ->
        {:error, :schema_version_conflict}

      true ->
        saved =
          current
          |> Ecto.Changeset.change(
            version: version,
            minimum_client_schema_version: minimum,
            collections: collections
          )
          |> Repo.insert_or_update!()

        {:ok, manifest_json(saved)}
    end
  end

  defp manifest_json(%SchemaManifest{minimum_client_schema_version: nil} = manifest) do
    %{"version" => manifest.version, "collections" => manifest.collections}
  end

  defp manifest_json(manifest) do
    %{
      "version" => manifest.version,
      @minimum_version_key => manifest.minimum_client_schema_version,
      "collections" => manifest.collections
    }
  end

  defp validate_manifest(%{"version" => version, "collections" => collections} = manifest, floor) do
    with :ok <- validate_manifest_keys(manifest),
         :ok <- validate_version(version),
         :ok <- validate_minimum_version(manifest, version),
         :ok <- validate_collections_shape(collections),
         manifest =
           if(floor, do: Map.put_new(manifest, @minimum_version_key, floor), else: manifest),
         :ok <- validate_json(manifest),
         :ok <- validate_collections(collections) do
      {:ok, manifest}
    end
  end

  defp validate_manifest(_manifest, _floor), do: invalid("", "invalid_manifest")

  defp validate_manifest_keys(manifest) do
    if Map.drop(manifest, ["version", "collections", @minimum_version_key]) == %{},
      do: :ok,
      else: invalid("", "invalid_manifest")
  end

  defp validate_version(version) when is_integer(version) and version in 1..@max_version,
    do: :ok

  defp validate_version(_version), do: invalid("/version", "invalid_version")

  defp validate_minimum_version(manifest, version) do
    case Map.fetch(manifest, @minimum_version_key) do
      :error -> :ok
      {:ok, minimum} when is_integer(minimum) and minimum in 1..version//1 -> :ok
      _ -> invalid("/" <> @minimum_version_key, "invalid_version")
    end
  end

  defp validate_collections_shape(collections)
       when is_map(collections) and not is_struct(collections) do
    if map_size(collections) <= @max_collections,
      do: :ok,
      else: invalid("/collections", "too_many_collections")
  end

  defp validate_collections_shape(_collections),
    do: invalid("/collections", "invalid_collections")

  defp validate_collections(collections) do
    collections
    |> Enum.sort()
    |> Enum.reduce_while(:ok, fn {name, collection}, :ok ->
      case validate_collection(name, collection) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp validate_json(manifest) do
    with true <- json_value?(manifest, 0),
         {:ok, json} <- Jason.encode_to_iodata(manifest) do
      if IO.iodata_length(json) <= @max_manifest_bytes,
        do: :ok,
        else: invalid("", "manifest_too_large")
    else
      _ -> invalid("", "invalid_json")
    end
  end

  defp json_value?(_value, depth) when depth > @max_json_depth, do: false
  defp json_value?(value, _depth) when is_binary(value), do: json_string?(value)

  defp json_value?(value, depth) when is_list(value),
    do: Enum.all?(value, &json_value?(&1, depth + 1))

  defp json_value?(value, depth) when is_map(value) and not is_struct(value) do
    Enum.all?(value, fn {key, entry} ->
      json_string?(key) and json_value?(entry, depth + 1)
    end)
  end

  defp json_value?(value, _depth), do: is_number(value) or is_boolean(value) or is_nil(value)

  defp json_string?(value) do
    is_binary(value) and String.valid?(value) and not String.contains?(value, <<0>>)
  end

  defp validate_collection(name, collection) do
    if Datasets.valid_collection_name?(name) do
      path = "/collections/" <> (name |> String.replace("~", "~0") |> String.replace("/", "~1"))
      validate_collection_entry(collection, path)
    else
      invalid("/collections", "invalid_collection_name")
    end
  end

  defp validate_collection_entry(
         %{"description" => description, "schema" => schema} = entry,
         path
       ) do
    with :ok <- validate_entry_keys(entry, path),
         :ok <- validate_metadata(description, path <> "/description"),
         :ok <- validate_metadata(Map.get(entry, "relationship", ""), path <> "/relationship"),
         :ok <- prefix_path(AgentSchemaValidator.validate_schema(schema), path <> "/schema") do
      case Map.fetch(entry, "example") do
        :error ->
          :ok

        {:ok, data} ->
          prefix_path(AgentSchemaValidator.validate_data(schema, data), path <> "/example")
      end
    end
  end

  defp validate_collection_entry(_entry, path), do: invalid(path, "invalid_collection")

  defp validate_entry_keys(entry, path) do
    if Map.drop(entry, ~w(description schema relationship example)) == %{},
      do: :ok,
      else: invalid(path, "invalid_collection")
  end

  defp validate_metadata(text, _path)
       when is_binary(text) and byte_size(text) <= @max_metadata_bytes,
       do: :ok

  defp validate_metadata(_text, path), do: invalid(path, "invalid_metadata")

  defp prefix_path(:ok, _prefix), do: :ok
  defp prefix_path({:error, details}, prefix), do: invalid(prefix <> details.path, details.code)

  defp invalid(path, code), do: {:error, {:invalid_manifest, %{path: path, code: code}}}
end
