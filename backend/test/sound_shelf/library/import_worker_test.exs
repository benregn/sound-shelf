defmodule SoundShelf.Library.ImportWorkerTest do
  @moduledoc """
  The import worker runs one accepted upload from its staged source to a
  published, verified master, and removes the checked source only afterwards.
  """

  # The controlled database failures change the table, so this file cannot
  # run beside other tests.
  use SoundShelf.DataCase, async: false

  import ExUnit.CaptureLog

  alias SoundShelf.HLS.Client
  alias SoundShelf.Library
  alias SoundShelf.Library.ImportWorker
  alias SoundShelf.Media
  alias SoundShelf.Media.Probe
  alias SoundShelf.Media.Runner
  alias SoundShelf.MediaFixtures
  alias SoundShelf.Storage

  @moduletag :tmp_dir

  @title "The Long Book"
  @author "A. Writer"

  setup %{tmp_dir: tmp_dir} do
    Req.Test.verify_on_exit!()
    %{storage_root: Path.join(tmp_dir, "storage")}
  end

  test "publishes a verified master and clears the checked source", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    for {extension, fixture} <- [
          {"mp3", MediaFixtures.mono_mp3(tmp_dir)},
          {"m4a", MediaFixtures.mono_m4a(tmp_dir)}
        ] do
      log = Path.join(tmp_dir, "invocations-#{extension}.log")
      capture = capture_executable(tmp_dir, log)
      jobs = Repo.aggregate(Oban.Job, :count)
      {audiobook, reference} = accept_upload(tmp_dir, storage_root, fixture)

      # the acceptance commits the import job with the record
      assert Repo.aggregate(Oban.Job, :count) == jobs + 1

      assert :ok =
               ImportWorker.import_audiobook(audiobook.id,
                 root: storage_root,
                 media_opts: [executable: capture]
               )

      ready = Library.get_audiobook!(audiobook.id)

      assert ready.state == :ready
      assert ready.master_path == reference.storage_directory <> "/The Long Book." <> extension
      assert ready.upload_path == nil
      assert ready.last_error == nil

      # the identity, the approved metadata and the directory did not change
      assert ready.id == audiobook.id
      assert ready.title == @title
      assert ready.author == @author
      assert ready.storage_directory == audiobook.storage_directory

      # the published master is a real file of the source's own format
      master = Path.join(storage_root, ready.master_path)
      assert File.regular?(master)

      media = probe(master)
      assert media.codec == codec(extension)
      assert media.container == container(extension)
      assert media.tags["title"] == @title
      assert media.tags["artist"] == @author
      assert decodes?(master)

      # the staged source is gone and its reference is cleared
      refute source_exists?(storage_root, reference)
      book = Path.join(storage_root, ready.storage_directory)

      refute book
             |> File.ls!()
             |> Enum.any?(&String.starts_with?(&1, ".attempt-"))
    end
  end

  test "keeps the upload path unchanged and acquires nothing", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    # An acquisition of an upload would be visible here.
    Process.put({Client, :req_test_options}, plug: {Req.Test, self()})
    test_pid = self()

    Req.Test.stub(self(), fn conn ->
      send(test_pid, {:requested, conn.request_path})

      conn |> Plug.Conn.put_status(:not_found) |> Plug.Conn.resp(:not_found, "missing")
    end)

    source = MediaFixtures.mono_mp3(tmp_dir)
    {audiobook, reference} = accept_upload(tmp_dir, storage_root, source)

    assert :ok = ImportWorker.import_audiobook(audiobook.id, root: storage_root)

    ready = Library.get_audiobook!(audiobook.id)

    # the upload keeps its own kind, its own master and its own cleanup
    assert ready.state == :ready
    assert ready.acquisition_kind == :upload
    assert ready.master_path == reference.storage_directory <> "/The Long Book.mp3"
    assert ready.upload_path == nil
    refute source_exists?(storage_root, reference)

    # the upload path acquired nothing
    refute_received {:requested, _path}
  end

  test "runs the committed job of an accepted upload to a published master", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    for {extension, fixture} <- [
          {"mp3", MediaFixtures.mono_mp3(tmp_dir)},
          {"m4a", MediaFixtures.mono_m4a(tmp_dir)}
        ] do
      {audiobook, reference} = accept_upload(tmp_dir, storage_root, fixture)

      # the committed job carries nothing but the audiobook ID
      job = committed_job(audiobook.id)
      assert job.args == %{"audiobook_id" => audiobook.id}
      assert job.worker == "SoundShelf.Library.ImportWorker"
      assert job.queue == "imports"

      # the worker runs in its own process, like the queue runs it, and it
      # reads the committed record and the committed source
      parent = self()

      pid =
        spawn(fn ->
          receive do
            :run -> send(parent, {:imported, ImportWorker.perform(job, root: storage_root)})
          end
        end)

      Ecto.Adapters.SQL.Sandbox.allow(Repo, self(), pid)
      send(pid, :run)

      assert_receive {:imported, :ok}, 120_000

      ready = Library.get_audiobook!(audiobook.id)

      assert ready.state == :ready
      assert ready.master_path == reference.storage_directory <> "/The Long Book." <> extension
      assert ready.upload_path == nil

      # the published master is a real file of the source's own format
      master = Path.join(storage_root, ready.master_path)
      assert File.regular?(master)

      media = probe(master)
      assert media.codec == codec(extension)
      assert media.tags["title"] == @title
      assert media.tags["artist"] == @author

      # the checked source is gone and its reference is cleared
      refute source_exists?(storage_root, reference)
    end
  end

  test "fetches, embeds and persists a supplied cover without re-encoding audio", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    replacement = MediaFixtures.replacement_jpeg(tmp_dir)
    bytes = File.read!(replacement)
    test_pid = self()

    for {extension, encoder} <- [{"mp3", "libmp3lame"}, {"m4a", "aac"}] do
      log = Path.join(tmp_dir, "invocations-#{extension}.log")
      capture = capture_executable(tmp_dir, log)

      Req.Test.stub(__MODULE__, fn conn ->
        send(test_pid, :cover_requested)

        conn
        |> Plug.Conn.put_resp_header("content-type", "image/jpeg")
        |> Plug.Conn.resp(:ok, bytes)
      end)

      source = MediaFixtures.decorated(tmp_dir, extension, encoder, measurable: true)

      {audiobook, reference} =
        accept_upload(tmp_dir, storage_root, source, cover_image_url: "https://covers.example/new-#{extension}.jpg")

      assert :ok =
               ImportWorker.import_audiobook(audiobook.id,
                 root: storage_root,
                 cover_test_plug: {Req.Test, __MODULE__},
                 media_opts: [executable: capture],
                 before_cleanup: fn ->
                   ready_before_cleanup = Library.get_audiobook!(audiobook.id)
                   published = Path.join(storage_root, ready_before_cleanup.master_path)

                   send(test_pid, {
                     :cover_master_before_source_cleanup,
                     File.regular?(published),
                     source_exists?(storage_root, reference),
                     artwork_digest(published)
                   })

                   :ok
                 end
               )

      assert_received {:cover_master_before_source_cleanup, true, true, digest}
      assert is_binary(digest)
      ready = Library.get_audiobook!(audiobook.id)
      master = Path.join(storage_root, ready.master_path)
      assert ready.state == :ready
      assert ready.cover_path == ready.storage_directory <> "/cover.jpg"
      assert ready.cover_error == nil
      master_artwork = artwork_digest(master)
      source_artwork = artwork_digest(source)
      assert master_artwork != source_artwork
      saved_cover = Path.join(storage_root, ready.cover_path)
      assert File.read!(saved_cover) == bytes

      master_media = probe(master)
      source_media = probe(source)
      assert master_media.tags["title"] == @title
      assert master_media.tags["artist"] == @author
      assert master_media.tags["genre"] == source_media.tags["genre"]
      assert master_media.tags["date"] == source_media.tags["date"]
      assert master_media.tags["composer"] == source_media.tags["composer"]
      assert chapter_titles(master_media) == chapter_titles(source_media)
      assert audio_layout(master_media) == audio_layout(source_media)
      {loudness_value, true_peak} = loudness(master)
      assert_in_delta loudness_value, -16.0, 1.0
      assert true_peak <= -1.0
      assert encode_count(log) == 1
      assert decodes?(master)
      assert_received :cover_requested

      assert :ok = ImportWorker.import_audiobook(audiobook.id, root: storage_root)
      refute_received :cover_requested
      assert encode_count(log) == 1
    end
  end

  test "reuses a published cover master before another fetch or encode", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    test_pid = self()
    cover = MediaFixtures.replacement_jpeg(tmp_dir)
    bytes = File.read!(cover)

    Req.Test.stub(__MODULE__, fn conn ->
      send(test_pid, :cover_requested)

      conn
      |> Plug.Conn.put_resp_header("content-type", "image/jpeg")
      |> Plug.Conn.resp(:ok, bytes)
    end)

    log = Path.join(tmp_dir, "invocations.log")
    executable = capture_executable(tmp_dir, log)
    source = MediaFixtures.decorated(tmp_dir, "m4a", "aac", measurable: true)

    {audiobook, reference} =
      accept_upload(tmp_dir, storage_root, source, cover_image_url: "https://covers.example/rerun.jpg")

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
    Repo.query!("ALTER TABLE audiobooks DROP CONSTRAINT blocked_cover_ready")

    assert :ok =
             ImportWorker.import_audiobook(audiobook.id,
               root: storage_root,
               cover_test_plug: {Req.Test, __MODULE__},
               media_opts: [executable: executable]
             )

    refute_received :cover_requested
    assert encode_count(log) == 1
    assert Library.get_audiobook!(audiobook.id).state == :ready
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

  test "keeps the verified audio and downloaded file when cover embedding fails", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    cover = MediaFixtures.replacement_jpeg(tmp_dir)
    cover_bytes = File.read!(cover)

    Req.Test.stub(__MODULE__, fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "image/jpeg")
      |> Plug.Conn.resp(:ok, cover_bytes)
    end)

    source = MediaFixtures.decorated(tmp_dir, "mp3", "libmp3lame", measurable: true)

    {audiobook, _reference} =
      accept_upload(tmp_dir, storage_root, source, cover_image_url: "https://covers.example/remux-fails.jpg")

    log = Path.join(tmp_dir, "invocations.log")
    executable = failing_cover_tool(tmp_dir, log)

    assert :ok =
             ImportWorker.import_audiobook(audiobook.id,
               root: storage_root,
               cover_test_plug: {Req.Test, __MODULE__},
               media_opts: [executable: executable]
             )

    ready = Library.get_audiobook!(audiobook.id)
    master = Path.join(storage_root, ready.master_path)
    assert ready.state == :ready
    assert ready.cover_path == ready.storage_directory <> "/cover.jpg"

    assert ready.cover_error ==
             "supplied cover could not be embedded; existing artwork was retained"

    saved_cover = Path.join(storage_root, ready.cover_path)
    assert File.read!(saved_cover) == cover_bytes
    master_artwork = artwork_digest(master)
    source_artwork = artwork_digest(source)
    assert master_artwork == source_artwork
    assert encode_count(log) == 1
    assert decodes?(master)
  end

  test "keeps audio usable and records a cover warning when the optional fetch fails", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    Req.Test.stub(
      __MODULE__,
      &Plug.Conn.resp(&1, :service_unavailable, "private transport detail")
    )

    source = MediaFixtures.decorated(tmp_dir, "mp3", "libmp3lame", measurable: true)

    {audiobook, _reference} =
      accept_upload(tmp_dir, storage_root, source, cover_image_url: "https://covers.example/fail.jpg")

    assert :ok =
             ImportWorker.import_audiobook(audiobook.id,
               root: storage_root,
               cover_test_plug: {Req.Test, __MODULE__}
             )

    ready = Library.get_audiobook!(audiobook.id)
    assert ready.state == :ready
    assert ready.cover_error == "supplied cover could not be fetched"
    assert ready.cover_path == nil
    master = Path.join(storage_root, ready.master_path)
    assert artwork_digest(master) == artwork_digest(source)
    assert decodes?(master)
  end

  test "keeps the supported tags, chapters and artwork in the published master", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    for {extension, encoder} <- [{"mp3", "libmp3lame"}, {"m4a", "aac"}] do
      log = Path.join(tmp_dir, "invocations-#{extension}.log")
      capture = capture_executable(tmp_dir, log)
      source = MediaFixtures.decorated(tmp_dir, extension, encoder, measurable: true)

      {audiobook, reference} =
        accept_upload(tmp_dir, storage_root, source,
          series: "Entered Series",
          source_url: "https://example.test/book"
        )

      test_pid = self()

      assert :ok =
               ImportWorker.import_audiobook(audiobook.id,
                 root: storage_root,
                 media_opts: [executable: capture],
                 before_cleanup: fn ->
                   send(
                     test_pid,
                     {:inspected, inspect_master(storage_root, Library.get_audiobook!(audiobook.id))}
                   )

                   :ok
                 end
               )

      # the final master was inspected while the original still existed
      assert_received {:inspected, facts}
      refute facts[:error]
      assert facts.source_exists

      master = facts.master
      source_media = facts.source

      # the entered title and author win
      assert master.tags["title"] == @title
      assert master.tags["artist"] == @author

      # the supplied series and source URL become the album and comment tags
      assert master.tags["album"] == "Entered Series"
      assert master.tags["comment"] == "https://example.test/book"

      # the other supported source tags are preserved
      assert master.tags["genre"] == "Science Fiction"
      assert master.tags["date"] == "2024-05-06"
      assert master.tags["composer"] == "A. Composer"

      # the supported chapters are preserved
      assert chapter_titles(master) == chapter_titles(source_media)

      # the supported attached picture is preserved with the same payload
      assert [%{"codec_name" => "mjpeg"}] = master.artwork
      assert facts.master_artwork == facts.source_artwork
      assert facts.master_artwork != nil

      # the container and the audio layout are the source's own
      assert master.codec == source_media.codec
      assert master.container == source_media.container
      assert audio_layout(master) == audio_layout(source_media)

      # the master decodes completely and is normalized
      assert decodes?(facts.master_path)
      {loudness, true_peak} = loudness(facts.master_path)
      assert_in_delta loudness, -16.0, 1.0
      assert true_peak <= -1.0

      # the audio was encoded exactly once
      assert encode_count(log) == 1

      # the checked source is gone and its reference is cleared
      ready = Library.get_audiobook!(audiobook.id)
      assert ready.state == :ready
      assert ready.upload_path == nil
      refute source_exists?(storage_root, reference)
    end
  end

  test "keeps the source album and comment when the library supplies neither", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    source = MediaFixtures.decorated(tmp_dir, "mp3", "libmp3lame", measurable: true)
    {audiobook, _reference} = accept_upload(tmp_dir, storage_root, source)
    test_pid = self()

    assert :ok =
             ImportWorker.import_audiobook(audiobook.id,
               root: storage_root,
               before_cleanup: fn ->
                 send(
                   test_pid,
                   {:inspected, inspect_master(storage_root, Library.get_audiobook!(audiobook.id))}
                 )

                 :ok
               end
             )

    assert_received {:inspected, facts}
    refute facts[:error]

    # the source's own album and comment are preserved
    assert facts.master.tags["album"] == "Series One"
    assert facts.master.tags["comment"] == "RIFFdataWAVE"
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

    assert :ok =
             ImportWorker.import_audiobook(audiobook.id,
               root: storage_root,
               media_opts: [executable: capture],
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

    # the rerun verified and reused the published master; it never encoded again
    assert encode_count(log) == 1
  end

  test "refuses an existing master that lost the supported artwork and keeps the source", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    source = MediaFixtures.decorated(tmp_dir, "mp3", "libmp3lame", measurable: true)
    {audiobook, reference} = accept_upload(tmp_dir, storage_root, source)

    master_path =
      write_master!(
        storage_root,
        reference,
        @title,
        master_without_artwork(tmp_dir, storage_root, reference)
      )

    master_bytes = File.read!(master_path)

    assert {:error, :artwork_mismatch} =
             ImportWorker.import_audiobook(audiobook.id, root: storage_root)

    # the master is untouched and the source is kept
    assert File.read!(master_path) == master_bytes
    assert source_exists?(storage_root, reference)
    assert Library.get_audiobook!(audiobook.id).state == :processing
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

  test "refuses an existing master that lost the supported chapters and keeps the source", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    source = MediaFixtures.decorated(tmp_dir, "mp3", "libmp3lame", measurable: true)
    {audiobook, reference} = accept_upload(tmp_dir, storage_root, source)

    master_path =
      write_master!(
        storage_root,
        reference,
        @title,
        master_without_chapters(tmp_dir, storage_root, reference)
      )

    master_bytes = File.read!(master_path)

    assert {:error, :chapter_mismatch} =
             ImportWorker.import_audiobook(audiobook.id, root: storage_root)

    # the master is untouched and the source is kept
    assert File.read!(master_path) == master_bytes
    assert source_exists?(storage_root, reference)
    assert Library.get_audiobook!(audiobook.id).state == :processing
  end

  test "refuses an existing master that carries other tags and keeps the source", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    source = MediaFixtures.decorated(tmp_dir, "mp3", "libmp3lame", measurable: true)
    {audiobook, reference} = accept_upload(tmp_dir, storage_root, source)

    other = MediaFixtures.normalized_mp3(tmp_dir, "other.mp3", "Another Book", "B. Writer")
    master_path = write_master!(storage_root, reference, @title, other)
    master_bytes = File.read!(master_path)

    assert {:error, :metadata_mismatch} =
             ImportWorker.import_audiobook(audiobook.id, root: storage_root)

    # the master is untouched and the source is kept
    assert File.read!(master_path) == master_bytes
    assert source_exists?(storage_root, reference)
    assert Library.get_audiobook!(audiobook.id).state == :processing
  end

  test "refuses a symlinked master and keeps the source", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    {audiobook, reference} = accept_upload(tmp_dir, storage_root, MediaFixtures.mono_mp3(tmp_dir))

    assert {:ok, master_reference} = Storage.expected_master_path(reference, @title)
    master_path = Path.join(storage_root, master_reference)
    foreign = MediaFixtures.mono_mp3(tmp_dir)
    File.ln_s!(foreign, master_path)

    assert {:error, :unsafe_file} =
             ImportWorker.import_audiobook(audiobook.id, root: storage_root)

    # the foreign master is untouched and the source is kept
    assert File.exists?(master_path)
    assert source_exists?(storage_root, reference)
    assert Library.get_audiobook!(audiobook.id).state == :processing
  end

  test "does not process a failed audiobook", %{tmp_dir: tmp_dir, storage_root: storage_root} do
    {audiobook, reference} = accept_upload(tmp_dir, storage_root, MediaFixtures.mono_mp3(tmp_dir))

    assert {:ok, failed} =
             Library.mark_failed(audiobook, %{}, private_arguments: %{last_error: "boom"})

    assert :ok = ImportWorker.import_audiobook(audiobook.id, root: storage_root)

    # the failed audiobook keeps its state, its error and its source
    reloaded = Library.get_audiobook!(audiobook.id)
    assert reloaded.state == :failed
    assert reloaded.last_error == "boom"
    assert reloaded.upload_path == failed.upload_path
    assert source_exists?(storage_root, reference)
  end

  test "resolves the master and succeeds for a ready audiobook whose source is gone", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    log = Path.join(tmp_dir, "invocations.log")
    capture = capture_executable(tmp_dir, log)
    {audiobook, reference} = accept_upload(tmp_dir, storage_root, MediaFixtures.mono_mp3(tmp_dir))

    assert :ok =
             ImportWorker.import_audiobook(audiobook.id,
               root: storage_root,
               media_opts: [executable: capture]
             )

    ready = Library.get_audiobook!(audiobook.id)
    assert ready.state == :ready
    assert ready.upload_path == nil
    refute source_exists?(storage_root, reference)

    # a rerun resolves the master and succeeds without the original source
    assert :ok =
             ImportWorker.import_audiobook(audiobook.id,
               root: storage_root,
               media_opts: [executable: capture]
             )

    assert Library.get_audiobook!(audiobook.id).state == :ready
    assert encode_count(log) == 1
  end

  test "retains a fetched cover across failed audio preparation and reuses it on retry", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    cover = MediaFixtures.replacement_jpeg(tmp_dir)
    bytes = File.read!(cover)
    parent = self()

    Req.Test.stub(__MODULE__, fn conn ->
      send(parent, :cover_requested)

      conn
      |> Plug.Conn.put_resp_header("content-type", "image/jpeg")
      |> Plug.Conn.resp(:ok, bytes)
    end)

    source = MediaFixtures.decorated(tmp_dir, "mp3", "libmp3lame", measurable: true)

    {audiobook, _reference} =
      accept_upload(tmp_dir, storage_root, source, cover_image_url: "https://covers.example/retry.jpg")

    assert {:error, _reason} =
             ImportWorker.import_audiobook(audiobook.id,
               root: storage_root,
               cover_test_plug: {Req.Test, __MODULE__},
               media_opts: [executable: "/usr/bin/false"]
             )

    assert_received :cover_requested
    before = Library.get_audiobook!(audiobook.id)
    assert before.cover_path == before.storage_directory <> "/cover.jpg"
    cover_path = Path.join(storage_root, before.cover_path)
    assert File.read!(cover_path) == bytes
    assert before.cover_error == nil
    log = Path.join(tmp_dir, "retry.log")

    assert :ok =
             ImportWorker.import_audiobook(audiobook.id,
               root: storage_root,
               cover_test_plug: {Req.Test, __MODULE__},
               media_opts: [executable: capture_executable(tmp_dir, log)]
             )

    refute_received :cover_requested
    ready = Library.get_audiobook!(audiobook.id)
    assert ready.cover_path == before.cover_path
    assert ready.cover_error == nil
    assert is_binary(artwork_digest(Path.join(storage_root, ready.master_path)))
    assert File.read!(cover_path) == bytes
    assert ready.cover_error == nil
  end

  test "keeps the source reference when the cleanup is refused", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    {audiobook, reference} = accept_upload(tmp_dir, storage_root, MediaFixtures.mono_mp3(tmp_dir))

    # An unexpected file keeps the source attempt directory from becoming
    # empty, so the targeted cleanup cannot remove it.
    stray = Path.join([storage_root, Path.dirname(reference.source_path), "stray.txt"])
    File.write!(stray, "stray")

    log =
      capture_log(fn ->
        assert :ok = ImportWorker.import_audiobook(audiobook.id, root: storage_root)
      end)

    # the refused cleanup is bounded and the job stays successful
    assert log =~ "import_source_cleanup_failed"
    assert log =~ audiobook.id
    refute log =~ storage_root

    ready = Library.get_audiobook!(audiobook.id)
    assert ready.state == :ready
    assert ready.upload_path == reference.source_path
    assert File.exists?(stray)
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

  test "records a separate artwork warning and keeps the verified audio usable", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    log = Path.join(tmp_dir, "invocations.log")
    capture = capture_executable(tmp_dir, log)

    # A PNG attached picture is a genuine unsupported case: the JPEG picture
    # is the supported one.
    source =
      MediaFixtures.decorated(tmp_dir, "mp3", "libmp3lame", measurable: true, image: :png)

    {audiobook, reference} = accept_upload(tmp_dir, storage_root, source)

    assert :ok =
             ImportWorker.import_audiobook(audiobook.id,
               root: storage_root,
               media_opts: [executable: capture]
             )

    ready = Library.get_audiobook!(audiobook.id)

    # the warning is separate from the audio result
    assert ready.state == :ready
    assert ready.last_error == nil

    assert ready.cover_error ==
             "attached artwork uses an unsupported image codec and was not preserved"

    # the audio is usable and the warning never triggers another encode
    master = Path.join(storage_root, ready.master_path)
    assert decodes?(master)
    assert probe(master).tags["title"] == @title
    assert encode_count(log) == 1

    # the checked source is gone and its reference is cleared
    assert ready.upload_path == nil
    refute source_exists?(storage_root, reference)
  end

  test "runs the import through the Oban entry point with a per-call root", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    {audiobook, reference} = accept_upload(tmp_dir, storage_root, MediaFixtures.mono_mp3(tmp_dir))

    # The job carries only the audiobook ID. The storage root is trusted
    # application code for this call, never a job argument.
    assert :ok =
             ImportWorker.perform(%Oban.Job{args: %{"audiobook_id" => audiobook.id}},
               root: storage_root
             )

    ready = Library.get_audiobook!(audiobook.id)
    assert ready.state == :ready
    assert ready.upload_path == nil
    refute source_exists?(storage_root, reference)
  end

  test "refuses job arguments that carry anything but the audiobook id", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    {audiobook, reference} = accept_upload(tmp_dir, storage_root, MediaFixtures.mono_mp3(tmp_dir))

    job = %Oban.Job{args: %{"audiobook_id" => audiobook.id, "path" => "/etc/passwd"}}

    assert {:error, :invalid_arguments} = ImportWorker.perform(job)
    assert {:error, :invalid_arguments} = ImportWorker.perform(%Oban.Job{args: %{}})

    # the same guard applies to the trusted per-call path
    assert {:error, :invalid_arguments} = ImportWorker.perform(job, root: storage_root)

    assert {:error, :invalid_arguments} =
             ImportWorker.perform(%Oban.Job{args: %{}}, root: storage_root)

    # the record and its source are untouched
    assert Library.get_audiobook!(audiobook.id).state == :processing
    assert source_exists?(storage_root, reference)
  end

  test "keeps the source and the job successful when the cleanup inspection raises", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    {audiobook, reference} = accept_upload(tmp_dir, storage_root, MediaFixtures.mono_mp3(tmp_dir))

    log =
      capture_log(fn ->
        assert :ok =
                 ImportWorker.import_audiobook(audiobook.id,
                   root: storage_root,
                   before_cleanup: fn -> raise "the inspection failed" end
                 )
      end)

    # the unexpected failure stays bounded and the job stays successful
    assert log =~ "import_cleanup_failed"
    assert log =~ "reason=unexpected"
    assert log =~ audiobook.id
    refute log =~ storage_root

    ready = Library.get_audiobook!(audiobook.id)

    # the audiobook is ready and its master is published
    assert ready.state == :ready
    assert ready.master_path != nil

    # the uncertain cleanup kept the source and its reference
    assert ready.upload_path == reference.source_path
    assert source_exists?(storage_root, reference)
  end

  test "keeps the source and the job successful when the source deletion raises", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    {audiobook, reference} = accept_upload(tmp_dir, storage_root, MediaFixtures.mono_mp3(tmp_dir))

    log =
      capture_log(fn ->
        assert :ok =
                 ImportWorker.import_audiobook(audiobook.id,
                   root: storage_root,
                   deletion: raising_deletion(:source)
                 )
      end)

    # the unexpected failure stays bounded and the job stays successful
    assert log =~ "import_source_cleanup_failed"
    assert log =~ "reason=unexpected"
    assert log =~ audiobook.id
    refute log =~ storage_root

    ready = Library.get_audiobook!(audiobook.id)

    # the audiobook is ready and its master is published
    assert ready.state == :ready
    assert ready.master_path != nil

    # the uncertain deletion kept the source and its reference
    assert ready.upload_path == reference.source_path
    assert source_exists?(storage_root, reference)
  end

  test "keeps the source and the job successful when the source deletion raises on a ready audiobook",
       %{
         tmp_dir: tmp_dir,
         storage_root: storage_root
       } do
    {audiobook, reference} = accept_upload(tmp_dir, storage_root, MediaFixtures.mono_mp3(tmp_dir))

    # the first attempt leaves the source behind, so the audiobook is ready
    # with a source that still has to be cleaned
    log =
      capture_log(fn ->
        assert :ok =
                 ImportWorker.import_audiobook(audiobook.id,
                   root: storage_root,
                   deletion: raising_deletion(:source)
                 )
      end)

    assert log =~ "import_source_cleanup_failed"
    assert Library.get_audiobook!(audiobook.id).upload_path == reference.source_path

    # the ready duplicate cleans up as well, and its failure stays bounded
    log =
      capture_log(fn ->
        assert :ok =
                 ImportWorker.import_audiobook(audiobook.id,
                   root: storage_root,
                   deletion: raising_deletion(:source)
                 )
      end)

    assert log =~ "import_source_cleanup_failed"
    assert log =~ "reason=unexpected"

    ready = Library.get_audiobook!(audiobook.id)
    assert ready.state == :ready
    assert ready.upload_path == reference.source_path
    assert source_exists?(storage_root, reference)
  end

  test "verifies and reuses a master that another attempt published first", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    log = Path.join(tmp_dir, "invocations.log")
    {audiobook, reference} = accept_upload(tmp_dir, storage_root, MediaFixtures.mono_mp3(tmp_dir))

    assert {:ok, master_reference} = Storage.expected_master_path(reference, @title)
    master_path = Path.join(storage_root, master_reference)

    # The master appears while the candidate is verified, so the worker's own
    # publication finds a master that another attempt published first.
    capture = publishing_executable(tmp_dir, log, master_path)

    output =
      capture_log(fn ->
        assert :ok =
                 ImportWorker.import_audiobook(audiobook.id,
                   root: storage_root,
                   media_opts: [executable: capture]
                 )
      end)

    # the master of the other attempt was verified against the source and
    # reused, not overwritten
    refute output =~ "import_candidate_cleanup_failed"
    assert measurement_count(log) == 2

    ready = Library.get_audiobook!(audiobook.id)
    assert ready.state == :ready
    assert ready.master_path == master_reference
    assert ready.upload_path == nil
    refute source_exists?(storage_root, reference)
  end

  test "keeps the job successful when the late candidate deletion of a publication race raises",
       %{
         tmp_dir: tmp_dir,
         storage_root: storage_root
       } do
    log = Path.join(tmp_dir, "invocations.log")
    {audiobook, reference} = accept_upload(tmp_dir, storage_root, MediaFixtures.mono_mp3(tmp_dir))

    assert {:ok, master_reference} = Storage.expected_master_path(reference, @title)
    master_path = Path.join(storage_root, master_reference)

    # The master appears while the candidate is verified, so the worker's own
    # publication finds a master that another attempt published first.
    capture = publishing_executable(tmp_dir, log, master_path)

    output =
      capture_log(fn ->
        assert :ok =
                 ImportWorker.import_audiobook(audiobook.id,
                   root: storage_root,
                   media_opts: [executable: capture],
                   deletion: raising_deletion(:candidate)
                 )
      end)

    # the late candidate deletion stays bounded and the job stays successful
    assert output =~ "import_candidate_cleanup_failed"
    assert output =~ "reason=unexpected"

    ready = Library.get_audiobook!(audiobook.id)
    assert ready.state == :ready
    assert ready.master_path == master_reference
    assert ready.upload_path == nil
    refute source_exists?(storage_root, reference)
  end

  test "runs on the imports queue with three attempts and a finite timeout" do
    assert ImportWorker.__opts__()[:queue] == :imports
    assert ImportWorker.__opts__()[:max_attempts] == 3

    timeout = ImportWorker.timeout(%Oban.Job{})
    assert is_integer(timeout)
    assert timeout == 20 * 60 * 60 * 1_000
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

  # The committed job of one audiobook.
  defp committed_job(audiobook_id) do
    query = from(job in Oban.Job, where: job.args["audiobook_id"] == ^audiobook_id)

    Repo.one!(query)
  end

  # The facts of the published master, read while the original source still
  # exists.
  defp inspect_master(storage_root, record) do
    master = Path.join(storage_root, record.master_path)
    source = Path.join(storage_root, record.upload_path)

    case {Probe.probe(master), Probe.probe(source)} do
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

  defp audio_layout(media) do
    media.streams
    |> Enum.filter(&(&1.type == "audio"))
    |> Enum.map(&{&1.codec, &1.sample_rate, &1.channels})
  end

  defp probe(path) do
    assert {:ok, media} = Probe.probe(path)
    media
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

  # The number of source measurement passes. A reused master is verified
  # against the source, so it measures the source a second time.
  defp measurement_count(log) do
    log
    |> invocations()
    |> Enum.count(fn args -> "-progress" in args and "-xerror" not in args end)
  end

  # A trusted fault injection for the checked deletions: it raises inside
  # the deletion of one kind and runs the real deletion of the other.
  defp raising_deletion(kind) do
    fn
      ^kind, _operation -> raise "the cleanup failed"
      _other, operation -> operation.()
    end
  end

  # The payload of the attached picture, measured the way the media module
  # measures it.
  defp artwork_digest(path) do
    case Probe.probe(path) do
      {:ok, %{artwork: [_picture]}} -> digest(path)
      _other -> nil
    end
  end

  defp digest(path) do
    executable = System.find_executable("ffmpeg")

    arguments =
      ["-nostdin", "-v", "error", "-protocol_whitelist", "file", "-f", demuxer(path)] ++
        ["-i", path, "-map", "0:v:0", "-c", "copy", "-f", "md5", "-"]

    case Runner.run(executable, arguments, timeout: 60_000) do
      {:ok, %{stdout: stdout}} -> stdout |> String.trim() |> String.replace_prefix("MD5=", "")
      _failed -> nil
    end
  end

  # The loudness and the true peak of a real file, measured the way the media
  # module measures them.
  defp loudness(path) do
    executable = System.find_executable("ffmpeg")

    arguments =
      ["-nostdin", "-v", "error", "-protocol_whitelist", "file", "-f", demuxer(path)] ++
        [
          "-i",
          path,
          "-map",
          "0:a:0",
          "-af",
          "loudnorm=I=-16.0:TP=-2.0:print_format=json:stats_file=-",
          "-f",
          "null",
          "-"
        ]

    assert {:ok, %{stdout: stdout}} = Runner.run(executable, arguments, timeout: 120_000)

    stats = Jason.decode!(stdout)
    {String.to_float(stats["input_i"]), String.to_float(stats["input_tp"])}
  end

  # A file decodes completely when FFmpeg reads it without a diagnostic.
  defp decodes?(path) do
    executable = System.find_executable("ffmpeg")

    arguments =
      ["-nostdin", "-v", "error", "-xerror", "-protocol_whitelist", "file", "-f", demuxer(path)] ++
        ["-i", path, "-map", "0:a:0", "-f", "null", "-"]

    case Runner.run(executable, arguments, timeout: 120_000) do
      {:ok, %{stderr: stderr}} -> stderr == ""
      _failed -> false
    end
  end

  defp codec("mp3"), do: "mp3"
  defp codec("m4a"), do: "aac"

  defp container("mp3"), do: "mp3"
  defp container("m4a"), do: "mov"

  defp demuxer(path) do
    if Path.extname(path) == ".m4a", do: "mov", else: "mp3"
  end

  defp muxer(path) do
    if Path.extname(path) == ".m4a", do: "ipod", else: "mp3"
  end

  # Writes a file at the book's deterministic master path and returns its
  # absolute path.
  defp write_master!(storage_root, reference, title, content) do
    assert {:ok, master_reference} = Storage.expected_master_path(reference, title)
    path = Path.join(storage_root, master_reference)
    File.cp!(content, path)
    File.chmod!(path, 0o600)
    path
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

  # A prepared candidate that lost its chapters. Its audio, its tags and its
  # attached picture are the real ones.
  defp master_without_chapters(tmp_dir, storage_root, reference) do
    candidate = prepare_candidate(storage_root, reference)
    stripped = Path.join(tmp_dir, "without-chapters.mp3")

    remux(candidate, stripped, [
      "-map",
      "0:a:0",
      "-map",
      "0:v:0",
      "-c",
      "copy",
      "-map_metadata",
      "0",
      "-map_chapters",
      "-1",
      "-disposition:v:0",
      "attached_pic"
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

  defp publishing_executable(root, log, master_path) do
    path = Path.join(root, "publishing-#{Path.basename(log)}")
    real = System.find_executable("ffmpeg")

    script = [
      "#!/bin/sh",
      "log='#{log}'",
      ~s|for arg in "$@"; do printf '%s\n' "$arg" >> "$log"; done|,
      ~s|printf -- '---\n' >> "$log"|,
      "stage=other",
      "input=''",
      "previous=''",
      ~s|for arg in "$@"; do|,
      ~s|  case "$arg" in -xerror) stage=verification ;; esac|,
      ~s|  if [ "$previous" = "-i" ]; then input="$arg"; fi|,
      ~s|  previous="$arg"|,
      ~s|done|,
      ~s|if [ "$stage" = "verification" ] && [ "$input" != '#{master_path}' ]; then cp "$input" '#{master_path}' 2>/dev/null && chmod 600 '#{master_path}' 2>/dev/null; fi|,
      ~s|exec '#{real}' "$@"|
    ]

    File.write!(path, Enum.join(script, "\n"))
    File.chmod!(path, 0o700)
    path
  end
end
