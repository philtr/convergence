defmodule ConvergenceWeb.SyncAttestControllerTest do
  use ConvergenceWeb.ConnCase
  use Convergence.DataCase

  alias Convergence.Repo
  alias Convergence.Sync.Auth
  alias Convergence.Sync.Auth.DeviceKey

  @app_id "signed-sync"
  @app_identity "A123456789.com.example.signed"

  setup do
    previous_mode = Application.fetch_env!(:convergence, :sync_app_attest)
    Application.put_env(:convergence, :sync_app_attest, :production)
    on_exit(fn -> Application.put_env(:convergence, :sync_app_attest, previous_mode) end)

    {:ok, _} =
      Auth.register_app(%{
        id: @app_id,
        display_name: "Signed Sync",
        apple_app_id_prefix: "A123456789",
        bundle_id: "com.example.signed"
      })

    {public_key, private_key} = :crypto.generate_key(:ecdh, :secp256r1)
    key_id = hash(public_key)

    Repo.insert!(%DeviceKey{
      app_id: @app_id,
      key_id: key_id,
      public_key: public_key,
      mode: :production
    })

    {:ok, key: {key_id, private_key}}
  end

  test "requires a fresh proof for the exact HTTP request and access token", %{
    conn: conn,
    key: key
  } do
    code_body = ~s({"app_id":"signed-sync", "email":"signed@example.com"})

    code_request =
      conn
      |> signed(key, 1, "POST", "/api/v1/auth/codes", code_body, "")
      |> put_req_header("content-type", "application/json")

    assert code_request
           |> post("/api/v1/auth/codes", code_body <> " ")
           |> json_response(401) == %{"error" => "invalid_assertion"}

    assert %{"id" => code_id} =
             code_request |> post("/api/v1/auth/codes", code_body) |> json_response(202)

    assert_receive {:email, %Swoosh.Email{text_body: text_body}}
    [code] = Regex.run(~r/\b[0-9]{8}\b/, text_body)
    body = Jason.encode!(%{app_id: @app_id, id: code_id, code: code})

    assert %{"access_token" => token} =
             conn
             |> signed(key, 2, "POST", "/api/v1/auth/verify", body, code)
             |> put_req_header("content-type", "application/json")
             |> post("/api/v1/auth/verify", body)
             |> json_response(200)

    authorized = put_req_header(conn, "authorization", "Bearer " <> token)

    assert authorized |> get("/api/v1/datasets") |> json_response(401) ==
             %{"error" => "invalid_assertion"}

    signed_list = signed(authorized, key, 3, "GET", "/api/v1/datasets?foo=one", "", token)

    assert signed_list |> get("/api/v1/datasets?foo=two") |> json_response(401) ==
             %{"error" => "invalid_assertion"}

    assert %{"datasets" => [%{"id" => dataset_id, "kind" => "private"}]} =
             signed_list |> get("/api/v1/datasets?foo=one") |> json_response(200)

    assert signed_list |> get("/api/v1/datasets?foo=one") |> json_response(401) ==
             %{"error" => "invalid_assertion"}

    grant_target = "/api/v1/datasets/#{dataset_id}/agent-tokens"
    grant_body = ~s({"name":"Grok Bot","allow_delete":true})
    grant_request = put_req_header(authorized, "content-type", "application/json")

    assert grant_request |> post(grant_target, grant_body) |> json_response(401) ==
             %{"error" => "invalid_assertion"}

    assert %{"token" => agent_token, "allow_delete" => true} =
             grant_request
             |> signed(key, 4, "POST", grant_target, grant_body, token)
             |> post(grant_target, grant_body)
             |> json_response(201)

    assert is_binary(agent_token)
  end

  defp signed(conn, {key_id, private_key}, counter, method, target, body, credential) do
    %{"challenge" => challenge} =
      build_conn()
      |> put_req_header("content-type", "application/json")
      |> post("/api/v1/auth/challenges", Jason.encode!(%{app_id: @app_id}))
      |> json_response(201)

    message =
      Enum.join(["v1", challenge, method, target, hex_digest(body), hex_digest(credential)], "\n")

    auth_data = <<hash(@app_identity)::binary, 0x40, counter::32>>

    signature =
      :crypto.sign(:ecdsa, :sha256, hash(auth_data <> hash(message)), [private_key, :secp256r1])

    assertion =
      <<0xA2, 0x69, "signature", 0x58, byte_size(signature), signature::binary, 0x71,
        "authenticatorData", 0x58, byte_size(auth_data), auth_data::binary>>

    conn
    |> put_req_header("x-app-attest-key-id", Base.url_encode64(key_id, padding: false))
    |> put_req_header("x-app-attest-challenge", challenge)
    |> put_req_header("x-app-attest-assertion", Base.url_encode64(assertion, padding: false))
  end

  defp hex_digest(value), do: Base.encode16(hash(value), case: :lower)
  defp hash(value), do: :crypto.hash(:sha256, value)
end
