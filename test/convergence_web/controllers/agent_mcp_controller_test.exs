defmodule ConvergenceWeb.AgentMcpControllerTest do
  use ConvergenceWeb.ConnCase, async: true

  alias Convergence.Repo
  alias Convergence.Sync.{AgentGrants, Auth, Datasets, SchemaManifests}
  alias Convergence.Sync.Auth.{App, User}
  alias Ecto.Adapters.SQL.Sandbox

  @modern "2026-07-28"
  @legacy "2025-11-25"

  setup context do
    if context[:unauthenticated], do: :ok, else: create_grant()
  end

  defp create_grant do
    owner = Sandbox.start_owner!(Repo)
    on_exit(fn -> Sandbox.stop_owner(owner) end)

    app = Repo.insert!(%App{id: "grok-mcp-test", display_name: "MCP Test"})
    user = Repo.insert!(%User{app_id: app.id, email: "owner@example.com"})
    scope = %{app_id: app.id, user_id: user.id}
    {:ok, [%{"id" => dataset_id}]} = Datasets.list(scope)
    {:ok, grant} = AgentGrants.create(scope, dataset_id, %{"name" => "Grok Bot"})

    %{scope: scope, dataset_id: dataset_id, grant: grant}
  end

  @tag unauthenticated: true
  test "requires a bearer token even when the body is malformed", %{conn: conn} do
    unauthorized = wire(conn, "{")
    assert response(unauthorized, 401)
    assert get_resp_header(unauthorized, "www-authenticate") == ["Bearer"]
    assert get_resp_header(unauthorized, "cache-control") == ["no-store"]
  end

  test "legacy initialize negotiates a version and accepts the initialized notification", %{
    conn: conn,
    grant: grant
  } do
    conn = bearer(conn, grant.token)

    for {requested, negotiated} <- [
          {@legacy, @legacy},
          {"2025-06-18", "2025-06-18"},
          {"2030-01-01", @legacy}
        ] do
      response =
        rpc(conn, "initialize", %{
          "protocolVersion" => requested,
          "clientInfo" => %{"name" => "Grok Bot", "version" => "1.0"},
          "capabilities" => %{}
        })

      assert %{
               "jsonrpc" => "2.0",
               "id" => "grok-1",
               "result" => %{
                 "protocolVersion" => ^negotiated,
                 "capabilities" => %{"tools" => %{}},
                 "serverInfo" => %{"name" => "convergence"}
               }
             } = json_response(response, 200)

      assert get_resp_header(response, "cache-control") == ["no-store"]
      assert get_resp_header(response, "mcp-session-id") == []
    end

    legacy = put_req_header(conn, "mcp-protocol-version", @legacy)

    assert wire(legacy, ~s({"jsonrpc":"2.0","method":"notifications/initialized"}))
           |> response(202) == ""

    assert %{"result" => %{}} = legacy |> rpc("ping") |> json_response(200)

    for method <- [:get, :delete] do
      unsupported = dispatch(legacy, @endpoint, method, "/mcp")
      assert get_resp_header(unsupported, "allow") == ["POST"]
      assert response(unsupported, 405) == ""
    end
  end

  test "modern discovery and tool requests require matching headers", %{conn: conn, grant: grant} do
    conn = bearer(conn, grant.token)

    assert %{"result" => %{"resultType" => "complete", "supportedVersions" => [@modern | _]}} =
             conn |> modern_rpc("server/discover") |> json_response(200)

    assert %{"result" => %{"resultType" => "complete", "tools" => [_ | _]}} =
             conn |> modern_rpc("tools/list") |> json_response(200)

    assert %{"cursor" => 0, "records" => []} =
             conn |> modern_rpc("tools/call", %{"name" => "list_records"}) |> structured()

    assert %{"id" => "grok-1", "error" => %{"code" => -32020}} =
             conn
             |> modern_rpc("tools/call", %{"name" => "list_records"}, name_header: "get_record")
             |> json_response(400)

    assert %{"id" => "grok-1", "error" => %{"code" => -32020}} =
             conn
             |> rpc("tools/list", modern_meta(@modern))
             |> json_response(400)

    assert %{
             "error" => %{
               "code" => -32022,
               "data" => %{"requested" => "2030-01-01", "supported" => [@modern | _]}
             }
           } =
             conn
             |> modern_rpc("tools/list", %{}, version: "2030-01-01")
             |> json_response(400)

    assert %{"error" => %{"code" => -32601}} =
             conn |> modern_rpc("resources/list") |> json_response(404)
  end

  test "authenticates every request and rejects browser origins", %{
    conn: conn,
    scope: scope,
    dataset_id: dataset_id,
    grant: grant
  } do
    assert conn |> bearer("bad-token") |> rpc("tools/list") |> response(401)
    assert conn |> dispatch(@endpoint, :get, "/mcp") |> response(401)

    authenticated = bearer(conn, grant.token)

    rejected =
      authenticated
      |> put_req_header("origin", "https://example.com")
      |> rpc("tools/list")

    assert response(rejected, 403)
    assert get_resp_header(rejected, "access-control-allow-origin") == []

    assert %{"result" => %{"tools" => [_ | _]}} =
             authenticated |> rpc("tools/list") |> json_response(200)

    assert {:ok, nil} = AgentGrants.revoke(scope, dataset_id, grant.id)
    assert authenticated |> rpc("ping") |> response(401)
  end

  test "parses one JSON-RPC message from the request body", %{conn: conn, grant: grant} do
    conn = bearer(conn, grant.token)

    assert %{"id" => nil, "error" => %{"code" => -32700}} =
             conn |> wire("{") |> json_response(400)

    assert %{"id" => nil, "error" => %{"code" => -32600}} =
             conn |> wire(~s([{"jsonrpc":"2.0","method":"ping","id":1}])) |> json_response(400)

    assert %{"id" => nil, "error" => %{"code" => -32600}} =
             conn |> wire(~s({"jsonrpc":"2.0","method":"ping","id":null})) |> json_response(400)

    assert conn
           |> put_req_header("accept", "text/event-stream")
           |> rpc("ping")
           |> response(406)

    assert conn
           |> post("/mcp", %{"jsonrpc" => "2.0", "method" => "ping", "id" => 1})
           |> response(415)

    assert %{"id" => nil, "error" => %{"code" => -32600}} =
             conn
             |> wire(~s({"jsonrpc":"2.0","id":1}), "/mcp?method=ping")
             |> json_response(400)
  end

  test "Grok can put, list, fetch and delete records with one dataset grant", %{
    conn: conn,
    scope: scope,
    dataset_id: dataset_id
  } do
    {:ok, %{token: token}} =
      AgentGrants.create(scope, dataset_id, %{
        "name" => "Grok with delete",
        "allow_delete" => true
      })

    conn = bearer(conn, token)

    assert %{"result" => %{"tools" => tools}} = conn |> rpc("tools/list") |> json_response(200)

    assert Enum.map(tools, & &1["name"]) ==
             ~w(describe_schema list_records search_records get_record put_record delete_record)

    assert Enum.all?(tools, fn tool ->
             schema = tool["inputSchema"]

             schema["additionalProperties"] == false and
               !Map.has_key?(schema["properties"], "dataset_id")
           end)

    key = %{"collection" => "notes", "record_id" => Ecto.UUID.generate()}

    args =
      Map.merge(key, %{
        "mutation_id" => Ecto.UUID.generate(),
        "expected_revision" => nil,
        "data" => %{"text" => "Buy peaches"}
      })

    assert %{
             "results" => [
               %{
                 "status" => "applied",
                 "record" => %{"data" => %{"text" => "Buy peaches"}, "revision" => 1}
               }
             ]
           } = applied = conn |> tool("put_record", args) |> structured()

    assert conn |> tool("put_record", args) |> structured() == applied

    assert %{"cursor" => 1, "has_more" => false, "records" => [_]} =
             conn |> tool("list_records", %{"cursor" => 0, "limit" => 1}) |> structured()

    assert %{"cursor" => 1, "has_more" => false, "records" => []} =
             conn |> tool("list_records", %{"cursor" => 1}) |> structured()

    assert %{"data" => %{"text" => "Buy peaches"}, "revision" => 1, "deleted" => false} =
             conn |> tool("get_record", key) |> structured()

    assert %{"results" => [%{"status" => "applied", "record" => %{"deleted" => true}}]} =
             conn
             |> tool(
               "delete_record",
               Map.merge(key, %{"mutation_id" => Ecto.UUID.generate(), "expected_revision" => 1})
             )
             |> structured()

    assert %{"deleted" => true, "data" => nil} =
             conn |> tool("get_record", key) |> structured()

    assert %{"records" => [], "has_more" => false, "next_offset" => nil} =
             conn |> tool("search_records", %{}) |> structured()
  end

  test "agents search active records by text, collection, filters and sort", %{
    conn: conn,
    grant: grant
  } do
    conn = bearer(conn, grant.token)

    records = [
      {"tasks",
       %{
         "title" => "Buy peaches",
         "status" => "open",
         "priority" => 2,
         "meta" => ["Market market trip to buy fruit"]
       }},
      {"tasks", %{"title" => "Buy pears", "status" => "done", "priority" => 10}},
      {"notes", %{"title" => "Peaches", "status" => "open", "priority" => nil}},
      {"notes", %{"title" => "Market"}}
    ]

    Enum.each(records, fn {collection, data} ->
      assert %{"results" => [%{"status" => "applied"}]} =
               conn
               |> tool("put_record", %{
                 "collection" => collection,
                 "record_id" => Ecto.UUID.generate(),
                 "mutation_id" => Ecto.UUID.generate(),
                 "expected_revision" => nil,
                 "data" => data
               })
               |> structured()
    end)

    assert %{
             "records" => [%{"data" => %{"title" => "Buy peaches"}}],
             "has_more" => false,
             "next_offset" => nil
           } =
             conn
             |> tool("search_records", %{"query" => "BUY market", "collection" => "tasks"})
             |> structured()

    assert %{"records" => [%{"revision" => 1}, %{"revision" => 4}]} =
             conn |> tool("search_records", %{"query" => "market"}) |> structured()

    assert %{"records" => [%{"revision" => 4}]} =
             conn
             |> tool("search_records", %{"query" => "market", "collection" => "notes"})
             |> structured()

    assert %{
             "records" => [%{"data" => %{"title" => "Buy pears"}}],
             "has_more" => false,
             "next_offset" => nil
           } =
             conn
             |> tool("search_records", %{
               "collection" => "tasks",
               "filters" => %{"status" => "done", "priority" => 10},
               "sort" => %{"field" => "title", "direction" => "asc"}
             })
             |> structured()

    assert %{
             "records" => [%{"data" => %{"title" => "Buy peaches"}}],
             "has_more" => false,
             "next_offset" => nil
           } =
             conn
             |> tool("search_records", %{
               "filters" => %{"status" => "open"},
               "limit" => 1,
               "offset" => 1
             })
             |> structured()

    assert %{
             "records" => [%{"data" => %{"title" => "Buy pears"}}],
             "has_more" => true,
             "next_offset" => 1
           } =
             conn
             |> tool("search_records", %{
               "query" => "buy",
               "sort" => %{"field" => "priority", "direction" => "desc"},
               "limit" => 1
             })
             |> structured()

    assert %{
             "records" => [
               %{"revision" => 1},
               %{"revision" => 2},
               %{"revision" => 4},
               %{"revision" => 3}
             ]
           } =
             conn
             |> tool("search_records", %{"sort" => %{"field" => "priority"}})
             |> structured()

    assert %{"records" => [%{"revision" => 3}]} =
             conn |> tool("search_records", %{"filters" => %{"priority" => nil}}) |> structured()
  end

  test "search_records rejects unsupported arguments and values", %{conn: conn, grant: grant} do
    conn = bearer(conn, grant.token)

    for args <- [
          %{"query" => 1},
          %{"query" => "   "},
          %{"query" => <<0>>},
          %{"collection" => ""},
          %{"filters" => %{"status" => %{"value" => "open"}}},
          %{"filters" => %{"status" => <<0>>}},
          %{"sort" => %{"field" => "title", "direction" => "sideways"}},
          %{"limit" => 26},
          %{"offset" => -1},
          %{"surprise" => true}
        ] do
      assert %{"isError" => true, "structuredContent" => %{"error" => "invalid_request"}} =
               conn |> tool("search_records", args) |> tool_result()
    end
  end

  test "a grant cannot read another dataset, even with a known record key", %{
    conn: conn,
    scope: scope,
    grant: grant
  } do
    key = %{"collection" => "notes", "record_id" => Ecto.UUID.generate()}
    dataset_id = Ecto.UUID.generate()

    assert {:ok, _} =
             Datasets.create(scope, %{
               "id" => dataset_id,
               "root" => Map.put(key, "data", %{"body" => "Other dataset"})
             })

    assert %{"isError" => true, "structuredContent" => %{"error" => "not_found"}} =
             conn |> bearer(grant.token) |> tool("get_record", key) |> tool_result()

    assert %{"records" => []} =
             conn
             |> bearer(grant.token)
             |> tool("search_records", %{"query" => "other dataset"})
             |> structured()
  end

  test "tool calls are rate limited per grant", %{
    conn: conn,
    scope: scope,
    dataset_id: dataset_id,
    grant: grant
  } do
    for _ <- 1..119, do: assert(:ok = Auth.rate_limit_agent("mcp", grant.id))
    limited = bearer(conn, grant.token)

    assert %{"records" => []} = limited |> tool("list_records", %{}) |> structured()

    assert %{"isError" => true, "structuredContent" => %{"error" => "rate_limited"}} =
             limited |> tool("list_records", %{}) |> tool_result()

    {:ok, %{token: other_token}} =
      AgentGrants.create(scope, dataset_id, %{"name" => "Other Grok Bot"})

    assert %{"records" => []} =
             conn |> bearer(other_token) |> tool("list_records", %{}) |> structured()
  end

  test "tools surface stale revisions and reject reused IDs and out-of-scope arguments", %{
    conn: conn,
    grant: grant
  } do
    conn = bearer(conn, grant.token)
    key = %{"collection" => "notes", "record_id" => Ecto.UUID.generate()}

    mutation =
      Map.merge(key, %{"mutation_id" => Ecto.UUID.generate(), "expected_revision" => nil})

    put = Map.put(mutation, "data", %{"text" => "sensitive"})

    assert %{"result" => %{"tools" => tools}} = conn |> rpc("tools/list") |> json_response(200)

    assert Enum.map(tools, & &1["name"]) ==
             ~w(describe_schema list_records search_records get_record put_record)

    assert %{"results" => [%{"status" => "applied"}]} =
             conn |> tool("put_record", put) |> structured()

    assert %{"isError" => true, "structuredContent" => %{"error" => "idempotency_conflict"}} =
             conn |> tool("put_record", %{put | "data" => %{}}) |> tool_result()

    assert %{
             "isError" => true,
             "structuredContent" => %{
               "results" => [
                 %{
                   "status" => "conflict",
                   "record" => %{"revision" => 1, "data" => %{"text" => "sensitive"}}
                 }
               ]
             }
           } =
             conn
             |> tool("put_record", %{put | "mutation_id" => Ecto.UUID.generate()})
             |> tool_result()

    assert %{"isError" => true, "structuredContent" => %{"error" => "forbidden"}} =
             conn
             |> tool("delete_record", %{mutation | "expected_revision" => 1})
             |> tool_result()

    assert %{"isError" => true, "structuredContent" => %{"error" => "invalid_request"}} =
             conn
             |> tool("get_record", Map.put(key, "dataset_id", Ecto.UUID.generate()))
             |> tool_result()

    assert %{"isError" => true, "structuredContent" => %{"error" => "invalid_request"}} =
             conn |> tool("list_records", %{"limit" => 26}) |> tool_result()
  end

  test "agents can discover a manifest and get actionable schema errors", %{
    conn: conn,
    grant: grant,
    scope: scope,
    dataset_id: dataset_id
  } do
    conn = bearer(conn, grant.token)
    assert %{"manifest" => nil} = conn |> tool("describe_schema", %{}) |> structured()

    manifest = %{
      "version" => 1,
      "collections" => %{
        "notes" => %{
          "description" => "Notes attached to the dataset.",
          "schema" => %{
            "type" => "object",
            "required" => ["text"],
            "properties" => %{"text" => %{"type" => "string"}}
          }
        }
      }
    }

    assert {:ok, ^manifest} = SchemaManifests.publish(scope, dataset_id, manifest)

    assert %{"manifest" => ^manifest} =
             conn |> tool("describe_schema", %{"collection" => "notes"}) |> structured()

    write = %{
      "collection" => "notes",
      "record_id" => Ecto.UUID.generate(),
      "mutation_id" => Ecto.UUID.generate(),
      "expected_revision" => nil,
      "data" => %{"text" => 42}
    }

    assert %{
             "isError" => true,
             "structuredContent" => %{
               "error" => "schema_validation_failed",
               "details" => %{"path" => "/text"}
             }
           } = conn |> tool("put_record", write) |> tool_result()

    assert %{"results" => [%{"status" => "applied"}]} =
             conn
             |> tool("put_record", %{write | "data" => %{"text" => "Example"}})
             |> structured()
  end

  defp bearer(conn, token), do: put_req_header(conn, "authorization", "Bearer " <> token)

  defp tool(conn, name, arguments),
    do: rpc(conn, "tools/call", %{"name" => name, "arguments" => arguments})

  defp tool_result(conn) do
    assert %{"id" => "grok-1", "result" => result} = json_response(conn, 200)
    result
  end

  defp structured(conn) do
    assert %{
             "content" => [%{"type" => "text", "text" => json}],
             "structuredContent" => data
           } = tool_result(conn)

    assert Jason.decode!(json) == data
    data
  end

  defp modern_rpc(conn, method, params \\ %{}, opts \\ []) do
    version = Keyword.get(opts, :version, @modern)

    conn =
      case Keyword.get(opts, :name_header, params["name"]) do
        nil -> conn
        name -> put_req_header(conn, "mcp-name", name)
      end

    conn
    |> put_req_header("mcp-protocol-version", version)
    |> put_req_header("mcp-method", method)
    |> rpc(method, Map.merge(params, modern_meta(version)))
  end

  defp modern_meta(version) do
    %{
      "_meta" => %{
        "io.modelcontextprotocol/protocolVersion" => version,
        "io.modelcontextprotocol/clientCapabilities" => %{}
      }
    }
  end

  defp rpc(conn, method, params \\ %{}) do
    wire(
      conn,
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "id" => "grok-1",
        "method" => method,
        "params" => params
      })
    )
  end

  defp wire(conn, json, path \\ "/mcp") do
    conn
    |> put_req_header("content-type", "application/json")
    |> put_new_req_header("accept", "application/json, text/event-stream")
    |> post(path, json)
  end

  defp put_new_req_header(conn, key, value) do
    if get_req_header(conn, key) == [], do: put_req_header(conn, key, value), else: conn
  end
end
