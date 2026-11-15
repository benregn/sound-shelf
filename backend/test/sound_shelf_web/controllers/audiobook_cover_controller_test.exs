defmodule SoundShelfWeb.AudiobookCoverControllerTest do
  @moduledoc """
  The ID-only read of an audiobook's owned supplied cover.

  The route takes nothing but the audiobook ID. The response is the owned
  cover itself, served inline with the media type of the backend's own
  allowlist, or one of two ordinary error responses with fixed text.

  A saved cover is independent of the audio state: a processing, a ready
  and a failed audiobook are all served the same owned cover.
  """

  use SoundShelfWeb.ConnCase, async: true

  import SoundShelf.Generator

  alias SoundShelf.Library
  alias SoundShelf.Media
  alias SoundShelf.Storage

  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  @title "The Long Book"
  @author "A. Writer"

  # Small stand-ins for the stored bytes. The storage layer stores bytes
  # without inspecting them, so the tests need no media tools.
  @jpeg <<255, 216, 255, 224, 0, 16, "JFIF", 0, 1, 1, 255, 217>>
  @png <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, "IHDR", 0, 0, 0, 1, 0, 0, 0, 1, 8, 6, 0, 0, 0, "IEND">>

  setup %{tmp_dir: tmp_dir} do
    # The storage root is private and the storage module creates it.
    {:ok, storage_root: Path.join(tmp_dir, "storage")}
  end

  test "serves the owned JPEG cover inline with its bytes and media type", %{
    conn: conn,
    storage_root: storage_root
  } do
    %{audiobook: audiobook} = covered_audiobook(storage_root, "jpg")

    conn = get(cover_conn(conn, storage_root), ~p"/audiobooks/#{audiobook.id}/cover")

    assert conn.status == 200
    assert ["image/jpeg"] = get_resp_header(conn, "content-type")
    assert get_resp_header(conn, "content-disposition") == []

    # The body is the stored cover itself.
    assert conn.resp_body == @jpeg
  end

  test "serves the owned PNG cover inline with its bytes and media type", %{
    conn: conn,
    storage_root: storage_root
  } do
    %{audiobook: audiobook} = covered_audiobook(storage_root, "png")

    conn = get(cover_conn(conn, storage_root), ~p"/audiobooks/#{audiobook.id}/cover")

    assert conn.status == 200
    assert ["image/png"] = get_resp_header(conn, "content-type")
    assert get_resp_header(conn, "content-disposition") == []
    assert conn.resp_body == @png
  end

  test "serves the cover of a ready audiobook", %{conn: conn, storage_root: storage_root} do
    %{audiobook: audiobook} = covered_audiobook(storage_root, "jpg")

    assert {:ok, ready} =
             Library.mark_ready(audiobook, %{},
               private_arguments: %{master_path: audiobook.storage_directory <> "/master.m4a"}
             )

    conn = get(cover_conn(conn, storage_root), ~p"/audiobooks/#{ready.id}/cover")

    assert conn.status == 200
    assert conn.resp_body == @jpeg
  end

  test "serves the cover of a failed audiobook", %{conn: conn, storage_root: storage_root} do
    %{audiobook: audiobook} = covered_audiobook(storage_root, "jpg")

    assert {:ok, failed} =
             Library.mark_failed(audiobook, %{}, private_arguments: %{last_error: "The import ran out of time."})

    conn = get(cover_conn(conn, storage_root), ~p"/audiobooks/#{failed.id}/cover")

    assert conn.status == 200
    assert conn.resp_body == @jpeg
  end

  test "an unknown audiobook is not found", %{conn: conn, storage_root: storage_root} do
    conn =
      get(
        cover_conn(conn, storage_root),
        ~p"/audiobooks/#{Ash.UUIDv7.generate()}/cover"
      )

    assert conn.status == 404
    assert response(conn, :not_found) == "This audiobook does not exist."
    assert_no_path_leak(conn, storage_root)
  end

  test "a malformed audiobook ID is not found", %{conn: conn, storage_root: storage_root} do
    conn = get(cover_conn(conn, storage_root), ~p"/audiobooks/not-a-uuid/cover")

    assert conn.status == 404
    assert response(conn, :not_found) == "This audiobook does not exist."
    assert_no_path_leak(conn, storage_root)
  end

  test "an audiobook without a recorded cover is not found", %{
    conn: conn,
    storage_root: storage_root
  } do
    audiobook = generate(audiobook())

    conn = get(cover_conn(conn, storage_root), ~p"/audiobooks/#{audiobook.id}/cover")

    assert conn.status == 404
    assert response(conn, :not_found) == "No cover image is saved for this audiobook."
    assert_no_path_leak(conn, storage_root)
  end

  test "a ready audiobook without a cover is still not found", %{
    conn: conn,
    storage_root: storage_root
  } do
    audiobook = generate(audiobook())

    assert {:ok, ready} =
             Library.mark_ready(audiobook, %{},
               private_arguments: %{master_path: audiobook.storage_directory <> "/master.m4a"}
             )

    conn = get(cover_conn(conn, storage_root), ~p"/audiobooks/#{ready.id}/cover")

    assert conn.status == 404
    assert response(conn, :not_found) == "No cover image is saved for this audiobook."
    assert_no_path_leak(conn, storage_root)
  end

  test "a missing cover file is unavailable", %{conn: conn, storage_root: storage_root} do
    %{audiobook: audiobook, cover_path: cover_path} = covered_audiobook(storage_root, "jpg")

    cover_file = Path.join(storage_root, cover_path)

    File.rm!(cover_file)

    conn = get(cover_conn(conn, storage_root), ~p"/audiobooks/#{audiobook.id}/cover")

    assert conn.status == 503
    assert response(conn, :service_unavailable) == unavailable_message()
    assert_no_path_leak(conn, storage_root)
  end

  test "an unreadable cover file is unavailable", %{conn: conn, storage_root: storage_root} do
    %{audiobook: audiobook, cover_path: cover_path} = covered_audiobook(storage_root, "jpg")

    cover_file = Path.join(storage_root, cover_path)

    File.chmod!(cover_file, 0o000)

    conn = get(cover_conn(conn, storage_root), ~p"/audiobooks/#{audiobook.id}/cover")

    if root_user?() do
      # A root user reads every file, so the unreadable case needs an
      # ordinary user.
      assert conn.status == 200
    else
      assert conn.status == 503
      assert response(conn, :service_unavailable) == unavailable_message()
      assert_no_path_leak(conn, storage_root)
    end
  end

  test "an empty cover file is unavailable", %{conn: conn, storage_root: storage_root} do
    %{audiobook: audiobook, cover_path: cover_path} = covered_audiobook(storage_root, "jpg")

    cover_file = Path.join(storage_root, cover_path)

    File.write!(cover_file, "")

    conn = get(cover_conn(conn, storage_root), ~p"/audiobooks/#{audiobook.id}/cover")

    assert conn.status == 503
    assert response(conn, :service_unavailable) == unavailable_message()
    assert_no_path_leak(conn, storage_root)
  end

  test "a cover past the byte limit is unavailable", %{
    conn: conn,
    storage_root: storage_root
  } do
    %{audiobook: audiobook, cover_path: cover_path} = covered_audiobook(storage_root, "jpg")

    cover_file = Path.join(storage_root, cover_path)

    File.write!(cover_file, :binary.copy(<<1>>, Media.Cover.max_bytes() + 1))

    conn = get(cover_conn(conn, storage_root), ~p"/audiobooks/#{audiobook.id}/cover")

    assert conn.status == 503
    assert response(conn, :service_unavailable) == unavailable_message()
    assert_no_path_leak(conn, storage_root)
  end

  test "a cover file that is not private is unavailable", %{
    conn: conn,
    storage_root: storage_root
  } do
    %{audiobook: audiobook, cover_path: cover_path} = covered_audiobook(storage_root, "jpg")

    cover_file = Path.join(storage_root, cover_path)

    File.chmod!(cover_file, 0o644)

    conn = get(cover_conn(conn, storage_root), ~p"/audiobooks/#{audiobook.id}/cover")

    assert conn.status == 503
    assert response(conn, :service_unavailable) == unavailable_message()
    assert_no_path_leak(conn, storage_root)
  end

  test "a symlinked cover is refused", %{conn: conn, storage_root: storage_root} do
    %{audiobook: audiobook, cover_path: cover_path} = covered_audiobook(storage_root, "jpg")

    cover_file = Path.join(storage_root, cover_path)
    other = cover_file |> Path.dirname() |> Path.join("other.jpg")
    File.write!(other, "other bytes")
    File.chmod!(other, 0o600)
    File.rm!(cover_file)
    File.ln_s!(other, cover_file)

    conn = get(cover_conn(conn, storage_root), ~p"/audiobooks/#{audiobook.id}/cover")

    assert conn.status == 503
    assert response(conn, :service_unavailable) == unavailable_message()
    assert_no_path_leak(conn, storage_root)
  end

  test "a recorded name that is not the owned cover name is refused", %{
    conn: conn,
    storage_root: storage_root
  } do
    %{audiobook: audiobook} = covered_audiobook(storage_root, "jpg")

    assert {:ok, recorded} =
             Library.record_cover_result(audiobook, %{},
               private_arguments: %{
                 cover_path: audiobook.storage_directory <> "/cover.gif",
                 cover_error: nil
               }
             )

    conn = get(cover_conn(conn, storage_root), ~p"/audiobooks/#{recorded.id}/cover")

    assert conn.status == 503
    assert response(conn, :service_unavailable) == unavailable_message()
    assert_no_path_leak(conn, storage_root)
  end

  test "a hostile query cannot redirect the cover read", %{
    conn: conn,
    storage_root: storage_root
  } do
    %{audiobook: audiobook} = covered_audiobook(storage_root, "jpg")

    other = generate(audiobook())

    path =
      "/audiobooks/#{audiobook.id}/cover" <>
        "?path=/etc/passwd&root=/&filename=other.png&id=#{other.id}"

    conn = get(cover_conn(conn, storage_root), path)

    # The route's own ID stays authoritative, so the owned cover is served.
    assert conn.status == 200
    assert conn.resp_body == @jpeg
    refute conn.resp_body =~ "passwd"
    assert_no_path_leak(conn, storage_root)
  end

  test "the cover read keeps the browser pipeline's secure headers", %{
    conn: conn,
    storage_root: storage_root
  } do
    %{audiobook: audiobook} = covered_audiobook(storage_root, "jpg")

    conn = get(cover_conn(conn, storage_root), ~p"/audiobooks/#{audiobook.id}/cover")

    assert conn.status == 200
    assert ["nosniff"] = get_resp_header(conn, "x-content-type-options")
    assert ["none"] = get_resp_header(conn, "x-permitted-cross-domain-policies")
    assert ["strict-origin-when-cross-origin"] = get_resp_header(conn, "referrer-policy")
    assert [csp] = get_resp_header(conn, "content-security-policy")
    assert csp =~ "frame-ancestors"
  end

  test "the error answers keep the browser pipeline's secure headers", %{
    conn: conn,
    storage_root: storage_root
  } do
    conn = get(cover_conn(conn, storage_root), ~p"/audiobooks/not-a-uuid/cover")

    assert conn.status == 404
    assert ["nosniff"] = get_resp_header(conn, "x-content-type-options")
    assert_no_path_leak(conn, storage_root)
  end

  # The trusted per-call storage root of this request.
  #
  # The key lives in `conn.private`, which no client can write, so it is a
  # server-private seam and not a public override. Without it the configured
  # root is used.
  defp cover_conn(conn, storage_root) do
    Plug.Conn.put_private(conn, :sound_shelf_storage_root, storage_root)
  end

  # The fixed text of an unavailable cover.
  defp unavailable_message do
    "This audiobook's cover image is not available right now. Please try again later."
  end

  # Neither the body nor any header carries a path of the machine.
  defp assert_no_path_leak(conn, storage_root) do
    body = conn.resp_body || ""

    refute body =~ storage_root
    refute body =~ "/Users/"
    refute body =~ "/tmp/"

    for {_name, value} <- conn.resp_headers do
      refute value =~ storage_root
    end
  end

  # Whether the tests run as the root user, which reads every file.
  defp root_user? do
    {uid, 0} = System.cmd("/usr/bin/id", ["-u"], stderr_to_stdout: true)
    String.trim(uid) == "0"
  end

  # An audiobook whose owned supplied cover was stored by the storage
  # module's own path, so the served cover is the one that was stored.
  defp covered_audiobook(storage_root, extension) do
    assert {:ok, reservation} =
             Storage.reserve_audiobook(%{author: @author, title: @title}, root: storage_root)

    {bytes, content_type} =
      case extension do
        "jpg" -> {@jpeg, "image/jpeg"}
        "png" -> {@png, "image/png"}
      end

    assert {:ok, stored} =
             Storage.store_cover(reservation, bytes, content_type, root: storage_root)

    staged = %SoundShelf.Storage.Source{
      audiobook_id: reservation.audiobook_id,
      storage_directory: reservation.storage_directory,
      source_path: reservation.storage_directory <> "/.source-#{Ash.UUIDv7.generate()}/source.mp3"
    }

    audiobook = generate(audiobook(staged_source: staged))

    assert {:ok, covered} =
             Library.record_cover_result(audiobook, %{},
               private_arguments: %{cover_path: stored.cover_path, cover_error: nil}
             )

    %{audiobook: covered, cover_path: stored.cover_path}
  end
end
