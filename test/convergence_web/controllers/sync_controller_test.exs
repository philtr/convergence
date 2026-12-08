defmodule ConvergenceWeb.SyncControllerTest do
  use ConvergenceWeb.ConnCase, async: true

  import Swoosh.TestAssertions

  alias Convergence.Repo
  alias Convergence.Sync.Auth
  alias Ecto.Adapters.SQL.Sandbox

  setup do
    owner = Sandbox.start_owner!(Repo)
    on_exit(fn -> Sandbox.stop_owner(owner) end)

    {:ok, _app} = Auth.register_app(%{"id" => "test-app", "display_name" => "Test App"})

    :ok
  end

  test "native sign-in, sync, and logout", %{conn: conn} do
    assert %{"id" => code_id} =
             conn
             |> request(:post, "/api/v1/auth/codes", %{
               "app_id" => "test-app",
               "email" => "family@example.com"
             })
             |> json_response(202)

    assert_email_sent(fn email ->
      assert email.to == [{"", "family@example.com"}]
      [code] = Regex.run(~r/\b\d{8}\b/, email.text_body)
      send(self(), {:sign_in_code, code})
    end)

    assert_received {:sign_in_code, code}

    assert %{"access_token" => access, "refresh_token" => refresh, "app_id" => "test-app"} =
             conn
             |> request(:post, "/api/v1/auth/verify", %{
               "app_id" => "test-app",
               "id" => code_id,
               "code" => code
             })
             |> json_response(200)

    first_session = put_req_header(conn, "authorization", "Bearer " <> access)

    assert %{"datasets" => [%{"id" => dataset_id, "kind" => "private"}]} =
             first_session |> get("/api/v1/datasets") |> json_response(200)

    mutation =
      %{
        "mutation_id" => Ecto.UUID.generate(),
        "collection" => "notes",
        "record_id" => Ecto.UUID.generate(),
        "expected_revision" => nil,
        "operation" => "put",
        "data" => %{"body" => "Offline draft"}
      }

    assert %{"results" => [%{"status" => "applied"}]} =
             first_session
             |> request(:post, "/api/v1/datasets/#{dataset_id}/push", %{"mutations" => [mutation]})
             |> json_response(200)

    assert %{"records" => [%{"data" => %{"body" => "Offline draft"}}], "has_more" => false} =
             first_session |> get("/api/v1/datasets/#{dataset_id}/pull") |> json_response(200)

    assert %{"access_token" => new_access, "refresh_token" => new_refresh} =
             conn
             |> request(:post, "/api/v1/auth/refresh", %{"refresh_token" => refresh})
             |> json_response(200)

    assert new_refresh != refresh

    assert conn
           |> request(:post, "/api/v1/auth/revoke", %{"refresh_token" => new_refresh})
           |> response(204) == ""

    assert conn
           |> put_req_header("authorization", "Bearer " <> new_access)
           |> get("/api/v1/datasets")
           |> json_response(401) == %{"error" => "unauthorized"}
  end

  test "sync routes require a session", %{conn: conn} do
    assert conn |> get("/api/v1/datasets") |> json_response(401) == %{"error" => "unauthorized"}
  end

  test "code requests read credentials from JSON only", %{conn: conn} do
    assert conn
           |> request(:post, "/api/v1/auth/codes?app_id=test-app&email=family@example.com", %{})
           |> json_response(422) == %{"error" => "invalid_request"}

    refute_received {:email, _}
  end

  defp request(conn, method, path, body) do
    conn
    |> put_req_header("content-type", "application/json")
    |> dispatch(@endpoint, method, path, Jason.encode!(body))
  end
end
