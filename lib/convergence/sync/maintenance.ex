defmodule Convergence.Sync.Maintenance do
  @moduledoc false

  use GenServer

  alias Convergence.Sync.Auth

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil)

  @impl true
  def init(nil) do
    schedule()
    {:ok, nil}
  end

  @impl true
  def handle_info(:prune, nil) do
    :ok = Auth.prune_expired()
    schedule()
    {:noreply, nil}
  end

  defp schedule, do: Process.send_after(self(), :prune, :timer.minutes(1))
end
