defmodule SoundShelf.Library.HLSImportWorkerFailureTest do
  @moduledoc """
  The import worker HLS cases that inject a controlled database failure by
  changing the audiobooks table.
  """

  # The controlled database failure changes the table, so this file cannot
  # run beside other tests.
  use SoundShelf.DataCase, async: false

  alias SoundShelf.HLS.Client
  alias SoundShelf.Library
  alias SoundShelf.Library.ImportWorker
  alias SoundShelf.MediaFixtures
  alias SoundShelf.Storage

  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  @playlist_url "https://media.test/v1/playlist"
  @segment_base "https://cdn.test/"
  @title "The Long Book"
  @author "A. Writer"

  setup %{tmp_dir: tmp_dir} do
    Req.Test.verify_on_exit!()

    # The test seam of the producer's client: the locked `Req.Test` plug is
    # injected through the process dictionary of this test.
    Process.put({Client, :req_test_options}, plug: {Req.Test, self()})

    %{storage_root: Path.join(tmp_dir, "storage")}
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

    identity = %{job_id: 42, attempt: 2, attempted_at: DateTime.utc_now(:microsecond)}

    assert :ok =
             ImportWorker.import_audiobook(audiobook.id,
               root: storage_root,
               media_opts: [executable: capture],
               hls_opts: [ffmpeg: capture],
               import_identity: identity
             )

    # the rerun acquired nothing and encoded nothing
    refute_received {:requested, _path}
    assert lossy_encode_count(log) == encoded

    ready = Library.get_audiobook!(audiobook.id)
    assert ready.state == :ready
    assert ready.master_path == reservation.storage_directory <> "/The Long Book.mp3"
    assert ready.upload_path == nil
    assert ready.import_stage["stage"] == "checking_existing"
    assert ready.import_stage["job_id"] == 42
    assert ready.import_stage["attempt"] == 2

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

  # The client accepts any HTTPS host, so the generated references become
  # absolute URLs on the synthetic segment host.
  defp absolute(segments) do
    Enum.map(segments, &%{&1 | reference: @segment_base <> &1.reference})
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

  # The requests the stub saw, and their messages are cleared.
  defp drain_requests do
    receive do
      {:requested, _path} -> drain_requests()
    after
      0 -> :ok
    end
  end

  # The number of encoder invocations the recorded run used that encode the
  # audio instead of copying it.
  defp lossy_encode_count(log) do
    log
    |> invocations()
    |> Enum.count(&(audio_codec(&1) not in [nil, "copy"]))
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
