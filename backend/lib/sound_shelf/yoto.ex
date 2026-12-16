defmodule SoundShelf.Yoto do
  @moduledoc """
  Ash domain interface for the installation's Yoto connection.

  Exposes guarded credential replacement, reconnection marking, metadata-only
  status reads and the trusted current-row read through the connection
  resource's actions.
  """

  use Ash.Domain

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
      define :get_delivery, action: :read, get_by: [:id]
    end
  end
end
