defmodule Convergence.Sync.AppAttest do
  @moduledoc false

  alias Convergence.Sync.AppAttest.CBOR

  require Record

  Record.defrecordp(
    :certificate,
    :OTPCertificate,
    Record.extract(:OTPCertificate, from_lib: "public_key/include/public_key.hrl")
  )

  Record.defrecordp(
    :tbs_certificate,
    :OTPTBSCertificate,
    Record.extract(:OTPTBSCertificate, from_lib: "public_key/include/public_key.hrl")
  )

  # https://www.apple.com/certificateauthority/private
  @root_file Path.expand("../../../priv/certificates/apple_app_attestation_root_ca.pem", __DIR__)
  @external_resource @root_file
  [{:Certificate, root_cert, :not_encrypted}] =
    @root_file |> File.read!() |> :public_key.pem_decode()

  @root_cert root_cert

  @development_aaguid "appattestdevelop"
  @production_aaguid <<"appattest", 0::56>>
  @ec_public_key {1, 2, 840, 10045, 2, 1}
  @p256_curve {:namedCurve, {1, 2, 840, 10045, 3, 1, 7}}
  @nonce_oid {1, 2, 840, 113_635, 100, 8, 2}

  def verify_attestation(attestation, client_data_hash, key_id, app_id, environment) do
    verify_attestation_with_root(
      attestation,
      client_data_hash,
      key_id,
      app_id,
      environment,
      @root_cert
    )
  end

  @doc false
  def verify_attestation_with_root(
        attestation,
        <<_::256>> = client_data_hash,
        <<_::256>> = key_id,
        app_id,
        environment,
        root_cert
      )
      when is_binary(app_id) and environment in [:development, :production] do
    with {:ok,
          %{
            "fmt" => "apple-appattest",
            "authData" => {:bytes, auth_data},
            "attStmt" =>
              %{
                "x5c" => [{:bytes, leaf}, {:bytes, intermediate}],
                "receipt" => {:bytes, receipt}
              } = statement
          } = object}
         when map_size(object) == 3 and map_size(statement) == 2 and byte_size(receipt) > 0 <-
           CBOR.decode(attestation),
         {:ok, public_key} <- attested_key(auth_data, key_id, app_id, environment),
         true <- sha256(public_key) == key_id,
         nonce = sha256(auth_data <> client_data_hash),
         {:ok, ^public_key} <- verified_certificate_key(root_cert, intermediate, leaf, nonce) do
      {:ok, public_key}
    else
      _ -> {:error, :invalid_attestation}
    end
  end

  def verify_attestation_with_root(_, _, _, _, _, _), do: {:error, :invalid_attestation}

  def verify_assertion(assertion, <<_::256>> = client_data_hash, <<4, _::512>> = key, app_id)
      when is_binary(assertion) and byte_size(assertion) <= 2_048 and is_binary(app_id) do
    with {:ok,
          %{"signature" => {:bytes, signature}, "authenticatorData" => {:bytes, auth_data}} =
            object}
         when map_size(object) == 2 and byte_size(signature) in 8..72 <- CBOR.decode(assertion),
         <<rp_id::binary-size(32), flags, counter::32, extensions::binary>> when counter > 0 <-
           auth_data,
         true <- rp_id == sha256(app_id),
         true <- valid_assertion_extensions?(flags, extensions),
         true <- valid_signature?(signature, sha256(auth_data <> client_data_hash), key) do
      {:ok, counter}
    else
      _ -> {:error, :invalid_assertion}
    end
  end

  def verify_assertion(_, _, _, _), do: {:error, :invalid_assertion}

  defp attested_key(
         <<rp_id::binary-size(32), flags, 0::32, aaguid::binary-size(16), 32::16,
           credential_id::binary-size(32), rest::binary>>,
         credential_id,
         app_id,
         environment
       ) do
    with true <- rp_id == sha256(app_id) and aaguid == aaguid(environment),
         {:ok,
          %{1 => 2, 3 => -7, -1 => 1, -2 => {:bytes, <<x::256>>}, -3 => {:bytes, <<y::256>>}} =
            cose_key, extensions}
         when map_size(cose_key) == 5 <- CBOR.decode_prefix(rest),
         true <- valid_attestation_extensions?(flags, extensions, environment) do
      {:ok, <<4, x::256, y::256>>}
    end
  end

  defp attested_key(_, _, _, _), do: :error

  defp aaguid(:development), do: @development_aaguid
  defp aaguid(:production), do: @production_aaguid

  defp valid_attestation_extensions?(0x40, <<>>, _environment), do: true

  # Apple's validation sample includes an extension map without setting the extension flag.
  defp valid_attestation_extensions?(flags, extensions, environment) when flags in [0x40, 0xC0],
    do: valid_extensions?(extensions, environment)

  defp valid_attestation_extensions?(_, _, _), do: false

  # Apple sets the credential flag on assertions even though they omit the credential data.
  defp valid_assertion_extensions?(flags, <<>>) when flags in [0x00, 0x40], do: true

  defp valid_assertion_extensions?(flags, extensions) when flags in [0x80, 0xC0],
    do: valid_extensions?(extensions, :production)

  defp valid_assertion_extensions?(_, _), do: false

  defp valid_extensions?(extensions, environment) do
    with {:ok,
          %{
            "apple_bundle_version_01" => version,
            "apple_validation_category_01" => {:bytes, <<category::little-32>>}
          }}
         when is_binary(version) and byte_size(version) > 0 <- CBOR.decode(extensions) do
      # Development signing can use Apple's production servers through the entitlement.
      case environment do
        :development -> category == 3
        :production -> category in [2, 3, 4, 5]
      end
    else
      _ -> false
    end
  end

  defp verified_certificate_key(root, intermediate, leaf, nonce) do
    with {:ok, {{@ec_public_key, {:ECPoint, <<4, _::512>> = public_key}, @p256_curve}, _}} <-
           :public_key.pkix_path_validation(root, [intermediate, leaf], max_path_length: 1),
         certificate(tbsCertificate: tbs_certificate(extensions: extensions)) <-
           :public_key.pkix_decode_cert(leaf, :otp),
         true <- nonce_extension_matches?(extensions, nonce) do
      {:ok, public_key}
    else
      _ -> :error
    end
  rescue
    _ -> :error
  end

  defp nonce_extension_matches?(extensions, nonce) when is_list(extensions) do
    # DER sequence containing a context-specific wrapper around one 32-byte octet string.
    case for {:Extension, @nonce_oid, _, value} <- extensions, do: value do
      [<<0x30, 0x24, 0xA1, 0x22, 0x04, 32, ^nonce::binary-size(32)>>] -> true
      _ -> false
    end
  end

  defp nonce_extension_matches?(_, _), do: false

  defp valid_signature?(signature, nonce, key) do
    :crypto.verify(:ecdsa, :sha256, nonce, signature, [key, :secp256r1])
  rescue
    _ -> false
  end

  defp sha256(data), do: :crypto.hash(:sha256, data)
end
