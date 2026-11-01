defmodule SoundShelf.Library.HLSImportWorkerTest do
  @moduledoc """
  The import worker runs an accepted HLS import from its acquired recording to
  a published, verified master.

  The recording is acquired from generated MPEG-TS segments that are served
  through `Req.Test`, so no public source is contacted. The producer, the
  storage module, the media module and FFmpeg are the real ones.
  """

  # The controlled database failure changes the table, so this file cannot run
  # beside other tests.
  use SoundShelf.DataCase, async: false

  alias SoundShelf.HLS.Client
  alias SoundShelf.Library
  alias SoundShelf.Library.ImportJobEvents
  alias SoundShelf.Library.ImportWorker
  alias SoundShelf.Media.Probe
  alias SoundShelf.MediaFixtures
  alias SoundShelf.Storage

  @moduletag :tmp_dir

  @playlist_url "https://media.test/v1/playlist"
  @segment_base "https://cdn.test/"
  @key :binary.copy(<<0x2A>>, 16)
  @iv :binary.copy(<<0x5C>>, 16)
  @title "The Long Book"
  @author "A. Writer"

  setup %{tmp_dir: tmp_dir} do
    Req.Test.verify_on_exit!()

    # The test seam of the producer's client: the locked `Req.Test` plug is
    # injected through the process dictionary of this test.
    Process.put({Client, :req_test_options}, plug: {Req.Test, self()})

    %{storage_root: Path.join(tmp_dir, "storage")}
  end

  test "acquires an unencrypted MP3 recording and publishes a verified master", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    log = Path.join(tmp_dir, "invocations.log")
    capture = capture_executable(tmp_dir, log)
    segments = MediaFixtures.mpegts_segments(tmp_dir, "hls-mp3", :mp3, 5)
    stub_source(segments, segments |> absolute() |> MediaFixtures.media_playlist())

    {audiobook, reservation} = accept_hls(storage_root)
    test_pid = self()

    assert :ok =
             ImportWorker.import_audiobook(audiobook.id,
               root: storage_root,
               media_opts: [executable: capture],
               hls_opts: [ffmpeg: capture],
               before_cleanup: fn ->
                 record = Library.get_audiobook!(audiobook.id)

                 send(
                   test_pid,
                   {:cleanup_started, record.upload_path, source_exists?(storage_root, record)}
                 )

                 :ok
               end
             )

    ready = Library.get_audiobook!(audiobook.id)

    assert ready.state == :ready
    assert ready.acquisition_kind == :hls
    assert ready.master_path == reservation.storage_directory <> "/The Long Book.mp3"
    assert ready.upload_path == nil
    assert ready.last_error == nil

    # the identity, the approved metadata and the directory did not change
    assert ready.id == audiobook.id
    assert ready.title == @title
    assert ready.author == @author
    assert ready.storage_directory == reservation.storage_directory
    assert ready.playlist_url == @playlist_url

    # the published master is a real file of the recording's own format
    master = Path.join(storage_root, ready.master_path)
    assert File.regular?(master)

    media = probe(master)
    assert media.codec == "mp3"
    assert media.container == "mp3"
    assert media.tags["title"] == @title
    assert media.tags["artist"] == @author

    # the acquired source was recorded on the record, and the master was
    # published before the acquired source was removed
    assert_received {:cleanup_started, source_path, true}
    assert source_path =~ ~r{\.source-[0-9a-f-]+/source\.mp3$}

    # the acquired source is gone and its reference is cleared
    book = Path.join(storage_root, reservation.storage_directory)
    names = File.ls!(book)
    refute Enum.any?(names, &String.starts_with?(&1, ".source-"))

    # the recording was acquired by a stream copy and the preparation encoded
    # the audio exactly once
    assert copy_count(log) == 1
    assert lossy_encode_count(log) == 1
  end

  test "acquires an encrypted AAC recording and publishes a verified master", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    log = Path.join(tmp_dir, "invocations.log")
    capture = capture_executable(tmp_dir, log)
    segments = MediaFixtures.mpegts_segments(tmp_dir, "hls-aac", :aac, 5)
    encrypted = encrypt(segments)

    playlist =
      segments
      |> absolute()
      |> MediaFixtures.media_playlist({@segment_base <> "key.bin", @key, @iv})

    stub_source(encrypted, playlist, %{"/key.bin" => @key})

    {audiobook, reservation} = accept_hls(storage_root)

    assert :ok =
             ImportWorker.import_audiobook(audiobook.id,
               root: storage_root,
               media_opts: [executable: capture],
               hls_opts: [ffmpeg: capture]
             )

    ready = Library.get_audiobook!(audiobook.id)

    assert ready.state == :ready
    assert ready.master_path == reservation.storage_directory <> "/The Long Book.m4a"
    assert ready.upload_path == nil

    master = Path.join(storage_root, ready.master_path)
    assert File.regular?(master)

    media = probe(master)
    assert media.codec == "aac"
    assert media.container == "mov"
    assert media.tags["title"] == @title
    assert media.tags["artist"] == @author

    book = Path.join(storage_root, reservation.storage_directory)
    names = File.ls!(book)
    refute Enum.any?(names, &String.starts_with?(&1, ".source-"))

    # the recording was acquired by a stream copy and the preparation encoded
    # the audio exactly once
    assert copy_count(log) == 1
    assert lossy_encode_count(log) == 1
  end

  test "runs the committed job of an accepted HLS import to a published master", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    segments = MediaFixtures.mpegts_segments(tmp_dir, "hls-job", :mp3, 5)
    stub_source(segments, segments |> absolute() |> MediaFixtures.media_playlist())

    {audiobook, reservation} = accept_hls(storage_root)

    # the committed job carries nothing but the audiobook ID
    job = committed_job(audiobook.id)
    assert job.args == %{"audiobook_id" => audiobook.id}
    assert job.worker == "SoundShelf.Library.ImportWorker"
    assert job.queue == "imports"

    # The worker runs in this process: the test seam of the producer's client
    # is a per-process setting, so a separate process would leave the stub.
    assert :ok = ImportWorker.perform(job, root: storage_root)

    ready = Library.get_audiobook!(audiobook.id)

    assert ready.state == :ready
    assert ready.master_path == reservation.storage_directory <> "/The Long Book.mp3"
    assert ready.upload_path == nil
  end

  test "keeps the reservation and stays not ready when the acquisition fails", %{
    storage_root: storage_root
  } do
    # A master playlist is outside the supported subset.
    stub_source([], master_playlist())

    {audiobook, reservation} = accept_hls(storage_root)

    assert {:error, :acquisition_unsupported} =
             ImportWorker.import_audiobook(audiobook.id, root: storage_root)

    record = Library.get_audiobook!(audiobook.id)

    # the import did not finish and nothing was published
    assert record.state == :processing
    assert record.master_path == nil
    assert record.upload_path == nil

    # the producer owns its attempt: it removed the attempt and kept the
    # reservation
    book = Path.join(storage_root, reservation.storage_directory)
    assert File.ls!(book) == [".sound-shelf-owner"]

    # the failure is safe: no URL, host, key or path is recorded
    assert record.last_error == nil
  end

  test "records a fixed safe diagnostic for a failed acquisition", %{
    storage_root: storage_root
  } do
    stub_source([], master_playlist())

    {audiobook, _reservation} = accept_hls(storage_root)

    assert {:error, :acquisition_unsupported} =
             ImportWorker.import_audiobook(audiobook.id, root: storage_root)

    # the ordinary outcome handling persists the fixed message
    ImportJobEvents.handle_event(
      [:oban, :job, :exception],
      %{},
      failure_event(audiobook.id, {:error, :acquisition_unsupported}),
      nil
    )

    record = Library.get_audiobook!(audiobook.id)

    assert record.state == :processing
    assert record.activity == nil
    assert record.last_error == "The recording is not supported."

    # the diagnostic carries no URL, host, key or path
    refute record.last_error =~ "media.test"
    refute record.last_error =~ "https"
    refute record.last_error =~ storage_root
  end

  test "retries an ordinary acquisition failure and finishes the import", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    stub_source([], master_playlist())

    {audiobook, reservation} = accept_hls(storage_root)

    assert {:error, :acquisition_unsupported} =
             ImportWorker.import_audiobook(audiobook.id, root: storage_root)

    record = Library.get_audiobook!(audiobook.id)

    # the ordinary outcome of the failed attempt moves the record to failed
    assert {:ok, failed} =
             Library.mark_failed(record, %{}, private_arguments: %{last_error: "the import failed"})

    # the job of the first attempt is over, so the guarded retry starts a new one
    finish_old_job(failed.id)

    assert {:ok, processing} = Library.retry(failed)
    assert processing.state == :processing
    assert processing.upload_path == nil

    # the recording is available now
    segments = MediaFixtures.mpegts_segments(tmp_dir, "hls-retry", :mp3, 5)
    stub_source(segments, segments |> absolute() |> MediaFixtures.media_playlist())

    assert :ok = ImportWorker.import_audiobook(processing.id, root: storage_root)

    ready = Library.get_audiobook!(processing.id)

    assert ready.state == :ready
    assert ready.master_path == reservation.storage_directory <> "/The Long Book.mp3"

    book = Path.join(storage_root, reservation.storage_directory)
    names = File.ls!(book)
    refute Enum.any?(names, &String.starts_with?(&1, ".source-"))
  end

  test "reuses the recorded source instead of acquiring the recording again", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    segments = MediaFixtures.mpegts_segments(tmp_dir, "hls-reuse", :mp3, 5)
    stub_source(segments, segments |> absolute() |> MediaFixtures.media_playlist())

    {audiobook, _reservation} = accept_hls(storage_root)

    # The acquisition succeeds, the preparation cannot run: the acquired
    # source is recorded and kept.
    assert {:error, :command_failed} =
             ImportWorker.import_audiobook(audiobook.id,
               root: storage_root,
               media_opts: [executable: "/nonexistent/ffmpeg"]
             )

    record = Library.get_audiobook!(audiobook.id)
    assert record.state == :processing
    assert is_binary(record.upload_path)

    # the requests of the first attempt are accounted for
    assert_received {:requested, "/v1/playlist"}
    assert :ok = drain_requests()

    # the second attempt reuses the recorded source: nothing is acquired again
    assert :ok = ImportWorker.import_audiobook(audiobook.id, root: storage_root)

    refute_received {:requested, _path}

    ready = Library.get_audiobook!(audiobook.id)
    assert ready.state == :ready
    assert ready.upload_path == nil
  end

  test "verifies a published master before acquiring or encoding again", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    log = Path.join(tmp_dir, "invocations.log")
    capture = capture_executable(tmp_dir, log)
    segments = MediaFixtures.mpegts_segments(tmp_dir, "hls-rerun", :mp3, 5)
    stub_source(segments, segments |> absolute() |> MediaFixtures.media_playlist())

    {audiobook, reservation} = accept_hls(storage_root)

    # the master is published and the acquired source is kept
    record = publish_without_ready(audiobook, storage_root, capture)

    published = Path.join(storage_root, reservation.storage_directory <> "/The Long Book.mp3")
    assert File.regular?(published)

    assert record.state == :processing
    assert is_binary(record.upload_path)

    # the requests and the encodings of the first attempt are accounted for
    assert :ok = drain_requests()
    encoded = lossy_encode_count(log)

    assert :ok =
             ImportWorker.import_audiobook(audiobook.id,
               root: storage_root,
               media_opts: [executable: capture],
               hls_opts: [ffmpeg: capture]
             )

    # the rerun acquired nothing and encoded nothing
    refute_received {:requested, _path}
    assert lossy_encode_count(log) == encoded

    ready = Library.get_audiobook!(audiobook.id)
    assert ready.state == :ready
    assert ready.master_path == reservation.storage_directory <> "/The Long Book.mp3"
    assert ready.upload_path == nil

    book = Path.join(storage_root, reservation.storage_directory)
    names = File.ls!(book)
    refute Enum.any?(names, &String.starts_with?(&1, ".source-"))
  end

  test "does not acquire the recording again when a published master has no retained source", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    log = Path.join(tmp_dir, "invocations.log")
    capture = capture_executable(tmp_dir, log)
    segments = MediaFixtures.mpegts_segments(tmp_dir, "hls-baseline", :mp3, 5)
    stub_source(segments, segments |> absolute() |> MediaFixtures.media_playlist())

    {audiobook, reservation} = accept_hls(storage_root)

    record = publish_without_ready(audiobook, storage_root, capture)

    master_path = Path.join(storage_root, reservation.storage_directory <> "/The Long Book.mp3")
    master_bytes = File.read!(master_path)

    # The retained source is gone, and the recording that is offered now has
    # another codec.
    source_path = Path.join(storage_root, record.upload_path)
    File.rm!(source_path)

    offered = MediaFixtures.mpegts_segments(tmp_dir, "hls-other-codec", :aac, 5)
    stub_source(offered, offered |> absolute() |> MediaFixtures.media_playlist())

    # the requests and the encodings of the first attempt are accounted for
    assert :ok = drain_requests()
    encoded = lossy_encode_count(log)

    assert {:error, :invalid_reference} =
             ImportWorker.import_audiobook(audiobook.id,
               root: storage_root,
               media_opts: [executable: capture],
               hls_opts: [ffmpeg: capture]
             )

    # nothing was acquired and nothing was encoded
    refute_received {:requested, _path}
    assert lossy_encode_count(log) == encoded

    # the published master keeps its identity and its bytes
    assert File.read!(master_path) == master_bytes

    # the retained source reference is unchanged and no other master appeared
    after_attempt = Library.get_audiobook!(audiobook.id)
    assert after_attempt.state == :processing
    assert after_attempt.upload_path == record.upload_path
    assert after_attempt.master_path == nil

    book = Path.join(storage_root, reservation.storage_directory)
    names = File.ls!(book)
    refute "The Long Book.m4a" in names
    assert Enum.count(names, &String.starts_with?(&1, ".source-")) == 1

    # a further attempt does not acquire the recording either
    assert {:error, :invalid_reference} =
             ImportWorker.import_audiobook(audiobook.id,
               root: storage_root,
               media_opts: [executable: capture],
               hls_opts: [ffmpeg: capture]
             )

    refute_received {:requested, _path}
    assert lossy_encode_count(log) == encoded
    assert File.read!(master_path) == master_bytes
    assert Library.get_audiobook!(audiobook.id).master_path == nil
  end

  test "does not acquire the recording again when a published master is invalid", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    log = Path.join(tmp_dir, "invocations.log")
    capture = capture_executable(tmp_dir, log)
    segments = MediaFixtures.mpegts_segments(tmp_dir, "hls-invalid", :mp3, 5)
    stub_source(segments, segments |> absolute() |> MediaFixtures.media_playlist())

    {audiobook, reservation} = accept_hls(storage_root)

    record = publish_without_ready(audiobook, storage_root, capture)

    master_path = Path.join(storage_root, reservation.storage_directory <> "/The Long Book.mp3")

    # the published master is damaged and its retained source is gone
    File.write!(master_path, "not a master")
    source_path = Path.join(storage_root, record.upload_path)
    File.rm!(source_path)

    # the requests and the encodings of the first attempt are accounted for
    assert :ok = drain_requests()
    encoded = lossy_encode_count(log)

    assert {:error, :invalid_reference} =
             ImportWorker.import_audiobook(audiobook.id,
               root: storage_root,
               media_opts: [executable: capture],
               hls_opts: [ffmpeg: capture]
             )

    # nothing was acquired and nothing was encoded
    refute_received {:requested, _path}
    assert lossy_encode_count(log) == encoded

    # the damaged master is untouched and no other master appeared
    assert File.read!(master_path) == "not a master"

    after_attempt = Library.get_audiobook!(audiobook.id)
    assert after_attempt.state == :processing
    assert after_attempt.upload_path == record.upload_path
    assert after_attempt.master_path == nil

    book = Path.join(storage_root, reservation.storage_directory)
    names = File.ls!(book)
    refute "The Long Book.m4a" in names
  end

  test "refuses an invalid published master without acquiring the recording again", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    log = Path.join(tmp_dir, "invocations.log")
    capture = capture_executable(tmp_dir, log)
    segments = MediaFixtures.mpegts_segments(tmp_dir, "hls-damaged", :mp3, 5)
    stub_source(segments, segments |> absolute() |> MediaFixtures.media_playlist())

    {audiobook, reservation} = accept_hls(storage_root)

    record = publish_without_ready(audiobook, storage_root, capture)

    master_path = Path.join(storage_root, reservation.storage_directory <> "/The Long Book.mp3")

    # the published master is damaged
    File.write!(master_path, "not a master")

    # the requests and the encodings of the first attempt are accounted for
    assert :ok = drain_requests()
    encoded = lossy_encode_count(log)

    assert {:error, :decode_failed} =
             ImportWorker.import_audiobook(audiobook.id,
               root: storage_root,
               media_opts: [executable: capture],
               hls_opts: [ffmpeg: capture]
             )

    # nothing was acquired and nothing was encoded
    refute_received {:requested, _path}
    assert lossy_encode_count(log) == encoded

    # the damaged master is untouched and the retained source is kept
    assert File.read!(master_path) == "not a master"

    after_attempt = Library.get_audiobook!(audiobook.id)
    assert after_attempt.state == :processing
    assert after_attempt.upload_path == record.upload_path
    assert after_attempt.master_path == nil
  end

  # -- helpers ------------------------------------------------------------

  # Publishes the master of an accepted HLS import while its ready commit is
  # refused, so that the master is there and the acquired source is retained.
  defp publish_without_ready(audiobook, storage_root, capture) do
    # A controlled database failure: the record cannot become ready.
    Repo.query!("ALTER TABLE audiobooks ADD CONSTRAINT blocked_ready CHECK (state <> 'ready')")

    result =
      ImportWorker.import_audiobook(audiobook.id,
        root: storage_root,
        media_opts: [executable: capture],
        hls_opts: [ffmpeg: capture]
      )

    Repo.query!("ALTER TABLE audiobooks DROP CONSTRAINT blocked_ready")

    assert {:error, :ready_failed} = result

    Library.get_audiobook!(audiobook.id)
  end

  # Accepts a real HLS import and returns the record and its reservation.
  defp accept_hls(storage_root, opts \\ []) do
    title = Keyword.get(opts, :title, @title)
    author = Keyword.get(opts, :author, @author)

    assert {:ok, reservation} =
             Storage.reserve_audiobook(%{author: author, title: title}, root: storage_root)

    assert {:ok, audiobook} =
             Library.accept_hls(
               %{title: title, author: author, playlist_url: @playlist_url},
               private_arguments: %{reservation: reservation, storage_root: storage_root}
             )

    {audiobook, reservation}
  end

  # A master playlist: outside the supported subset of the producer.
  defp master_playlist do
    """
    #EXTM3U
    #EXT-X-VERSION:3
    #EXT-X-STREAM-INF:BANDWIDTH=128000
    #{@segment_base}variant.m3u8
    """
  end

  # The client accepts any HTTPS host, so the generated references become
  # absolute URLs on the synthetic segment host.
  defp absolute(segments) do
    Enum.map(segments, &%{&1 | reference: @segment_base <> &1.reference})
  end

  defp encrypt(segments) do
    Enum.map(segments, fn segment ->
      %{segment | body: MediaFixtures.aes_128_cbc(segment.body, @key, @iv)}
    end)
  end

  # Serves the generated recording and reports every request it saw.
  defp stub_source(segments, playlist, extra \\ %{}) do
    test_pid = self()

    routes =
      segments
      |> Map.new(fn segment -> {"/" <> segment.reference, segment.body} end)
      |> Map.put("/v1/playlist", playlist)
      |> Map.merge(extra)

    Req.Test.stub(self(), fn conn ->
      send(test_pid, {:requested, conn.request_path})

      case Map.fetch(routes, conn.request_path) do
        {:ok, :missing} ->
          conn |> Plug.Conn.put_status(:not_found) |> Plug.Conn.resp(:not_found, "missing")

        {:ok, body} ->
          Plug.Conn.resp(conn, :ok, body)

        :error ->
          conn |> Plug.Conn.put_status(:not_found) |> Plug.Conn.resp(:not_found, "missing")
      end
    end)
  end

  # The committed job of one audiobook.
  defp committed_job(audiobook_id) do
    query = from(job in Oban.Job, where: job.args["audiobook_id"] == ^audiobook_id)

    Repo.one!(query)
  end

  # The requests the stub saw, and their messages are cleared.
  defp drain_requests do
    receive do
      {:requested, _path} -> drain_requests()
    after
      0 -> :ok
    end
  end

  # The metadata of one recorded retryable failure, in the shape Oban emits.
  defp failure_event(audiobook_id, result) do
    %{
      job: %{
        id: 1,
        worker: "SoundShelf.Library.ImportWorker",
        queue: "imports",
        args: %{"audiobook_id" => audiobook_id},
        attempt: 1,
        max_attempts: 3
      },
      state: :failure,
      kind: :error,
      result: result,
      reason: %Oban.PerformError{reason: result},
      stacktrace: []
    }
  end

  # The test owns the state of the job of the first attempt: a deliberate
  # retry needs the old job to be over.
  defp finish_old_job(audiobook_id) do
    query = from(job in Oban.Job, where: job.args["audiobook_id"] == ^audiobook_id)

    Repo.update_all(query, set: [state: "discarded", attempted_at: DateTime.utc_now()])
  end

  # The retained source of the record is still on disk.
  defp source_exists?(storage_root, record) do
    case record.upload_path do
      path when is_binary(path) ->
        absolute = Path.join(storage_root, path)
        File.exists?(absolute)

      _no_source ->
        false
    end
  end

  defp probe(path) do
    assert {:ok, media} = Probe.probe(path)
    media
  end

  # The number of encoder invocations the recorded run used that encode the
  # audio instead of copying it.
  defp lossy_encode_count(log) do
    log
    |> invocations()
    |> Enum.count(&(audio_codec(&1) not in [nil, "copy"]))
  end

  # The number of stream copies of the recorded run.
  defp copy_count(log) do
    log
    |> invocations()
    |> Enum.count(&(audio_codec(&1) == "copy"))
  end

  defp audio_codec(args) do
    case Enum.find_index(args, &(&1 == "-c:a")) do
      nil -> nil
      index -> Enum.at(args, index + 1)
    end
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
end
