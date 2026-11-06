defmodule SoundShelfWeb.AudiobookCoverController do
  @moduledoc """
  Serves the owned supplied cover of one audiobook by its ID.

  The audiobook ID in the route is the only input. The controller hands it
  to the domain's `cover_read` action and serves what that action resolved:
  the owned cover itself, inline, with the media type of the backend's own
  allowlist.

  The controller reads no path, no filename and no root from the request, so
  no query parameter can redirect a cover read to another file. The route's
  own ID stays authoritative.

  A saved cover is independent of the audio state, so a processing, a ready
  and a failed audiobook are all served the same owned cover.

  The outcomes are ordinary responses:

  - An unknown or malformed ID is a not found.
  - An audiobook without a recorded cover is a not found.
  - A recorded cover that cannot be served is a service unavailable.

  Every error answers with fixed, actionable text. No absolute path, no raw
  diagnostic and no reason from the storage module ever reaches the client.
  """

  use SoundShelfWeb, :controller

  alias SoundShelf.Library
  alias SoundShelfWeb.StorageRoot

  @not_found_message "This audiobook does not exist."

  @no_cover_message "No cover image is saved for this audiobook."

  @unavailable_message "This audiobook's cover image is not available right now. " <>
                         "Please try again later."

  def cover(conn, %{"id" => audiobook_id}) do
    case Library.cover_read(audiobook_id, private_arguments: StorageRoot.private_arguments(conn)) do
      {:ok, %{outcome: :available} = cover} -> send_cover(conn, cover)
      {:ok, %{outcome: :not_found}} -> respond(conn, :not_found, @not_found_message)
      {:ok, %{outcome: :no_cover}} -> respond(conn, :not_found, @no_cover_message)
      {:ok, %{outcome: :unavailable}} -> respond(conn, :service_unavailable, @unavailable_message)
      {:error, _error} -> respond(conn, :not_found, @not_found_message)
    end
  end

  # The owned cover, as the domain resolved it. The bytes are the ones the
  # action read through the checked handle, and the media type is the
  # backend's own allowlist.
  defp send_cover(conn, %{bytes: bytes, media_type: media_type}) do
    conn
    |> put_resp_content_type(media_type, nil)
    |> send_resp(:ok, bytes)
  end

  # A fixed, actionable answer. Nothing technical is in the body.
  defp respond(conn, status, message) do
    conn
    |> put_status(status)
    |> text(message)
  end
end
