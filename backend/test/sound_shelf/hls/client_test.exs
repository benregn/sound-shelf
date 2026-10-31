defmodule SoundShelf.HLS.ClientTest do
  @moduledoc """
  Tests for the small HLS client.

  The client is exercised through `Req.Test`, so no public source and no
  custom TLS server is contacted.
  """

  use ExUnit.Case, async: true

  alias SoundShelf.HLS.Client

  @playlist_url "https://audio.api.streaming.pubhub.dk/v1/playlist?signature=secret"
  @first_url "https://encrypted-audiobooks-cdn.gcp.wedobooks.io/one.ts?token=one"
  @second_url "https://encrypted-audiobooks-cdn.gcp.wedobooks.io/two.ts?token=two"
  @key_url "https://encrypted-audiobooks-cdn.gcp.wedobooks.io/key"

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

  test "refuses a playlist URL that is not on the playlist host" do
    requests = :atomics.new(1, [])

    Req.Test.stub(self(), fn conn ->
      :atomics.add(requests, 1, 1)
      Req.Test.text(conn, playlist([@first_url]))
    end)

    for url <- [
          "http://audio.api.streaming.pubhub.dk/list.m3u8",
          "https://user:pass@audio.api.streaming.pubhub.dk/list.m3u8",
          "https://audio.api.streaming.pubhub.dk:444/list.m3u8",
          "https://other.example/list.m3u8"
        ] do
      assert {:error, %{stage: :playlist, reason: :unsupported_url}} = Client.stream(url)
    end

    assert :atomics.get(requests, 1) == 0
  end

  test "refuses a segment that is not on the segment host" do
    parent = self()

    Req.Test.stub(self(), fn conn ->
      if conn.request_path == "/v1/playlist" do
        Req.Test.text(conn, playlist(["https://other.example/one.ts"]))
      else
        send(parent, {:segment_request, conn.request_path})
        Req.Test.text(conn, "audio")
      end
    end)

    assert {:error, %{stage: :playlist, reason: :unsupported_playlist}} =
             Client.stream(@playlist_url)

    refute_received {:segment_request, _}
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

  defp playlist(urls) do
    segments = Enum.map_join(urls, "", &"#EXTINF:1,\n#{&1}\n")
    "#EXTM3U\n#{segments}#EXT-X-ENDLIST\n"
  end

  defp encrypted_playlist(urls) do
    segments = Enum.map_join(urls, "", &"#EXTINF:1,\n#{&1}\n")

    ~s|#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI="#{@key_url}",IV=0x#{Base.encode16(<<1::128>>, case: :lower)}\n#{segments}#EXT-X-ENDLIST\n|
  end
end
