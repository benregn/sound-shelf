defmodule SoundShelf.Yoto.Connection.Changes.MarkReconnectRequired do
  @moduledoc """
  Sets `reconnect_required`, leaving an already marked row untouched so a
  repeated `require_reconnection` neither writes nor bumps `updated_at`.
  """
  use Ash.Resource.Change

  @impl Ash.Resource.Change
  def change(changeset, _opts, _context) do
    if Ash.Changeset.get_attribute(changeset, :reconnect_required) do
      changeset
    else
      Ash.Changeset.change_attribute(changeset, :reconnect_required, true)
    end
  end
end
