defmodule SoundShelf.HLS.ProducerTest do
  @moduledoc """
  Tests for the standalone HLS producer.

  The producer is exercised against a generated loopback TLS server that
  serves a generated MPEG-TS recording. Those tests prove what the producer
  does with a controlled destination; they do not claim that a public
  destination was allowed by the default policy.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias SoundShelf.HLS
  alias SoundShelf.Media
  alias SoundShelf.Media.Probe
  alias SoundShelf.MediaFixtures
  alias SoundShelf.Storage
  alias SoundShelf.TLSFixture

  @moduletag :tmp_dir

  @hostname "media.test"
  @loopback {127, 0, 0, 1}
  @key :binary.copy(<<0x2A>>, 16)
  @iv :binary.copy(<<0x5C>>, 16)

  setup_all do
    {:ok, certificates} = TLSFixture.certificates()
    {:ok, certificates: certificates}
  end

  describe "acquisition" do
    test "acquires an unencrypted MP3 recording into an owned source", context do
      %{tmp_dir: root, certificates: certificates} = context
      storage_root = Path.join(root, "storage")
      segments = MediaFixtures.mpegts_segments(root, "mp3", :mp3, 5)
      server = start_server(routes(segments, MediaFixtures.media_playlist(segments)))
      reservation = reserve!(storage_root, "MP3 Book")

      assert {:ok, reference} =
               HLS.acquire(
                 reservation,
                 playlist_url(server),
                 acquire_options(storage_root, certificates)
               )

      assert reference.source_path =~ ~r{\.source-[0-9a-f-]+/source\.mp3$}
      assert {:ok, source} = Storage.resolve_source(reference, root: storage_root)
      assert {:ok, media} = Probe.probe(source)
      assert media.codec == "mp3"
      assert media.container == "mp3"
    end

    test "acquires an encrypted AAC recording into an owned source", context do
      %{tmp_dir: root, certificates: certificates} = context
      storage_root = Path.join(root, "storage")
      segments = MediaFixtures.mpegts_segments(root, "aac", :aac, 5)
      encrypted = encrypt(segments, @key, @iv)
      playlist = MediaFixtures.media_playlist(segments, {"key.bin", @key, @iv})
      server = start_server(routes(encrypted, playlist, %{"/key.bin" => @key}))
      reservation = reserve!(storage_root, "AAC Book")

      assert {:ok, reference} =
               HLS.acquire(
                 reservation,
                 playlist_url(server),
                 acquire_options(storage_root, certificates)
               )

      assert reference.source_path =~ ~r{\.source-[0-9a-f-]+/source\.m4a$}
      assert {:ok, source} = Storage.resolve_source(reference, root: storage_root)
      assert {:ok, media} = Probe.probe(source)
      assert media.codec == "aac"
      assert media.container == "mov"
    end

    test "hands the acquired source to the existing preparation", context do
      %{tmp_dir: root, certificates: certificates} = context
      storage_root = Path.join(root, "storage")

      for {codec, extension} <- [{:mp3, "mp3"}, {:aac, "m4a"}] do
        segments = MediaFixtures.mpegts_segments(root, codec, codec, 5)
        server = start_server(routes(segments, MediaFixtures.media_playlist(segments)))
        reservation = reserve!(storage_root, "Prepared #{extension}")

        assert {:ok, reference} =
                 HLS.acquire(
                   reservation,
                   playlist_url(server),
                   acquire_options(storage_root, certificates)
                 )

        assert {:ok, prepared} =
                 Media.prepare_source(
                   reference,
                   %{title: "Prepared #{extension}", author: "A. Writer"},
                   root: storage_root
                 )

        assert String.ends_with?(prepared.candidate_reference, "/candidate.#{extension}")
        assert_in_delta prepared.loudness, -16.0, 1.0
        assert prepared.true_peak <= -1.0
      end
    end
  end

  describe "refusals" do
    test "refuses a playlist that is not https", context do
      %{tmp_dir: root, certificates: certificates} = context
      storage_root = Path.join(root, "storage")
      reservation = reserve!(storage_root, "Insecure")

      assert {:error, :unsupported_scheme} =
               HLS.acquire(
                 reservation,
                 "http://#{@hostname}/playlist.m3u8",
                 acquire_options(storage_root, certificates)
               )
    end

    test "refuses a live playlist", context do
      %{tmp_dir: root, certificates: certificates} = context
      storage_root = Path.join(root, "storage")
      segments = MediaFixtures.mpegts_segments(root, "mp3", :mp3, 5)
      playlist = MediaFixtures.media_playlist(segments)
      live = String.replace(playlist, "#EXT-X-ENDLIST\n", "")
      server = start_server(routes(segments, live))
      reservation = reserve!(storage_root, "Live")

      assert {:error, :live_playlist} =
               HLS.acquire(
                 reservation,
                 playlist_url(server),
                 acquire_options(storage_root, certificates)
               )
    end

    test "refuses a key that is not sixteen bytes", context do
      %{tmp_dir: root, certificates: certificates} = context
      storage_root = Path.join(root, "storage")
      segments = MediaFixtures.mpegts_segments(root, "aac", :aac, 5)
      encrypted = encrypt(segments, @key, @iv)
      playlist = MediaFixtures.media_playlist(segments, {"key.bin", @key, @iv})
      server = start_server(routes(encrypted, playlist, %{"/key.bin" => <<1, 2, 3>>}))
      reservation = reserve!(storage_root, "Short Key")

      assert {:error, :invalid_key} =
               HLS.acquire(
                 reservation,
                 playlist_url(server),
                 acquire_options(storage_root, certificates)
               )
    end

    test "refuses a wrong key", context do
      %{tmp_dir: root, certificates: certificates} = context
      storage_root = Path.join(root, "storage")
      segments = MediaFixtures.mpegts_segments(root, "aac", :aac, 5)
      encrypted = encrypt(segments, @key, @iv)
      playlist = MediaFixtures.media_playlist(segments, {"key.bin", @key, @iv})
      wrong = wrong_key(hd(encrypted).body, @iv)
      server = start_server(routes(encrypted, playlist, %{"/key.bin" => wrong}))
      reservation = reserve!(storage_root, "Wrong Key")

      assert {:error, :decryption_failed} =
               HLS.acquire(
                 reservation,
                 playlist_url(server),
                 acquire_options(storage_root, certificates)
               )
    end

    test "refuses a segment with a malformed padding", context do
      %{tmp_dir: root, certificates: certificates} = context
      storage_root = Path.join(root, "storage")
      segments = MediaFixtures.mpegts_segments(root, "aac", :aac, 5)

      malformed =
        Enum.map(segments, fn segment ->
          if segment == hd(segments) do
            %{
              segment
              | body: MediaFixtures.aes_128_cbc(bad_padding(segment.body), @key, @iv, padding: :none)
            }
          else
            segment
          end
        end)

      playlist = MediaFixtures.media_playlist(segments, {"key.bin", @key, @iv})
      server = start_server(routes(malformed, playlist, %{"/key.bin" => @key}))
      reservation = reserve!(storage_root, "Bad Padding")

      assert {:error, :decryption_failed} =
               HLS.acquire(
                 reservation,
                 playlist_url(server),
                 acquire_options(storage_root, certificates)
               )
    end

    test "refuses a missing segment", context do
      %{tmp_dir: root, certificates: certificates} = context
      storage_root = Path.join(root, "storage")
      segments = MediaFixtures.mpegts_segments(root, "mp3", :mp3, 5)
      missing = tl(segments)
      server = start_server(routes(missing, MediaFixtures.media_playlist(segments)))
      reservation = reserve!(storage_root, "Missing Segment")

      assert {:error, {:http_status, 404}} =
               HLS.acquire(
                 reservation,
                 playlist_url(server),
                 acquire_options(storage_root, certificates)
               )
    end

    test "refuses an unsupported codec", context do
      %{tmp_dir: root, certificates: certificates} = context
      storage_root = Path.join(root, "storage")
      segments = MediaFixtures.mpegts_segments(root, "ac3", :ac3, 5)
      server = start_server(routes(segments, MediaFixtures.media_playlist(segments)))
      reservation = reserve!(storage_root, "Unsupported Codec")

      assert {:error, :unsupported_codec} =
               HLS.acquire(
                 reservation,
                 playlist_url(server),
                 acquire_options(storage_root, certificates)
               )
    end

    test "refuses a declared duration that the recording does not have", context do
      %{tmp_dir: root, certificates: certificates} = context
      storage_root = Path.join(root, "storage")
      segments = MediaFixtures.mpegts_segments(root, "mp3", :mp3, 5)

      declared =
        Enum.map(segments, fn segment -> %{segment | duration: segment.duration * 10} end)

      server = start_server(routes(segments, MediaFixtures.media_playlist(declared)))
      reservation = reserve!(storage_root, "Wrong Duration")

      assert {:error, :duration_mismatch} =
               HLS.acquire(
                 reservation,
                 playlist_url(server),
                 acquire_options(storage_root, certificates)
               )
    end

    test "refuses a segment larger than the segment limit", context do
      %{tmp_dir: root, certificates: certificates} = context
      storage_root = Path.join(root, "storage")
      segments = MediaFixtures.mpegts_segments(root, "mp3", :mp3, 5)
      server = start_server(routes(segments, MediaFixtures.media_playlist(segments)))
      reservation = reserve!(storage_root, "Oversize Segment")

      assert {:error, :response_too_large} =
               HLS.acquire(
                 reservation,
                 playlist_url(server),
                 acquire_options(storage_root, certificates, max_segment_bytes: 1_024)
               )
    end

    test "refuses to spend more than the shared request budget", context do
      %{tmp_dir: root, certificates: certificates} = context
      storage_root = Path.join(root, "storage")
      segments = MediaFixtures.mpegts_segments(root, "mp3", :mp3, 5)
      server = start_server(routes(segments, MediaFixtures.media_playlist(segments)))
      reservation = reserve!(storage_root, "Budget")

      assert {:error, :request_budget_exhausted} =
               HLS.acquire(
                 reservation,
                 playlist_url(server),
                 acquire_options(storage_root, certificates, budget: [max_requests: 1])
               )
    end

    test "spends the shared request budget over the manifest, the key and the segments",
         context do
      %{tmp_dir: root, certificates: certificates} = context
      storage_root = Path.join(root, "storage")
      segments = MediaFixtures.mpegts_segments(root, "aac", :aac, 5)
      encrypted = encrypt(segments, @key, @iv)
      playlist = MediaFixtures.media_playlist(segments, {"key.bin", @key, @iv})
      server = start_server(routes(encrypted, playlist, %{"/key.bin" => @key}))
      reservation = reserve!(storage_root, "Shared Budget")

      assert {:error, :request_budget_exhausted} =
               HLS.acquire(
                 reservation,
                 playlist_url(server),
                 acquire_options(storage_root, certificates, budget: [max_requests: 2])
               )
    end

    test "refuses to receive more than the shared byte budget", context do
      %{tmp_dir: root, certificates: certificates} = context
      storage_root = Path.join(root, "storage")
      segments = MediaFixtures.mpegts_segments(root, "mp3", :mp3, 5)
      server = start_server(routes(segments, MediaFixtures.media_playlist(segments)))
      reservation = reserve!(storage_root, "Byte Budget")

      assert {:error, :byte_budget_exhausted} =
               HLS.acquire(
                 reservation,
                 playlist_url(server),
                 acquire_options(storage_root, certificates, budget: [max_bytes: 1_024])
               )
    end

    test "refuses an empty segment", context do
      %{tmp_dir: root, certificates: certificates} = context
      storage_root = Path.join(root, "storage")
      segments = MediaFixtures.mpegts_segments(root, "empty", :mp3, 5)
      [first | rest] = segments
      broken = [%{first | body: <<>>} | rest]
      server = start_server(routes(broken, MediaFixtures.media_playlist(segments)))
      reservation = reserve!(storage_root, "Empty Segment")

      assert {:error, reason} =
               HLS.acquire(
                 reservation,
                 playlist_url(server),
                 acquire_options(storage_root, certificates)
               )

      assert reason in [:invalid_segment, :malformed_segment, :unsupported_payload]
      assert only_marker?(storage_root, reservation)
    end

    test "refuses a segment that is not a supported recording", context do
      %{tmp_dir: root, certificates: certificates} = context
      storage_root = Path.join(root, "storage")
      segments = MediaFixtures.mpegts_segments(root, "garbage", :mp3, 5)
      [first | rest] = segments
      broken = [%{first | body: :binary.copy(<<0>>, 1_880)} | rest]
      server = start_server(routes(broken, MediaFixtures.media_playlist(segments)))
      reservation = reserve!(storage_root, "Garbage Segment")

      assert {:error, reason} =
               HLS.acquire(
                 reservation,
                 playlist_url(server),
                 acquire_options(storage_root, certificates)
               )

      assert reason in [:invalid_segment, :unsupported_payload]
      assert only_marker?(storage_root, reservation)
    end

    test "refuses a recording with more than one stream", context do
      %{tmp_dir: root, certificates: certificates} = context
      storage_root = Path.join(root, "storage")
      segment = MediaFixtures.mpegts_two_audio_streams(root)
      server = start_server(routes([segment], MediaFixtures.media_playlist([segment])))
      reservation = reserve!(storage_root, "Two Streams")

      assert {:error, :unsupported_payload} =
               HLS.acquire(
                 reservation,
                 playlist_url(server),
                 acquire_options(storage_root, certificates)
               )

      assert only_marker?(storage_root, reservation)
    end

    test "refuses a codec change between the segments", context do
      %{tmp_dir: root, certificates: certificates} = context
      storage_root = Path.join(root, "storage")
      mp3_segments = MediaFixtures.mpegts_segments(root, "first-mp3", :mp3, 5)
      aac_segments = MediaFixtures.mpegts_segments(root, "then-aac", :aac, 5)
      mixed = [hd(mp3_segments) | aac_segments]
      server = start_server(routes(mixed, MediaFixtures.media_playlist(mixed)))
      reservation = reserve!(storage_root, "Mixed Codecs")

      assert {:error, :inconsistent_segments} =
               HLS.acquire(
                 reservation,
                 playlist_url(server),
                 acquire_options(storage_root, certificates)
               )

      assert only_marker?(storage_root, reservation)
    end

    test "refuses a source larger than the source limit", context do
      %{tmp_dir: root, certificates: certificates} = context
      storage_root = Path.join(root, "storage")
      segments = MediaFixtures.mpegts_segments(root, "large", :mp3, 5)
      server = start_server(routes(segments, MediaFixtures.media_playlist(segments)))
      reservation = reserve!(storage_root, "Too Large")

      assert {:error, :source_too_large} =
               HLS.acquire(
                 reservation,
                 playlist_url(server),
                 acquire_options(storage_root, certificates, max_source_bytes: 10_000)
               )

      assert only_marker?(storage_root, reservation)
    end

    test "refuses a truncated source", context do
      %{tmp_dir: root, certificates: certificates} = context
      storage_root = Path.join(root, "storage")
      wrapper = Path.join(root, "truncating-ffmpeg")

      File.write!(wrapper, """
      #!/bin/sh
      out=""
      for a in "$@"; do out="$a"; done
      #{System.find_executable("ffmpeg")} "$@"
      status=$?
      if [ "$out" != "-" ] && [ -f "$out" ]; then
        size=$(wc -c < "$out")
        dd if="$out" of="$out.part" bs=1 count=$((size / 2)) 2>/dev/null && mv "$out.part" "$out"
      fi
      exit $status
      """)

      File.chmod!(wrapper, 0o700)
      segments = MediaFixtures.mpegts_segments(root, "truncated", :mp3, 5)
      server = start_server(routes(segments, MediaFixtures.media_playlist(segments)))
      reservation = reserve!(storage_root, "Truncated")

      assert {:error, reason} =
               HLS.acquire(
                 reservation,
                 playlist_url(server),
                 acquire_options(storage_root, certificates, ffmpeg: wrapper)
               )

      assert reason in [:duration_mismatch, :decode_failed]
      assert only_marker?(storage_root, reservation)
    end

    test "refuses to finish beyond the overall deadline", context do
      %{tmp_dir: root, certificates: certificates} = context
      storage_root = Path.join(root, "storage")
      wrapper = Path.join(root, "slow-probe")

      File.write!(wrapper, """
      #!/bin/sh
      sleep 2
      exec #{System.find_executable("ffprobe")} "$@"
      """)

      File.chmod!(wrapper, 0o700)
      segments = MediaFixtures.mpegts_segments(root, "deadline", :mp3, 5)
      server = start_server(routes(segments, MediaFixtures.media_playlist(segments)))
      reservation = reserve!(storage_root, "Deadline")

      assert {:error, reason} =
               HLS.acquire(
                 reservation,
                 playlist_url(server),
                 acquire_options(storage_root, certificates,
                   budget: [overall_timeout_ms: 1_500],
                   storage_opts: [probe: [executable: wrapper]]
                 )
               )

      assert reason in [:timeout, :acquisition_timeout]
      assert only_marker?(storage_root, reservation)
    end

    test "applies the configured idle timeout", context do
      %{tmp_dir: root, certificates: certificates} = context
      storage_root = Path.join(root, "storage")
      segments = MediaFixtures.mpegts_segments(root, "idle", :mp3, 5)
      server = start_server(routes(segments, MediaFixtures.media_playlist(segments)), delay: 400)
      reservation = reserve!(storage_root, "Idle Timeout")

      assert {:error, :idle_timeout} =
               HLS.acquire(
                 reservation,
                 playlist_url(server),
                 acquire_options(storage_root, certificates, idle_timeout_ms: 100)
               )
    end

    test "applies the configured request timeout", context do
      %{tmp_dir: root, certificates: certificates} = context
      storage_root = Path.join(root, "storage")
      segments = MediaFixtures.mpegts_segments(root, "request", :mp3, 5)
      server = start_server(routes(segments, MediaFixtures.media_playlist(segments)), delay: 400)
      reservation = reserve!(storage_root, "Request Timeout")

      assert {:error, :request_timeout} =
               HLS.acquire(
                 reservation,
                 playlist_url(server),
                 acquire_options(storage_root, certificates, request_timeout_ms: 100)
               )
    end

    test "applies the configured redirect limit", context do
      %{tmp_dir: root, certificates: certificates} = context
      storage_root = Path.join(root, "storage")

      handler = fn request, socket ->
        case request.path do
          "/playlist.m3u8" -> TLSFixture.respond(socket, 302, [{"location", "/one"}], "moved")
          "/one" -> TLSFixture.respond(socket, 302, [{"location", "/two"}], "moved")
          _other -> TLSFixture.respond(socket, 200, [], "playlist")
        end
      end

      {:ok, server} = TLSFixture.start_server(handler)
      on_exit(fn -> :ssl.close(server.socket) end)
      reservation = reserve!(storage_root, "Redirects")

      assert {:error, :too_many_redirects} =
               HLS.acquire(
                 reservation,
                 "https://#{@hostname}:#{server.port}/playlist.m3u8",
                 acquire_options(storage_root, certificates, max_redirects: 1)
               )
    end

    test "keeps a source that was already there when the remux is refused", context do
      %{tmp_dir: root, certificates: certificates} = context
      storage_root = Path.join(root, "storage")
      parent = self()

      chmod = fn path, mode ->
        sentinel = Path.join(path, "source.mp3")
        File.write!(sentinel, "reviewer-owned pre-existing file")
        send(parent, {:sentinel, sentinel})
        File.chmod(path, mode)
      end

      segments = MediaFixtures.mpegts_segments(root, "occupied", :mp3, 5)
      server = start_server(routes(segments, MediaFixtures.media_playlist(segments)))
      reservation = reserve!(storage_root, "Occupied Source")

      assert {:error, :remux_failed} =
               HLS.acquire(
                 reservation,
                 playlist_url(server),
                 acquire_options(storage_root, certificates, storage_opts: [source_chmod_fun: chmod])
               )

      assert_receive {:sentinel, sentinel}
      assert File.read(sentinel) == {:ok, "reviewer-owned pre-existing file"}
    end

    test "closes the first scratch descriptor when the second scratch is refused", context do
      %{tmp_dir: root, certificates: certificates} = context
      storage_root = Path.join(root, "storage")

      chmod = fn path, mode ->
        sentinel = Path.join(path, "input.ts")
        File.write!(sentinel, "reviewer-owned scratch sentinel")
        File.chmod(path, mode)
      end

      segments = MediaFixtures.mpegts_segments(root, "descriptor", :mp3, 5)
      server = start_server(routes(segments, MediaFixtures.media_playlist(segments)))
      reservation = reserve!(storage_root, "Descriptor")

      assert {:error, :scratch_failed} =
               HLS.acquire(
                 reservation,
                 playlist_url(server),
                 acquire_options(storage_root, certificates, storage_opts: [source_chmod_fun: chmod])
               )

      book = Path.join(storage_root, reservation.storage_directory)
      assert open_descriptors(book) == []
    end

    test "shares one deadline across both invocations of the finishing probe", context do
      %{tmp_dir: root, certificates: certificates} = context
      storage_root = Path.join(root, "storage")
      wrapper = Path.join(root, "two-slow-probes")
      marker = Path.join(root, "probe-called")

      File.write!(wrapper, """
      #!/bin/sh
      if [ -f "#{marker}" ]; then
        sleep 3
      else
        touch "#{marker}"
        sleep 2.5
      fi
      exec #{System.find_executable("ffprobe")} "$@"
      """)

      File.chmod!(wrapper, 0o700)
      segments = MediaFixtures.mpegts_segments(root, "finish", :mp3, 20)
      server = start_server(routes(segments, MediaFixtures.media_playlist(segments)))
      reservation = reserve!(storage_root, "Finish Deadline")

      started = System.monotonic_time(:millisecond)

      assert {:error, _reason} =
               HLS.acquire(
                 reservation,
                 playlist_url(server),
                 acquire_options(storage_root, certificates,
                   budget: [overall_timeout_ms: 4_000],
                   storage_opts: [probe: [executable: wrapper]]
                 )
               )

      elapsed = System.monotonic_time(:millisecond) - started
      assert elapsed < 5_000, "the finishing probe reused its timeout for a second invocation"
    end

    test "respects the configured timeout of one invocation while finishing", context do
      %{tmp_dir: root, certificates: certificates} = context
      storage_root = Path.join(root, "storage")
      wrapper = Path.join(root, "slow-probe")

      File.write!(wrapper, """
      #!/bin/sh
      sleep 1
      exec #{System.find_executable("ffprobe")} "$@"
      """)

      File.chmod!(wrapper, 0o700)
      segments = MediaFixtures.mpegts_segments(root, "invocation", :mp3, 5)
      server = start_server(routes(segments, MediaFixtures.media_playlist(segments)))
      reservation = reserve!(storage_root, "Invocation Timeout")

      assert {:error, :timeout} =
               HLS.acquire(
                 reservation,
                 playlist_url(server),
                 acquire_options(storage_root, certificates,
                   timeout: 500,
                   budget: [overall_timeout_ms: 10_000],
                   storage_opts: [probe: [executable: wrapper]]
                 )
               )

      tighter = reserve!(storage_root, "Tighter Invocation Timeout")

      assert {:error, :timeout} =
               HLS.acquire(
                 tighter,
                 playlist_url(server),
                 acquire_options(storage_root, certificates,
                   timeout: 5_000,
                   budget: [overall_timeout_ms: 10_000],
                   storage_opts: [probe: [executable: wrapper, timeout: 200]]
                 )
               )

      looser = reserve!(storage_root, "Looser Invocation Timeout")

      assert {:error, :timeout} =
               HLS.acquire(
                 looser,
                 playlist_url(server),
                 acquire_options(storage_root, certificates,
                   timeout: 500,
                   budget: [overall_timeout_ms: 10_000],
                   storage_opts: [probe: [executable: wrapper, timeout: 5_000]]
                 )
               )
    end

    test "refuses an invalid setting", context do
      %{tmp_dir: root, certificates: certificates} = context
      storage_root = Path.join(root, "storage")
      reservation = reserve!(storage_root, "Invalid Setting")

      assert {:error, :invalid_limit} =
               HLS.acquire(
                 reservation,
                 "https://#{@hostname}/playlist.m3u8",
                 acquire_options(storage_root, certificates, max_segment_bytes: 0)
               )
    end
  end

  describe "cleanup" do
    test "keeps the primary error when the cleanup is refused", context do
      %{tmp_dir: root, certificates: certificates} = context
      storage_root = Path.join(root, "storage")
      parent = self()

      chmod = fn path, mode ->
        sentinel = Path.join(path, "source.mp3")
        File.write!(sentinel, "not created by the producer")
        send(parent, {:sentinel, sentinel})
        File.chmod(path, mode)
      end

      segments = MediaFixtures.mpegts_segments(root, "ac3", :ac3, 5)
      server = start_server(routes(segments, MediaFixtures.media_playlist(segments)))
      reservation = reserve!(storage_root, "Refused Cleanup")

      log =
        capture_log(fn ->
          assert {:error, :unsupported_codec} =
                   HLS.acquire(
                     reservation,
                     playlist_url(server),
                     acquire_options(storage_root, certificates, storage_opts: [source_chmod_fun: chmod])
                   )
        end)

      assert log =~ "hls_cleanup_failed"
    end

    test "keeps a file that the producer did not create", context do
      %{tmp_dir: root, certificates: certificates} = context
      storage_root = Path.join(root, "storage")
      parent = self()

      chmod = fn path, mode ->
        sentinel = Path.join(path, "input.ts")
        File.write!(sentinel, "not created by the producer")
        send(parent, {:sentinel, sentinel})
        File.chmod(path, mode)
      end

      segments = MediaFixtures.mpegts_segments(root, "scratch", :mp3, 5)
      server = start_server(routes(segments, MediaFixtures.media_playlist(segments)))
      reservation = reserve!(storage_root, "Existing Scratch")

      assert {:error, :scratch_failed} =
               HLS.acquire(
                 reservation,
                 playlist_url(server),
                 acquire_options(storage_root, certificates, storage_opts: [source_chmod_fun: chmod])
               )

      assert_receive {:sentinel, sentinel}
      assert File.exists?(sentinel), "the file the producer did not create was removed"
    end

    test "keeps the reservation and the sibling attempts when the acquisition fails", context do
      %{tmp_dir: root, certificates: certificates} = context
      storage_root = Path.join(root, "storage")
      segments = MediaFixtures.mpegts_segments(root, "ac3", :ac3, 5)
      server = start_server(routes(segments, MediaFixtures.media_playlist(segments)))
      reservation = reserve!(storage_root, "Siblings")

      {:ok, sibling} = Storage.allocate_source_attempt(reservation, root: storage_root)
      sibling_file = Path.join(sibling.absolute_directory, "source.mp3")
      File.write!(sibling_file, "sibling")

      assert {:error, :unsupported_codec} =
               HLS.acquire(
                 reservation,
                 playlist_url(server),
                 acquire_options(storage_root, certificates)
               )

      assert File.exists?(sibling_file)

      book = Path.join(storage_root, reservation.storage_directory)
      assert File.dir?(book)

      assert book |> File.ls!() |> Enum.sort() == [
               ".sound-shelf-owner",
               Path.basename(sibling.source_directory)
             ]
    end
  end

  defp reserve!(storage_root, title) do
    {:ok, reservation} =
      Storage.reserve_audiobook(%{author: "A. Writer", title: title}, root: storage_root)

    reservation
  end

  defp routes(segments, playlist, extra \\ %{}) do
    segments
    |> Map.new(fn segment -> {"/" <> segment.reference, segment.body} end)
    |> Map.put("/playlist.m3u8", playlist)
    |> Map.merge(extra)
  end

  defp encrypt(segments, key, iv) do
    Enum.map(segments, fn segment ->
      %{segment | body: MediaFixtures.aes_128_cbc(segment.body, key, iv)}
    end)
  end

  # A plaintext whose last block claims a padding that is not there.
  defp bad_padding(body) do
    plain = binary_part(body, 0, 64)
    binary_part(plain, 0, 59) <> <<0, 0, 0, 0, 5>>
  end

  # A key that is known to fail the padding check, so the refusal of a wrong
  # key does not depend on chance.
  defp wrong_key(body, iv) do
    attempt =
      Enum.find(1..64, fn attempt ->
        key = :binary.copy(<<attempt>>, 16)

        plain =
          :crypto.crypto_one_time(:aes_128_cbc, key, iv, body, padding: :none, encrypt: false)

        not valid_padding?(plain)
      end)

    :binary.copy(<<attempt>>, 16)
  end

  defp valid_padding?(plain) do
    size = byte_size(plain)
    pad = :binary.last(plain)

    pad >= 1 and pad <= 16 and
      :binary.part(plain, size - pad, pad) == :binary.copy(<<pad>>, pad)
  end

  defp start_server(routes, opts \\ []) do
    delay = Keyword.get(opts, :delay, 0)

    handler = fn request, socket ->
      if delay > 0, do: Process.sleep(delay)

      case Map.fetch(routes, request.path) do
        {:ok, body} ->
          TLSFixture.respond(socket, 200, [{"content-type", "application/octet-stream"}], body)

        :error ->
          TLSFixture.respond(socket, 404, [], "missing")
      end
    end

    {:ok, server} = TLSFixture.start_server(handler)
    on_exit(fn -> :ssl.close(server.socket) end)
    server
  end

  defp only_marker?(storage_root, reservation) do
    book = Path.join(storage_root, reservation.storage_directory)
    File.ls!(book) == [".sound-shelf-owner"]
  end

  # The open descriptors of this process that point at the given path.
  defp open_descriptors(path) do
    case System.find_executable("lsof") do
      nil -> proc_descriptors(path)
      lsof -> lsof_descriptors(lsof, path)
    end
  end

  defp lsof_descriptors(lsof, path) do
    {output, _status} = System.cmd(lsof, ["-nP", "-p", System.pid()], stderr_to_stdout: true)

    output
    |> String.split("\n")
    |> Enum.filter(&String.contains?(&1, path))
  end

  defp proc_descriptors(path) do
    case File.ls("/proc/self/fd") do
      {:ok, entries} -> Enum.filter(entries, &proc_descriptor?(&1, path))
      {:error, _reason} -> []
    end
  end

  defp proc_descriptor?(entry, path) do
    "/proc/self/fd"
    |> Path.join(entry)
    |> File.read_link()
    |> points_at(path)
  end

  defp points_at({:ok, target}, path), do: String.contains?(target, path)
  defp points_at(_other, _path), do: false

  defp playlist_url(server), do: "https://#{@hostname}:#{server.port}/playlist.m3u8"

  defp acquire_options(storage_root, certificates, opts \\ []) do
    Keyword.merge(
      [
        root: storage_root,
        dns_resolver: fn _host, _timeout -> {:ok, [@loopback]} end,
        allowed_addresses: [@loopback],
        trusted_certificates: certificates.trusted_ca
      ],
      opts
    )
  end
end
