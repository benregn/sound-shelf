defmodule SoundShelf.Media.MasterInputIsolationTest do
  use ExUnit.Case, async: true

  import SoundShelf.MasterHelpers

  alias SoundShelf.Audio
  alias SoundShelf.Media
  alias SoundShelf.MediaFixtures
  alias SoundShelf.Storage

  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  test "a MOV external-reference source cannot reach the sentinel during the measurement pass",
       %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    source = MediaFixtures.mono_m4a(root)
    reference = stage!(storage_root, source, "book.m4a")
    sentinel = create_sentinel!(root)
    hostile = MediaFixtures.external_reference(source, Path.join(root, "alias.m4a"), sentinel)
    executable = hostile_input_wrapper(root, log, "measurement", hostile)

    assert {:error, :unmeasurable_audio} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               timeout: 30_000,
               executable: executable
             )

    # The measurement pass really ran with the external-reference input and
    # rejected it fast instead of blocking on the sentinel.
    assert [measurement] = invocations(log)
    assert option(measurement, "-i") == hostile
    assert_isolated_input(measurement, "mov")

    assert {:ok, staged} = Storage.resolve_source(reference, root: storage_root)
    assert File.exists?(staged)

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)

    # Positive control: the same external reference really reaches the
    # sentinel when the MOV restrictions are absent.
    assert_external_reference_reaches(hostile)
  end

  test "a MOV external-reference source cannot reach the sentinel during the encode pass",
       %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    source = MediaFixtures.mono_m4a(root)
    reference = stage!(storage_root, source, "book.m4a")
    sentinel = create_sentinel!(root)
    hostile = MediaFixtures.external_reference(source, Path.join(root, "alias.m4a"), sentinel)
    executable = hostile_input_wrapper(root, log, "encode", hostile)

    assert {:error, :decode_failed} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               timeout: 30_000,
               executable: executable
             )

    # The measurement really measured the staged source and only the encode
    # pass received the external-reference input; its empty candidate then
    # failed the verification decode instead of blocking on the sentinel.
    assert {:ok, staged} = Storage.resolve_source(reference, root: storage_root)
    assert [measurement, encode, verification] = invocations(log)
    assert option(measurement, "-i") == staged
    assert_isolated_input(measurement, "mov")
    assert option(encode, "-i") == hostile
    assert_isolated_input(encode, "mov")
    assert "-n" in encode
    assert option(verification, "-i") =~ "candidate.m4a"

    assert File.exists?(staged)

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)

    # Positive control: the same external reference really reaches the
    # sentinel when the MOV restrictions are absent.
    assert_external_reference_reaches(hostile)
  end

  test "a MOV external-reference candidate cannot reach the sentinel during verification",
       %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    source = MediaFixtures.mono_m4a(root)
    reference = stage!(storage_root, source, "book.m4a")
    sentinel = create_sentinel!(root)
    hostile = MediaFixtures.external_reference(source, Path.join(root, "alias.m4a"), sentinel)
    encoded = Path.join(root, "encoded-candidate.m4a")
    executable = hostile_input_wrapper(root, log, "verification", hostile, encoded)

    assert {:error, :unmeasurable_audio} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               timeout: 30_000,
               executable: executable
             )

    # Measurement and encode really ran on the staged source and produced the
    # real candidate, then only the verification pass read the
    # external-reference input and rejected it fast.
    assert [_measurement, _encode, verification] = invocations(log)
    assert option(verification, "-i") == hostile
    assert_isolated_input(verification, "mov")
    assert "-xerror" in verification
    assert_real_candidate(encoded, "The Long Book", "A. Writer", "mov", 44_100, 1)

    assert {:ok, staged} = Storage.resolve_source(reference, root: storage_root)
    assert File.exists?(staged)

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)

    # Positive control: the same external reference really reaches the
    # sentinel when the MOV restrictions are absent.
    assert_external_reference_reaches(hostile)
  end

  test "a disguised playlist cannot contact a test-owned listener during the measurement pass",
       %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    reference = stage!(storage_root, MediaFixtures.mono_m4a(root), "book.m4a")
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    on_exit(fn -> :gen_tcp.close(listener) end)
    {:ok, port} = :inet.port(listener)
    playlist = Path.join(root, "playlist.m4a")

    File.write!(
      playlist,
      "#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXTINF:1,\nhttp://127.0.0.1:#{port}/segment.m4s\n#EXT-X-ENDLIST\n"
    )

    executable = hostile_input_wrapper(root, log, "measurement", playlist)

    assert {:error, :command_failed} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               timeout: 30_000,
               executable: executable
             )

    # The measurement pass really opened the playlist with the forced MOV
    # demuxer and failed before any protocol could contact the listener.
    assert [measurement] = invocations(log)
    assert option(measurement, "-i") == playlist
    assert_isolated_input(measurement, "mov")
    assert {:error, :timeout} = :gen_tcp.accept(listener, 50)

    assert {:ok, source} = Storage.resolve_source(reference, root: storage_root)
    assert File.exists?(source)

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)

    # Positive control: the same playlist really reaches the listener when
    # the demuxer and protocol restrictions are absent.
    responder =
      Task.async(fn ->
        {:ok, socket} = :gen_tcp.accept(listener, 2_000)
        :gen_tcp.send(socket, "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n")
        :gen_tcp.close(socket)
        :connected
      end)

    assert {:error, :command_failed} =
             "ffprobe"
             |> System.find_executable()
             |> Audio.run(
               [
                 "-v",
                 "error",
                 "-protocol_whitelist",
                 "file,http,tcp",
                 "-f",
                 "hls",
                 "-show_streams",
                 "-i",
                 playlist
               ],
               timeout: 2_000
             )

    assert :connected = Task.await(responder)
  end

  test "a disguised playlist candidate cannot read a sibling sentinel", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")
    sentinel = create_sentinel!(root)
    {executable, encoded} = candidate_wrapper(root, log, disguise_candidate(sentinel))

    assert {:error, :decode_failed} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               timeout: 30_000,
               executable: executable
             )

    # The real candidate was encoded first and only then disguised, so the
    # verification pass really read the disguised candidate and rejected it
    # instead of blocking on the sentinel.
    assert stages(log) == [:measurement, :encode, :verification]
    assert_real_candidate(encoded, "The Long Book", "A. Writer")

    assert [_measurement, _encode, verification] = invocations(log)
    assert "-xerror" in verification
    assert option(verification, "-i") =~ "candidate.mp3"

    assert {:ok, source} = Storage.resolve_source(reference, root: storage_root)
    assert File.exists?(source)

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)

    # Positive control: the same playlist really does reach the sentinel when
    # the demuxer and the protocol restrictions are absent.
    assert_sentinel_reachable(create_hostile_playlist!(root, sentinel))
  end

  test "a hostile source cannot reach a sentinel during the measurement pass", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")
    sentinel = create_sentinel!(root)
    hostile = create_hostile_playlist!(root, sentinel)
    executable = hostile_input_wrapper(root, log, "measurement", hostile)

    assert {:error, :command_failed} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               timeout: 30_000,
               executable: executable
             )

    # The measurement pass really ran with the hostile input and rejected it
    # fast instead of blocking on the sentinel.
    assert [measurement] = invocations(log)
    assert option(measurement, "-i") == hostile
    assert option(measurement, "-protocol_whitelist") == "file"
    assert options(measurement, "-f") == ["mp3", "null"]

    assert {:ok, source} = Storage.resolve_source(reference, root: storage_root)
    assert File.exists?(source)

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)

    # Positive control: the same playlist really does reach the sentinel when
    # the demuxer and the protocol restrictions are absent.
    assert_sentinel_reachable(hostile)
  end

  test "a hostile source cannot reach a sentinel during the encode pass", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")
    sentinel = create_sentinel!(root)
    hostile = create_hostile_playlist!(root, sentinel)
    executable = hostile_input_wrapper(root, log, "encode", hostile)
    assert {:ok, source} = Storage.resolve_source(reference, root: storage_root)

    assert {:error, :command_failed} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               timeout: 30_000,
               executable: executable
             )

    # The measurement really measured the staged source and only the encode
    # pass received the hostile input, which it rejected instead of blocking
    # on the sentinel.
    assert [measurement, encode] = invocations(log)
    assert option(measurement, "-i") == source
    assert option(encode, "-i") == hostile
    assert option(encode, "-protocol_whitelist") == "file"
    assert "-n" in encode

    assert File.exists?(source)

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)

    # Positive control: the same playlist really does reach the sentinel when
    # the demuxer and the protocol restrictions are absent.
    assert_sentinel_reachable(hostile)
  end
end
