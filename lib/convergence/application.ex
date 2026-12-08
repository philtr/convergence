defmodule Convergence.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      ConvergenceWeb.Telemetry,
      Convergence.RoomRegistry,
      {DNSCluster, query: Application.get_env(:convergence, :dns_cluster_query) || :ignore},
      {Phoenix.PubSub, name: Convergence.PubSub},
      # Start a worker by calling: Convergence.Worker.start_link(arg)
      # {Convergence.Worker, arg},
      # Start to serve requests, typically the last entry
      ConvergenceWeb.Endpoint
    ]

    children =
      if Application.fetch_env!(:convergence, :sync_enabled) do
        [Convergence.Repo | sync_workers()] ++ children
      else
        children
      end

    # See https://hexdocs.pm/elixir/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: Convergence.Supervisor]
    Supervisor.start_link(children, opts)
  end

  defp sync_workers do
    if Application.get_env(:convergence, :sync_maintenance, true) do
      [Convergence.Sync.Maintenance]
    else
      []
    end
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    ConvergenceWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
