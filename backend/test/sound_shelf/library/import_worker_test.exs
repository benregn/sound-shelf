defmodule SoundShelf.Library.ImportWorkerTest do
  @moduledoc """
  The import worker runs one accepted upload from its staged source to a
  published, verified master, and removes the checked source only afterwards.
  """

  # The cases that change the table to inject database failures live in
  # ImportWorkerFailureTest, and the log-capturing cases live in
  # ImportWorkerLogTest, so these tests run beside other tests.
  use SoundShelf.DataCase, async: true

  alias Ecto.Adapters.SQL.Sandbox
  alias SoundShelf.Audio
  alias SoundShelf.HLS.Client
  alias SoundShelf.Library
  alias SoundShelf.Library.ImportProgress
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

      # the worker entry point, not the implementation beneath it: an
      # automatic delivery enqueue would live in perform/2
      job = committed_job(audiobook.id)

      assert :ok =
               ImportWorker.perform(job,
                 root: storage_root,
                 media_opts: [executable: capture]
               )

      ready = Library.get_audiobook!(audiobook.id)

      assert ready.state == :ready
      assert ready.master_path == reference.storage_directory <> "/The Long Book." <> extension
      assert ready.upload_path == nil
      assert ready.last_error == nil
      # the available job carries no performing claim, so it observes no stage
      assert ready.import_stage == nil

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

      # import completion never enqueues a Yoto delivery: delivery is
      # explicit, so the only jobs in the table are the import jobs
      yoto_jobs = from(job in Oban.Job, where: job.queue == "yoto")
      refute Repo.exists?(yoto_jobs)
      assert Repo.aggregate(Oban.Job, :count) == jobs + 1
    end
  end

  test "records each real upload milestone against the performing Oban attempt", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    source = MediaFixtures.mono_mp3(tmp_dir)
    {audiobook, _reference} = accept_upload(tmp_dir, storage_root, source)
    job = committed_job(audiobook.id)
    job = claim_job(job)
    test_pid = self()

    assert :ok =
             ImportWorker.perform(job,
               root: storage_root,
               checkpoint_writer: checkpoint_writer(test_pid)
             )

    assert observed_stages() == [
             :preparing,
             :encoding,
             :checking_candidate,
             :publishing,
             :checking_published
           ]

    ready = Library.get_audiobook!(audiobook.id)
    assert ready.state == :ready
    assert ready.import_finished_at != nil

    job_id = job.id
    attempt = job.attempt
    attempted_at = DateTime.to_iso8601(job.attempted_at)

    assert %{
             "stage" => "checking_published",
             "job_id" => ^job_id,
             "attempt" => ^attempt,
             "attempted_at" => ^attempted_at,
             "reached_at" => reached_at
           } = ready.import_stage

    assert {:ok, _time, _offset} = DateTime.from_iso8601(reached_at)
  end

  test "a refused checkpoint write does not change the media outcome or induce a retry", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    source = MediaFixtures.mono_mp3(tmp_dir)
    {audiobook, _reference} = accept_upload(tmp_dir, storage_root, source)
    job = committed_job(audiobook.id)
    job = claim_job(job)

    writer = fn record, stage, identity ->
      if stage == :checking_candidate do
        {:error, :refused}
      else
        checkpoint_writer(self()).(record, stage, identity)
      end
    end

    assert :ok =
             ImportWorker.perform(job,
               root: storage_root,
               checkpoint_writer: writer
             )

    ready = Library.get_audiobook!(audiobook.id)
    assert ready.state == :ready
    assert ready.import_stage["stage"] == "checking_published"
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

      Sandbox.allow(Repo, self(), pid)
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
    replacement = MediaFixtures.replacement_png(tmp_dir)
    bytes = File.read!(replacement)
    test_pid = self()

    for {extension, encoder} <- [{"mp3", "libmp3lame"}, {"m4a", "aac"}] do
      log = Path.join(tmp_dir, "invocations-#{extension}.log")
      capture = capture_executable(tmp_dir, log)

      Req.Test.stub(__MODULE__, fn conn ->
        send(test_pid, :cover_requested)

        conn
        |> Plug.Conn.put_resp_header("content-type", "image/png")
        |> Plug.Conn.resp(:ok, bytes)
      end)

      source = MediaFixtures.decorated(tmp_dir, extension, encoder, measurable: true, duration: 4)

      {audiobook, reference} =
        accept_upload(tmp_dir, storage_root, source, cover_image_url: "https://covers.example/new-#{extension}.png")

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
      assert ready.cover_path == ready.storage_directory <> "/cover.png"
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
      # ebur128 reports only one decimal place
      assert true_peak <= -0.9
      assert encode_count(log) == 1
      assert decodes?(master)
      assert_received :cover_requested

      assert :ok = ImportWorker.import_audiobook(audiobook.id, root: storage_root)
      refute_received :cover_requested
      assert encode_count(log) == 1
    end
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

    source = MediaFixtures.decorated(tmp_dir, "mp3", "libmp3lame", measurable: true, duration: 4)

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

  test "a post-replacement sync failure stops before publication and the retry reprepares",
       %{tmp_dir: tmp_dir, storage_root: storage_root} do
    cover = MediaFixtures.replacement_png(tmp_dir)
    cover_bytes = File.read!(cover)

    Req.Test.stub(__MODULE__, fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "image/png")
      |> Plug.Conn.resp(:ok, cover_bytes)
    end)

    # The source carries its own artwork, different from the supplied
    # cover: publishing the changed candidate under the fallback would
    # verify it against artwork it no longer carries.
    source = MediaFixtures.decorated(tmp_dir, "mp3", "libmp3lame", measurable: true, duration: 4)

    {audiobook, _reference} =
      accept_upload(tmp_dir, storage_root, source, cover_image_url: "https://covers.example/sync-fails.png")

    # Directory syncs fail only while the replacement's liveness marker
    # exists — exactly the post-rename syncs inside the protected window.
    # Every other sync of the import runs outside it.
    sync_fun = fn path ->
      marker =
        if path |> Path.basename() |> String.starts_with?(".attempt-") do
          path |> Path.dirname() |> Path.join(".replace-in-progress")
        else
          Path.join(path, ".replace-in-progress")
        end

      if File.exists?(marker), do: {:error, :sync_failed}, else: :ok
    end

    assert {:error, :post_replace_sync_failed} =
             ImportWorker.import_audiobook(audiobook.id,
               root: storage_root,
               cover_test_plug: {Req.Test, __MODULE__},
               media_opts: [sync_directory_fun: sync_fun]
             )

    # Nothing was published and nothing of the changed candidate survives:
    # the book holds neither a master nor an attempt directory, and the
    # record waits for its retry.
    processing = Library.get_audiobook!(audiobook.id)
    assert processing.state == :processing
    assert processing.master_path == nil
    book = Path.join(storage_root, processing.storage_directory)
    refute book |> Path.join("The Long Book.mp3") |> File.exists?()

    refute book
           |> File.ls!()
           |> Enum.any?(&String.starts_with?(&1, ".attempt-"))

    # The retry reprepares from the retained source and publishes the
    # master carrying the supplied artwork.
    assert :ok =
             ImportWorker.import_audiobook(audiobook.id,
               root: storage_root,
               cover_test_plug: {Req.Test, __MODULE__}
             )

    ready = Library.get_audiobook!(audiobook.id)
    assert ready.state == :ready
    assert ready.cover_error == nil
    master = Path.join(storage_root, ready.master_path)
    assert artwork_digest(master) != artwork_digest(source)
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

    source = MediaFixtures.decorated(tmp_dir, "mp3", "libmp3lame", measurable: true, duration: 4)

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

      source =
        MediaFixtures.decorated(tmp_dir, extension, encoder,
          measurable: true,
          image: :png,
          duration: 4
        )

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

      # the supported attached PNG picture is preserved with the same payload
      assert [%{"codec_name" => "png"}] = master.artwork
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
      # ebur128 reports only one decimal place
      assert true_peak <= -0.9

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
    source = MediaFixtures.decorated(tmp_dir, "mp3", "libmp3lame", measurable: true, duration: 4)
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

  test "refuses an existing master that lost the supported artwork and keeps the source", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    source = MediaFixtures.decorated(tmp_dir, "mp3", "libmp3lame", measurable: true, duration: 4)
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

    identity = %{
      job_id: 42,
      attempt: 1,
      attempted_at: DateTime.utc_now(:microsecond)
    }

    assert {:error, :metadata_mismatch} =
             ImportWorker.import_audiobook(audiobook.id,
               root: storage_root,
               import_identity: identity
             )

    # the master is untouched and the source is kept
    assert File.read!(master_path) == master_bytes
    assert source_exists?(storage_root, reference)

    processing = Library.get_audiobook!(audiobook.id)
    assert processing.state == :processing
    assert processing.import_stage["stage"] == "checking_existing"
    assert processing.import_stage["job_id"] == 42
    assert processing.import_stage["attempt"] == 1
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

    identity = %{job_id: 42, attempt: 1, attempted_at: DateTime.utc_now(:microsecond)}

    assert {:error, :unsafe_file} =
             ImportWorker.import_audiobook(audiobook.id,
               root: storage_root,
               import_identity: identity
             )

    # the foreign master is untouched and the source is kept
    assert File.exists?(master_path)
    assert source_exists?(storage_root, reference)

    processing = Library.get_audiobook!(audiobook.id)
    assert processing.state == :processing
    # the unsafe master was found before any checkpoint was entered
    assert processing.import_stage == nil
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

    source = MediaFixtures.decorated(tmp_dir, "mp3", "libmp3lame", measurable: true, duration: 4)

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

  test "records a separate artwork warning and keeps the verified audio usable", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    log = Path.join(tmp_dir, "invocations.log")
    capture = capture_executable(tmp_dir, log)

    # A GIF attached picture is a genuine unsupported case: only the JPEG and
    # PNG pictures are supported.
    source =
      MediaFixtures.decorated(tmp_dir, "mp3", "libmp3lame",
        measurable: true,
        image: :gif,
        duration: 4
      )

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

  test "a raised cleanup inspection fails the attempt and the retry converges", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    {audiobook, reference} = accept_upload(tmp_dir, storage_root, MediaFixtures.mono_mp3(tmp_dir))

    # A raised inspection is a bug in trusted code: the ready commit has
    # already landed, so the attempt fails with the original exception and
    # nothing is removed.
    assert_raise RuntimeError, ~r/inspection failed/, fn ->
      ImportWorker.import_audiobook(audiobook.id,
        root: storage_root,
        before_cleanup: fn -> raise "the inspection failed" end
      )
    end

    ready = Library.get_audiobook!(audiobook.id)

    # the audiobook is ready and its master is published
    assert ready.state == :ready
    assert ready.master_path != nil

    # the interrupted cleanup kept the source and its reference
    assert ready.upload_path == reference.source_path
    assert source_exists?(storage_root, reference)

    # the retried attempt enters through reuse_ready and finishes the
    # pending cleanup
    assert :ok = ImportWorker.import_audiobook(audiobook.id, root: storage_root)

    converged = Library.get_audiobook!(audiobook.id)
    assert converged.state == :ready
    assert converged.upload_path == nil
    refute source_exists?(storage_root, reference)
  end

  test "a raised source deletion fails the attempt and the retry converges", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    {audiobook, reference} = accept_upload(tmp_dir, storage_root, MediaFixtures.mono_mp3(tmp_dir))

    assert_raise RuntimeError, ~r/cleanup failed/, fn ->
      ImportWorker.import_audiobook(audiobook.id,
        root: storage_root,
        deletion: raising_deletion(:source)
      )
    end

    ready = Library.get_audiobook!(audiobook.id)
    assert ready.state == :ready
    assert ready.upload_path == reference.source_path
    assert source_exists?(storage_root, reference)

    # the retried ready job re-enters cleanup through reuse_ready
    assert :ok = ImportWorker.import_audiobook(audiobook.id, root: storage_root)

    converged = Library.get_audiobook!(audiobook.id)
    assert converged.upload_path == nil
    refute source_exists?(storage_root, reference)
  end

  test "a raised candidate deletion of a publication race fails the attempt",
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

    identity = %{job_id: 42, attempt: 1, attempted_at: DateTime.utc_now(:microsecond)}

    # The raised candidate deletion is a bug: the ready commit already
    # landed and the source cleanup already ran, so the attempt fails with
    # the original exception and only the candidate attempt stays behind.
    assert_raise RuntimeError, ~r/cleanup failed/, fn ->
      ImportWorker.import_audiobook(audiobook.id,
        root: storage_root,
        media_opts: [executable: capture],
        deletion: raising_deletion(:candidate),
        import_identity: identity
      )
    end

    ready = Library.get_audiobook!(audiobook.id)
    assert ready.state == :ready
    assert ready.master_path == master_reference
    # the publication race used the existing-master branch, not a fresh check
    # of a master this attempt published
    assert ready.import_stage["stage"] == "checking_existing"
    assert ready.import_stage["job_id"] == 42
    assert ready.upload_path == nil
    refute source_exists?(storage_root, reference)

    # the owned candidate attempt is the documented scratch residual
    book = Path.join(storage_root, reference.storage_directory)
    assert book |> File.ls!() |> Enum.any?(&String.starts_with?(&1, ".attempt-"))

    # the retried ready job re-enters through reuse_ready and succeeds:
    # the source reference is already cleared and the absent source is
    # treated as already cleaned
    assert :ok = ImportWorker.import_audiobook(audiobook.id, root: storage_root)
    assert Library.get_audiobook!(audiobook.id).state == :ready
  end

  test "runs on the imports queue with three attempts and a finite timeout" do
    assert ImportWorker.__opts__()[:queue] == :imports
    assert ImportWorker.__opts__()[:max_attempts] == 3

    timeout = ImportWorker.timeout(%Oban.Job{})
    assert is_integer(timeout)
    assert timeout == 20 * 60 * 60 * 1_000
  end

  test "builds its job with the worker's own defaults" do
    audiobook_id = Ecto.UUID.generate()
    changeset = ImportWorker.new(%{"audiobook_id" => audiobook_id})

    assert changeset.valid?

    # the job carries nothing but the audiobook ID
    assert changeset.changes.args == %{"audiobook_id" => audiobook_id}

    # the queue, the attempts and the uniqueness policy are the worker's own
    assert changeset.changes.queue == "imports"
    assert changeset.changes.worker == "SoundShelf.Library.ImportWorker"
    assert changeset.changes.max_attempts == 3

    assert changeset.changes.unique == %{
             fields: [:args, :queue, :worker],
             keys: [:audiobook_id],
             period: :infinity,
             states: [:suspended, :available, :scheduled, :executing, :retryable],
             timestamp: :inserted_at
           }
  end

  # -- helpers ------------------------------------------------------------

  # The performing claim of a committed job. Oban owns these fields when it
  # runs the job; the worker must use exactly this persisted identity.
  defp claim_job(job) do
    attempted_at = DateTime.utc_now(:microsecond)

    Oban.Job
    |> where([row], row.id == ^job.id)
    |> Repo.update_all(set: [state: "executing", attempt: 1, attempted_at: attempted_at])

    %{job | state: "executing", attempt: 1, attempted_at: attempted_at}
  end

  # A checkpoint writer that delegates to the real private action while
  # exposing the observation order to the test.
  defp checkpoint_writer(test_pid) do
    fn record, stage, identity ->
      send(test_pid, {:observed_stage, stage})

      with {:ok, _record} <-
             Library.record_import_stage(record, %{}, private_arguments: Map.put(identity, :stage, stage)) do
        :ok
      end
    end
  end

  defp observed_stages(acc \\ []) do
    receive do
      {:observed_stage, stage} -> observed_stages([stage | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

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

  defp audio_layout(media) do
    media.streams
    |> Enum.filter(&(&1.type == "audio"))
    |> Enum.map(&{&1.codec, &1.sample_rate, &1.channels})
  end

  defp probe(path) do
    assert {:ok, media} = Audio.probe(path)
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

    assert {:ok, %{stdout: stdout}} = Audio.run(executable, arguments, timeout: 120_000)

    stats = Jason.decode!(stdout)
    {String.to_float(stats["input_i"]), String.to_float(stats["input_tp"])}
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

  test "reports the live FFmpeg progress of the exact executing attempt through perform/2", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    fixture = MediaFixtures.mono_mp3(tmp_dir)
    {audiobook, reference} = accept_upload(tmp_dir, storage_root, fixture)

    # a real persisted executing job fixture: the row the queue owns, in
    # the executing state with its attempt and attempt time
    job = committed_job(audiobook.id)
    execute(job.id, 1)
    job = Repo.get!(Oban.Job, job.id)

    gate = Path.join(tmp_dir, "progress-gate")
    File.mkdir_p!(gate)
    wrapper = gating_executable(tmp_dir, gate)

    parent = self()

    pid =
      spawn(fn ->
        receive do
          :run ->
            result =
              ImportWorker.perform(job, root: storage_root, media_opts: [executable: wrapper])

            send(parent, {:imported, result})
        end
      end)

    Sandbox.allow(Repo, self(), pid)
    send(pid, :run)

    key = {audiobook.id, job.id, job.attempt, job.attempted_at}

    # the measurement pass reaches its gate mid-report and the exact
    # attempt projects its position
    eventually(fn -> gate |> Path.join("marker") |> File.exists?() end)

    eventually(fn ->
      ImportProgress.read(key) == %{pass: :measure_source, position_us: 1_000_000}
    end)

    # the book's own detail view projects the same live position
    assert {:ok, detail} = Library.import_progress(audiobook.id)
    assert detail.status == :running
    assert detail.ffmpeg == %{pass: :measure_source, position_us: 1_000_000}

    # the import finishes once the gate opens, and nothing lingers
    gate |> Path.join("open") |> File.touch()
    assert_receive {:imported, :ok}, 120_000

    assert ImportProgress.read(key) == nil

    assert {:ok, detail} = Library.import_progress(audiobook.id)
    assert detail.status == :ready
    assert detail.ffmpeg == nil

    ready = Library.get_audiobook!(audiobook.id)
    assert ready.state == :ready
    refute source_exists?(storage_root, reference)
  end

  test "a job the queue does not execute projects no live progress", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    fixture = MediaFixtures.mono_mp3(tmp_dir)
    {audiobook, _reference} = accept_upload(tmp_dir, storage_root, fixture)

    # the same committed job, but still in its available state: it carries
    # no executing identity, so perform/2 binds nothing
    job = committed_job(audiobook.id)
    assert job.state == "available"

    gate = Path.join(tmp_dir, "progress-gate")
    File.mkdir_p!(gate)
    wrapper = gating_executable(tmp_dir, gate)

    parent = self()

    pid =
      spawn(fn ->
        receive do
          :run ->
            result =
              ImportWorker.perform(job, root: storage_root, media_opts: [executable: wrapper])

            send(parent, {:imported, result})
        end
      end)

    Sandbox.allow(Repo, self(), pid)
    send(pid, :run)

    # the measurement pass reports and waits at its gate, yet no identity
    # ever projects a position for the book
    eventually(fn -> gate |> Path.join("marker") |> File.exists?() end)

    key = {audiobook.id, job.id, job.attempt, job.attempted_at}
    assert ImportProgress.read(key) == nil

    assert {:ok, detail} = Library.import_progress(audiobook.id)
    assert detail.ffmpeg == nil

    gate |> Path.join("open") |> File.touch()
    assert_receive {:imported, :ok}, 120_000
  end

  # A test-owned ffmpeg wrapper whose first invocation writes one
  # well-formed progress report to the diagnostic stream and then waits at
  # its gate. The report shapes are the exact bytes the pinned ffmpeg
  # prints. Every later invocation runs straight through.
  defp gating_executable(root, gate) do
    path = Path.join(root, "gating-ffmpeg")
    real = System.find_executable("ffmpeg")

    script = [
      "#!/bin/sh",
      "count_file='#{Path.join(gate, "count")}'",
      ~s{n=$(cat "$count_file" 2>/dev/null || echo 0)},
      "n=$((n + 1))",
      ~s{echo "$n" > "$count_file"},
      ~s{if [ "$n" = "1" ]; then},
      "  printf 'bitrate=N/A\ntotal_size=N/A\nout_time_us=1000000\nout_time_ms=1000000\nout_time=00:00:01.000000\ndup_frames=0\ndrop_frames=0\nspeed=1.0x\nprogress=continue\n' >&2",
      "  touch '#{Path.join(gate, "marker")}'",
      ~s{  while [ ! -f '#{Path.join(gate, "open")}' ]; do sleep 0.01; done},
      "fi",
      ~s|exec '#{real}' "$@"|
    ]

    File.write!(path, Enum.join(script, "\n"))
    File.chmod!(path, 0o700)
    path
  end

  # Marks a committed import job as the executing attempt of its queue,
  # the way the queue holds it while the worker runs.
  defp execute(job_id, attempt) do
    attempted_at = DateTime.utc_now()

    {1, _result} =
      Oban.Job
      |> where([row], row.id == ^job_id)
      |> Repo.update_all(set: [state: "executing", attempt: attempt, attempted_at: attempted_at])

    :ok
  end

  # Waits for a deterministic condition with a bounded deadline.
  defp eventually(fun, deadline \\ System.monotonic_time(:millisecond) + 3_000) do
    if fun.() do
      true
    else
      if System.monotonic_time(:millisecond) > deadline do
        raise "condition never became true"
      else
        Process.sleep(5)
        eventually(fun, deadline)
      end
    end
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
