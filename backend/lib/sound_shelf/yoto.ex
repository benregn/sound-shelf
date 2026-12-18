defmodule SoundShelf.Yoto do
  @moduledoc """
  Ash domain interface for the installation's Yoto connection.

  Exposes guarded credential replacement, reconnection marking, metadata-only
  status reads and the trusted current-row read through the connection
  resource's actions.
  """

  use Ash.Domain

  alias SoundShelf.Yoto.Isolated

  resources do
    resource SoundShelf.Yoto.Connection do
      define :save_connection, action: :save_connection
      define :require_reconnection, action: :require_reconnection
      define :connection_status, action: :connection_status, not_found_error?: false
      define :current_connection, action: :read, get?: true, not_found_error?: false
    end

    resource SoundShelf.Yoto.Delivery do
      define :accept_delivery, action: :accept_delivery, args: [:audiobook_id]
      define :retry_delivery, action: :retry_delivery
      define :claim_delivery_creation, action: :claim_delivery_creation
      define :fail_pending_delivery, action: :fail_pending_delivery, args: [:failure_code]
      define :complete_delivery, action: :complete_delivery, args: [:playlist_id, :playlist_title]
      define :mark_delivery_unknown, action: :mark_delivery_unknown
      define :get_delivery, action: :read, get_by: [:id]

      define :delivery_for_audiobook,
        action: :read,
        get_by: [:audiobook_id],
        not_found_error?: false

      define :delivery_eligibility, action: :delivery_eligibility, args: [:audiobook_id]
      define :delivery_controls, action: :delivery_controls, args: [:audiobook_id]
    end
  end

  @doc "Names the ID-only delivery-change topic of one audiobook."
  @spec delivery_topic(String.t()) :: String.t()
  def delivery_topic(audiobook_id) when is_binary(audiobook_id) do
    "yoto:delivery:" <> audiobook_id
  end

  @doc """
  Publishes an ID-only delivery-change notification for one audiobook.

  A missing PubSub registry is the bounded `:pubsub_unavailable` error, not
  an exception. The broadcast itself runs in a supervised unlinked task, so
  even a registry restart or inconsistent registry state after the check
  becomes a bounded error tuple instead of raising through a telemetry
  handler, worker or post-commit caller.
  """
  @spec notify_delivery_changed(String.t()) :: :ok | {:error, term()}
  def notify_delivery_changed(audiobook_id) when is_binary(audiobook_id) do
    pubsub = pubsub_name()

    if Process.whereis(pubsub) do
      broadcast_delivery_change(pubsub, audiobook_id)
    else
      {:error, :pubsub_unavailable}
    end
  end

  defp broadcast_delivery_change(pubsub, audiobook_id) do
    with {:ok, result} <-
           Isolated.call(fn ->
             Phoenix.PubSub.broadcast(
               pubsub,
               delivery_topic(audiobook_id),
               {:yoto_delivery_changed, audiobook_id}
             )
           end) do
      result
    end
  end

  # Test seam only: the registry name is injected through the process
  # dictionary, the same pattern as the Req test seams. It lets a test use a
  # real registry whose PubSub metadata is absent; production always uses
  # SoundShelf.PubSub.
  defp pubsub_name do
    case Process.get({__MODULE__, :pubsub_name}) do
      nil -> SoundShelf.PubSub
      name when is_atom(name) -> name
      _invalid -> SoundShelf.PubSub
    end
  end
end
