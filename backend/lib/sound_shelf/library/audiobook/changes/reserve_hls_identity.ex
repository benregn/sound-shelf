defmodule SoundShelf.Library.Audiobook.Changes.ReserveHlsIdentity do
  @moduledoc """
  Reserves the identity of an HLS import on the server.

  A trusted boundary that owns its reservations lets the action make the
  reservation itself instead of taking the private `reservation` argument
  from its caller. The JSON:API submission route is such a boundary: the
  request carries only the approved metadata, so the reservation can never
  come from ordinary input.

  The reservation is made through `SoundShelf.Storage.reserve_audiobook/2`,
  from the approved author and title of the changeset, and the returned
  reference becomes the private `reservation` argument that
  `AcceptHlsImport` accepts. The action runs this change only for an
  already-valid changeset, so a refused submission never leaves a
  reservation behind. A refused reservation leaves nothing to clean up:
  its refusal is an ordinary error on the changeset.
  """

  use Ash.Resource.Change

  alias Ash.Error.Changes.InvalidChanges
  alias SoundShelf.Storage

  require Logger

  @impl Ash.Resource.Change
  def change(changeset, _opts, _context) do
    labels = %{
      author: Ash.Changeset.get_attribute(changeset, :author),
      title: Ash.Changeset.get_attribute(changeset, :title)
    }

    case Storage.reserve_audiobook(labels) do
      {:ok, reservation} ->
        Ash.Changeset.set_private_argument(changeset, :reservation, reservation)

      {:error, reason} ->
        refuse(changeset, reason)
    end
  end

  # Approved labels that cannot name a directory are refused input. Every
  # other refusal belongs to the storage itself: its reason is logged, never
  # returned to the caller.
  defp refuse(changeset, :invalid_metadata_labels) do
    Ash.Changeset.add_error(
      changeset,
      InvalidChanges.exception(message: "the approved author and title cannot name the reservation")
    )
  end

  defp refuse(changeset, reason) do
    Logger.warning("hls_reservation_refused event=hls_reservation_refused reason=#{reason}")

    Ash.Changeset.add_error(
      changeset,
      InvalidChanges.exception(message: "the reservation could not be made")
    )
  end
end
