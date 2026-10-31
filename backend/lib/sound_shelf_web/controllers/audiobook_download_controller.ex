defmodule SoundShelfWeb.AudiobookDownloadController do
  @moduledoc """
  Serves the owned ready master of one audiobook by its ID.

  The audiobook ID in the route is the only input. The controller hands it to
  the domain's `master_download` action and serves what that action
  resolved: the owned master itself, with the media type of the backend's
  own allowlist and the safe bounded attachment filename the action derived
  from the master's own name.

  The controller reads no path, no filename and no root from the request, so
  no query parameter can redirect a download to another file. The route's own
  ID stays authoritative.

  The outcomes are ordinary responses:

  - An unknown or malformed ID is a not found.
  - An audiobook that is still processing or that has failed is a conflict.
  - A ready audiobook whose master cannot be served is a service unavailable.

  Every error answers with fixed, actionable text. No absolute path, no raw
  diagnostic and no reason from the storage module ever reaches the client.
  """

  use SoundShelfWeb, :controller

  alias SoundShelf.Library

  # The trusted storage root of this call.
  #
  # The key lives in `conn.private`, which no client can write, so it is a
  # server-private seam and not a public override. Production never sets it,
  # so the configured root is used.
  @storage_root_key :sound_shelf_storage_root

  @not_found_message "This audiobook does not exist."

  @not_ready_message "This audiobook is not ready to download yet. " <>
                       "Wait for the import to finish and try again."

  @unavailable_message "This audiobook's audio file is not available right now. " <>
                         "Please try again later."

  def download(conn, %{"id" => audiobook_id}) do
    case Library.master_download(audiobook_id, private_arguments: private_arguments(conn)) do
      {:ok, %{outcome: :available} = master} -> send_master(conn, master)
      {:ok, %{outcome: :not_found}} -> respond(conn, :not_found, @not_found_message)
      {:ok, %{outcome: :not_ready}} -> respond(conn, :conflict, @not_ready_message)
      {:ok, %{outcome: :unavailable}} -> respond(conn, :service_unavailable, @unavailable_message)
      {:error, _error} -> respond(conn, :not_found, @not_found_message)
    end
  end

  # The owned master, as the domain resolved it.
  defp send_master(conn, %{path: path, filename: filename, media_type: media_type}) do
    send_download(conn, {:file, path}, filename: filename, content_type: media_type)
  end

  # A fixed, actionable answer. Nothing technical is in the body.
  defp respond(conn, status, message) do
    conn
    |> put_status(status)
    |> text(message)
  end

  # The trusted arguments of this call.
  defp private_arguments(conn) do
    case conn.private[@storage_root_key] do
      root when is_binary(root) -> %{storage_root: root}
      _other -> %{}
    end
  end
end
