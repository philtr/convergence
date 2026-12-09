defmodule ConvergenceWeb.Router do
  use ConvergenceWeb, :router

  pipeline :api do
    plug :accepts, ["json"]
  end

  pipeline :sync do
    plug ConvergenceWeb.SyncRequest
  end

  pipeline :sync_session do
    plug :authenticate_sync
  end

  pipeline :sync_json do
    plug :require_sync_json
  end

  scope "/api/v1/auth", ConvergenceWeb do
    pipe_through [:api, :sync, :sync_json]

    post "/challenges", SyncAuthController, :challenge, log: false
    post "/attest", SyncAuthController, :attest, log: false
    post "/codes", SyncAuthController, :request_code, log: false
    post "/verify", SyncAuthController, :verify_code, log: false
    post "/refresh", SyncAuthController, :refresh, log: false
    post "/revoke", SyncAuthController, :revoke, log: false
  end

  scope "/api/v1", ConvergenceWeb do
    pipe_through [:api, :sync, :sync_session]

    get "/datasets", SyncController, :index, log: false
    get "/datasets/:dataset_id/pull", SyncController, :pull, log: false
    get "/datasets/:dataset_id/schema", SyncSchemaController, :show, log: false
    delete "/datasets/:dataset_id", SyncController, :delete, log: false
    get "/datasets/:dataset_id/invitations", SyncController, :dataset_invitations, log: false
    delete "/datasets/:dataset_id/invitations/:invitation_id", SyncController, :revoke, log: false
    get "/datasets/:dataset_id/members", SyncController, :members, log: false
    delete "/datasets/:dataset_id/members/:user_id", SyncController, :remove_member, log: false
    get "/datasets/:dataset_id/agent-tokens", AgentTokenController, :index, log: false

    delete "/datasets/:dataset_id/agent-tokens/:token_id", AgentTokenController, :revoke,
      log: false

    get "/datasets/:dataset_id/agent-tokens/:token_id/audit", AgentTokenController, :audit,
      log: false

    get "/invitations", SyncController, :invitations, log: false
  end

  scope "/api/v1", ConvergenceWeb do
    pipe_through [:api, :sync, :sync_json, :sync_session]

    post "/datasets", SyncController, :create, log: false
    post "/datasets/:dataset_id/push", SyncController, :push, log: false
    put "/datasets/:dataset_id/schema", SyncSchemaController, :publish, log: false
    post "/datasets/:dataset_id/invitations", SyncController, :invite, log: false
    patch "/datasets/:dataset_id/members/:user_id", SyncController, :update_member, log: false
    post "/invitations/:invitation_id/accept", SyncController, :accept, log: false
    post "/datasets/:dataset_id/agent-tokens", AgentTokenController, :create, log: false
  end

  defp authenticate_sync(conn, opts), do: ConvergenceWeb.SyncRequest.authenticate(conn, opts)
  defp require_sync_json(conn, opts), do: ConvergenceWeb.SyncRequest.require_json(conn, opts)

  scope "/", ConvergenceWeb do
    pipe_through :sync

    post "/mcp", AgentMcpController, :post, log: false
    get "/mcp", AgentMcpController, :unsupported, log: false
    delete "/mcp", AgentMcpController, :unsupported, log: false
  end

  scope "/", ConvergenceWeb do
    pipe_through :api

    get "/healthz", HealthController, :show
  end

  scope "/api", ConvergenceWeb do
    pipe_through :api

    get "/rooms/:room_id", RoomController, :show
    put "/rooms/:room_id", RoomController, :upsert
  end

  # Enable LiveDashboard and Swoosh mailbox preview in development
  if Application.compile_env(:convergence, :dev_routes) do
    # If you want to use the LiveDashboard in production, you should put
    # it behind authentication and allow only admins to access it.
    # If your application does not have an admins-only section yet,
    # you can use Plug.BasicAuth to set up some basic authentication
    # as long as you are also using SSL (which you should anyway).
    import Phoenix.LiveDashboard.Router

    scope "/dev" do
      pipe_through [:fetch_session, :protect_from_forgery]

      live_dashboard "/dashboard", metrics: ConvergenceWeb.Telemetry
      forward "/mailbox", Plug.Swoosh.MailboxPreview
    end
  end
end
