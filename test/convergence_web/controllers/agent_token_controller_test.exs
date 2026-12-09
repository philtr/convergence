defmodule ConvergenceWeb.AgentTokenControllerTest do
  use ConvergenceWeb.ConnCase, async: true
  use Convergence.DataCase, async: true

  alias Convergence.Sync.{AgentGrants, Auth, Datasets}

  @app_id "agent-token-test"

  setup do
    {:ok, _} = Auth.register_app(%{id: @app_id, display_name: "Agent token test"})
    :ok
  end

  test "the mobile app can issue, list, and revoke a write token", %{conn: conn} do
    {access, scope} = sign_in("owner@example.org")
    {:ok, [%{"id" => dataset_id}]} = Datasets.list(scope)
    endpoint = "/api/v1/datasets/#{dataset_id}/agent-tokens"
    mobile = put_req_header(conn, "authorization", "Bearer " <> access)

    creation = json_post(mobile, endpoint, %{name: "Grok Bot"})
    assert get_resp_header(creation, "cache-control") == ["no-store"]
    issued = json_response(creation, 201)

    assert %{"id" => token_id, "token" => token, "allow_delete" => false, "name" => "Grok Bot"} =
             issued

    assert %{"tokens" => [%{"id" => ^token_id} = metadata]} =
             mobile |> get(endpoint) |> json_response(200)

    refute Map.has_key?(metadata, "token")

    assert conn
           |> put_req_header("authorization", "Bearer " <> token)
           |> json_post(endpoint, %{name: "Extra token"})
           |> json_response(401) == %{"error" => "unauthorized"}

    {:ok, grant} = AgentGrants.authenticate(token)
    record_id = Ecto.UUID.generate()
    mutation_id = Ecto.UUID.generate()

    assert {:ok, %{"results" => [%{"status" => "applied"}]}} =
             AgentGrants.push(grant, %{
               "mutations" => [
                 %{
                   "mutation_id" => mutation_id,
                   "operation" => "put",
                   "collection" => "notes",
                   "record_id" => record_id,
                   "expected_revision" => nil,
                   "data" => %{"body" => "Add via Grok"}
                 }
               ]
             })

    assert mobile |> delete("#{endpoint}/#{token_id}") |> response(204) == ""

    assert %{"tokens" => [%{"id" => ^token_id, "revoked_at" => revoked_at}]} =
             mobile |> get(endpoint) |> json_response(200)

    assert is_binary(revoked_at)

    assert %{
             "entries" => [
               %{
                 "grant_name" => "Grok Bot",
                 "mutation_id" => ^mutation_id,
                 "record_id" => ^record_id
               }
             ],
             "has_more" => false
           } = mobile |> get("#{endpoint}/#{token_id}/audit") |> json_response(200)
  end

  test "someone else's token settings are not accessible", %{conn: conn} do
    {_owner_access, owner} = sign_in("alice@example.org")
    {:ok, [%{"id" => dataset_id}]} = Datasets.list(owner)
    {access, _scope} = sign_in("bob@example.org")
    endpoint = "/api/v1/datasets/#{dataset_id}/agent-tokens"
    mobile = put_req_header(conn, "authorization", "Bearer " <> access)

    assert mobile |> get(endpoint) |> json_response(404) == %{"error" => "not_found"}

    assert mobile |> json_post(endpoint, %{name: "Grok Bot"}) |> json_response(404) ==
             %{"error" => "not_found"}
  end

  test "a mobile owner can publish and read a versioned schema", %{conn: conn} do
    {access, scope} = sign_in("schema-owner@example.org")
    {:ok, [%{"id" => id}]} = Datasets.list(scope)
    path = "/api/v1/datasets/#{id}/schema"
    mobile = put_req_header(conn, "authorization", "Bearer " <> access)
    json = put_req_header(mobile, "content-type", "application/json")

    manifest = %{
      "version" => 1,
      "collections" => %{
        "notes" => %{
          "description" => "Notes attached to the dataset.",
          "schema" => %{"type" => "object"},
          "example" => %{"text" => "Example note"}
        }
      }
    }

    assert mobile |> get(path) |> json_response(200) == %{"manifest" => nil}

    assert json |> put(path, Jason.encode!(manifest)) |> json_response(200) ==
             %{"manifest" => manifest}

    assert mobile |> get(path) |> json_response(200) == %{"manifest" => manifest}

    changed = put_in(manifest, ["collections", "notes", "description"], "A different description")

    assert json |> put(path, Jason.encode!(changed)) |> json_response(409) ==
             %{"error" => "schema_version_conflict"}

    invalid =
      put_in(manifest, ["collections", "notes", "schema", "$ref"], "#/elsewhere")
      |> Map.put("version", 2)

    assert json |> put(path, Jason.encode!(invalid)) |> json_response(422) ==
             %{
               "error" => "invalid_manifest",
               "details" => %{
                 "path" => "/collections/notes/schema/$ref",
                 "code" => "unsupported_keyword"
               }
             }

    assert mobile |> get(path) |> json_response(200) == %{"manifest" => manifest}
  end

  test "outdated mobile clients get an upgrade signal before reading or writing", %{conn: conn} do
    {access, scope} = sign_in("upgrade-owner@example.org")
    {:ok, [%{"id" => id}]} = Datasets.list(scope)
    mobile = put_req_header(conn, "authorization", "Bearer " <> access)
    json = put_req_header(mobile, "content-type", "application/json")
    dataset = "/api/v1/datasets/#{id}"

    manifest = %{
      "version" => 3,
      "minimum_client_schema_version" => 2,
      "collections" => %{}
    }

    assert json |> put("#{dataset}/schema", Jason.encode!(manifest)) |> json_response(200) ==
             %{"manifest" => manifest}

    assert %{
             "datasets" => [
               %{"id" => ^id, "schema_version" => 3, "minimum_client_schema_version" => 2}
             ]
           } = mobile |> get("/api/v1/datasets") |> json_response(200)

    upgrade = %{
      "error" => "schema_upgrade_required",
      "message" => "Update this app to keep syncing this dataset.",
      "schema_version" => 3,
      "minimum_client_schema_version" => 2
    }

    assert mobile |> get("#{dataset}/pull") |> json_response(409) == upgrade

    assert mobile |> get("#{dataset}/pull?client_schema_version=1") |> json_response(409) ==
             upgrade

    mutation = %{
      "mutation_id" => Ecto.UUID.generate(),
      "collection" => "notes",
      "record_id" => Ecto.UUID.generate(),
      "expected_revision" => nil,
      "operation" => "put",
      "data" => %{"text" => "Mobile edit"}
    }

    body = %{"mutations" => [mutation]}

    assert mobile |> json_post("#{dataset}/push", body) |> json_response(409) == upgrade

    assert mobile
           |> json_post("#{dataset}/push", Map.put(body, "client_schema_version", 1))
           |> json_response(409) == upgrade

    assert %{"records" => [], "cursor" => 0} =
             mobile |> get("#{dataset}/pull?client_schema_version=2") |> json_response(200)

    assert %{"results" => [%{"status" => "applied"}]} =
             mobile
             |> json_post("#{dataset}/push", Map.put(body, "client_schema_version", 2))
             |> json_response(200)
  end

  defp sign_in(email) do
    {:ok, %{id: id}} = Auth.request_code(@app_id, email, "192.0.2.25", nil)
    assert_receive {:email, %Swoosh.Email{text_body: body}}
    [code] = Regex.run(~r/\b[0-9]{8}\b/, body)
    {:ok, %{access_token: token}} = Auth.verify_code(@app_id, id, code, nil)
    {:ok, scope} = Auth.authenticate(token, nil)
    {token, scope}
  end

  defp json_post(conn, path, body) do
    conn
    |> put_req_header("content-type", "application/json")
    |> post(path, Jason.encode!(body))
  end
end
