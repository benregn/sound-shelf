defmodule SoundShelfWeb.AudiobookPreviewTest do
  @moduledoc """
  The inline, seekable preview of an audiobook's owned ready master.

  The route takes nothing but the audiobook ID. The response is the owned
  master itself, inline, with the media type of the backend's own allowlist
  and single byte-range support, or one of the ordinary error responses
  with fixed, actionable text. The attachment download is unchanged.
  """

  use SoundShelfWeb.ConnCase, async: true

  import SoundShelf.Generator
  import SoundShelf.ReadyBookHelpers

  alias SoundShelf.Library
  alias SoundShelf.MediaFixtures

  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  setup %{tmp_dir: tmp_dir} do
    input_root = Path.join(tmp_dir, "input")
    File.mkdir_p!(input_root)

    {:ok, storage_root: Path.join(tmp_dir, "storage"), input_root: input_root}
  end

  test "serves the full master inline without a range", %{
    conn: conn,
    storage_root: storage_root,
    input_root: input_root
  } do
    %{ready: ready, absolute_master_path: master_path} =
      ready_book(storage_root, input_root)

    conn =
      conn
      |> preview_conn(storage_root)
      |> get(~p"/audiobooks/#{ready.id}/preview")

    assert conn.status == 200
    assert get_resp_header(conn, "content-type") == ["audio/mpeg"]
    assert conn.resp_body == File.read!(master_path)

    # The preview is inline: nothing asks the browser to download it.
    assert get_resp_header(conn, "content-disposition") == []

    assert get_resp_header(conn, "accept-ranges") == ["bytes"]
    assert get_resp_header(conn, "cache-control") == ["no-store"]
  end

  test "a HEAD request answers the full length without a body", %{
    conn: conn,
    storage_root: storage_root,
    input_root: input_root
  } do
    %{ready: ready, absolute_master_path: master_path} =
      ready_book(storage_root, input_root)

    conn =
      conn
      |> preview_conn(storage_root)
      |> head(~p"/audiobooks/#{ready.id}/preview")

    assert conn.status == 200
    assert conn.resp_body == ""

    assert get_resp_header(conn, "content-length") == ["#{File.stat!(master_path).size}"]
  end

  test "an open-ended range at a late offset is a partial answer", %{
    conn: conn,
    storage_root: storage_root,
    input_root: input_root
  } do
    %{ready: ready, absolute_master_path: master_path} =
      ready_book(storage_root, input_root)

    size = File.stat!(master_path).size
    offset = size - 1024

    conn =
      conn
      |> preview_conn(storage_root)
      |> put_req_header("range", "bytes=#{offset}-")
      |> get(~p"/audiobooks/#{ready.id}/preview")

    assert conn.status == 206

    assert get_resp_header(conn, "content-range") == ["bytes #{offset}-#{size - 1}/#{size}"]
    assert get_resp_header(conn, "content-length") == ["1024"]

    master = File.read!(master_path)
    assert conn.resp_body == :binary.part(master, offset, size - offset)
    assert byte_size(conn.resp_body) == 1024
  end

  test "a bounded range answers exactly the requested bytes", %{
    conn: conn,
    storage_root: storage_root,
    input_root: input_root
  } do
    %{ready: ready, absolute_master_path: master_path} =
      ready_book(storage_root, input_root)

    conn =
      conn
      |> preview_conn(storage_root)
      |> put_req_header("range", "bytes=100-199")
      |> get(~p"/audiobooks/#{ready.id}/preview")

    assert conn.status == 206

    size = File.stat!(master_path).size
    assert get_resp_header(conn, "content-range") == ["bytes 100-199/#{size}"]
    master = File.read!(master_path)
    assert conn.resp_body == :binary.part(master, 100, 100)
  end

  test "a suffix range answers the tail of the file", %{
    conn: conn,
    storage_root: storage_root,
    input_root: input_root
  } do
    %{ready: ready, absolute_master_path: master_path} =
      ready_book(storage_root, input_root)

    size = File.stat!(master_path).size

    conn =
      conn
      |> preview_conn(storage_root)
      |> put_req_header("range", "bytes=-500")
      |> get(~p"/audiobooks/#{ready.id}/preview")

    assert conn.status == 206

    assert get_resp_header(conn, "content-range") == [
             "bytes #{size - 500}-#{size - 1}/#{size}"
           ]

    master = File.read!(master_path)
    assert conn.resp_body == :binary.part(master, size - 500, 500)
  end

  test "a range beyond the end of the file is unsatisfiable", %{
    conn: conn,
    storage_root: storage_root,
    input_root: input_root
  } do
    %{ready: ready, absolute_master_path: master_path} =
      ready_book(storage_root, input_root)

    size = File.stat!(master_path).size

    conn =
      conn
      |> preview_conn(storage_root)
      |> put_req_header("range", "bytes=#{size + 100}-")
      |> get(~p"/audiobooks/#{ready.id}/preview")

    assert conn.status == 416
    assert get_resp_header(conn, "content-range") == ["bytes */#{size}"]
    assert conn.resp_body == ""
  end

  test "a multipart or malformed range is unsatisfiable", %{
    conn: conn,
    storage_root: storage_root,
    input_root: input_root
  } do
    %{ready: ready, absolute_master_path: master_path} =
      ready_book(storage_root, input_root)

    size = File.stat!(master_path).size

    for range <- ["bytes=0-1,3-4", "bytes=abc", "items=0-100"] do
      conn =
        conn
        |> preview_conn(storage_root)
        |> put_req_header("range", range)
        |> get(~p"/audiobooks/#{ready.id}/preview")

      assert conn.status == 416
      assert get_resp_header(conn, "content-range") == ["bytes */#{size}"]
    end
  end

  test "an unknown audiobook is not found", %{conn: conn, storage_root: storage_root} do
    conn =
      conn
      |> preview_conn(storage_root)
      |> get(~p"/audiobooks/#{Ash.UUIDv7.generate()}/preview")

    assert conn.status == 404
    assert response(conn, :not_found) == "This audiobook does not exist."
  end

  test "a malformed audiobook ID is not found", %{conn: conn, storage_root: storage_root} do
    conn =
      conn
      |> preview_conn(storage_root)
      |> get(~p"/audiobooks/not-a-uuid/preview")

    assert conn.status == 404
    assert response(conn, :not_found) == "This audiobook does not exist."
  end

  test "a processing audiobook is not ready", %{conn: conn, storage_root: storage_root} do
    audiobook = generate(audiobook())

    conn =
      conn
      |> preview_conn(storage_root)
      |> get(~p"/audiobooks/#{audiobook.id}/preview")

    assert conn.status == 409
    assert response(conn, :conflict) =~ "not ready"
  end

  test "a missing master file is unavailable", %{
    conn: conn,
    storage_root: storage_root,
    input_root: input_root
  } do
    %{ready: ready, absolute_master_path: master_path} =
      ready_book(storage_root, input_root)

    File.rm!(master_path)

    conn =
      conn
      |> preview_conn(storage_root)
      |> get(~p"/audiobooks/#{ready.id}/preview")

    assert conn.status == 503
    assert response(conn, :service_unavailable) =~ "not available"
  end

  test "a hostile query cannot redirect the preview", %{
    conn: conn,
    storage_root: storage_root,
    input_root: input_root
  } do
    %{ready: ready, absolute_master_path: master_path} =
      ready_book(storage_root, input_root)

    other = generate(audiobook())

    path =
      "/audiobooks/#{ready.id}/preview" <>
        "?path=/etc/passwd&root=/&filename=other.mp3&id=#{other.id}"

    conn =
      conn
      |> preview_conn(storage_root)
      |> get(path)

    assert conn.status == 200
    assert conn.resp_body == File.read!(master_path)
  end

  # A ready audiobook whose owned master was published from a real file.
  # The twelve-second fixture is large enough for the byte spans the tests
  # request.
  defp ready_book(storage_root, input_root) do
    input = MediaFixtures.mono_mp3(input_root)
    ready_audiobook(storage_root, input)
  end

  # The trusted per-call storage root of this request, as in the download
  # controller tests.
  defp preview_conn(conn, storage_root) do
    Plug.Conn.put_private(conn, :sound_shelf_storage_root, storage_root)
  end
end
