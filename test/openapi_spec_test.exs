defmodule Convergence.OpenApiSpecTest do
  use ExUnit.Case, async: true

  test "openapi spec exists and defines room endpoints" do
    spec =
      "openapi.json"
      |> File.read!()
      |> Jason.decode!()

    assert spec["openapi"] == "3.0.3"
    assert spec["info"]["title"] == "Convergence Sync API"

    assert Map.has_key?(spec["paths"], "/api/rooms/{room_id}")
  end

  test "agent token management and the connector use distinct credentials" do
    paths = "openapi.json" |> File.read!() |> Jason.decode!() |> Map.fetch!("paths")
    management = "/api/v1/datasets/{dataset_id}/agent-tokens"

    for {path, method} <- [
          {management, "get"},
          {management, "post"},
          {management <> "/{token_id}", "delete"},
          {management <> "/{token_id}/audit", "get"}
        ] do
      assert get_in(paths, [path, method, "security"]) == [%{"SyncBearer" => []}]
    end

    assert get_in(paths, ["/mcp", "post", "security"]) == [%{"AgentBearer" => []}]
  end
end
