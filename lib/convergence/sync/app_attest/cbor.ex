defmodule Convergence.Sync.AppAttest.CBOR do
  @moduledoc false

  @max_bytes 32_768
  @max_depth 8
  @max_items 32

  def decode(binary) do
    with {:ok, item, <<>>} <- decode_prefix(binary) do
      {:ok, item}
    else
      _ -> :error
    end
  end

  def decode_prefix(binary) when is_binary(binary) and byte_size(binary) <= @max_bytes,
    do: item(binary, 0)

  def decode_prefix(_), do: :error

  defp item(<<type::3, info::5, rest::binary>>, depth) when depth <= @max_depth do
    with {:ok, size, rest} <- argument(info, rest) do
      value(type, size, rest, depth)
    end
  end

  defp item(_, _), do: :error

  defp argument(info, rest) when info < 24, do: {:ok, info, rest}
  defp argument(24, <<value, rest::binary>>) when value >= 24, do: {:ok, value, rest}
  defp argument(25, <<value::16, rest::binary>>) when value > 255, do: {:ok, value, rest}
  defp argument(26, <<value::32, rest::binary>>) when value > 65_535, do: {:ok, value, rest}

  defp argument(_, _), do: :error

  defp value(0, value, rest, _depth), do: {:ok, value, rest}
  defp value(1, value, rest, _depth), do: {:ok, -1 - value, rest}

  defp value(2, size, input, _depth) when size <= byte_size(input) do
    <<bytes::binary-size(^size), rest::binary>> = input
    {:ok, {:bytes, bytes}, rest}
  end

  defp value(3, size, input, _depth) when size <= byte_size(input) do
    <<text::binary-size(^size), rest::binary>> = input
    if String.valid?(text), do: {:ok, text, rest}, else: :error
  end

  defp value(4, size, rest, depth) when size <= @max_items,
    do: array(size, rest, depth + 1, [])

  defp value(5, size, rest, depth) when size <= @max_items,
    do: map(size, rest, depth + 1, nil, %{})

  defp value(7, 20, rest, _depth), do: {:ok, false, rest}
  defp value(7, 21, rest, _depth), do: {:ok, true, rest}
  defp value(7, 22, rest, _depth), do: {:ok, nil, rest}
  defp value(_, _, _, _), do: :error

  defp array(0, rest, _depth, items), do: {:ok, Enum.reverse(items), rest}

  defp array(count, input, depth, items) do
    with {:ok, item, rest} <- item(input, depth) do
      array(count - 1, rest, depth, [item | items])
    end
  end

  defp map(0, rest, _depth, _previous_key, items), do: {:ok, items, rest}

  defp map(count, input, depth, previous_key, items) do
    with {:ok, key, rest} when is_binary(key) or is_integer(key) <- item(input, depth),
         encoded_key = binary_part(input, 0, byte_size(input) - byte_size(rest)),
         true <- is_nil(previous_key) or previous_key < encoded_key,
         {:ok, value, rest} <- item(rest, depth) do
      map(count - 1, rest, depth, encoded_key, Map.put(items, key, value))
    else
      _ -> :error
    end
  end
end
