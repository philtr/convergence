defmodule Convergence.Sync.AgentSchemaValidator do
  @moduledoc false

  @max_depth 12
  @types ~w(object array string integer number boolean null)
  @optional_sizes ~w(minLength maxLength minItems maxItems)
  @numeric_limits ~w(minimum maximum)
  @annotations ~w(description title)
  @constraints @optional_sizes ++
                 @numeric_limits ++ ~w(type properties required items enum additionalProperties)

  defguardp object?(value) when is_map(value) and not is_struct(value)
  defguardp json_integer?(value) when is_number(value) and trunc(value) == value

  def validate_schema(%{"type" => type} = schema)
      when object?(schema) and type in ["object", ["object"]] do
    validate_node(schema, "", 0, false)
  end

  def validate_schema(schema) when object?(schema), do: violation("/type", "invalid_schema")
  def validate_schema(_schema), do: violation("", "invalid_schema")

  def validate_data(schema, data) do
    with :ok <- validate_schema(schema) do
      validate_instance(schema, data, "")
    end
  end

  def validate_write(schema, data, previous_data) do
    with :ok <- validate_data(schema, data) do
      schema
      |> Map.get("properties", %{})
      |> Enum.sort()
      |> check_all(fn
        {name, %{"readOnly" => true}} ->
          if Map.fetch(data, name) == Map.fetch(previous_data || %{}, name) do
            :ok
          else
            violation(pointer("", name), "readOnly")
          end

        _property ->
          :ok
      end)
    end
  end

  defp validate_node(_schema, path, depth, _direct_property?) when depth > @max_depth,
    do: violation(path, "schema_too_deep")

  defp validate_node(schema, path, depth, direct_property?) when object?(schema) do
    schema
    |> Enum.sort()
    |> check_all(fn {keyword, value} ->
      if json_string?(keyword) do
        validate_keyword(keyword, value, pointer(path, keyword), depth, direct_property?)
      else
        violation(path, "invalid_schema")
      end
    end)
  end

  defp validate_node(_schema, path, _depth, _direct_property?),
    do: violation(path, "invalid_schema")

  defp validate_keyword("type", type, _path, _depth, _direct_property?) when type in @types,
    do: :ok

  defp validate_keyword("type", [_ | _] = types, path, _depth, _direct_property?) do
    schema_check(Enum.all?(types, &(&1 in @types)) and Enum.uniq(types) == types, path)
  end

  defp validate_keyword("properties", properties, path, depth, _direct_property?)
       when object?(properties) do
    properties
    |> Enum.sort()
    |> check_all(fn {name, schema} ->
      if json_string?(name) do
        validate_node(schema, pointer(path, name), depth + 1, depth == 0)
      else
        violation(path, "invalid_schema")
      end
    end)
  end

  defp validate_keyword("required", names, path, _depth, _direct_property?) when is_list(names) do
    schema_check(Enum.all?(names, &json_string?/1) and Enum.uniq(names) == names, path)
  end

  defp validate_keyword("items", items, path, depth, _direct_property?) when object?(items),
    do: validate_node(items, path, depth + 1, false)

  defp validate_keyword("enum", [_ | _] = values, path, _depth, _direct_property?),
    do: schema_check(Enum.all?(values, &json_value?(&1, 0)), path)

  defp validate_keyword(keyword, value, _path, _depth, _direct_property?)
       when keyword in @optional_sizes and json_integer?(value) and value >= 0,
       do: :ok

  defp validate_keyword(keyword, value, _path, _depth, _direct_property?)
       when keyword in @numeric_limits and is_number(value),
       do: :ok

  defp validate_keyword(keyword, value, path, _depth, _direct_property?)
       when keyword in @annotations,
       do: schema_check(json_string?(value), path)

  defp validate_keyword("additionalProperties", value, _path, _depth, _direct_property?)
       when is_boolean(value),
       do: :ok

  defp validate_keyword("readOnly", _value, path, _depth, false),
    do: violation(path, "unsupported_keyword")

  defp validate_keyword("readOnly", value, path, _depth, true),
    do: schema_check(is_boolean(value), path)

  defp validate_keyword(keyword, _value, path, _depth, _direct_property?)
       when keyword in @constraints,
       do: violation(path, "invalid_schema")

  defp validate_keyword(_keyword, _value, path, _depth, _direct_property?),
    do: violation(path, "unsupported_keyword")

  defp schema_check(true, _path), do: :ok
  defp schema_check(false, path), do: violation(path, "invalid_schema")

  defp json_string?(value), do: is_binary(value) and String.valid?(value)

  defp json_value?(_value, depth) when depth > @max_depth, do: false

  defp json_value?(value, depth) when object?(value) do
    Enum.all?(value, fn {name, child} -> json_string?(name) and json_value?(child, depth + 1) end)
  end

  defp json_value?(value, depth) when is_list(value),
    do: Enum.all?(value, &json_value?(&1, depth + 1))

  defp json_value?(value, _depth),
    do: is_number(value) or is_boolean(value) or is_nil(value) or json_string?(value)

  defp validate_instance(schema, value, path) do
    with :ok <- validate_type(schema, value, path),
         :ok <- validate_constraints(schema, value, path) do
      validate_enum(schema, value, path)
    end
  end

  defp validate_type(%{"type" => type}, value, path) do
    if Enum.any?(List.wrap(type), &matches_type?(&1, value)) do
      :ok
    else
      violation(path, "type")
    end
  end

  defp validate_type(_schema, _value, _path), do: :ok

  defp matches_type?("object", value), do: object?(value)
  defp matches_type?("array", value), do: is_list(value)
  defp matches_type?("string", value), do: json_string?(value)
  defp matches_type?("integer", value), do: json_integer?(value)
  defp matches_type?("number", value), do: is_number(value)
  defp matches_type?("boolean", value), do: is_boolean(value)
  defp matches_type?("null", value), do: is_nil(value)

  defp validate_constraints(schema, value, path) when object?(value) do
    properties = Map.get(schema, "properties", %{})

    with :ok <- validate_required(Map.get(schema, "required", []), value, path),
         :ok <- validate_properties(properties, value, path) do
      validate_additional_properties(schema, properties, value, path)
    end
  end

  defp validate_constraints(schema, value, path) when is_list(value) do
    with :ok <- validate_bounds(schema, "minItems", "maxItems", length(value), path) do
      validate_items(schema, value, path)
    end
  end

  defp validate_constraints(schema, value, path)
       when is_binary(value) and
              (is_map_key(schema, "minLength") or is_map_key(schema, "maxLength")) do
    # A user-visible character may have more than one Unicode code point.
    size = value |> String.codepoints() |> length()
    validate_bounds(schema, "minLength", "maxLength", size, path)
  end

  defp validate_constraints(schema, value, path) when is_number(value),
    do: validate_bounds(schema, "minimum", "maximum", value, path)

  defp validate_constraints(_schema, _value, _path), do: :ok

  defp validate_bounds(schema, minimum, maximum, value, path) do
    case schema do
      %{^minimum => bound} when value < bound -> violation(path, minimum)
      %{^maximum => bound} when value > bound -> violation(path, maximum)
      _schema -> :ok
    end
  end

  defp validate_required(names, data, path) do
    check_all(names, fn name ->
      if Map.has_key?(data, name), do: :ok, else: violation(pointer(path, name), "required")
    end)
  end

  defp validate_properties(properties, data, path) do
    properties
    |> Enum.sort()
    |> check_all(fn {name, schema} ->
      case Map.fetch(data, name) do
        {:ok, value} -> validate_instance(schema, value, pointer(path, name))
        :error -> :ok
      end
    end)
  end

  defp validate_additional_properties(%{"additionalProperties" => false}, properties, data, path) do
    if Enum.any?(data, fn {name, _value} -> not Map.has_key?(properties, name) end) do
      violation(path, "additionalProperties")
    else
      :ok
    end
  end

  defp validate_additional_properties(_schema, _properties, _data, _path), do: :ok

  defp validate_items(%{"items" => schema}, items, path) do
    items
    |> Stream.with_index()
    |> check_all(fn {value, index} ->
      validate_instance(schema, value, pointer(path, Integer.to_string(index)))
    end)
  end

  defp validate_items(_schema, _items, _path), do: :ok

  defp validate_enum(%{"enum" => values}, value, path) do
    if Enum.any?(values, &(&1 == value)), do: :ok, else: violation(path, "enum")
  end

  defp validate_enum(_schema, _value, _path), do: :ok

  defp check_all(values, check) do
    Enum.reduce_while(values, :ok, fn value, :ok ->
      case check.(value) do
        :ok -> {:cont, :ok}
        {:error, _details} = error -> {:halt, error}
      end
    end)
  end

  defp pointer(path, token) do
    escaped = token |> String.replace("~", "~0") |> String.replace("/", "~1")
    path <> "/" <> escaped
  end

  defp violation(path, code), do: {:error, %{path: path, code: code}}
end
