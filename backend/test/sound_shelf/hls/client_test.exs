defmodule SoundShelf.HLS.ClientTest do
  @moduledoc """
  Tests for the small HLS client.

  The client is exercised through `Req.Test`, so no public source and no
  custom TLS server is contacted.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias SoundShelf.HLS.Client

  @playlist_url "https://media.test/v1/playlist?signature=secret"
  @first_url "https://cdn.test/one.ts?token=one"
  @second_url "https://cdn.test/two.ts?token=two"
  @key_url "https://cdn.test/key"

  setup do
    Req.Test.verify_on_exit!()
    Process.put({Client, :req_test_options}, plug: {Req.Test, self()})
    :ok
  end

  test "fetches the playlist eagerly and the segments lazily, in order" do
    parent = self()

    Req.Test.stub(self(), fn conn ->
      send(parent, {:request, conn.request_path, conn.req_headers})

      case conn.request_path do
        "/v1/playlist" -> Req.Test.text(conn, playlist([@first_url, @second_url]))
        "/one.ts" -> Req.Test.text(conn, "first")
        "/two.ts" -> Req.Test.text(conn, "second")
      end
    end)

    assert {:ok, stream} = Client.stream(@playlist_url)
    assert_received {:request, "/v1/playlist", headers}
    refute Enum.any?(headers, fn {name, _value} -> name in ["authorization", "cookie"] end)
    refute_received {:request, "/one.ts", _}

    assert Enum.take(stream, 1) == ["first"]
    assert_received {:request, "/one.ts", _}
    refute_received {:request, "/two.ts", _}

    assert Enum.to_list(stream) == ["first", "second"]
    assert_received {:request, "/two.ts", _}
  end

  test "fetches one key eagerly and decrypts every segment" do
    key = <<0::128>>
    iv = <<1::128>>
    plaintexts = ["first independent segment", "second independent segment"]

    ciphertexts =
      Enum.map(
        plaintexts,
        &:crypto.crypto_one_time(:aes_128_cbc, key, iv, &1, encrypt: true, padding: :pkcs_padding)
      )

    parent = self()

    Req.Test.stub(self(), fn conn ->
      send(parent, {:request, conn.request_path})

      case conn.request_path do
        "/v1/playlist" -> Req.Test.text(conn, encrypted_playlist([@first_url, @second_url]))
        "/key" -> Plug.Conn.resp(conn, :ok, key)
        "/one.ts" -> Plug.Conn.resp(conn, :ok, Enum.at(ciphertexts, 0))
        "/two.ts" -> Plug.Conn.resp(conn, :ok, Enum.at(ciphertexts, 1))
      end
    end)

    assert {:ok, stream} = Client.stream(@playlist_url)
    assert_received {:request, "/v1/playlist"}
    assert_received {:request, "/key"}
    refute_received {:request, "/one.ts"}

    assert Enum.to_list(stream) == plaintexts
    assert_received {:request, "/one.ts"}
    assert_received {:request, "/two.ts"}
  end

  test "accepts a playlist and its segments on any HTTPS host" do
    parent = self()

    Req.Test.stub(self(), fn conn ->
      send(parent, {:request, conn.host, conn.request_path})

      case conn.request_path do
        "/v1/playlist" ->
          Req.Test.text(conn, playlist(["https://cdn.test/one.ts", "https://other.test/two.ts"]))

        _path ->
          Req.Test.text(conn, "audio")
      end
    end)

    assert {:ok, stream} = Client.stream("https://media.test/v1/playlist")
    assert_received {:request, "media.test", "/v1/playlist"}
    assert Enum.to_list(stream) == ["audio", "audio"]
    assert_received {:request, "cdn.test", "/one.ts"}
    assert_received {:request, "other.test", "/two.ts"}
  end

  test "refuses a playlist URL with an unsupported scheme, credentials or a non-default port" do
    requests = :atomics.new(1, [])

    Req.Test.stub(self(), fn conn ->
      :atomics.add(requests, 1, 1)
      Req.Test.text(conn, playlist([@first_url]))
    end)

    for url <- [
          "http://media.test/list.m3u8",
          "https://user:pass@media.test/list.m3u8",
          "https://media.test:444/list.m3u8",
          "https:///list.m3u8"
        ] do
      assert {:error, %{stage: :playlist, reason: :unsupported_url}} = Client.stream(url)
    end

    assert :atomics.get(requests, 1) == 0
  end

  test "refuses a segment URL with an unsupported scheme, credentials or a non-default port" do
    parent = self()

    for segment <- [
          "http://cdn.test/one.ts",
          "https://user:pass@cdn.test/one.ts",
          "https://cdn.test:444/one.ts"
        ] do
      Req.Test.stub(self(), fn conn ->
        if conn.request_path == "/v1/playlist" do
          Req.Test.text(conn, playlist([segment]))
        else
          send(parent, {:segment_request, conn.request_path})
          Req.Test.text(conn, "audio")
        end
      end)

      assert {:error, %{stage: :playlist, reason: :unsupported_playlist}} =
               Client.stream(@playlist_url)

      refute_received {:segment_request, _}
    end
  end

  test "refuses a key URL with an unsupported scheme, credentials or a non-default port" do
    parent = self()

    for key <- [
          "http://cdn.test/key",
          "https://user:pass@cdn.test/key",
          "https://cdn.test:444/key"
        ] do
      Req.Test.stub(self(), fn conn ->
        if conn.request_path == "/v1/playlist" do
          Req.Test.text(conn, encrypted_playlist([@first_url], key))
        else
          send(parent, {:key_request, conn.request_path})
          Req.Test.text(conn, "key")
        end
      end)

      assert {:error, %{stage: :key, reason: :unsupported_url}} = Client.stream(@playlist_url)
      refute_received {:key_request, _}
    end
  end

  test "refuses malformed playlist bodies with fixed safe reasons" do
    parent = self()

    bodies = [
      # An EXTINF chunk with no URI line: HLS.Segment.build raises BadMapError.
      {"#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6.0,\n#EXT-X-ENDLIST\n", :invalid_playlist},
      # A partial numeric field: Float.parse remainder match raises MatchError.
      {"#EXTM3U\n#EXT-X-TARGETDURATION:1x\n#EXTINF:1,\n#{@first_url}\n#EXT-X-ENDLIST\n", :invalid_playlist},
      # An attribute pair without '=': the list match raises MatchError.
      {"#EXTM3U\n#EXT-X-KEY:METHOD=NONE,BROKEN\n#EXTINF:1,\n#{@first_url}\n#EXT-X-ENDLIST\n", :invalid_playlist},
      # A segment chunk with no EXTINF: get_float_attribute(nil) raises
      # FunctionClauseError.
      {"#EXTM3U\n#EXT-X-PROGRAM-DATE-TIME:2024-01-01T00:00:00Z\n#{@first_url}\n#EXT-X-ENDLIST\n", :invalid_playlist},
      # Not UTF-8: refused before the parser runs.
      {<<0xFF, 0xFE, 0xFD>>, :invalid_playlist},
      {<<0, 1, 2, 255, 254>>, :invalid_playlist},
      # A lone URI line is a segment chunk without EXTINF:
      # get_float_attribute(nil) raises FunctionClauseError.
      {"plain text without any tags\n", :invalid_playlist},
      # A complete segment without EXT-X-ENDLIST parses to a live manifest,
      # which is unsupported rather than invalid.
      {"#EXTM3U\n#EXTINF:1,\n#{@first_url}\n", :unsupported_playlist}
    ]

    for {body, expected} <- bodies do
      Req.Test.stub(self(), fn conn ->
        send(parent, {:requested, conn.request_path})
        Req.Test.text(conn, body)
      end)

      assert {:error, %{stage: :playlist, reason: ^expected}} = Client.stream(@playlist_url)
    end
  end

  test "refuses unsupported tag families before parser builders run" do
    parent = self()

    for {body, expected} <- [
          # A master playlist missing its variant URI used to reach
          # HLS.Variant.build and classify as invalid; the family screen
          # rejects it as unsupported before any builder runs.
          {"#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=10\n#EXT-X-ENDLIST\n", :unsupported_playlist},
          {~s(#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,URI="a.m3u8"\n#EXT-X-ENDLIST\n), :unsupported_playlist},
          {"#EXTM3U\n#EXT-X-BYTERANGE:100@0\n#EXTINF:1,\n#{@first_url}\n#EXT-X-ENDLIST\n", :unsupported_playlist},
          {"#EXTM3U\n#EXTINF:1,\n#EXT-X-DISCONTINUITY\n#{@first_url}\n#EXT-X-ENDLIST\n", :unsupported_playlist}
        ] do
      Req.Test.stub(self(), fn conn ->
        send(parent, {:requested, conn.request_path})
        Req.Test.text(conn, body)
      end)

      assert {:error, %{stage: :playlist, reason: ^expected}} = Client.stream(@playlist_url)
    end

    # Only the playlist request was made: unsupported bodies never reach
    # segment or key fetches.
    for _request <- 1..4, do: assert_received({:requested, "/v1/playlist"})
    refute_received {:requested, _}
  end

  test "keeps malformed playlist errors free of playlist content" do
    marker = "token=secret-marker"

    Req.Test.stub(
      self(),
      &Req.Test.text(
        &1,
        "#EXTM3U\n#EXT-X-TARGETDURATION:1x\n#EXTINF:1,\nhttps://cdn.test/a.ts?#{marker}\n#EXT-X-ENDLIST\n"
      )
    )

    log =
      capture_log(fn ->
        assert {:error, %{stage: :playlist, reason: :invalid_playlist}} =
                 Client.stream(@playlist_url)
      end)

    refute log =~ marker
  end

  test "accepts a playlist whose unparseable numeric field becomes its default" do
    # Locked-parser find_int returns nil for a wholly nonnumeric field; the
    # playlist is otherwise valid, matching the previous accept behavior.
    Req.Test.stub(self(), fn conn ->
      case conn.request_path do
        "/v1/playlist" ->
          Req.Test.text(
            conn,
            "#EXTM3U\n#EXT-X-TARGETDURATION:notanum\n#EXTINF:1,\n#{@first_url}\n#EXT-X-ENDLIST\n"
          )

        "/one.ts" ->
          Req.Test.text(conn, "audio")
      end
    end)

    assert {:ok, stream} = Client.stream(@playlist_url)
    assert Enum.to_list(stream) == ["audio"]
  end

  test "refuses an unsupported playlist shape without requesting a key" do
    parent = self()

    bodies = [
      # A master playlist.
      {"#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=10\n#{@first_url}\n#EXT-X-ENDLIST\n", :playlist},
      # An initialization map.
      {~s|#EXTM3U\n#EXT-X-MAP:URI="init.mp4"\n#EXTINF:1,\n#{@first_url}\n#EXT-X-ENDLIST\n|, :playlist},
      # A key without an explicit IV.
      {~s|#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI="#{@key_url}"\n#EXTINF:1,\n#{@first_url}\n#EXT-X-ENDLIST\n|, :key}
    ]

    for {body, stage} <- bodies do
      Req.Test.stub(self(), fn conn ->
        if conn.request_path == "/key", do: send(parent, :key_requested)
        Req.Test.text(conn, body)
      end)

      assert {:error, %{stage: ^stage}} = Client.stream(@playlist_url)
      refute_received :key_requested
    end
  end

  test "checks one URL against the ordinary HTTPS rule without requesting it" do
    requests = :atomics.new(1, [])

    Req.Test.stub(self(), fn conn ->
      :atomics.add(requests, 1, 1)
      Req.Test.text(conn, "never")
    end)

    for url <- [
          "https://media.test/v1/playlist",
          "https://media.test:443/v1/playlist",
          "https://203.0.113.10/v1/playlist",
          "https://[2001:db8::1]/v1/playlist"
        ] do
      assert Client.validate_url(url) == :ok
    end

    for url <- [
          "http://media.test/v1/playlist",
          "https://user:pass@media.test/v1/playlist",
          "https://media.test:444/v1/playlist",
          "https:///v1/playlist",
          "https://media.test:bad/v1/playlist",
          "not a URL",
          <<255>>,
          nil
        ] do
      assert Client.validate_url(url) == {:error, :unsupported_url}
    end

    assert :atomics.get(requests, 1) == 0
  end

  test "enforces the playlist byte cap exactly at the fetch boundary" do
    # The cap is 2 MiB. A trailing "# " line pads the body to the boundary;
    # the parser rejects "# " lines as comments, so the pad changes nothing.
    base = playlist([@first_url])
    limit = 2 * 1024 * 1024
    pad = &(base <> "# " <> String.duplicate("x", &1 - byte_size(base) - 2))

    Req.Test.stub(self(), fn conn ->
      case conn.query_string do
        "signature=at-limit" -> Req.Test.text(conn, pad.(limit))
        "signature=over-limit" -> Req.Test.text(conn, pad.(limit + 1))
      end
    end)

    at_limit = String.replace(@playlist_url, "signature=secret", "signature=at-limit")
    over_limit = String.replace(@playlist_url, "signature=secret", "signature=over-limit")

    assert {:ok, _stream} = Client.stream(at_limit)
    assert {:error, %{stage: :playlist, reason: :body_too_large}} = Client.stream(over_limit)
  end

  test "accepts the segment-count boundary and refuses one segment more" do
    body = fn count ->
      segments = Enum.map_join(1..count, "", &"#EXTINF:1,\nhttps://cdn.test/s#{&1}.ts\n")
      "#EXTM3U\n#{segments}#EXT-X-ENDLIST\n"
    end

    Req.Test.stub(self(), fn conn ->
      case conn.query_string do
        "signature=edge" -> Req.Test.text(conn, body.(10_000))
        "signature=over" -> Req.Test.text(conn, body.(10_001))
      end
    end)

    edge = String.replace(@playlist_url, "signature=secret", "signature=edge")
    over = String.replace(@playlist_url, "signature=secret", "signature=over")

    assert {:ok, _stream} = Client.stream(edge)
    assert {:error, %{stage: :playlist, reason: :unsupported_playlist}} = Client.stream(over)
  end

  test "a raising playlist request crashes with the original exception" do
    Req.Test.stub(self(), fn _conn ->
      raise "playlist step bug #{@playlist_url}"
    end)

    # A raised request step is a bug, not a transport failure: it surfaces
    # unchanged so Oban retries with the real stacktrace instead of a
    # routine request_failed. The client itself logs nothing.
    log =
      capture_log(fn ->
        assert_raise RuntimeError, ~r/playlist step bug/, fn ->
          Client.stream(@playlist_url)
        end
      end)

    refute log =~ "playlist step bug"
    refute log =~ "signature=secret"
  end

  test "a raising key request crashes with the original exception" do
    Req.Test.stub(self(), fn conn ->
      case conn.request_path do
        "/v1/playlist" -> Req.Test.text(conn, encrypted_playlist([@first_url]))
        "/key" -> raise "key step bug"
      end
    end)

    assert_raise RuntimeError, ~r/key step bug/, fn ->
      Client.stream(@playlist_url)
    end
  end

  test "a raising segment request crashes the stream with the original exception" do
    Req.Test.stub(self(), fn conn ->
      case conn.request_path do
        "/v1/playlist" -> Req.Test.text(conn, playlist([@first_url]))
        "/one.ts" -> raise "segment step bug token=one"
      end
    end)

    assert {:ok, stream} = Client.stream(@playlist_url)

    # A bug raised inside fetch propagates through the segment stream as
    # itself; only returned failures are wrapped into DownloadError.
    assert_raise RuntimeError, ~r/segment step bug/, fn ->
      Enum.to_list(stream)
    end
  end

  defp playlist(urls) do
    segments = Enum.map_join(urls, "", &"#EXTINF:1,\n#{&1}\n")
    "#EXTM3U\n#{segments}#EXT-X-ENDLIST\n"
  end

  defp encrypted_playlist(urls, key_url \\ @key_url) do
    segments = Enum.map_join(urls, "", &"#EXTINF:1,\n#{&1}\n")

    ~s|#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI="#{key_url}",IV=0x#{Base.encode16(<<1::128>>, case: :lower)}\n#{segments}#EXT-X-ENDLIST\n|
  end
end
