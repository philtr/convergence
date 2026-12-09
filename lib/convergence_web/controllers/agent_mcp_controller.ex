defmodule ConvergenceWeb.AgentMcpController do
  use ConvergenceWeb, :controller

  alias Convergence.Sync.{AgentGrants, Auth}
  alias ConvergenceWeb.AgentMcpTools
  alias Plug.Conn.Utils

  @current "2026-07-28"
  @legacy ~w(2025-11-25 2025-06-18)
  @versions [@current | @legacy]
  @version_key "io.modelcontextprotocol/protocolVersion"
  @capabilities_key "io.modelcontextprotocol/clientCapabilities"
  @server_info_key "io.modelcontextprotocol/serverInfo"
  @max_body_bytes 1_048_576

  def post(conn, _params) do
    with {:ok, grant} <- authenticate(conn),
         :ok <- require_json(conn),
         :ok <- accept_json(conn) do
      read_message(conn, grant)
    else
      {:error, reason} -> http_error(conn, reason)
    end
  end

  def unsupported(conn, _params) do
    with {:ok, _grant} <- authenticate(conn) do
      conn |> put_resp_header("allow", "POST") |> send_resp(405, "")
    else
      {:error, reason} -> http_error(conn, reason)
    end
  end

  defp authenticate(conn) do
    case get_req_header(conn, "origin") do
      [] -> authenticate_bearer(conn)
      _ -> {:error, :forbidden}
    end
  end

  defp authenticate_bearer(conn) do
    with [header] <- get_req_header(conn, "authorization"),
         [scheme, token] when byte_size(scheme) == 6 and byte_size(token) in 1..128 <-
           String.split(header, " ", parts: 2),
         "bearer" <- String.downcase(scheme) do
      AgentGrants.authenticate(token)
    else
      _ -> {:error, :unauthorized}
    end
  end

  defp require_json(conn) do
    with [content_type] <- get_req_header(conn, "content-type"),
         {:ok, "application", "json", _} <- Utils.content_type(content_type) do
      :ok
    else
      _ -> {:error, :unsupported_media_type}
    end
  end

  defp accept_json(conn) do
    case get_req_header(conn, "accept") do
      [] ->
        :ok

      values ->
        match =
          values
          |> Enum.flat_map(&Utils.list/1)
          |> Enum.map(&Utils.media_type/1)
          |> Enum.flat_map(fn
            {:ok, "application", "json", params} -> [{2, quality(params)}]
            {:ok, "application", "*", params} -> [{1, quality(params)}]
            {:ok, "*", "*", params} -> [{0, quality(params)}]
            _ -> []
          end)
          |> Enum.max(fn -> {0, 0} end)

        case match do
          {_specificity, q} when q > 0 -> :ok
          _ -> {:error, :not_acceptable}
        end
    end
  end

  defp quality(params) do
    case Float.parse(Map.get(params, "q", "1")) do
      {q, ""} when q >= 0 and q <= 1 -> q
      _ -> 0
    end
  end

  defp read_message(conn, grant) do
    case read_body(conn, length: @max_body_bytes) do
      {:ok, body, conn} when byte_size(body) <= @max_body_bytes ->
        case Jason.decode(body) do
          {:ok, message} -> handle_message(conn, grant, message)
          {:error, _} -> rpc_error(conn, nil, 400, -32700, "Parse error")
        end

      {status, _body, conn} when status in [:ok, :more] ->
        http_error(conn, :payload_too_large)

      {:error, _} ->
        rpc_error(conn, nil, 400, -32700, "Could not read the request body")
    end
  end

  defp handle_message(
         conn,
         grant,
         %{"jsonrpc" => "2.0", "id" => id, "method" => method} = message
       )
       when (is_integer(id) or is_binary(id)) and is_binary(method) and method != "" and
              not is_map_key(message, "result") and not is_map_key(message, "error") do
    params = Map.get(message, "params", %{})

    if is_map(params) do
      with_version(conn, id, method, params, fn version ->
        dispatch(conn, grant, version, id, method, params)
      end)
    else
      rpc_error(conn, id, 400, -32602, "Invalid params")
    end
  end

  defp handle_message(conn, _grant, %{"jsonrpc" => "2.0", "method" => method} = message)
       when is_binary(method) and method != "" and not is_map_key(message, "id") and
              not is_map_key(message, "result") and not is_map_key(message, "error") do
    params = Map.get(message, "params", %{})

    if is_map(params) do
      with_version(conn, nil, method, params, fn
        :legacy -> send_resp(conn, 202, "")
        :current -> send_resp(conn, 400, "")
      end)
    else
      rpc_error(conn, nil, 400, -32600, "Invalid Request")
    end
  end

  defp handle_message(conn, _grant, %{"jsonrpc" => "2.0", "id" => id} = message)
       when (is_integer(id) or is_binary(id)) and not is_map_key(message, "method") do
    case message do
      %{"result" => result} when is_map(result) and not is_map_key(message, "error") ->
        acknowledge_legacy_response(conn)

      %{"error" => %{"code" => code, "message" => reason}}
      when is_integer(code) and is_binary(reason) and not is_map_key(message, "result") ->
        acknowledge_legacy_response(conn)

      _ ->
        rpc_error(conn, nil, 400, -32600, "Invalid Request")
    end
  end

  defp handle_message(conn, _grant, _message),
    do: rpc_error(conn, nil, 400, -32600, "Invalid Request")

  defp acknowledge_legacy_response(conn) do
    with_version(conn, nil, nil, %{}, fn
      :legacy -> send_resp(conn, 202, "")
      :current -> send_resp(conn, 400, "")
    end)
  end

  defp with_version(conn, id, method, params, handle) do
    meta =
      case params["_meta"] do
        meta when is_map(meta) -> meta
        _ -> %{}
      end

    case {get_req_header(conn, "mcp-protocol-version"), meta[@version_key]} do
      {[], nil} ->
        handle.(:legacy)

      {[version], nil} when version in @legacy ->
        handle.(:legacy)

      {[@current], @current} ->
        with :ok <- validate_headers(conn, method, params),
             true <- is_map(meta[@capabilities_key]) do
          handle.(:current)
        else
          {:error, :header_mismatch} -> header_mismatch(conn, id)
          false -> rpc_error(conn, id, 400, -32602, "Invalid client capabilities")
        end

      {[version], expected}
      when version != @current and (is_nil(expected) or expected == version) ->
        rpc_error(conn, id, 400, -32022, "Unsupported protocol version", %{
          supported: @versions,
          requested: version
        })

      _ ->
        header_mismatch(conn, id)
    end
  end

  defp validate_headers(conn, method, params) do
    with [^method] <- get_req_header(conn, "mcp-method"),
         true <- name_matches?(conn, method, params) do
      :ok
    else
      _ -> {:error, :header_mismatch}
    end
  end

  defp name_matches?(conn, method, params)
       when method in ~w(tools/call prompts/get resources/read) do
    field = if method == "resources/read", do: "uri", else: "name"

    case get_req_header(conn, "mcp-name") do
      [value] -> decode_name(value) == {:ok, params[field]}
      _ -> false
    end
  end

  defp name_matches?(_conn, _method, _params), do: true

  defp decode_name("=?base64?" <> rest = value) do
    if String.ends_with?(rest, "?=") do
      rest |> binary_part(0, byte_size(rest) - 2) |> Base.decode64()
    else
      {:ok, value}
    end
  end

  defp decode_name(value), do: {:ok, value}

  defp dispatch(conn, _grant, :legacy, id, "initialize", %{
         "protocolVersion" => version,
         "capabilities" => capabilities,
         "clientInfo" => %{"name" => name, "version" => client_version}
       })
       when is_binary(version) and is_map(capabilities) and is_binary(name) and
              is_binary(client_version) do
    protocol_version = if version in @legacy, do: version, else: hd(@legacy)

    result(conn, :legacy, id, %{
      protocolVersion: protocol_version,
      capabilities: capabilities(),
      serverInfo: server_info()
    })
  end

  defp dispatch(conn, _grant, :legacy, id, "initialize", _params),
    do: rpc_error(conn, id, 400, -32602, "Invalid initialization params")

  defp dispatch(conn, _grant, :current, id, "server/discover", _params),
    do: result(conn, :current, id, %{supportedVersions: @versions, capabilities: capabilities()})

  defp dispatch(conn, _grant, version, id, "ping", _params), do: result(conn, version, id, %{})

  defp dispatch(conn, grant, version, id, "tools/list", params) do
    if Map.has_key?(params, "cursor") do
      rpc_error(conn, id, 400, -32602, "Invalid tools cursor")
    else
      result(conn, version, id, %{tools: AgentMcpTools.definitions(grant)})
    end
  end

  defp dispatch(conn, grant, version, id, "tools/call", %{"name" => name} = params)
       when is_binary(name) do
    case Map.get(params, "arguments", %{}) do
      args when is_map(args) -> call_tool(conn, grant, version, id, name, args)
      _ -> rpc_error(conn, id, 400, -32602, "Invalid tool call params")
    end
  end

  defp dispatch(conn, _grant, _version, id, "tools/call", _params),
    do: rpc_error(conn, id, 400, -32602, "Invalid tool call params")

  defp dispatch(conn, _grant, version, id, _method, _params) do
    status = if version == :current, do: 404, else: 200
    rpc_error(conn, id, status, -32601, "Method not found")
  end

  defp call_tool(conn, grant, version, id, name, args) do
    outcome =
      with :ok <- Auth.rate_limit_agent("mcp", grant.id) do
        AgentMcpTools.call(grant, name, args)
      end

    case outcome do
      {:ok, %{"results" => [%{"status" => "conflict"}]} = data} ->
        message =
          "The record changed. Review the current record and use a new mutation ID to retry."

        result(conn, version, id, tool_result(Map.put(data, "message", message), true))

      {:ok, data} ->
        result(conn, version, id, tool_result(data, false))

      {:error, :unknown_tool} ->
        rpc_error(conn, id, 200, -32602, "Unknown tool")

      {:error, :unauthorized} ->
        http_error(conn, :unauthorized)

      {:error, {:schema_validation_failed, details}} ->
        data = %{
          error: "schema_validation_failed",
          message: "Use describe_schema to check the collection's requirements.",
          details: details
        }

        result(conn, version, id, tool_result(data, true))

      {:error, reason} ->
        data = %{error: reason, message: tool_error_message(reason)}
        result(conn, version, id, tool_result(data, true))
    end
  end

  defp tool_error_message(:invalid_request), do: "Check the tool's arguments and try again."

  defp tool_error_message(:not_found),
    do: "The record or collection was not found in this dataset."

  defp tool_error_message(:forbidden), do: "This grant does not allow that operation."
  defp tool_error_message(:rate_limited), do: "Too many requests. Wait and try again."

  defp tool_error_message(:idempotency_conflict),
    do: "This mutation ID was used with different arguments. Use a new ID for a new change."

  defp tool_result(data, error?) do
    %{
      content: [%{type: "text", text: Jason.encode!(data)}],
      structuredContent: data,
      isError: error?
    }
  end

  defp capabilities, do: %{tools: %{}}

  defp server_info do
    %{name: "convergence", version: to_string(Application.spec(:convergence, :vsn))}
  end

  defp result(conn, :legacy, id, result),
    do: json(conn, %{jsonrpc: "2.0", id: id, result: result})

  defp result(conn, :current, id, result) do
    result =
      Map.merge(result, %{resultType: "complete", _meta: %{@server_info_key => server_info()}})

    json(conn, %{jsonrpc: "2.0", id: id, result: result})
  end

  defp header_mismatch(conn, id),
    do: rpc_error(conn, id, 400, -32020, "MCP request headers do not match the body")

  defp rpc_error(conn, id, status, code, message, data \\ nil) do
    error =
      if is_nil(data),
        do: %{code: code, message: message},
        else: %{code: code, message: message, data: data}

    conn |> put_status(status) |> json(%{jsonrpc: "2.0", id: id, error: error})
  end

  defp http_error(conn, :unauthorized) do
    conn |> put_resp_header("www-authenticate", "Bearer") |> http_error(401, :unauthorized)
  end

  defp http_error(conn, :forbidden), do: http_error(conn, 403, :forbidden)
  defp http_error(conn, :not_acceptable), do: http_error(conn, 406, :not_acceptable)
  defp http_error(conn, :payload_too_large), do: http_error(conn, 413, :payload_too_large)

  defp http_error(conn, :unsupported_media_type),
    do: http_error(conn, 415, :unsupported_media_type)

  defp http_error(conn, status, reason), do: conn |> put_status(status) |> json(%{error: reason})
end
