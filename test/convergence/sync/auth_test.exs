defmodule Convergence.Sync.AuthTest do
  use Convergence.DataCase, async: true

  alias Convergence.Repo
  alias Convergence.Sync.Auth

  @app_attrs %{
    id: "garden",
    display_name: "Garden",
    apple_app_id_prefix: "A123456789",
    bundle_id: "com.example.garden"
  }
  @email "gardener@example.org"
  @ip "192.0.2.4"

  setup do
    assert {:ok, %{id: "garden"}} = Auth.register_app(@app_attrs)
    :ok
  end

  test "registration requires a valid app identity and rejects duplicate ids" do
    assert {:error, :invalid_app} = Auth.register_app(%{@app_attrs | id: "../garden"})
    assert {:error, :invalid_app} = Auth.register_app(%{@app_attrs | apple_app_id_prefix: "ABC"})
    assert {:error, :app_exists} = Auth.register_app(@app_attrs)
  end

  test "an app created with attestation off can add its Apple identity once" do
    assert {:ok, %{apple_app_id_prefix: nil, bundle_id: nil}} =
             Auth.register_app(%{id: "journal", display_name: "Journal"})

    assert Auth.challenge("journal", @ip) == {:error, :not_found}

    assert {:ok, %{apple_app_id_prefix: "A123456789", bundle_id: "com.example.journal"}} =
             Auth.configure_apple_identity("journal", "A123456789", "com.example.journal")

    assert Auth.configure_apple_identity("journal", "A123456789", "com.example.other") ==
             {:error, :app_exists}
  end

  test "a code verifies once, and repeated sign-ins return the same user" do
    {id, code} = request_code("  GARDENER@example.org ")

    assert {:ok, tokens} = Auth.verify_code("garden", id, code, nil)

    assert %{app_id: "garden", user_id: user_id, access_token: access, refresh_token: refresh} =
             tokens

    assert access != refresh

    assert Auth.authenticate(access, nil) ==
             {:ok, %{app_id: "garden", user_id: user_id, email: @email}}

    assert Auth.authenticate(refresh, nil) == {:error, :unauthorized}
    assert Auth.verify_code("garden", id, code, nil) == {:error, :invalid_code}

    {new_id, new_code} = request_code(@email)
    assert {:ok, %{user_id: ^user_id}} = Auth.verify_code("garden", new_id, new_code, nil)
  end

  test "a code and account belong to one app" do
    assert {:ok, _} =
             Auth.register_app(%{@app_attrs | id: "journal", bundle_id: "com.example.journal"})

    {id, code} = request_code(@email)
    assert Auth.verify_code("journal", id, code, nil) == {:error, :invalid_code}
    assert {:ok, %{user_id: garden_user}} = Auth.verify_code("garden", id, code, nil)

    {journal_id, journal_code} = request_code(@email, app_id: "journal")

    assert {:ok, %{user_id: journal_user}} =
             Auth.verify_code("journal", journal_id, journal_code, nil)

    assert garden_user != journal_user
  end

  test "expired codes and codes with five incorrect guesses cannot sign in" do
    {id, code} = request_code(@email)
    wrong_code = if code == "00000000", do: "11111111", else: "00000000"

    for _ <- 1..5 do
      assert Auth.verify_code("garden", id, wrong_code, nil) == {:error, :invalid_code}
    end

    assert Auth.verify_code("garden", id, code, nil) == {:error, :invalid_code}

    {expired_id, expired_code} = request_code(@email)

    Repo.query!(
      "UPDATE sync_email_codes SET expires_at = (NOW() AT TIME ZONE 'UTC') - INTERVAL '1 second'"
    )

    assert Auth.verify_code("garden", expired_id, expired_code, nil) == {:error, :invalid_code}
  end

  test "both the email and IP limit code requests" do
    for ip_suffix <- 1..5 do
      request_code(@email, ip: "192.0.2.#{ip_suffix}")
    end

    assert Auth.request_code("garden", String.upcase(@email), "192.0.2.6", nil) ==
             {:error, :rate_limited}

    for n <- 1..20 do
      request_code("gardener#{n}@example.org", ip: "192.0.2.200")
    end

    assert Auth.request_code("garden", "other@example.org", "192.0.2.200", nil) ==
             {:error, :rate_limited}
  end

  test "refresh rotates both tokens and replay revokes the session" do
    {id, code} = request_code(@email)
    assert {:ok, tokens} = Auth.verify_code("garden", id, code, nil)
    assert {:ok, rotated} = Auth.refresh(tokens.refresh_token, nil)

    assert rotated.user_id == tokens.user_id
    assert rotated.access_token != tokens.access_token
    assert rotated.refresh_token != tokens.refresh_token
    assert Auth.authenticate(tokens.access_token, nil) == {:error, :unauthorized}
    assert {:ok, _} = Auth.authenticate(rotated.access_token, nil)
    assert Auth.refresh(tokens.refresh_token, nil) == {:error, :unauthorized}
    assert Auth.authenticate(rotated.access_token, nil) == {:error, :unauthorized}
    assert Auth.refresh(rotated.refresh_token, nil) == {:error, :unauthorized}
  end

  test "access expiration leaves refresh available until the session expires" do
    {id, code} = request_code(@email)
    assert {:ok, tokens} = Auth.verify_code("garden", id, code, nil)

    Repo.query!(
      "UPDATE sync_sessions SET access_expires_at = (NOW() AT TIME ZONE 'UTC') - INTERVAL '1 second'"
    )

    assert Auth.authenticate(tokens.access_token, nil) == {:error, :unauthorized}
    assert {:ok, rotated} = Auth.refresh(tokens.refresh_token, nil)

    Repo.query!(
      "UPDATE sync_sessions SET expires_at = (NOW() AT TIME ZONE 'UTC') - INTERVAL '1 second'"
    )

    assert Auth.authenticate(rotated.access_token, nil) == {:error, :unauthorized}
    assert Auth.refresh(rotated.refresh_token, nil) == {:error, :unauthorized}
  end

  test "refresh extends an active session by 90 days" do
    {id, code} = request_code(@email)
    assert {:ok, tokens} = Auth.verify_code("garden", id, code, nil)

    Repo.query!(
      "UPDATE sync_sessions SET expires_at = (NOW() AT TIME ZONE 'UTC') + INTERVAL '1 hour'"
    )

    assert {:ok, _rotated} = Auth.refresh(tokens.refresh_token, nil)

    assert %{rows: [[true]]} =
             Repo.query!(
               "SELECT expires_at > (NOW() AT TIME ZONE 'UTC') + INTERVAL '89 days' FROM sync_sessions"
             )
  end

  test "a current refresh token can revoke the session after access expires" do
    {id, code} = request_code(@email)
    assert {:ok, tokens} = Auth.verify_code("garden", id, code, nil)

    Repo.query!(
      "UPDATE sync_sessions SET access_expires_at = (NOW() AT TIME ZONE 'UTC') - INTERVAL '1 second'"
    )

    assert :ok = Auth.revoke(tokens.refresh_token, nil)
    assert Auth.authenticate(tokens.access_token, nil) == {:error, :unauthorized}
    assert Auth.refresh(tokens.refresh_token, nil) == {:error, :unauthorized}
  end

  test "invalid input and unknown credentials return controlled errors" do
    for email <- ["invalid", "invalid @example.org", "invalid\0@example.org", nil] do
      assert Auth.request_code("garden", email, @ip, nil) == {:error, :invalid_request}
    end

    assert Auth.request_code("unknown", @email, @ip, nil) == {:error, :not_found}
    assert Auth.verify_code("garden", "invalid", "12345678", nil) == {:error, :invalid_code}
    assert Auth.authenticate("invalid", nil) == {:error, :unauthorized}
    assert Auth.refresh("invalid", nil) == {:error, :unauthorized}
  end

  test "cleanup removes expired auth state and keeps unexpired refresh replay history" do
    {id, code} = request_code(@email)
    assert {:ok, tokens} = Auth.verify_code("garden", id, code, nil)
    assert {:ok, rotated} = Auth.refresh(tokens.refresh_token, nil)
    request_code(@email)

    Repo.query!(
      "UPDATE sync_email_codes SET expires_at = (NOW() AT TIME ZONE 'UTC') - INTERVAL '1 day'"
    )

    Repo.query!("UPDATE sync_auth_limits SET expires_at = 0")

    assert :ok = Auth.prune_expired()
    assert %{rows: [[0]]} = Repo.query!("SELECT count(*) FROM sync_email_codes")
    assert %{rows: [[0]]} = Repo.query!("SELECT count(*) FROM sync_auth_limits")
    assert Auth.refresh(tokens.refresh_token, nil) == {:error, :unauthorized}
    assert Auth.authenticate(rotated.access_token, nil) == {:error, :unauthorized}

    Repo.query!(
      "UPDATE sync_sessions SET expires_at = (NOW() AT TIME ZONE 'UTC') - INTERVAL '1 day'"
    )

    assert :ok = Auth.prune_expired()
    assert %{rows: [[0]]} = Repo.query!("SELECT count(*) FROM sync_sessions")
    assert %{rows: [[0]]} = Repo.query!("SELECT count(*) FROM sync_refresh_tokens")
  end

  defp request_code(email, opts \\ []) do
    app_id = Keyword.get(opts, :app_id, "garden")
    ip = Keyword.get(opts, :ip, @ip)
    assert {:ok, %{id: id}} = Auth.request_code(app_id, email, ip, nil)
    assert_receive {:email, %Swoosh.Email{text_body: body, to: [{_, recipient}]}}
    assert recipient == email |> String.trim() |> String.downcase()
    [code] = Regex.run(~r/\b[0-9]{8}\b/, body)
    {id, code}
  end
end
