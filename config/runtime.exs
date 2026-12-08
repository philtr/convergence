import Config

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

# ## Using releases
#
# If you use `mix release`, you need to explicitly enable the server
# by passing the PHX_SERVER=true when you start it:
#
#     PHX_SERVER=true bin/convergence start
#
# Alternatively, you can use `mix phx.gen.release` to generate a `bin/server`
# script that automatically sets the env var above.
if System.get_env("PHX_SERVER") do
  config :convergence, ConvergenceWeb.Endpoint, server: true
end

config :convergence, ConvergenceWeb.Endpoint,
  http: [port: String.to_integer(System.get_env("PORT", "4000"))]

if cors_origins = System.get_env("CORS_ORIGINS") do
  config :convergence, cors_origins: cors_origins |> String.split(",", trim: true)
end

app_attest_mode =
  case System.get_env("SYNC_APP_ATTEST", "off") do
    "off" -> :off
    "development" -> :development
    "production" -> :production
    _ -> raise "SYNC_APP_ATTEST must be off, development, or production"
  end

config :convergence, :sync_app_attest, app_attest_mode

if config_env() == :test do
  config :convergence, sync_enabled: true

  config :convergence, Convergence.Repo,
    url:
      System.get_env(
        "SYNC_TEST_DATABASE_URL",
        "ecto://postgres:postgres@localhost/convergence_test"
      ),
    pool: Ecto.Adapters.SQL.Sandbox,
    pool_size: 10,
    log: false
else
  if database_url = System.get_env("DATABASE_URL") do
    config :convergence, sync_enabled: true

    config :convergence, Convergence.Repo,
      url: database_url,
      pool_size: String.to_integer(System.get_env("POOL_SIZE", "10")),
      log: false

    if config_env() == :prod do
      config :convergence, Convergence.Mailer,
        adapter: Swoosh.Adapters.Resend,
        api_key: System.fetch_env!("RESEND_API_KEY")

      config :convergence, :sync_from, System.fetch_env!("SYNC_FROM")
    end
  else
    if app_attest_mode != :off do
      raise "DATABASE_URL is required when SYNC_APP_ATTEST is enabled"
    end
  end
end

if config_env() == :prod do
  # The secret key base is used to sign/encrypt cookies and other secrets.
  # A default value is used in config/dev.exs and config/test.exs but you
  # want to use a different value for prod and you most likely don't want
  # to check this value into version control, so we use an environment
  # variable instead.
  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  host = System.get_env("PHX_HOST") || "example.com"

  config :convergence, :dns_cluster_query, System.get_env("DNS_CLUSTER_QUERY")

  check_origin =
    System.get_env("CHECK_ORIGINS") ||
      raise """
      environment variable CHECK_ORIGINS is missing.
      Provide a comma-separated list of allowed origins, for example:
      https://example.com,https://sync.example.com
      """

  check_origin = check_origin |> String.split(",", trim: true)

  config :convergence, ConvergenceWeb.Endpoint,
    url: [host: host, port: 443, scheme: "https"],
    http: [
      # Enable IPv6 and bind on all interfaces.
      # Set it to  {0, 0, 0, 0, 0, 0, 0, 1} for local network only access.
      # See the documentation on https://hexdocs.pm/bandit/Bandit.html#t:options/0
      # for details about using IPv6 vs IPv4 and loopback vs public addresses.
      ip: {0, 0, 0, 0, 0, 0, 0, 0}
    ],
    check_origin: check_origin,
    secret_key_base: secret_key_base

  # ## SSL Support
  #
  # To get SSL working, you will need to add the `https` key
  # to your endpoint configuration:
  #
  #     config :convergence, ConvergenceWeb.Endpoint,
  #       https: [
  #         ...,
  #         port: 443,
  #         cipher_suite: :strong,
  #         keyfile: System.get_env("SOME_APP_SSL_KEY_PATH"),
  #         certfile: System.get_env("SOME_APP_SSL_CERT_PATH")
  #       ]
  #
  # The `cipher_suite` is set to `:strong` to support only the
  # latest and more secure SSL ciphers. This means old browsers
  # and clients may not be supported. You can set it to
  # `:compatible` for wider support.
  #
  # `:keyfile` and `:certfile` expect an absolute path to the key
  # and cert in disk or a relative path inside priv, for example
  # "priv/ssl/server.key". For all supported SSL configuration
  # options, see https://hexdocs.pm/plug/Plug.SSL.html#configure/1
  #
  # We also recommend setting `force_ssl` in your config/prod.exs,
  # ensuring no data is ever sent via http, always redirecting to https:
  #
  #     config :convergence, ConvergenceWeb.Endpoint,
  #       force_ssl: [hsts: true]
  #
  # Check `Plug.SSL` for all available options in `force_ssl`.

  # ## Configuring the mailer
  #
  # In production you need to configure the mailer to use a different adapter.
  # Here is an example configuration for Mailgun:
  #
  #     config :convergence, Convergence.Mailer,
  #       adapter: Swoosh.Adapters.Mailgun,
  #       api_key: System.get_env("MAILGUN_API_KEY"),
  #       domain: System.get_env("MAILGUN_DOMAIN")
  #
  # Most non-SMTP adapters require an API client. Swoosh supports Req, Hackney,
  # and Finch out-of-the-box. This configuration is typically done at
  # compile-time in your config/prod.exs:
  #
  #     config :swoosh, :api_client, Swoosh.ApiClient.Req
  #
  # See https://hexdocs.pm/swoosh/Swoosh.html#module-installation for details.
end
