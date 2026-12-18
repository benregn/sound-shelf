defmodule SoundShelf.Yoto.DeliveryBroadcast do
  @moduledoc """
  The non-raising broadcast boundary of Yoto delivery notifications.

  Ash's notifier and the settlement listener both use this boundary. A
  missing registry returns a bounded error tuple, and the broadcast itself
  runs in a supervised unlinked task so a registry restart or inconsistent
  registry state after the check cannot raise through a post-commit caller or
  telemetry handler.
  """

  alias SoundShelf.Yoto.Isolated

  @doc "Broadcasts one delivery notification without raising at the caller."
  @spec broadcast(atom(), String.t(), term()) :: :ok | {:error, term()}
  def broadcast(pubsub, topic, message)
      when is_atom(pubsub) and is_binary(topic) do
    if Process.whereis(pubsub) do
      isolated_broadcast(pubsub, topic, message)
    else
      {:error, :pubsub_unavailable}
    end
  end

  defp isolated_broadcast(pubsub, topic, message) do
    with {:ok, result} <-
           Isolated.call(fn -> Phoenix.PubSub.broadcast(pubsub, topic, message) end) do
      result
    end
  end
end
