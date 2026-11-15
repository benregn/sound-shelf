defmodule SoundShelf.Media.CoverTest do
  use ExUnit.Case, async: true

  alias SoundShelf.Media.Cover
  alias SoundShelf.MediaFixtures
  alias SoundShelf.Storage

  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  @png <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, "IHDR", 0, 0, 0, 1, 0, 0, 0, 1, 8, 6, 0, 0, 0, "IEND">>

  setup %{tmp_dir: root} do
    Req.Test.verify_on_exit!()

    assert {:ok, reservation} =
             Storage.reserve_audiobook(%{author: "Author", title: "Book"},
               root: Path.join(root, "storage")
             )

    %{root: Path.join(root, "storage"), reservation: reservation}
  end

  test "fetches and stores an image response privately", %{root: root, reservation: reservation} do
    Req.Test.stub(__MODULE__, &image_response(&1, :ok, @png, "image/png"))

    assert {:ok, result} =
             Cover.fetch_test(
               "https://covers.example/book.png",
               reservation,
               {Req.Test, __MODULE__},
               root: root
             )

    path = Path.join(root, result.cover_path)
    assert File.read!(path) == @png
    mode = File.stat!(path).mode
    assert Bitwise.band(mode, 0o077) == 0
  end

  test "resolves only the private cover owned by the same book", %{
    root: root,
    reservation: reservation
  } do
    assert {:ok, %{cover_path: relative} = cover} =
             Storage.store_cover(reservation, @png, "image/png", root: root)

    assert {:ok, resolved} = Storage.resolve_cover(cover, root: root)
    assert resolved == Path.join(root, relative)

    assert {:error, :cover_unavailable} =
             Storage.resolve_cover(
               %{cover | cover_path: reservation.storage_directory <> "/../other/cover.png"},
               root: root
             )

    assert {:error, :cover_unavailable} =
             Storage.resolve_cover(%{cover | audiobook_id: Ecto.UUID.generate()}, root: root)

    cover_file = Path.join(root, relative)
    replacement = MediaFixtures.replacement_jpeg(root)
    File.rm!(cover_file)
    File.ln_s!(replacement, cover_file)
    assert {:error, :cover_unavailable} = Storage.resolve_cover(cover, root: root)
  end

  test "accepts generated real PNG and JPEG fixtures", %{root: root, reservation: reservation} do
    jpeg_path = MediaFixtures.replacement_jpeg(root)
    png_path = Path.join(root, "fixture.png")

    {_output, 0} =
      System.cmd(
        "ffmpeg",
        [
          "-nostdin",
          "-v",
          "error",
          "-f",
          "lavfi",
          "-i",
          "color=c=red:s=2x2:d=0.04",
          "-frames:v",
          "1",
          "-c:v",
          "png",
          png_path
        ],
        stderr_to_stdout: true
      )

    for {path, type, suffix} <- [{jpeg_path, "image/jpeg", "jpg"}, {png_path, "image/png", "png"}] do
      bytes = File.read!(path)
      Req.Test.stub(__MODULE__, &image_response(&1, :ok, bytes, type))

      assert {:ok, %{cover_path: cover_path}} =
               Cover.fetch_test(
                 "https://covers.example/generated." <> suffix,
                 reservation,
                 {Req.Test, __MODULE__},
                 root: root
               )

      stored_path = Path.join(root, cover_path)
      assert File.read!(stored_path) == bytes
    end
  end

  test "rejects non-HTTPS and obvious private literal URLs without requesting", %{
    reservation: reservation,
    root: root
  } do
    assert {:error, :invalid_url} =
             Cover.fetch_test(
               "http://covers.example/a",
               reservation,
               fn _request -> flunk("requested") end,
               root: root
             )

    assert {:error, :blocked_address} =
             Cover.fetch_test(
               "https://127.0.0.1/a",
               reservation,
               fn _request -> flunk("requested") end,
               root: root
             )

    assert {:error, :blocked_address} =
             Cover.fetch_test(
               "https://[::ffff:127.0.0.1]/a",
               reservation,
               fn _request -> flunk("requested") end,
               root: root
             )

    assert {:error, :blocked_address} =
             Cover.fetch_test(
               "https://localhost/a",
               reservation,
               fn _request -> flunk("requested") end,
               root: root
             )
  end

  test "rejects a host carrying invalid UTF-8 without requesting", %{
    reservation: reservation,
    root: root
  } do
    # URI.parse accepts an invalid-UTF-8 host, which String.to_charlist/1 then
    # rejects; the refusal must still land on the safe :invalid_url.
    assert {:error, :invalid_url} =
             Cover.fetch_test(
               "https://" <> <<0xFF, 0xFE, 0x61>> <> "/x",
               reservation,
               fn _request -> flunk("requested") end,
               root: root
             )
  end

  test "maps a raising request step to the fixed safe error", %{
    root: root,
    reservation: reservation
  } do
    Req.Test.stub(__MODULE__, fn _request -> raise "boom" end)

    assert {:error, :fetch_failed} =
             Cover.fetch_test("https://covers.example/a", reservation, {Req.Test, __MODULE__}, root: root)
  end

  test "rejects unsupported MIME and malformed image bytes", %{
    root: root,
    reservation: reservation
  } do
    Req.Test.stub(__MODULE__, &image_response(&1, :ok, "not an image", "text/plain"))

    assert {:error, :invalid_image} =
             Cover.fetch_test("https://covers.example/a", reservation, {Req.Test, __MODULE__}, root: root)

    Req.Test.stub(__MODULE__, &image_response(&1, :ok, "bad", "image/png"))

    assert {:error, :invalid_image} =
             Cover.fetch_test("https://covers.example/a", reservation, {Req.Test, __MODULE__}, root: root)
  end

  test "manually follows only bounded HTTPS redirects", %{root: root, reservation: reservation} do
    Req.Test.stub(__MODULE__, fn conn ->
      case conn.request_path do
        "/start" ->
          conn
          |> redirect_response("https://covers.example/final")

        "/final" ->
          conn
          |> image_response(:ok, @png, "image/png")
      end
    end)

    assert {:ok, %{cover_path: path}} =
             Cover.fetch_test("https://covers.example/start", reservation, {Req.Test, __MODULE__}, root: root)

    stored_path = Path.join(root, path)
    assert File.read!(stored_path) == @png

    Req.Test.stub(__MODULE__, &redirect_response(&1, "http://127.0.0.1/x"))

    assert {:error, :invalid_url} =
             Cover.fetch_test("https://covers.example/start", reservation, {Req.Test, __MODULE__}, root: root)

    Req.Test.stub(__MODULE__, &redirect_response(&1, "/again"))

    assert {:error, :fetch_failed} =
             Cover.fetch_test("https://covers.example/start", reservation, {Req.Test, __MODULE__}, root: root)
  end

  test "maps request timeouts and transport failures to a fixed safe error", %{
    root: root,
    reservation: reservation
  } do
    Req.Test.stub(__MODULE__, &Req.Test.transport_error(&1, :timeout))

    assert {:error, :fetch_failed} =
             Cover.fetch_test("https://covers.example/slow", reservation, {Req.Test, __MODULE__}, root: root)
  end

  test "rejects an oversized streamed redirect before requesting its destination", %{
    root: root,
    reservation: reservation
  } do
    test_process = self()
    oversized_chunk = :binary.copy("x", 1_024 * 1_024)

    Req.Test.stub(__MODULE__, fn conn ->
      case conn.request_path do
        "/redirect" ->
          conn =
            conn
            |> Plug.Conn.put_resp_header("location", "https://covers.example/target")
            |> Plug.Conn.send_chunked(:found)

          Enum.reduce(List.duplicate(oversized_chunk, 10) ++ ["x"], conn, fn chunk, acc ->
            {:ok, next} = Plug.Conn.chunk(acc, chunk)
            next
          end)

        "/target" ->
          send(test_process, :redirect_destination_requested)
          image_response(conn, :ok, @png, "image/png")
      end
    end)

    assert {:error, :too_large} =
             Cover.fetch_test(
               "https://covers.example/redirect",
               reservation,
               {Req.Test, __MODULE__},
               root: root
             )

    refute_receive :redirect_destination_requested
  end

  test "rejects response larger than the fixed cap and does not leave a file", %{
    root: root,
    reservation: reservation
  } do
    Req.Test.stub(
      __MODULE__,
      &image_response(&1, :ok, :binary.copy("x", 10 * 1_024 * 1_024 + 1), "image/png")
    )

    assert {:error, :too_large} =
             Cover.fetch_test("https://covers.example/large", reservation, {Req.Test, __MODULE__}, root: root)

    cover_path = Path.join(root, reservation.storage_directory <> "/cover.png")
    refute File.exists?(cover_path)
  end

  defp redirect_response(conn, location) do
    conn
    |> Plug.Conn.put_resp_header("location", location)
    |> Plug.Conn.resp(:found, "")
  end

  defp image_response(conn, status, body, type) do
    conn
    |> Plug.Conn.put_resp_header("content-type", type)
    |> Plug.Conn.resp(status, body)
  end

  test "storage refuses overwrite and foreign ownership", %{root: root, reservation: reservation} do
    assert {:ok, %{cover_path: relative}} =
             Storage.store_cover(reservation, @png, "image/png", root: root)

    assert {:error, :cover_store_failed} =
             Storage.store_cover(reservation, @png, "image/png", root: root)

    assert {:error, :cover_store_failed} =
             Storage.store_cover(
               %{reservation | audiobook_id: "00000000-0000-7000-8000-000000000000"},
               @png,
               "image/png",
               root: root
             )

    cover_path = Path.join(root, relative)
    assert File.read!(cover_path) == @png
    cover_directory = Path.dirname(cover_path)
    cover_files = File.ls!(cover_directory)
    refute Enum.any?(cover_files, &String.starts_with?(&1, ".cover-"))
  end

  test "obtains the recorded cover without recovering or fetching", %{
    root: root,
    reservation: reservation
  } do
    assert {:ok, %{cover_path: relative}} =
             Storage.store_cover(reservation, @png, "image/png", root: root)

    record = record(reservation, cover_path: relative)
    Req.Test.stub(__MODULE__, fn _request -> flunk("requested") end)

    assert {:ok, %{cover_path: ^relative}} =
             Cover.obtain(record, reservation,
               root: root,
               cover_test_plug: {Req.Test, __MODULE__}
             )

    assert Cover.verification_path(record, root: root) == Path.join(root, relative)
  end

  test "recovers an eligible adjacent cover without fetching", %{
    root: root,
    reservation: reservation
  } do
    bytes = root |> MediaFixtures.replacement_jpeg() |> File.read!()

    assert {:ok, %{cover_path: relative}} =
             Storage.store_cover(reservation, bytes, "image/jpeg", root: root)

    record = record(reservation, cover_image_url: "https://covers.example/book.jpg")
    Req.Test.stub(__MODULE__, fn _request -> flunk("requested") end)

    assert {:ok, %{cover_path: ^relative}} =
             Cover.obtain(record, reservation,
               root: root,
               cover_test_plug: {Req.Test, __MODULE__}
             )

    assert Cover.verification_path(record, root: root) == Path.join(root, relative)
  end

  test "fails closed on a missing recorded cover and expects nothing without one", %{
    root: root,
    reservation: reservation
  } do
    missing = record(reservation, cover_path: reservation.storage_directory <> "/cover.jpg")
    assert {:error, :cover_unavailable} = Cover.verification_path(missing, root: root)

    unsupplied = record(reservation, [])
    assert Cover.verification_path(unsupplied, root: root) == nil
    assert {:ok, nil} = Cover.obtain(unsupplied, reservation, root: root)

    pending = record(reservation, cover_image_url: "https://covers.example/book.jpg")
    assert Cover.verification_path(pending, root: root) == nil
  end

  test "refuses foreign and symlinked adjacent covers", %{
    root: root,
    reservation: reservation
  } do
    foreign = MediaFixtures.replacement_jpeg(root)
    book_directory = Path.join(root, reservation.storage_directory)
    symlinked = Path.join(book_directory, "cover.jpg")
    File.ln_s!(foreign, symlinked)

    permissive = Path.join(book_directory, "cover.png")
    File.write!(permissive, @png)
    File.chmod!(permissive, 0o644)

    record = record(reservation, cover_image_url: "https://covers.example/book.jpg")

    # neither file is adopted: nothing is expected for the verification
    assert Cover.verification_path(record, root: root) == nil

    # the refusal falls through to the bounded fetch, which cannot
    # overwrite the squatting symlink either
    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      send(test_pid, :cover_requested)

      conn
      |> Plug.Conn.put_resp_header("content-type", "image/jpeg")
      |> Plug.Conn.resp(:ok, File.read!(foreign))
    end)

    assert {:error, :fetch_failed} =
             Cover.obtain(record, reservation,
               root: root,
               cover_test_plug: {Req.Test, __MODULE__}
             )

    assert_received :cover_requested
    assert File.lstat!(symlinked).type == :symlink
  end

  defp record(reservation, fields) do
    Map.merge(
      %{
        id: reservation.audiobook_id,
        storage_directory: reservation.storage_directory,
        cover_path: nil,
        cover_image_url: nil,
        cover_error: nil
      },
      Map.new(fields)
    )
  end
end
