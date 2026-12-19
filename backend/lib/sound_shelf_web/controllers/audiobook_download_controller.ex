defmodule SoundShelfWeb.AudiobookDownloadController do
  @moduledoc """
  Serves the owned ready master of one audiobook by its ID.

  The audiobook ID in the route is the only input. The controller hands it to
  the domain's `master_download` action and serves what that action
  resolved: the owned master itself, with the media type of the backend's
  own allowlist. The download is an attachment with the safe bounded
  filename the action derived from the master's own name; the preview is the
  same master inline, with single byte-range support so the browser's own
  player can seek into a long book.

  The controller reads no path, no filename and no root from the request, so
  no query parameter can redirect a download or a preview to another file.
  The route's own ID stays authoritative.

  The outcomes are ordinary responses:

  - An unknown or malformed ID is a not found.
  - An audiobook that is still processing or that has failed is a conflict.
  - A ready audiobook whose master cannot be served is a service unavailable.

  Every error answers with fixed, actionable text. No absolute path, no raw
  diagnostic and no reason from the storage module ever reaches the client.
  """

  use SoundShelfWeb, :controller

  alias SoundShelf.Library
  alias SoundShelfWeb.StorageRoot

  @not_found_message "This audiobook does not exist."
  @not_ready_message "This audiobook is not ready to download yet. " <>
                       "Wait for the import to finish and try again."

  @unavailable_message "This audiobook's audio file is not available right now. " <>
                         "Please try again later."

  def download(conn, %{"id" => audiobook_id}) do
    serve_master(conn, audiobook_id, &send_attachment/2)
  end

  # The same owned master, inline instead of as an attachment, so the
  # browser's own player can play it — and seekable, so the player can jump
  # into a long book without receiving the whole file. A satisfiable single
  # byte range is a partial content answer, an unsatisfiable or malformed
  # range is a range error, and no range is the full inline body. Multipart
  # ranges are not implemented; the media players this route serves use
  # single ranges.
  def preview(conn, %{"id" => audiobook_id}) do
    serve_master(conn, audiobook_id, &send_inline/2)
  end

  # The resolution of the route's audiobook ID by the domain, mapped to the
  # ordinary outcomes. Only an available master is served, each action in
  # its own way.
  defp serve_master(conn, audiobook_id, sender) do
    case Library.master_download(audiobook_id,
           private_arguments: StorageRoot.private_arguments(conn)
         ) do
      {:ok, %{outcome: :available} = master} -> sender.(conn, master)
      {:ok, %{outcome: :not_found}} -> respond(conn, :not_found, @not_found_message)
      {:ok, %{outcome: :not_ready}} -> respond(conn, :conflict, @not_ready_message)
      {:ok, %{outcome: :unavailable}} -> respond(conn, :service_unavailable, @unavailable_message)
      {:error, _error} -> respond(conn, :not_found, @not_found_message)
    end
  end

  # The owned master, as the domain resolved it.
  defp send_attachment(conn, %{path: path, filename: filename, media_type: media_type}) do
    send_download(conn, {:file, path}, filename: filename, content_type: media_type)
  end

  # The owned master, as the domain resolved it, inline and seekable. The
  # resolution already proved a private, owned, readable and non-empty
  # regular file, so its size can be read straight away. The content length
  # is set explicitly: a range answer has the length of its span, and the
  # answer to a HEAD is the length the GET would have.
  defp send_inline(conn, %{path: path, media_type: media_type}) do
    %{size: size} = File.stat!(path)

    conn =
      conn
      |> put_resp_content_type(media_type, nil)
      |> put_resp_header("accept-ranges", "bytes")
      |> put_resp_header("cache-control", "no-store")

    case single_range(get_req_header(conn, "range"), size) do
      :full ->
        conn
        |> put_resp_header("content-length", "#{size}")
        |> send_file(:ok, path)

      {:ok, first, last} ->
        conn
        |> put_resp_header("content-range", "bytes #{first}-#{last}/#{size}")
        |> put_resp_header("content-length", "#{last - first + 1}")
        |> send_file(:partial_content, path, first, last - first + 1)

      :invalid ->
        conn
        |> put_resp_header("content-range", "bytes */#{size}")
        |> send_resp(:requested_range_not_satisfiable, "")
    end
  end

  # The one byte range of the request. A bounded span, an open-ended span
  # and a suffix span are the single ranges a media player sends. Anything
  # else — several ranges, a malformed span, a span beyond the end of the
  # file — is unsatisfiable.
  defp single_range([], _size), do: :full

  defp single_range(["bytes=" <> range], size) when byte_size(range) <= 42 do
    case Regex.run(~r/\A(\d*)-(\d*)\z/, range, capture: :all_but_first) do
      ["", suffix] when suffix != "" ->
        length = String.to_integer(suffix)
        if length > 0, do: {:ok, max(0, size - length), size - 1}, else: :invalid

      [start, finish] when start != "" ->
        first = String.to_integer(start)
        last = if finish == "", do: size - 1, else: min(String.to_integer(finish), size - 1)
        if first <= last, do: {:ok, first, last}, else: :invalid

      _other ->
        :invalid
    end
  end

  defp single_range(_header, _size), do: :invalid

  # A fixed, actionable answer. Nothing technical is in the body.
  defp respond(conn, status, message) do
    conn
    |> put_status(status)
    |> text(message)
  end
end
