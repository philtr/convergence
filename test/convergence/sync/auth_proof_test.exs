defmodule Convergence.Sync.AuthProofTest do
  use Convergence.DataCase

  alias Convergence.Repo
  alias Convergence.Sync.Auth
  alias Convergence.Sync.Auth.{App, DeviceKey}
  alias Ecto.Adapters.SQL.Sandbox

  @app_id "garden"
  @app_identity "A123456789.com.example.garden"
  @ip "192.0.2.21"
  @email "garden@example.org"

  setup do
    mode = Application.fetch_env!(:convergence, :sync_app_attest)
    Application.put_env(:convergence, :sync_app_attest, :production)
    on_exit(fn -> Application.put_env(:convergence, :sync_app_attest, mode) end)

    {:ok, _} =
      Auth.register_app(%{
        id: @app_id,
        display_name: "Garden",
        apple_app_id_prefix: "A123456789",
        bundle_id: "com.example.garden"
      })

    :ok
  end

  test "login and session credentials require the same enrolled key" do
    key = enroll_device()
    other_key = enroll_device()

    assert Auth.request_code(@app_id, @email, @ip, nil) == {:error, :invalid_assertion}
    {id, code} = request_code(signed_proof(key, 1))

    assert Auth.verify_code(@app_id, id, code, signed_proof(other_key, 1)) ==
             {:error, :invalid_assertion}

    assert {:ok, tokens} = Auth.verify_code(@app_id, id, code, signed_proof(key, 2))
    assert Auth.authenticate(tokens.access_token, nil) == {:error, :invalid_assertion}

    assert Auth.refresh(tokens.refresh_token, signed_proof(other_key, 2)) ==
             {:error, :invalid_assertion}

    assert Auth.revoke(tokens.refresh_token, signed_proof(other_key, 3)) ==
             {:error, :invalid_assertion}

    assert {:ok, _} = Auth.authenticate(tokens.access_token, signed_proof(key, 3))
    assert :ok = Auth.revoke(tokens.refresh_token, signed_proof(key, 4))
    assert Auth.authenticate(tokens.access_token, signed_proof(key, 5)) == {:error, :unauthorized}
  end

  test "proofs bind the challenge and signed request and advance the counter" do
    key = enroll_device()
    proof = signed_proof(key, 1)

    assert Auth.request_code(@app_id, @email, @ip, %{proof | request: proof.request <> " "}) ==
             {:error, :invalid_assertion}

    {id, code} = request_code(proof)

    assert Auth.verify_code(@app_id, id, code, proof) == {:error, :invalid_assertion}

    assert Auth.verify_code(@app_id, id, code, signed_proof(key, 1)) ==
             {:error, :invalid_assertion}

    next_proof = signed_proof(key, 2)

    assert Auth.verify_code(@app_id, id, code, %{next_proof | challenge: issue_challenge()}) ==
             {:error, :invalid_assertion}

    assert {:ok, _} = Auth.verify_code(@app_id, id, code, next_proof)
  end

  test "a challenge has to be current and belong to the same app" do
    key = enroll_device()
    proof = signed_proof(key, 1)

    Repo.query!(
      "UPDATE sync_auth_challenges SET expires_at = (NOW() AT TIME ZONE 'UTC') - INTERVAL '1 second'"
    )

    assert Auth.request_code(@app_id, @email, @ip, proof) == {:error, :invalid_assertion}

    assert {:ok, _} =
             Auth.register_app(%{
               id: "other-app",
               display_name: "Other App",
               apple_app_id_prefix: "A123456789",
               bundle_id: "com.example.other"
             })

    assert {:ok, %{challenge: other_challenge}} = Auth.challenge("other-app", @ip)

    assert Auth.request_code(@app_id, @email, @ip, signed_proof(key, 1, other_challenge)) ==
             {:error, :invalid_assertion}

    request_code(signed_proof(key, 1))
  end

  test "production mode rejects keys enrolled in development mode" do
    key = enroll_device(:development)

    assert Auth.request_code(@app_id, @email, @ip, signed_proof(key, 1)) ==
             {:error, :invalid_assertion}
  end

  test "only one of two concurrent assertions can advance the same counter" do
    app_id = "counter-" <> Ecto.UUID.generate()
    bundle_id = "com.example." <> app_id
    identity = "A123456789." <> bundle_id
    {public_key, private_key} = :crypto.generate_key(:ecdh, :secp256r1)
    key_id = hash(public_key)

    Sandbox.unboxed_run(Repo, fn ->
      {:ok, _} =
        Auth.register_app(%{
          id: app_id,
          display_name: "Counter test",
          apple_app_id_prefix: "A123456789",
          bundle_id: bundle_id
        })

      Repo.insert!(%DeviceKey{
        app_id: app_id,
        key_id: key_id,
        public_key: public_key,
        mode: :production
      })
    end)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn -> Repo.delete!(Repo.get!(App, app_id)) end)
    end)

    parent = self()

    requests =
      for _ <- 1..2 do
        Task.async(fn ->
          Sandbox.unboxed_run(Repo, fn ->
            {:ok, %{challenge: challenge}} = Auth.challenge(app_id, @ip)
            proof = signed_proof({key_id, private_key}, 1, challenge, identity)
            send(parent, {:ready, self()})
            assert_receive :start, 2_000
            Auth.request_code(app_id, @email, @ip, proof)
          end)
        end)
      end

    for request <- requests do
      pid = request.pid
      assert_receive {:ready, ^pid}, 2_000
      send(pid, :start)
    end

    outcomes = Task.await_many(requests)
    assert Enum.count(outcomes, &match?({:ok, %{id: _}}, &1)) == 1
    assert Enum.count(outcomes, &(&1 == {:error, :invalid_assertion})) == 1
  end

  defp enroll_device(mode \\ :production) do
    {public_key, private_key} = :crypto.generate_key(:ecdh, :secp256r1)
    key_id = hash(public_key)
    Repo.insert!(%DeviceKey{app_id: @app_id, key_id: key_id, public_key: public_key, mode: mode})
    {key_id, private_key}
  end

  defp signed_proof(
         {key_id, private_key},
         counter,
         challenge \\ issue_challenge(),
         identity \\ @app_identity
       ) do
    request = "v1\n#{challenge}\nPOST\n/api/v1/auth/codes\nbody-digest\ncredential-digest"
    auth_data = <<hash(identity)::binary, 0x40, counter::32>>
    nonce = hash(auth_data <> hash(request))
    signature = :crypto.sign(:ecdsa, :sha256, nonce, [private_key, :secp256r1])

    assertion =
      <<0xA2, 0x69, "signature", 0x58, byte_size(signature), signature::binary, 0x71,
        "authenticatorData", 0x58, byte_size(auth_data), auth_data::binary>>

    %{
      key_id: Base.url_encode64(key_id, padding: false),
      challenge: challenge,
      assertion: Base.url_encode64(assertion, padding: false),
      request: request
    }
  end

  defp request_code(proof) do
    assert {:ok, %{id: id}} = Auth.request_code(@app_id, @email, @ip, proof)
    assert_receive {:email, %Swoosh.Email{text_body: body}}
    [code] = Regex.run(~r/\b[0-9]{8}\b/, body)
    {id, code}
  end

  defp issue_challenge do
    assert {:ok, %{challenge: challenge}} = Auth.challenge(@app_id, @ip)
    challenge
  end

  defp hash(value), do: :crypto.hash(:sha256, value)
end
