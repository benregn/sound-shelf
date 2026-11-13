defmodule SoundShelf.HLS.PlaylistTest do
  @moduledoc """
  Direct tests for the playlist validation boundary.

  `ClientTest` exercises `Playlist.parse/2` through `Client.stream/1`; these
  tests pin the boundary's own contract on small bodies: the checked
  representation it returns, the fixed reasons, and which locked-parser
  exceptions are converted to `:invalid_playlist`. `parse/2` is pure, so
  every input is inline.
  """

  # The log-capturing case lives in PlaylistLogTest, so these tests can run
  # beside other tests without captures interleaving.
  use ExUnit.Case, async: true

  alias HLS.M3ULine
  alias HLS.Segment
  alias SoundShelf.HLS.Playlist

  @segment_url "https://cdn.test/one.ts?sig=MARKER"
  @key_url "https://key.test/k?sig=MARKER"

  describe "accepted playlists" do
    test "returns the checked representation for a valid vod playlist" do
      body = vod()

      assert {:ok,
              %Playlist{
                lines: [
                  %M3ULine{
                    type: :tag,
                    tag_name: "EXTM3U",
                    value: "",
                    attributes: %{},
                    raw: "#EXTM3U"
                  },
                  %M3ULine{
                    type: :tag,
                    tag_name: "EXTINF",
                    value: "8.0,Title One",
                    attributes: %{"VALUE" => "8.0,Title One"},
                    raw: "#EXTINF:8.0,Title One"
                  },
                  %M3ULine{
                    type: :uri,
                    tag_name: "URI",
                    value: @segment_url,
                    attributes: %{},
                    raw: @segment_url
                  },
                  %M3ULine{
                    type: :tag,
                    tag_name: "EXT-X-ENDLIST",
                    value: "",
                    attributes: %{},
                    raw: "#EXT-X-ENDLIST"
                  }
                ],
                segments: [
                  %Segment{
                    uri: @segment_url,
                    duration: 8.0,
                    title: nil,
                    discontinuity: false,
                    byte_range: nil,
                    program_date_time: nil,
                    bit_rate: "TODO",
                    tiles: nil
                  }
                ]
              }} = Playlist.parse(body, 10)
    end

    test "returns every segment in order" do
      urls = ["https://cdn.test/1.ts", "https://cdn.test/2.ts", "https://cdn.test/3.ts"]

      body = vod([], urls)

      assert {:ok, %Playlist{segments: segments}} = body |> Playlist.parse(10)
      assert Enum.map(segments, & &1.uri) == urls
      assert Enum.all?(segments, &match?(%Segment{duration: 8.0}, &1))
    end

    test "accepts crlf line endings" do
      assert {:ok, %Playlist{segments: [%Segment{uri: @segment_url}]}} =
               vod() |> String.replace("\n", "\r\n") |> Playlist.parse(10)
    end
  end

  describe "malformed input" do
    test "rejects non-binary bodies" do
      for body <- [nil, 123, ["#EXTM3U"], %{}] do
        assert {:error, :invalid_playlist} = Playlist.parse(body, 10)
      end
    end

    test "rejects non-utf8 bodies" do
      for body <- ["\xFF\xFE", String.replace(vod(), "one.ts", "o\xFFne.ts")] do
        assert {:error, :invalid_playlist} = Playlist.parse(body, 10)
      end
    end

    test "converts each named locked-parser raise to :invalid_playlist" do
      cases = [
        {BadMapError, "#EXTM3U\n#EXTINF:8.0,\n"},
        {FunctionClauseError, "#EXTM3U\n#{@segment_url}\n#EXT-X-ENDLIST\n"},
        {MatchError, vod(["#EXT-X-TARGETDURATION:8x"])},
        {MatchError, vod(["#EXT-X-KEY:METHOD=NONE,broken"])}
      ]

      for {exception, body} <- cases do
        assert_raise exception, fn -> HLS.parse(body) end
        assert {:error, :invalid_playlist} = Playlist.parse(body, 10)
      end
    end
  end

  describe "unsupported playlists" do
    test "rejects master and unsupported tag families" do
      for tag <- [
            ~s|#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="a",URI="a.m3u8"|,
            "#EXT-X-STREAM-INF:BANDWIDTH=1280000",
            ~s|#EXT-X-MAP:URI="init.mp4"|,
            "#EXT-X-BYTERANGE:100@0",
            "#EXT-X-DISCONTINUITY"
          ] do
        assert {:error, :unsupported_playlist} = [tag] |> vod() |> Playlist.parse(10)
      end
    end

    test "rejects a real master playlist before the parser sees it" do
      body =
        "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1280000\nlow/index.m3u8\n" <>
          "#EXT-X-STREAM-INF:BANDWIDTH=2560000\nhi/index.m3u8\n"

      assert {:error, :unsupported_playlist} = Playlist.parse(body, 10)
    end

    test "rejects a live playlist without endlist" do
      body = "#EXTM3U\n#EXTINF:8.0,Title One\n#{@segment_url}\n"

      assert {:error, :unsupported_playlist} = Playlist.parse(body, 10)
    end

    test "rejects a vod playlist with no segments" do
      assert {:error, :unsupported_playlist} =
               Playlist.parse("#EXTM3U\n#EXT-X-ENDLIST\n", 10)
    end

    test "bounds the segment count at max_segments" do
      urls = ["https://cdn.test/1.ts", "https://cdn.test/2.ts"]

      body = vod([], urls)

      assert {:error, :unsupported_playlist} = body |> Playlist.parse(1)
      assert {:ok, %Playlist{segments: segments}} = body |> Playlist.parse(2)
      assert [%Segment{}, %Segment{}] = segments
    end
  end

  describe "key declarations" do
    test "passes one key declaration through on lines, off segments" do
      key_line =
        ~s|#EXT-X-KEY:METHOD=AES-128,URI="#{@key_url}",IV=0x00000000000000000000000000000001|

      body = vod([key_line])

      assert {:ok, %Playlist{lines: lines, segments: [segment]}} =
               body |> Playlist.parse(10)

      assert %M3ULine{
               tag_name: "EXT-X-KEY",
               attributes: %{
                 "METHOD" => "AES-128",
                 "URI" => @key_url,
                 "IV" => "0x00000000000000000000000000000001"
               }
             } = Enum.find(lines, &(&1.tag_name == "EXT-X-KEY"))

      assert %Segment{uri: @segment_url} = segment
    end

    test "passes repeated and METHOD=NONE key lines through unchanged" do
      none = ~s|#EXT-X-KEY:METHOD=NONE|
      aes = ~s|#EXT-X-KEY:METHOD=AES-128,URI="#{@key_url}"|

      assert {:ok, %Playlist{lines: lines}} = [none, aes] |> vod() |> Playlist.parse(10)

      keys = Enum.filter(lines, &(&1.tag_name == "EXT-X-KEY"))
      assert Enum.map(keys, & &1.raw) == [none, aes]

      assert Enum.map(keys, & &1.attributes) == [
               %{"METHOD" => "NONE"},
               %{"METHOD" => "AES-128", "URI" => @key_url}
             ]
    end
  end

  defp vod(extra_lines \\ [], urls \\ [@segment_url]) do
    extra = Enum.map_join(extra_lines, "", &"#{&1}\n")
    segments = Enum.map_join(urls, "", &"#EXTINF:8.0,Title One\n#{&1}\n")
    "#EXTM3U\n#{extra}#{segments}#EXT-X-ENDLIST\n"
  end
end
