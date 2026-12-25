defmodule SoundShelf.Library.ImportWorkerFailureTest do
  @moduledoc """
  The import worker cases that inject controlled database failures by
  changing the audiobooks table.
  """

  # The controlled database failures change the table, so this file cannot
  # run beside other tests.
  use SoundShelf.DataCase, async: false

  import ExUnit.CaptureLog

  alias SoundShelf.Audio
  alias SoundShelf.Library
  alias SoundShelf.Library.ImportWorker
  alias SoundShelf.Media
  alias SoundShelf.MediaFixtures
  alias SoundShelf.Storage

  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  @title "The Long Book"
  @author "A. Writer"

  setup %{tmp_dir: tmp_dir} do
    Req.Test.verify_on_exit!()
    %{storage_root: Path.join(tmp_dir, "storage")}
  end

  test "reuses a published cover master before another fetch or encode", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    test_pid = self()
    cover = MediaFixtures.replacement_png(tmp_dir)
    bytes = File.read!(cover)

    Req.Test.stub(__MODULE__, fn conn ->
      send(test_pid, :cover_requested)

      conn
      |> Plug.Conn.put_resp_header("content-type", "image/png")
      |> Plug.Conn.resp(:ok, bytes)
    end)

    log = Path.join(tmp_dir, "invocations.log")
    executable = capture_executable(tmp_dir, log)
    source = MediaFixtures.decorated(tmp_dir, "m4a", "aac", measurable: true)

    {audiobook, reference} =
      accept_upload(tmp_dir, storage_root, source, cover_image_url: "https://covers.example/rerun.png")

    Repo.query!("ALTER TABLE audiobooks ADD CONSTRAINT blocked_cover_ready CHECK (state <> 'ready')")

    on_exit(fn ->
      Repo.query!("ALTER TABLE audiobooks DROP CONSTRAINT IF EXISTS blocked_cover_ready")
    end)

    assert {:error, :ready_failed} =
             ImportWorker.import_audiobook(audiobook.id,
               root: storage_root,
               cover_test_plug: {Req.Test, __MODULE__},
               media_opts: [executable: executable]
             )

    assert_received :cover_requested
    assert source_exists?(storage_root, reference)

    # the published master with the embedded PNG cover is already in place
    assert {:ok, master_reference} = Storage.expected_master_path(reference, @title)
    published = Path.join(storage_root, master_reference)
    master_bytes = File.read!(published)

    Repo.query!("ALTER TABLE audiobooks DROP CONSTRAINT blocked_cover_ready")

    assert :ok =
             ImportWorker.import_audiobook(audiobook.id,
               root: storage_root,
               cover_test_plug: {Req.Test, __MODULE__},
               media_opts: [executable: executable]
             )

    refute_received :cover_requested
    assert encode_count(log) == 1
    assert File.read!(published) == master_bytes

    ready = Library.get_audiobook!(audiobook.id)
    assert ready.state == :ready
    assert ready.cover_path == ready.storage_directory <> "/cover.png"
    saved_cover = Path.join(storage_root, ready.cover_path)
    assert File.read!(saved_cover) == bytes
  end

  test "recovers a published replacement when cover result and ready writes initially fail", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    cover = MediaFixtures.replacement_jpeg(tmp_dir)
    bytes = File.read!(cover)
    parent = self()

    Req.Test.stub(__MODULE__, fn conn ->
      send(parent, :recovery_cover_requested)

      conn
      |> Plug.Conn.put_resp_header("content-type", "image/jpeg")
      |> Plug.Conn.resp(:ok, bytes)
    end)

    source = MediaFixtures.decorated(tmp_dir, "mp3", "libmp3lame", measurable: true)

    {audiobook, _reference} =
      accept_upload(tmp_dir, storage_root, source, cover_image_url: "https://covers.example/recover.jpg")

    log = Path.join(tmp_dir, "invocations.log")
    executable = capture_executable(tmp_dir, log)

    Repo.query!("ALTER TABLE audiobooks ADD CONSTRAINT blocked_cover_result CHECK (cover_path IS NULL)")

    Repo.query!("ALTER TABLE audiobooks ADD CONSTRAINT blocked_ready CHECK (state <> 'ready')")

    assert {:error, :ready_failed} =
             ImportWorker.import_audiobook(audiobook.id,
               root: storage_root,
               cover_test_plug: {Req.Test, __MODULE__},
               media_opts: [executable: executable]
             )

    assert_received :recovery_cover_requested
    Repo.query!("ALTER TABLE audiobooks DROP CONSTRAINT blocked_cover_result")
    Repo.query!("ALTER TABLE audiobooks DROP CONSTRAINT blocked_ready")

    assert :ok =
             ImportWorker.import_audiobook(audiobook.id,
               root: storage_root,
               cover_test_plug: {Req.Test, __MODULE__},
               media_opts: [executable: executable]
             )

    refute_received :recovery_cover_requested
    ready = Library.get_audiobook!(audiobook.id)
    assert ready.cover_path == ready.storage_directory <> "/cover.jpg"

    assert ready.master_path
           |> then(&Path.join(storage_root, &1))
           |> artwork_digest()
           |> is_binary()

    assert ready.cover_path
           |> then(&Path.join(storage_root, &1))
           |> File.read!() == bytes

    assert encode_count(log) == 1
  end

  test "does not fail audio processing when the optional cover result cannot persist", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    cover = MediaFixtures.replacement_jpeg(tmp_dir)
    bytes = File.read!(cover)

    Req.Test.stub(__MODULE__, fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "image/jpeg")
      |> Plug.Conn.resp(:ok, bytes)
    end)

    source = MediaFixtures.decorated(tmp_dir, "mp3", "libmp3lame", measurable: true)

    {audiobook, _reference} =
      accept_upload(tmp_dir, storage_root, source, cover_image_url: "https://covers.example/result-write-fails.jpg")

    Repo.query!("ALTER TABLE audiobooks ADD CONSTRAINT blocked_cover_result CHECK (cover_path IS NULL)")

    on_exit(fn ->
      Repo.query!("ALTER TABLE audiobooks DROP CONSTRAINT IF EXISTS blocked_cover_result")
    end)

    log =
      capture_log(fn ->
        assert :ok =
                 ImportWorker.import_audiobook(audiobook.id,
                   root: storage_root,
                   cover_test_plug: {Req.Test, __MODULE__}
                 )
      end)

    ready = Library.get_audiobook!(audiobook.id)
    assert ready.state == :ready
    assert ready.master_path
    assert ready.cover_path == nil
    assert decodes?(Path.join(storage_root, ready.master_path))
    assert log =~ "import_cover_result_persistence_failed"
    refute log =~ storage_root
  end

  test "keeps remux fallback valid when cover warning persistence is refused", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    cover = MediaFixtures.replacement_jpeg(tmp_dir)
    bytes = File.read!(cover)
    parent = self()

    Req.Test.stub(__MODULE__, fn conn ->
      send(parent, :fallback_cover_requested)

      conn
      |> Plug.Conn.put_resp_header("content-type", "image/jpeg")
      |> Plug.Conn.resp(:ok, bytes)
    end)

    source = MediaFixtures.decorated(tmp_dir, "mp3", "libmp3lame", measurable: true)
    source_artwork = artwork_digest(source)

    {audiobook, _reference} =
      accept_upload(tmp_dir, storage_root, source, cover_image_url: "https://covers.example/fallback-warning-fails.jpg")

    log = Path.join(tmp_dir, "invocations.log")
    executable = failing_cover_tool(tmp_dir, log)

    Repo.query!("ALTER TABLE audiobooks ADD CONSTRAINT blocked_cover_warning CHECK (cover_error IS NULL)")

    Repo.query!("ALTER TABLE audiobooks ADD CONSTRAINT blocked_ready CHECK (state <> 'ready')")

    first_log =
      capture_log(fn ->
        assert {:error, :ready_failed} =
                 ImportWorker.import_audiobook(audiobook.id,
                   root: storage_root,
                   cover_test_plug: {Req.Test, __MODULE__},
                   media_opts: [executable: executable]
                 )
      end)

    assert first_log =~ "import_cover_result_persistence_failed"
    assert_received :fallback_cover_requested
    Repo.query!("ALTER TABLE audiobooks DROP CONSTRAINT blocked_ready")
    Repo.query!("ALTER TABLE audiobooks DROP CONSTRAINT blocked_cover_warning")

    rerun_log =
      capture_log(fn ->
        assert :ok =
                 ImportWorker.import_audiobook(audiobook.id,
                   root: storage_root,
                   cover_test_plug: {Req.Test, __MODULE__},
                   media_opts: [executable: executable]
                 )
      end)

    refute_received :fallback_cover_requested
    refute rerun_log =~ "import_cover_result_persistence_failed"

    ready = Library.get_audiobook!(audiobook.id)
    assert ready.state == :ready
    assert ready.cover_path == ready.storage_directory <> "/cover.jpg"

    assert ready.cover_error ==
             "supplied cover could not be embedded; existing artwork was retained"

    master = Path.join(storage_root, ready.master_path)
    assert artwork_digest(master) == source_artwork
    cover_path = Path.join(storage_root, ready.storage_directory <> "/cover.jpg")
    assert File.read!(cover_path) == bytes
    assert encode_count(log) == 1
  end

  test "reuses adjacent cover after its early reference write fails and audio preparation fails",
       %{
         tmp_dir: tmp_dir,
         storage_root: storage_root
       } do
    cover = MediaFixtures.replacement_jpeg(tmp_dir)
    bytes = File.read!(cover)
    parent = self()

    Req.Test.stub(__MODULE__, fn conn ->
      send(parent, :retained_cover_requested)

      conn
      |> Plug.Conn.put_resp_header("content-type", "image/jpeg")
      |> Plug.Conn.resp(:ok, bytes)
    end)

    source = MediaFixtures.decorated(tmp_dir, "mp3", "libmp3lame", measurable: true)

    {audiobook, _reference} =
      accept_upload(tmp_dir, storage_root, source, cover_image_url: "https://covers.example/lost-reference.jpg")

    Repo.query!("ALTER TABLE audiobooks ADD CONSTRAINT blocked_cover_path CHECK (cover_path IS NULL)")

    assert {:error, _reason} =
             ImportWorker.import_audiobook(audiobook.id,
               root: storage_root,
               cover_test_plug: {Req.Test, __MODULE__},
               media_opts: [executable: "/usr/bin/false"]
             )

    assert_received :retained_cover_requested
    record = Library.get_audiobook!(audiobook.id)
    assert record.cover_path == nil
    adjacent = Path.join(storage_root, record.storage_directory <> "/cover.jpg")
    assert File.read!(adjacent) == bytes

    Repo.query!("ALTER TABLE audiobooks DROP CONSTRAINT blocked_cover_path")
    log = Path.join(tmp_dir, "retry.log")

    assert :ok =
             ImportWorker.import_audiobook(audiobook.id,
               root: storage_root,
               cover_test_plug: {Req.Test, __MODULE__},
               media_opts: [executable: capture_executable(tmp_dir, log)]
             )

    refute_received :retained_cover_requested
    ready = Library.get_audiobook!(audiobook.id)
    assert ready.state == :ready
    assert ready.cover_path == record.storage_directory <> "/cover.jpg"
    assert ready.cover_error == nil
    assert File.read!(adjacent) == bytes
    master = Path.join(storage_root, ready.master_path)
    assert is_binary(artwork_digest(master))
    assert artwork_digest(master) != artwork_digest(source)
    assert encode_count(log) == 1
  end

  test "reuses the published master after a failed ready update without a new encode", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    log = Path.join(tmp_dir, "invocations.log")
    capture = capture_executable(tmp_dir, log)
    source = MediaFixtures.decorated(tmp_dir, "mp3", "libmp3lame", measurable: true)
    {audiobook, reference} = accept_upload(tmp_dir, storage_root, source)
    test_pid = self()

    # A controlled database failure: the record cannot become ready.
    Repo.query!("ALTER TABLE audiobooks ADD CONSTRAINT blocked_ready CHECK (state <> 'ready')")

    assert {:error, :ready_failed} =
             ImportWorker.import_audiobook(audiobook.id,
               root: storage_root,
               media_opts: [executable: capture]
             )

    # the master is published and the source is kept
    assert {:ok, master_reference} = Storage.expected_master_path(reference, @title)
    published = Path.join(storage_root, master_reference)
    assert File.regular?(published)
    assert source_exists?(storage_root, reference)
    assert Library.get_audiobook!(audiobook.id).state == :processing

    Repo.query!("ALTER TABLE audiobooks DROP CONSTRAINT blocked_ready")

    identity = %{job_id: 42, attempt: 2, attempted_at: DateTime.utc_now(:microsecond)}

    assert :ok =
             ImportWorker.import_audiobook(audiobook.id,
               root: storage_root,
               media_opts: [executable: capture],
               import_identity: identity,
               before_cleanup: fn ->
                 send(
                   test_pid,
                   {:inspected, inspect_master(storage_root, Library.get_audiobook!(audiobook.id))}
                 )

                 :ok
               end
             )

    # the published master still carries the preserved content
    assert_received {:inspected, facts}
    refute facts[:error]
    assert facts.source_exists
    assert facts.master.tags["title"] == @title
    assert facts.master.tags["genre"] == "Science Fiction"
    assert chapter_titles(facts.master) == chapter_titles(facts.source)
    assert facts.master_artwork == facts.source_artwork

    ready = Library.get_audiobook!(audiobook.id)
    assert ready.state == :ready
    assert ready.master_path == master_reference
    assert ready.upload_path == nil
    refute source_exists?(storage_root, reference)
    assert ready.import_stage["stage"] == "checking_existing"
    assert ready.import_stage["job_id"] == 42
    assert ready.import_stage["attempt"] == 2

    # the rerun verified and reused the published master; it never encoded again
    assert encode_count(log) == 1
  end

  test "fails closed when a saved replacement is missing and master lost artwork", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    replacement = MediaFixtures.replacement_jpeg(tmp_dir)
    bytes = File.read!(replacement)

    Req.Test.stub(__MODULE__, fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "image/jpeg")
      |> Plug.Conn.resp(:ok, bytes)
    end)

    source = MediaFixtures.mono_mp3(tmp_dir)

    {audiobook, reference} =
      accept_upload(tmp_dir, storage_root, source, cover_image_url: "https://covers.example/lost.jpg")

    Repo.query!("ALTER TABLE audiobooks ADD CONSTRAINT blocked_ready CHECK (state <> 'ready')")

    assert {:error, :ready_failed} =
             ImportWorker.import_audiobook(audiobook.id,
               root: storage_root,
               cover_test_plug: {Req.Test, __MODULE__}
             )

    Repo.query!("ALTER TABLE audiobooks DROP CONSTRAINT blocked_ready")
    saved = Library.get_audiobook!(audiobook.id).cover_path
    assert is_binary(saved)

    record = Library.get_audiobook!(audiobook.id)
    master = Path.join(storage_root, record.storage_directory <> "/The Long Book.mp3")

    stripped = master_without_artwork(tmp_dir, storage_root, reference)
    File.cp!(stripped, master)
    File.chmod!(master, 0o600)

    saved
    |> then(&Path.join(storage_root, &1))
    |> File.rm!()

    assert {:error, :cover_unavailable} =
             ImportWorker.import_audiobook(audiobook.id, root: storage_root)

    assert source_exists?(storage_root, reference)
    assert Library.get_audiobook!(audiobook.id).state == :processing
  end

  test "keeps the source reference when the clear is refused", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    {audiobook, reference} = accept_upload(tmp_dir, storage_root, MediaFixtures.mono_mp3(tmp_dir))

    # A controlled database failure: the retained reference cannot be cleared.
    Repo.query!("ALTER TABLE audiobooks ADD CONSTRAINT kept_source CHECK (upload_path IS NOT NULL)")

    on_exit(fn ->
      Repo.query!("ALTER TABLE audiobooks DROP CONSTRAINT IF EXISTS kept_source")
    end)

    log =
      capture_log(fn ->
        assert :ok = ImportWorker.import_audiobook(audiobook.id, root: storage_root)
      end)

    # the refused clear is bounded and the job stays successful
    assert log =~ "import_source_clear_failed"
    assert log =~ audiobook.id
    refute log =~ storage_root

    ready = Library.get_audiobook!(audiobook.id)
    assert ready.state == :ready
    assert ready.upload_path == reference.source_path
  end

  # -- helpers ------------------------------------------------------------

  # Accepts a real staged upload and returns the record and its reference.
  defp accept_upload(tmp_dir, storage_root, fixture, opts \\ []) do
    title = Keyword.get(opts, :title, @title)
    author = Keyword.get(opts, :author, @author)
    extension = fixture |> Path.extname() |> String.trim_leading(".")

    upload = Path.join(tmp_dir, "upload.#{extension}")
    File.cp!(fixture, upload)

    assert {:ok, reference} =
             Storage.stage_upload(
               %{path: upload, filename: "book.#{extension}"},
               %{author: author, title: title},
               root: storage_root
             )

    File.rm!(upload)

    metadata =
      %{title: title, author: author}
      |> put_optional(:series, opts[:series])
      |> put_optional(:source_url, opts[:source_url])
      |> put_optional(:cover_image_url, opts[:cover_image_url])

    assert {:ok, audiobook} =
             Library.accept_upload(metadata,
               private_arguments: %{staged_source: reference, storage_root: storage_root}
             )

    {audiobook, reference}
  end

  defp put_optional(metadata, _key, nil), do: metadata
  defp put_optional(metadata, key, value), do: Map.put(metadata, key, value)

  # The facts of the published master, read while the original source still
  # exists.
  defp inspect_master(storage_root, record) do
    master = Path.join(storage_root, record.master_path)
    source = Path.join(storage_root, record.upload_path)

    case {Audio.probe(master), Audio.probe(source)} do
      {{:ok, master_media}, {:ok, source_media}} ->
        %{
          master_path: master,
          master: master_media,
          source: source_media,
          source_exists: File.exists?(source),
          master_artwork: artwork_digest(master),
          source_artwork: artwork_digest(source)
        }

      _failed ->
        %{error: :inspection_failed}
    end
  end

  defp chapter_titles(media) do
    Enum.map(media.chapters, &get_in(&1, ["tags", "title"]))
  end

  # The staged source is still on disk.
  defp source_exists?(storage_root, reference) do
    path = Path.join(storage_root, reference.source_path)

    File.exists?(path)
  end

  # The number of encoder invocations the recorded run used.
  defp encode_count(log) do
    log
    |> invocations()
    |> Enum.count(&("-c:a" in &1))
  end

  # The payload of the attached picture, measured the way the media module
  # measures it.
  defp artwork_digest(path) do
    case Audio.probe(path) do
      {:ok, %{artwork: [_picture]}} -> digest(path)
      _other -> nil
    end
  end

  defp digest(path) do
    executable = System.find_executable("ffmpeg")

    arguments =
      ["-nostdin", "-v", "error", "-protocol_whitelist", "file", "-f", demuxer(path)] ++
        ["-i", path, "-map", "0:v:0", "-c", "copy", "-f", "md5", "-"]

    case Audio.run(executable, arguments, timeout: 60_000) do
      {:ok, %{stdout: stdout}} -> stdout |> String.trim() |> String.replace_prefix("MD5=", "")
      _failed -> nil
    end
  end

  # A file decodes completely when FFmpeg reads it without a diagnostic.
  defp decodes?(path) do
    executable = System.find_executable("ffmpeg")

    arguments =
      ["-nostdin", "-v", "error", "-xerror", "-protocol_whitelist", "file", "-f", demuxer(path)] ++
        ["-i", path, "-map", "0:a:0", "-f", "null", "-"]

    case Audio.run(executable, arguments, timeout: 120_000) do
      {:ok, %{stderr: stderr}} -> stderr == ""
      _failed -> false
    end
  end

  defp demuxer(path) do
    if Path.extname(path) == ".m4a", do: "mov", else: "mp3"
  end

  defp muxer(path) do
    if Path.extname(path) == ".m4a", do: "ipod", else: "mp3"
  end

  # A prepared candidate that lost its attached picture. Its audio, its tags
  # and its chapters are the real ones.
  defp master_without_artwork(tmp_dir, storage_root, reference) do
    candidate = prepare_candidate(storage_root, reference)
    stripped = Path.join(tmp_dir, "without-artwork.mp3")

    remux(candidate, stripped, [
      "-map",
      "0:a:0",
      "-c",
      "copy",
      "-map_metadata",
      "0",
      "-map_chapters",
      "0"
    ])
  end

  defp prepare_candidate(storage_root, reference) do
    assert {:ok, prepared} =
             Media.prepare_source(reference, %{title: @title, author: @author}, root: storage_root)

    Path.join(storage_root, prepared.candidate_reference)
  end

  # A copy of a real file with the given stream mapping.
  defp remux(source, destination, mapping) do
    arguments =
      ["-nostdin", "-v", "error", "-y", "-copyts"] ++
        ["-protocol_whitelist", "file", "-f", demuxer(source), "-i", source] ++
        mapping ++ ["-f", muxer(destination), destination]

    {_output, 0} = System.cmd("ffmpeg", arguments, stderr_to_stdout: true)
    destination
  end

  # A test-owned wrapper that records every argument array FFmpeg receives,
  # so a test can count the encoder invocations.
  defp capture_executable(root, log) do
    path = Path.join(root, "capture-#{Path.basename(log)}")
    real = System.find_executable("ffmpeg")

    script = [
      "#!/bin/sh",
      "log='#{log}'",
      ~s(for arg in "$@"; do printf '%s\n' "$arg" >> "$log"; done),
      ~s(printf -- '---\n' >> "$log"),
      ~s(exec '#{real}' "$@")
    ]

    File.write!(path, Enum.join(script, "\n"))
    File.chmod!(path, 0o700)
    path
  end

  # The recorded invocations, in order.
  defp invocations(log) do
    log
    |> File.read!()
    |> String.split("---\n")
    |> Enum.map(&String.split(&1, "\n", trim: true))
    |> Enum.reject(&(&1 == []))
  end

  # A test-owned wrapper that records every argument array FFmpeg receives
  # and publishes the candidate as the book's master while the candidate is
  # verified, so the worker's own publication finds a master that another
  # attempt published first.
  defp failing_cover_tool(root, log) do
    path = Path.join(root, "fail-cover-ffmpeg")
    real = System.find_executable("ffmpeg")

    script = [
      "#!/bin/sh",
      "log='#{log}'",
      ~s|for arg in "$@"; do printf '%s\n' "$arg" >> "$log"; done|,
      ~s|printf -- '---\n' >> "$log"|,
      ~s|for arg in "$@"; do|,
      ~s|  if [ "$arg" = '1:v:0' ]; then exit 1; fi|,
      "done",
      ~s|exec '#{real}' "$@"|
    ]

    File.write!(path, Enum.join(script, "\n"))
    File.chmod!(path, 0o700)
    path
  end
end
