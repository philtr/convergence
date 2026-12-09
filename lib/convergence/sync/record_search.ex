defmodule Convergence.Sync.RecordSearch do
  @moduledoc false

  import Ecto.Query

  alias Convergence.Repo
  alias Convergence.Sync.{Datasets, Record}

  @keys ~w(query collection filters sort limit offset)
  @max_offset 2_147_483_647
  @document ~s|jsonb_to_tsvector('pg_catalog.simple'::regconfig, ?, '["string"]'::jsonb)|
  @terms "plainto_tsquery('pg_catalog.simple'::regconfig, ?)"
  @matches @document <> " @@ " <> @terms
  @rank "ts_rank(" <> @document <> ", " <> @terms <> ")"

  def search(dataset, args) when is_map(args) and not is_struct(args) do
    text = Map.get(args, "query", :omitted)
    collection = Map.get(args, "collection", :omitted)
    filters = Map.get(args, "filters", %{})
    limit = Map.get(args, "limit", 10)
    offset = Map.get(args, "offset", 0)

    with true <- Map.drop(args, @keys) == %{},
         true <- valid_query?(text),
         true <- collection == :omitted or Datasets.valid_collection_name?(collection),
         true <- valid_filters?(filters),
         {:ok, sort} <- parse_sort(Map.get(args, "sort", :omitted)),
         true <- is_integer(limit) and limit in 1..25,
         true <- is_integer(offset) and offset in 0..@max_offset do
      search_page(dataset.key, text, collection, filters, sort, limit, offset)
    else
      _ -> {:error, :invalid_request}
    end
  end

  def search(_dataset, _args), do: {:error, :invalid_request}

  defp search_page(dataset_key, text, collection, filters, sort, limit, offset) do
    query = from r in Record, where: r.dataset_key == ^dataset_key and not r.deleted

    records =
      query
      |> filter_collection(collection)
      |> filter_values(filters)
      |> match_text(text)
      |> sort_records(sort, text)
      |> order_by([r], desc: r.revision)
      |> limit(^(limit + 1))
      |> offset(^offset)
      |> Repo.all()

    {page, remaining} = Enum.split(records, limit)
    next_offset = if remaining != [] and offset + limit <= @max_offset, do: offset + limit

    {:ok, %{"records" => page, "has_more" => next_offset != nil, "next_offset" => next_offset}}
  end

  defp filter_collection(query, :omitted), do: query

  defp filter_collection(query, collection),
    do: where(query, [r], r.collection == ^collection)

  defp filter_values(query, filters) do
    Enum.reduce(filters, query, fn {field, value}, query ->
      encoded = Jason.encode!(value)

      where(
        query,
        [r],
        fragment("(? -> ?::text) = ?::text::jsonb", r.data, ^field, ^encoded)
      )
    end)
  end

  defp match_text(query, :omitted), do: query

  defp match_text(query, text),
    do: where(query, [r], fragment(@matches, r.data, ^text))

  defp sort_records(query, nil, :omitted), do: query

  defp sort_records(query, nil, text),
    do: order_by(query, [r], desc: fragment(@rank, r.data, ^text))

  defp sort_records(query, {field, direction}, _text) do
    order_by(query, [r], [
      {^direction,
       fragment(
         "CASE WHEN jsonb_typeof(? -> ?::text) IN ('string', 'number', 'boolean') THEN ? -> ?::text END",
         r.data,
         ^field,
         r.data,
         ^field
       )}
    ])
  end

  defp valid_query?(:omitted), do: true

  defp valid_query?(text) do
    clean_string?(text) and byte_size(text) in 1..500 and String.trim(text) != ""
  end

  defp valid_filters?(filters)
       when is_map(filters) and not is_struct(filters) and map_size(filters) <= 10 do
    Enum.all?(filters, fn {field, value} ->
      Datasets.valid_collection_name?(field) and valid_filter_value?(value)
    end) and match?({:ok, json} when byte_size(json) <= 32_768, Jason.encode(filters))
  end

  defp valid_filters?(_filters), do: false

  defp valid_filter_value?(value) when is_binary(value), do: clean_string?(value)
  defp valid_filter_value?(value), do: is_number(value) or is_boolean(value) or is_nil(value)

  defp parse_sort(:omitted), do: {:ok, nil}

  defp parse_sort(%{"field" => field} = sort) do
    direction = Map.get(sort, "direction", "asc")

    if Map.drop(sort, ~w(field direction)) == %{} and Datasets.valid_collection_name?(field) do
      case direction do
        "asc" -> {:ok, {field, :asc_nulls_last}}
        "desc" -> {:ok, {field, :desc_nulls_last}}
        _ -> :error
      end
    else
      :error
    end
  end

  defp parse_sort(_sort), do: :error

  defp clean_string?(value),
    do: is_binary(value) and String.valid?(value) and not String.contains?(value, <<0>>)
end
