defmodule SoundShelfWeb.AudiobookDownloadControllerTest do
  @moduledoc """
  The ID-only download of an audiobook's owned ready master.

  The route takes nothing but the audiobook ID. The response is the owned
  master itself, with the media type of the backend's own allowlist and a
  safe bounded attachment filename, or one of three ordinary error responses
  with fixed, actionable text.
  """

  use SoundShelfWeb.ConnCase, async: true

  import SoundShelf.Generator

  alias SoundShelf.Library
  alias SoundShelf.Library.ImportWorker
  alias SoundShelf.MediaFixtures
  alias SoundShelf.Repo
  alias SoundShelf.Storage

  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  @title "The Long Book"
  @author "A. Writer"

  setup %{tmp_dir: tmp_dir} do
    # The storage root is private and the storage module creates it. The
    # inputs live outside it, so they are never part of the owned tree.
    input_root = Path.join(tmp_dir, "input")
    File.mkdir_p!(input_root)

    {:ok, storage_root: Path.join(tmp_dir, "storage"), input_root: input_root}
  end

  test "serves the published MP3 master with its bytes and headers", %{
    conn: conn,
    storage_root: storage_root,
    input_root: input_root
  } do
    %{ready: ready, master_path: master_path} =
      ready_audiobook(storage_root, input_root, "mp3", "libmp3lame")

    conn = get(download_conn(conn, storage_root), ~p"/audiobooks/#{ready.id}/download")

    assert conn.status == 200
    assert ["audio/mpeg"] = get_resp_header(conn, "content-type")
    assert [disposition] = get_resp_header(conn, "content-disposition")
    assert disposition =~ "attachment"
    assert disposition =~ "The%20Long%20Book.mp3"

    # The body is the published master itself.
    assert conn.resp_body == File.read!(master_path)
  end

  test "serves the published M4A master with its bytes and headers", %{
    conn: conn,
    storage_root: storage_root,
    input_root: input_root
  } do
    %{ready: ready, master_path: master_path} =
      ready_audiobook(storage_root, input_root, "m4a", "aac")

    conn = get(download_conn(conn, storage_root), ~p"/audiobooks/#{ready.id}/download")

    assert conn.status == 200
    assert ["audio/mp4"] = get_resp_header(conn, "content-type")
    assert [disposition] = get_resp_header(conn, "content-disposition")
    assert disposition =~ "attachment"
    assert disposition =~ "The%20Long%20Book.m4a"

    assert conn.resp_body == File.read!(master_path)
  end

  test "serves the master of an upload that ran through the domain and its job", %{
    conn: conn,
    storage_root: storage_root,
    input_root: input_root
  } do
    input = MediaFixtures.mono_mp3(input_root)

    assert {:ok, reference} =
             Storage.stage_upload(
               %{path: input, filename: "book.mp3"},
               %{author: @author, title: @title},
               root: storage_root,
               max_upload_bytes: 1_000_000
             )

    audiobook = generate(audiobook(staged_source: reference))

    # The acceptance committed the record and its import job together.
    assert [job] = Repo.all(Oban.Job)
    assert job.args == %{"audiobook_id" => audiobook.id}

    assert :ok = ImportWorker.import_audiobook(audiobook.id, root: storage_root)

    ready = Library.get_audiobook!(audiobook.id)
    assert ready.state == :ready

    # The worker removed the staged source and cleared its reference. The
    # master stays downloadable, even with a leftover of the cleanup.
    assert ready.upload_path == nil

    book_directory = storage_root |> Path.join(ready.master_path) |> Path.dirname()

    leftovers = %{
      "leftover.tmp" => "leftover bytes",
      "candidate.mp3" => "unfinished candidate bytes"
    }

    for {name, bytes} <- leftovers do
      book_directory |> Path.join(name) |> File.write!(bytes)
    end

    conn = get(download_conn(conn, storage_root), ~p"/audiobooks/#{ready.id}/download")

    assert conn.status == 200
    assert ["audio/mpeg"] = get_resp_header(conn, "content-type")

    # The downloaded bytes are the verified published master, never a
    # leftover or an unfinished candidate.
    assert conn.resp_body == storage_root |> Path.join(ready.master_path) |> File.read!()
    refute conn.resp_body =~ "unfinished candidate bytes"
    refute conn.resp_body =~ "leftover bytes"
  end

  test "an unknown audiobook is not found", %{conn: conn, storage_root: storage_root} do
    conn =
      get(
        download_conn(conn, storage_root),
        ~p"/audiobooks/#{Ash.UUIDv7.generate()}/download"
      )

    assert conn.status == 404
    assert response(conn, :not_found) == "This audiobook does not exist."
    assert get_resp_header(conn, "content-disposition") == []
    assert_no_path_leak(conn, storage_root)
  end

  test "a malformed audiobook ID is not found", %{conn: conn, storage_root: storage_root} do
    conn = get(download_conn(conn, storage_root), ~p"/audiobooks/not-a-uuid/download")

    assert conn.status == 404
    assert response(conn, :not_found) == "This audiobook does not exist."
    assert get_resp_header(conn, "content-disposition") == []
    assert_no_path_leak(conn, storage_root)
  end

  test "a processing audiobook is not ready", %{conn: conn, storage_root: storage_root} do
    audiobook = generate(audiobook())

    conn = get(download_conn(conn, storage_root), ~p"/audiobooks/#{audiobook.id}/download")

    assert conn.status == 409
    assert response(conn, :conflict) == not_ready_message()
    assert get_resp_header(conn, "content-disposition") == []
    assert_no_path_leak(conn, storage_root)
  end

  test "a failed audiobook is not ready", %{conn: conn, storage_root: storage_root} do
    audiobook = generate(audiobook())

    {:ok, failed} =
      Library.mark_failed(audiobook, %{}, private_arguments: %{last_error: "The import ran out of time."})

    conn = get(download_conn(conn, storage_root), ~p"/audiobooks/#{failed.id}/download")

    assert conn.status == 409
    assert response(conn, :conflict) == not_ready_message()
    assert get_resp_header(conn, "content-disposition") == []
    assert_no_path_leak(conn, storage_root)
  end

  test "a missing master file is unavailable", %{
    conn: conn,
    storage_root: storage_root,
    input_root: input_root
  } do
    %{ready: ready, master_path: master_path} =
      ready_audiobook(storage_root, input_root, "mp3", "libmp3lame")

    File.rm!(master_path)

    conn = get(download_conn(conn, storage_root), ~p"/audiobooks/#{ready.id}/download")

    assert conn.status == 503
    assert response(conn, :service_unavailable) == unavailable_message()
    assert get_resp_header(conn, "content-disposition") == []
    assert_no_path_leak(conn, storage_root)
  end

  test "an unreadable master file is unavailable", %{
    conn: conn,
    storage_root: storage_root,
    input_root: input_root
  } do
    %{ready: ready, master_path: master_path} =
      ready_audiobook(storage_root, input_root, "mp3", "libmp3lame")

    File.chmod!(master_path, 0o000)

    conn = get(download_conn(conn, storage_root), ~p"/audiobooks/#{ready.id}/download")

    if root_user?() do
      # A root user reads every file, so the unreadable case needs an
      # ordinary user.
      assert conn.status == 200
    else
      assert conn.status == 503
      assert response(conn, :service_unavailable) == unavailable_message()
      assert get_resp_header(conn, "content-disposition") == []
      assert_no_path_leak(conn, storage_root)
    end
  end

  test "an empty master file is unavailable", %{
    conn: conn,
    storage_root: storage_root,
    input_root: input_root
  } do
    %{ready: ready, master_path: master_path} =
      ready_audiobook(storage_root, input_root, "mp3", "libmp3lame")

    File.write!(master_path, "")

    conn = get(download_conn(conn, storage_root), ~p"/audiobooks/#{ready.id}/download")

    assert conn.status == 503
    assert response(conn, :service_unavailable) == unavailable_message()
    assert get_resp_header(conn, "content-disposition") == []
    assert_no_path_leak(conn, storage_root)
  end

  test "a symlinked master is refused", %{
    conn: conn,
    storage_root: storage_root,
    input_root: input_root
  } do
    %{ready: ready, master_path: master_path} =
      ready_audiobook(storage_root, input_root, "mp3", "libmp3lame")

    other = master_path |> Path.dirname() |> Path.join("other.mp3")
    File.write!(other, "other bytes")
    File.chmod!(other, 0o600)
    File.rm!(master_path)
    File.ln_s!(other, master_path)

    conn = get(download_conn(conn, storage_root), ~p"/audiobooks/#{ready.id}/download")

    assert conn.status == 503
    assert response(conn, :service_unavailable) == unavailable_message()
    assert get_resp_header(conn, "content-disposition") == []
    assert_no_path_leak(conn, storage_root)
  end

  test "a hostile query cannot redirect the download", %{
    conn: conn,
    storage_root: storage_root,
    input_root: input_root
  } do
    %{ready: ready, master_path: master_path} =
      ready_audiobook(storage_root, input_root, "mp3", "libmp3lame")

    other = generate(audiobook())

    path =
      "/audiobooks/#{ready.id}/download" <>
        "?path=/etc/passwd&root=/&filename=other.mp3&id=#{other.id}"

    conn = get(download_conn(conn, storage_root), path)

    # The route's own ID stays authoritative, so the owned master is served.
    assert conn.status == 200
    assert conn.resp_body == File.read!(master_path)

    assert [disposition] = get_resp_header(conn, "content-disposition")
    assert disposition =~ "The%20Long%20Book.mp3"
    refute disposition =~ "passwd"
    refute disposition =~ "other.mp3"
  end

  test "the download keeps the browser pipeline's secure headers", %{
    conn: conn,
    storage_root: storage_root,
    input_root: input_root
  } do
    %{ready: ready} = ready_audiobook(storage_root, input_root, "mp3", "libmp3lame")

    conn = get(download_conn(conn, storage_root), ~p"/audiobooks/#{ready.id}/download")

    assert conn.status == 200
    assert ["nosniff"] = get_resp_header(conn, "x-content-type-options")
    assert ["none"] = get_resp_header(conn, "x-permitted-cross-domain-policies")
    assert ["strict-origin-when-cross-origin"] = get_resp_header(conn, "referrer-policy")
    assert [csp] = get_resp_header(conn, "content-security-policy")
    assert csp =~ "frame-ancestors"
  end

  test "the library and detail routes keep working", %{conn: conn} do
    assert conn |> get(~p"/audiobooks") |> html_response(:ok)

    {404, _headers, _body} =
      assert_error_sent(404, fn -> get(conn, ~p"/audiobooks/#{Ash.UUIDv7.generate()}") end)
  end

  # The trusted per-call storage root of this request.
  #
  # The key lives in `conn.private`, which no client can write, so it is a
  # server-private seam and not a public override. Without it the configured
  # root is used.
  defp download_conn(conn, storage_root) do
    Plug.Conn.put_private(conn, :sound_shelf_storage_root, storage_root)
  end

  # The fixed text of an audiobook that is not ready yet.
  defp not_ready_message do
    "This audiobook is not ready to download yet. Wait for the import to finish and try again."
  end

  # The fixed text of an unavailable master.
  defp unavailable_message do
    "This audiobook's audio file is not available right now. Please try again later."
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

  # A ready audiobook whose owned master was published from a real file.
  #
  # The reservation, the candidate and the publication are the storage
  # module's own path, so the downloaded master is the one that was published.
  defp ready_audiobook(storage_root, input_root, extension, codec) do
    input = MediaFixtures.audio(input_root, extension, codec)

    assert {:ok, reference} =
             Storage.stage_upload(
               %{path: input, filename: "book.#{extension}"},
               %{author: @author, title: @title},
               root: storage_root,
               max_upload_bytes: 1_000_000
             )

    assert {:ok, attempt} = Storage.allocate_candidate_attempt(reference, root: storage_root)
    File.write!(attempt.candidate_path, File.read!(input))

    assert {:ok, %{master_path: master_path}} =
             Storage.publish_master(attempt, @title, root: storage_root)

    audiobook = generate(audiobook(staged_source: reference))

    assert {:ok, ready} =
             Library.mark_ready(audiobook, %{}, private_arguments: %{master_path: master_path})

    %{ready: ready, master_path: Path.join(storage_root, master_path)}
  end
end
