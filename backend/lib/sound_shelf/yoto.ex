defmodule SoundShelf.Yoto do
  use Ash.Domain

  resources do
    resource SoundShelf.Yoto.Connection do
      define :save_connection, action: :save_connection
      define :require_reconnection, action: :require_reconnection
      define :connection_status, action: :connection_status, not_found_error?: false
    end
  end
end
