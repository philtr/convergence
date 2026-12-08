defmodule Convergence.Sync.AppAttestTest do
  use ExUnit.Case, async: true

  alias Convergence.Sync.AppAttest

  @app_id "TESTTEAM12.example.convergence"
  @client_hash :crypto.hash(:sha256, "example client data")
  @production_aaguid <<"appattest", 0::56>>
  @development_aaguid "appattestdevelop"
  @curve {:namedCurve, {1, 2, 840, 10045, 3, 1, 7}}
  @nonce_oid {1, 2, 840, 113_635, 100, 8, 2}

  describe "attestation" do
    test "validates a signed chain and returns the credential public key" do
      for {environment, aaguid, category} <- [
            {:development, @development_aaguid, 3},
            {:production, @production_aaguid, 2},
            {:production, @production_aaguid, 3},
            {:production, @production_aaguid, 5}
          ] do
        {proof, root, key_id, public_key} =
          attestation(aaguid: aaguid, flags: 0xC0, extensions: extensions(category))

        assert AppAttest.verify_attestation_with_root(
                 proof,
                 @client_hash,
                 key_id,
                 @app_id,
                 environment,
                 root
               ) == {:ok, public_key}
      end
    end

    test "validates pre-iOS 27 attestations and Apple's sample extension flag" do
      for extensions <- [<<>>, extensions(4)] do
        {proof, root, key_id, public_key} = attestation(extensions: extensions)

        assert AppAttest.verify_attestation_with_root(
                 proof,
                 @client_hash,
                 key_id,
                 @app_id,
                 :production,
                 root
               ) == {:ok, public_key}
      end
    end

    test "rejects a certificate chain outside the pinned Apple root" do
      {proof, _root, key_id, _public_key} = attestation()

      assert AppAttest.verify_attestation(proof, @client_hash, key_id, @app_id, :production) ==
               {:error, :invalid_attestation}
    end

    test "rejects a different app ID, challenge, key ID or environment" do
      {proof, root, key_id, _public_key} = attestation()

      for {client_hash, submitted_key_id, app_id, mode} <- [
            {@client_hash, key_id, "OTHERTEAM1.example.convergence", :production},
            {<<0::256>>, key_id, @app_id, :production},
            {@client_hash, <<0::256>>, @app_id, :production},
            {@client_hash, key_id, @app_id, :development}
          ] do
        assert AppAttest.verify_attestation_with_root(
                 proof,
                 client_hash,
                 submitted_key_id,
                 app_id,
                 mode,
                 root
               ) == {:error, :invalid_attestation}
      end
    end

    test "rejects signed attestations with invalid authenticator fields or nonce extension" do
      for options <- [
            [counter: 1],
            [flags: 0],
            [flags: 0xC0],
            [extensions: extensions(0)],
            [extensions: extensions(6)],
            [extensions: extensions(4, "")],
            [extensions: <<0>>],
            [credential_id: <<0::256>>],
            [credential_id: <<0::248>>],
            [cose_key: <<0xA0>>],
            [cose_key: cose_key(<<4, 0::512>>)],
            [nonce_extension: <<0x30, 0x02, 0x04, 0x00>>],
            [nonce_extension: <<0x30, 0x24, 0xA1, 0x22, 4, 32, 0::256>>],
            [nonce_extension: nil]
          ] do
        {proof, root, key_id, _public_key} = attestation(options)

        assert AppAttest.verify_attestation_with_root(
                 proof,
                 @client_hash,
                 key_id,
                 @app_id,
                 :production,
                 root
               ) == {:error, :invalid_attestation},
               inspect(options)
      end
    end

    test "rejects a malformed certificate, an expired leaf, and reversed chain order" do
      for options <- [
            [certs: :malformed],
            [certs: :reversed],
            [validity: {{2020, 1, 1}, {2020, 1, 2}}]
          ] do
        {proof, root, key_id, _public_key} = attestation(options)

        assert AppAttest.verify_attestation_with_root(
                 proof,
                 @client_hash,
                 key_id,
                 @app_id,
                 :production,
                 root
               ) == {:error, :invalid_attestation}
      end
    end
  end

  describe "assertion" do
    test "validates the signature and returns the unsigned counter" do
      for {counter, flags, extensions} <- [
            {1, 0x40, <<>>},
            {4_294_967_295, 0xC0, extensions(2)}
          ] do
        {proof, public_key} = assertion(counter, flags, extensions)

        assert AppAttest.verify_assertion(proof, @client_hash, public_key, @app_id) ==
                 {:ok, counter}
      end
    end

    test "rejects a different signed request, app ID or key" do
      {proof, public_key} = assertion(1, 0x40, <<>>)
      {other_key, _} = :crypto.generate_key(:ecdh, :secp256r1)

      for {client_hash, key, app_id} <- [
            {<<0::256>>, public_key, @app_id},
            {@client_hash, public_key, "OTHERTEAM1.example.convergence"},
            {@client_hash, other_key, @app_id},
            {@client_hash, <<4, 0::512>>, @app_id}
          ] do
        assert AppAttest.verify_assertion(proof, client_hash, key, app_id) ==
                 {:error, :invalid_assertion}
      end
    end

    test "rejects signed assertions with invalid authenticator fields" do
      for {counter, flags, extensions} <- [
            {0, 0x40, <<>>},
            {1, 0x20, <<>>},
            {1, 0xC0, <<>>},
            {1, 0x40, extensions(4)},
            {1, 0xC0, extensions(7)},
            {1, 0xC0, extensions(4, "")},
            {1, 0xC0, extensions(4) <> <<0>>},
            {1, 0xC0,
             <<0xA2, text("apple_bundle_version_01")::binary, text("1")::binary,
               text("apple_validation_category_01")::binary, 2>>}
          ] do
        {proof, public_key} = assertion(counter, flags, extensions)

        assert AppAttest.verify_assertion(proof, @client_hash, public_key, @app_id) ==
                 {:error, :invalid_assertion}
      end
    end

    test "rejects truncated, oversized, and noncanonical CBOR" do
      {<<_map, contents::binary>> = proof, public_key} = assertion(1, 0x40, <<>>)
      <<signature_entry::binary-size(10), signature_and_auth_data::binary>> = contents

      <<_length_tag, signature_size, signature::binary-size(signature_size), auth_entry::binary>> =
        signature_and_auth_data

      for malformed <- [
            <<>>,
            <<0xBF, contents::binary, 0xFF>>,
            <<0xA2, contents::binary, 0>>,
            <<0xA3, contents::binary, auth_entry::binary>>,
            <<0xA2, signature_entry::binary, 0x59, signature_size::16, signature::binary,
              auth_entry::binary>>,
            binary_part(proof, 0, byte_size(proof) - 1),
            :binary.copy(proof, 1024)
          ] do
        assert AppAttest.verify_assertion(malformed, @client_hash, public_key, @app_id) ==
                 {:error, :invalid_assertion}
      end
    end
  end

  defp attestation(options \\ []) do
    private_key = :public_key.generate_key(@curve)
    {:ECPrivateKey, _, _, _, public_key, _} = private_key
    key_id = :crypto.hash(:sha256, public_key)
    credential_id = Keyword.get(options, :credential_id, key_id)

    auth_data =
      <<:crypto.hash(:sha256, @app_id)::binary, Keyword.get(options, :flags, 0x40),
        Keyword.get(options, :counter, 0)::32,
        Keyword.get(options, :aaguid, @production_aaguid)::binary, byte_size(credential_id)::16,
        credential_id::binary, Keyword.get(options, :cose_key, cose_key(public_key))::binary,
        Keyword.get(options, :extensions, <<>>)::binary>>

    nonce = :crypto.hash(:sha256, auth_data <> @client_hash)

    nonce_extension =
      Keyword.get(options, :nonce_extension, <<0x30, 0x24, 0xA1, 0x22, 4, 32, nonce::binary>>)

    extensions =
      if nonce_extension, do: [{:Extension, @nonce_oid, false, nonce_extension}], else: []

    peer = [key: private_key, digest: :sha256, extensions: extensions]
    peer = Keyword.merge(peer, Keyword.take(options, [:validity]))

    certificates =
      :public_key.pkix_test_data(%{
        root: [key: @curve, digest: :sha256],
        intermediates: [[key: @curve, digest: :sha256]],
        peer: peer
      })

    [root, intermediate | _] = certificates[:cacerts]
    certs = [certificates[:cert], intermediate]

    certs =
      case options[:certs] do
        :malformed -> [<<1>>, intermediate]
        :reversed -> Enum.reverse(certs)
        nil -> certs
      end

    proof =
      IO.iodata_to_binary([
        <<0xA3>>,
        text("fmt"),
        text("apple-appattest"),
        text("attStmt"),
        <<0xA2>>,
        text("x5c"),
        <<0x82>>,
        Enum.map(certs, &bytes/1),
        text("receipt"),
        bytes(<<0>>),
        text("authData"),
        bytes(auth_data)
      ])

    {proof, root, key_id, public_key}
  end

  defp assertion(counter, flags, extensions) do
    {public_key, private_key} = :crypto.generate_key(:ecdh, :secp256r1)
    auth_data = <<:crypto.hash(:sha256, @app_id)::binary, flags, counter::32, extensions::binary>>
    nonce = :crypto.hash(:sha256, auth_data <> @client_hash)
    signature = :crypto.sign(:ecdsa, :sha256, nonce, [private_key, :secp256r1])

    proof =
      IO.iodata_to_binary([
        <<0xA2>>,
        text("signature"),
        bytes(signature),
        text("authenticatorData"),
        bytes(auth_data)
      ])

    {proof, public_key}
  end

  defp cose_key(<<4, x::binary-size(32), y::binary-size(32)>>),
    do: <<0xA5, 1, 2, 3, 0x26, 0x20, 1, 0x21, 0x58, 32, x::binary, 0x22, 0x58, 32, y::binary>>

  defp extensions(category, version \\ "1") do
    <<0xA2, text("apple_bundle_version_01")::binary, text(version)::binary,
      text("apple_validation_category_01")::binary, 0x44, category::little-32>>
  end

  defp text(value) when byte_size(value) < 24, do: <<0x60 + byte_size(value), value::binary>>
  defp text(value), do: <<0x78, byte_size(value), value::binary>>

  defp bytes(value) when byte_size(value) < 24, do: <<0x40 + byte_size(value), value::binary>>
  defp bytes(value) when byte_size(value) < 256, do: <<0x58, byte_size(value), value::binary>>
  defp bytes(value), do: <<0x59, byte_size(value)::16, value::binary>>
end
