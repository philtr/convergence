defmodule Convergence.Sync.Auth do
  @moduledoc """
  Signs users into registered sync apps and manages their device-bound sessions.
  """

  import Ecto.Query

  alias Convergence.Repo
  alias Convergence.Sync.{AppAttest, Email}
  alias Convergence.Sync.Auth.{App, Challenge, DeviceKey, EmailCode, RefreshToken, Session, User}

  @code_lifetime 10 * 60
  @challenge_lifetime 5 * 60
  @access_lifetime 15 * 60
  @session_lifetime 90 * 24 * 60 * 60
  @code_attempts 5
  @prune_batch 1_000

  def register_app(attrs) when is_map(attrs) do
    %App{}
    |> App.changeset(attrs, attest_mode() != :off)
    |> Repo.insert()
    |> app_result()
  end

  def register_app(_attrs), do: {:error, :invalid_app}

  def configure_apple_identity(id, prefix, bundle_id) do
    with {:ok, app} <- fetch_app(id) do
      Repo.transact(fn ->
        case Repo.one(from row in App, where: row.id == ^app.id, lock: "FOR UPDATE") do
          %App{apple_app_id_prefix: nil, bundle_id: nil} = app ->
            app |> App.identity_changeset(prefix, bundle_id) |> Repo.update() |> app_result()

          %App{apple_app_id_prefix: ^prefix, bundle_id: ^bundle_id} = app ->
            {:ok, app}

          %App{} ->
            {:error, :app_exists}

          nil ->
            {:error, :not_found}
        end
      end)
    end
  end

  def challenge(app_id, ip) do
    with {:ok, _mode} <- enabled_attest_mode(),
         {:ok, app} <- fetch_app(app_id),
         {:ok, _identity} <- identity(app),
         :ok <- rate_limit("challenge-ip", app.id, ip, 120, 60) do
      value = :crypto.strong_rand_bytes(32)

      Repo.insert!(%Challenge{
        app_id: app.id,
        digest: digest(value),
        expires_at: DateTime.add(now(), @challenge_lifetime)
      })

      {:ok, %{challenge: encode(value)}}
    end
  end

  def attest(app_id, params) when is_map(params) do
    with {:ok, mode} <- enabled_attest_mode(),
         {:ok, app} <- fetch_app(app_id),
         {:ok, identity} <- identity(app),
         {:ok, raw_challenge} <- decode(params["challenge"], 32),
         {:ok, key_id} <- decode(params["key_id"], 32),
         {:ok, attestation} <- decode_blob(params["attestation"], 16_384),
         challenge_digest = digest(raw_challenge),
         :ok <- use_challenge(app.id, challenge_digest),
         {:ok, public_key} <-
           AppAttest.verify_attestation(attestation, challenge_digest, key_id, identity, mode),
         {1, _} <- insert_device_key(app.id, key_id, public_key, mode) do
      :ok
    else
      {:error, :not_found} -> {:error, :not_found}
      _ -> {:error, :invalid_attestation}
    end
  end

  def attest(_app_id, _params), do: {:error, :invalid_attestation}

  def request_code(app_id, email, ip, proof) do
    with {:ok, email} <- normalize_email(email),
         {:ok, app} <- fetch_app(app_id),
         {:ok, device_id} <- prove_device(app.id, proof, :any),
         :ok <- rate_limit("code-ip", app.id, ip, 20, 15 * 60),
         :ok <- rate_limit("code-email", app.id, email, 5, 15 * 60) do
      send_code(app, device_id, email)
    end
  end

  def verify_code(app_id, id, code, proof) do
    with true <- code_format?(code),
         {:ok, id} <- Ecto.UUID.cast(id),
         %EmailCode{app_id: ^app_id} = stored <- Repo.get(EmailCode, id),
         {:ok, _device_id} <- prove_device(app_id, proof, stored.device_id) do
      {:ok, result} = Repo.transaction(fn -> verify_email_code(id, code) end)
      result
    else
      {:error, :invalid_assertion} = error -> error
      _ -> {:error, :invalid_code}
    end
  end

  def authenticate(token, proof) do
    with {:ok, session} <- access_session(token),
         {:ok, _device_id} <- prove_device(session.app_id, proof, session.device_id),
         %User{} = user <- Repo.get(User, session.user_id) do
      {:ok, %{app_id: session.app_id, user_id: user.id, email: user.email}}
    else
      nil -> {:error, :unauthorized}
      {:error, _} = error -> error
    end
  end

  def refresh(token, proof), do: with_refresh_session(token, proof, &rotate_refresh/3)
  def revoke(token, proof), do: with_refresh_session(token, proof, &disable_session/3)

  def rate_limit_invite(app_id, user_id), do: rate_limit("invite", app_id, user_id, 15, 60 * 60)
  def rate_limit_agent(app_id, grant_id), do: rate_limit("agent", app_id, grant_id, 120, 60)

  def prune_expired do
    time = now()
    prune(Challenge, time, :digest)
    prune(EmailCode, time, :id)
    prune(RefreshToken, time, :digest)
    prune(Session, time, :id)
    prune("sync_auth_limits", DateTime.to_unix(time), :digest)
    :ok
  end

  def normalize_email(email) when is_binary(email) and byte_size(email) <= 320 do
    if String.valid?(email) do
      email = email |> String.trim() |> String.downcase()

      if byte_size(email) <= 254 and
           Regex.match?(~r/\A[^\s\p{C}@,<>:;]+@[^\s\p{C}@,<>:;]+\.[^\s\p{C}@,<>:;.]+\z/u, email) do
        {:ok, email}
      else
        {:error, :invalid_request}
      end
    else
      {:error, :invalid_request}
    end
  end

  def normalize_email(_email), do: {:error, :invalid_request}

  defp fetch_app(id) when is_binary(id) and byte_size(id) in 1..64 do
    if Regex.match?(~r/\A[a-z0-9][a-z0-9_-]*\z/, id) do
      case Repo.get(App, id) do
        nil -> {:error, :not_found}
        app -> {:ok, app}
      end
    else
      {:error, :invalid_request}
    end
  end

  defp fetch_app(_id), do: {:error, :invalid_request}

  defp app_result({:ok, app}), do: {:ok, app}

  defp app_result({:error, %{errors: errors}}) do
    if Enum.any?(errors, fn {_field, {_message, meta}} -> meta[:constraint] == :unique end) do
      {:error, :app_exists}
    else
      {:error, :invalid_app}
    end
  end

  defp send_code(app, device_id, email) do
    id = Ecto.UUID.generate()
    code = generate_code()

    stored =
      Repo.insert!(%EmailCode{
        id: id,
        app_id: app.id,
        device_id: device_id,
        digest: sign_code(id, code),
        email: email,
        expires_at: DateTime.add(now(), @code_lifetime)
      })

    case Email.sign_in(email, app.display_name, code) do
      {:ok, _} ->
        {:ok, %{id: id}}

      {:error, _} ->
        Repo.delete(stored)
        {:error, :delivery_failed}
    end
  end

  defp verify_email_code(id, code) do
    time = now()

    stored =
      Repo.one(
        from row in EmailCode,
          where: row.id == ^id and row.expires_at > ^time and row.attempts < @code_attempts,
          lock: "FOR UPDATE"
      )

    cond do
      is_nil(stored) ->
        {:error, :invalid_code}

      Plug.Crypto.secure_compare(stored.digest, sign_code(id, code)) ->
        Repo.delete!(stored)
        user = find_or_create_user(stored.app_id, stored.email)
        session = %Session{app_id: user.app_id, device_id: stored.device_id, user_id: user.id}
        issue_tokens(session, time)

      true ->
        stored |> Ecto.Changeset.change(attempts: stored.attempts + 1) |> Repo.update!()
        {:error, :invalid_code}
    end
  end

  defp find_or_create_user(app_id, email) do
    Repo.insert!(%User{app_id: app_id, email: email},
      on_conflict: [set: [email: email]],
      conflict_target: [:app_id, :email],
      returning: true
    )
  end

  defp access_session(token) do
    time = now()

    with {:ok, digest} <- token_digest(token),
         %Session{} = session <-
           Repo.one(
             from row in Session,
               where:
                 row.access_digest == ^digest and is_nil(row.revoked_at) and
                   row.access_expires_at > ^time and row.expires_at > ^time
           ) do
      {:ok, session}
    else
      _ -> {:error, :unauthorized}
    end
  end

  defp with_refresh_session(token, proof, callback) do
    with {:ok, digest} <- token_digest(token),
         %RefreshToken{session_id: session_id} <- Repo.get(RefreshToken, digest),
         %Session{} = session <- Repo.get(Session, session_id),
         {:ok, _device_id} <- prove_device(session.app_id, proof, session.device_id) do
      {:ok, result} =
        Repo.transaction(fn -> use_refresh_session(session_id, digest, callback) end)

      result
    else
      {:error, :invalid_assertion} = error -> error
      _ -> {:error, :unauthorized}
    end
  end

  defp use_refresh_session(session_id, digest, callback) do
    session =
      Repo.one(from row in Session, where: row.id == ^session_id, lock: "FOR UPDATE")

    refresh = Repo.get(RefreshToken, digest)
    time = now()

    cond do
      is_nil(session) or is_nil(refresh) or not is_nil(session.revoked_at) ->
        {:error, :unauthorized}

      DateTime.compare(session.expires_at, time) != :gt or
          DateTime.compare(refresh.expires_at, time) != :gt ->
        {:error, :unauthorized}

      true ->
        callback.(session, refresh, time)
    end
  end

  defp rotate_refresh(session, %RefreshToken{used_at: nil} = refresh, time) do
    refresh |> Ecto.Changeset.change(used_at: time) |> Repo.update!()
    issue_tokens(session, time)
  end

  defp rotate_refresh(session, _refresh, time) do
    revoke_session(session, time)
    {:error, :unauthorized}
  end

  defp disable_session(session, %RefreshToken{used_at: nil}, time) do
    revoke_session(session, time)
    :ok
  end

  defp disable_session(_session, _refresh, _time), do: {:error, :unauthorized}

  defp revoke_session(session, time) do
    session |> Ecto.Changeset.change(revoked_at: time) |> Repo.update!()
  end

  defp issue_tokens(session, time) do
    access = :crypto.strong_rand_bytes(32)
    refresh = :crypto.strong_rand_bytes(32)
    expires_at = DateTime.add(time, @session_lifetime)

    session =
      session
      |> Ecto.Changeset.change(
        access_digest: digest(access),
        access_expires_at: DateTime.add(time, @access_lifetime),
        expires_at: expires_at
      )
      |> Repo.insert_or_update!()

    Repo.insert!(%RefreshToken{
      session_id: session.id,
      digest: digest(refresh),
      expires_at: expires_at
    })

    {:ok,
     %{
       app_id: session.app_id,
       user_id: session.user_id,
       access_token: encode(access),
       refresh_token: encode(refresh),
       expires_in: @access_lifetime
     }}
  end

  defp use_challenge(app_id, digest) do
    time = now()

    case Repo.delete_all(
           from row in Challenge,
             where: row.digest == ^digest and row.app_id == ^app_id and row.expires_at > ^time
         ) do
      {1, _} -> :ok
      {0, _} -> {:error, :invalid_assertion}
    end
  end

  defp insert_device_key(app_id, key_id, public_key, mode) do
    time = now()

    Repo.insert_all(
      DeviceKey,
      [
        %{
          id: Ecto.UUID.generate(),
          app_id: app_id,
          key_id: key_id,
          public_key: public_key,
          mode: mode,
          inserted_at: time,
          updated_at: time
        }
      ],
      conflict_target: [:app_id, :key_id],
      on_conflict: :nothing
    )
  end

  defp prove_device(app_id, proof, expected_device_id) do
    case attest_mode() do
      :off when expected_device_id in [:any, nil] ->
        {:ok, nil}

      mode when mode in [:development, :production] ->
        Repo.transact(fn -> verify_assertion(app_id, proof, expected_device_id, mode) end)

      _ ->
        {:error, :invalid_assertion}
    end
  end

  defp verify_assertion(
         app_id,
         %{key_id: key, challenge: challenge, assertion: assertion, request: request},
         expected_device_id,
         mode
       )
       when is_binary(request) do
    with {:ok, key_id} <- decode(key, 32),
         {:ok, raw_challenge} <- decode(challenge, 32),
         true <- String.starts_with?(request, "v1\n" <> challenge <> "\n"),
         {:ok, assertion} <- decode_blob(assertion, 2048),
         {:ok, app} <- fetch_app(app_id),
         {:ok, identity} <- identity(app),
         %DeviceKey{mode: ^mode} = device <- lock_device_key(app.id, key_id),
         true <- expected_device_id in [:any, device.id],
         :ok <- use_challenge(app.id, digest(raw_challenge)),
         {:ok, counter} <-
           AppAttest.verify_assertion(assertion, digest(request), device.public_key, identity),
         true <- counter > device.counter do
      device |> Ecto.Changeset.change(counter: counter) |> Repo.update!()
      {:ok, device.id}
    else
      _ -> {:error, :invalid_assertion}
    end
  end

  defp verify_assertion(_app_id, _proof, _expected, _mode), do: {:error, :invalid_assertion}

  defp lock_device_key(app_id, key_id) do
    Repo.one(
      from row in DeviceKey,
        where: row.app_id == ^app_id and row.key_id == ^key_id,
        lock: "FOR UPDATE"
    )
  end

  defp rate_limit(action, app_id, key, limit, lifetime) when is_binary(key) do
    time = System.system_time(:second)
    bucket = mac("sync-rate-limit:" <> action <> ":" <> app_id <> ":" <> key)

    result =
      Repo.query!(
        """
        INSERT INTO sync_auth_limits AS rate (digest, count, expires_at)
        VALUES ($1, 1, $2::bigint + $3::bigint)
        ON CONFLICT (digest) DO UPDATE SET
          count = CASE WHEN rate.expires_at <= $2 THEN 1 ELSE rate.count + 1 END,
          expires_at = CASE WHEN rate.expires_at <= $2 THEN EXCLUDED.expires_at ELSE rate.expires_at END
        WHERE rate.expires_at <= $2 OR rate.count < $4
        """,
        [bucket, time, lifetime, limit]
      )

    case result.num_rows do
      1 -> :ok
      0 -> {:error, :rate_limited}
    end
  end

  defp rate_limit(_action, _app_id, _key, _limit, _lifetime), do: {:error, :invalid_request}

  defp prune(table, time, key) do
    expired =
      from row in table,
        where: row.expires_at <= ^time,
        order_by: row.expires_at,
        limit: @prune_batch,
        lock: "FOR UPDATE SKIP LOCKED",
        select: field(row, ^key)

    Repo.delete_all(from row in table, where: field(row, ^key) in subquery(expired))
  end

  defp identity(%App{apple_app_id_prefix: prefix, bundle_id: bundle_id})
       when is_binary(prefix) and is_binary(bundle_id),
       do: {:ok, prefix <> "." <> bundle_id}

  defp identity(_app), do: {:error, :invalid_app}

  defp code_format?(code) when is_binary(code) and byte_size(code) == 8,
    do: Regex.match?(~r/\A[0-9]{8}\z/, code)

  defp code_format?(_code), do: false

  defp generate_code do
    <<number::32>> = :crypto.strong_rand_bytes(4)

    if number < 4_200_000_000 do
      number |> rem(100_000_000) |> Integer.to_string() |> String.pad_leading(8, "0")
    else
      generate_code()
    end
  end

  defp sign_code(id, code), do: mac("sync-email-code:" <> id <> ":" <> code)

  defp mac(value) do
    :crypto.mac(:hmac, :sha256, ConvergenceWeb.Endpoint.config(:secret_key_base), value)
  end

  defp digest(value), do: :crypto.hash(:sha256, value)

  defp token_digest(token) do
    with {:ok, raw} <- decode(token, 32), do: {:ok, digest(raw)}
  end

  defp encode(value), do: Base.url_encode64(value, padding: false)

  defp decode(value, bytes) do
    with {:ok, decoded} <- decode_blob(value, div(4 * bytes + 2, 3)),
         true <- byte_size(decoded) == bytes do
      {:ok, decoded}
    else
      _ -> :error
    end
  end

  defp decode_blob(value, max) when is_binary(value) and byte_size(value) in 1..max//1 do
    with {:ok, raw} <- Base.url_decode64(value, padding: false),
         ^value <- encode(raw) do
      {:ok, raw}
    else
      _ -> :error
    end
  end

  defp decode_blob(_value, _max), do: :error

  defp enabled_attest_mode do
    case attest_mode() do
      mode when mode in [:development, :production] -> {:ok, mode}
      _ -> {:error, :not_found}
    end
  end

  defp attest_mode, do: Application.get_env(:convergence, :sync_app_attest, :production)
  defp now, do: DateTime.utc_now(:second)
end
