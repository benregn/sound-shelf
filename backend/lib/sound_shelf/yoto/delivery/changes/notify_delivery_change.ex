defmodule SoundShelf.Yoto.Delivery.Changes.NotifyDeliveryChange do
  @moduledoc """
  Announces a committed delivery change on the audiobook's ID-only topic.

  The announcement is published after the transaction commits, so a
  rolled-back write announces nothing. The payload is the audiobook ID and
  nothing else; readers read the backend again rather than trusting the
  hint.
  """

  use Ash.Resource.Change

  alias SoundShelf.Yoto

  @impl Ash.Resource.Change
  def change(changeset, _opts, _context) do
    attach(changeset)
  end

  @impl Ash.Resource.Change
  def atomic(changeset, _opts, _context) do
    {:atomic, attach(changeset), %{}}
  end

  defp attach(changeset) do
    Ash.Changeset.after_transaction(changeset, fn _changeset, result ->
      case result do
        {:ok, record} ->
          :ok = Yoto.notify_delivery_changed(record.audiobook_id)
          {:ok, record}

        {:error, _error} ->
          result
      end
    end)
  end
end
