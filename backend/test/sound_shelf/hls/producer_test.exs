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
      segments = MediaFixtures.mpegts_segments(root, "ac3", :ac3, 5)
      server = start_server(routes(segments, MediaFixtures.media_playlist(segments)))
      reservation = reserve!(storage_root, "Refused Cleanup")
      uid = File.stat!(storage_root).uid

      stat_fun = fn path ->
        if Path.basename(path) in ["source.mp3", "source.m4a"] do
          {:ok, %File.Stat{type: :regular, mode: 0o600, uid: uid}}
        else
          File.lstat(path)
        end
      end

      log =
        capture_log(fn ->
          assert {:error, :unsupported_codec} =
                   HLS.acquire(
                     reservation,
                     playlist_url(server),
                     acquire_options(storage_root, certificates, storage_opts: [stat_fun: stat_fun])
                   )
        end)

      assert log =~ "hls_cleanup_failed"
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

  defp start_server(routes) do
    handler = fn request, socket ->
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
