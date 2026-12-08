defmodule ConvergenceWeb.RoomChannel do
  use ConvergenceWeb, :channel

  alias Convergence.RoomRegistry
  alias Convergence.RoomState

  require Logger

  def join("room:" <> room_id, _params, socket) do
    Logger.metadata(channel: "room", room_id: room_id, topic: "room:" <> room_id)
    Logger.info("channel.joined", event: :channel_joined)

    :ok = RoomRegistry.subscribe(room_id, self())

    room =
      case RoomRegistry.get_room(room_id) do
        {:ok, room} -> room
        :not_found -> RoomState.default_room(room_id)
      end

    send(self(), {:room_init, room})

    {:ok, assign(socket, :room_id, room_id)}
  end

  def handle_in("state:update", %{"state" => state}, socket) do
    room_id = socket.assigns.room_id

    Logger.info("channel.state_update", event: :channel_in, incoming_event: "state:update")

    with :ok <- RoomState.validate_state(state),
         :ok <- RoomState.validate_size(state) do
      {:ok, room} = RoomRegistry.put_room(room_id, state)
      Logger.info("channel.state_updated", event: :channel_state_updated)
      {:reply, {:ok, RoomState.room_response(room)}, socket}
    else
      {:error, :invalid_state} ->
        Logger.warning("channel.state_update.invalid_state", event: :channel_error)
        {:reply, {:error, %{error: "invalid_state"}}, socket}

      {:error, :payload_too_large} ->
        Logger.warning("channel.state_update.payload_too_large", event: :channel_error)
        {:reply, {:error, %{error: "payload_too_large"}}, socket}
    end
  end

  def handle_info({:room_init, room}, socket) do
    Logger.info("channel.room_init", event: :channel_room_init)
    push(socket, "state", RoomState.room_response(room))
    {:noreply, socket}
  end

  def handle_info({:room_update, room}, socket) do
    Logger.info("channel.room_update", event: :channel_room_update)
    push(socket, "state", RoomState.room_response(room))
    {:noreply, socket}
  end

  def terminate(reason, socket) do
    Logger.info("channel.terminated", event: :channel_terminated, reason: inspect(reason))
    RoomRegistry.unsubscribe(socket.assigns.room_id, self())
    :ok
  end
end
