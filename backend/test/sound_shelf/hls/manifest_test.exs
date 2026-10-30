defmodule SoundShelf.HLS.ManifestTest do
  @moduledoc """
  Tests for the narrow completed-media manifest parser.

  Every fixture is generated. No signed URL, key or source content is
  committed, and no test needs the network.
  """
  use ExUnit.Case, async: true

  alias SoundShelf.HLS.Manifest

  @effective_url URI.parse("https://media.test/v1/stream/hls/1/playlist.m3u8")

  describe "a plain media playlist" do
    test "keeps the ordered segments with their durations" do
      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXT-X-TARGETDURATION:120
      #EXT-X-PLAYLIST-TYPE:VOD
      #EXT-X-MEDIA-SEQUENCE:0
      #EXTINF:120.5,
      segment0.ts
      #EXTINF:120.25,
      segment1.ts
      #EXT-X-ENDLIST
      """

      assert {:ok, plan} = Manifest.parse(body, @effective_url)

      assert plan.version == 3
      assert plan.encryption == nil
      assert plan.total_duration == 240.75

      assert [
               %{duration: 120.5, uri: first},
               %{duration: 120.25, uri: second}
             ] = plan.segments

      assert URI.to_string(first) == "https://media.test/v1/stream/hls/1/segment0.ts"
      assert URI.to_string(second) == "https://media.test/v1/stream/hls/1/segment1.ts"
    end

    test "ignores comments and descriptive tags" do
      body = """
      #EXTM3U
      # a comment
      #EXT-X-VERSION:3
      #EXT-X-TARGETDURATION:120
      #EXT-X-MEDIA-SEQUENCE:7
      #EXT-X-DISCONTINUITY-SEQUENCE:0
      #EXT-X-INDEPENDENT-SEGMENTS
      #EXTINF:10.0,a title
      segment0.ts
      #EXT-X-ENDLIST
      """

      assert {:ok, plan} = Manifest.parse(body, @effective_url)
      assert [%{duration: 10.0}] = plan.segments
    end

    test "resolves a relative reference against the effective URL after a redirect" do
      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXTINF:10.0,
      segment0.ts
      #EXT-X-ENDLIST
      """

      effective_url = URI.parse("https://media.test/nested/other/playlist.m3u8")

      assert {:ok, plan} = Manifest.parse(body, effective_url)
      assert [segment] = plan.segments
      assert URI.to_string(segment.uri) == "https://media.test/nested/other/segment0.ts"
    end

    test "resolves a root relative reference" do
      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXTINF:10.0,
      /segments/segment0.ts
      #EXT-X-ENDLIST
      """

      assert {:ok, plan} = Manifest.parse(body, @effective_url)
      assert [segment] = plan.segments
      assert URI.to_string(segment.uri) == "https://media.test/segments/segment0.ts"
    end

    test "keeps the case and the query of a reference" do
      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXTINF:10.0,
      Segment0.ts?Expires=2026&Signature=AbCdEf
      #EXT-X-ENDLIST
      """

      assert {:ok, plan} = Manifest.parse(body, @effective_url)
      assert [segment] = plan.segments

      assert URI.to_string(segment.uri) ==
               "https://media.test/v1/stream/hls/1/Segment0.ts?Expires=2026&Signature=AbCdEf"
    end

    test "keeps an absolute reference with its own host" do
      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXTINF:10.0,
      https://cdn.test/Segment0.ts?Token=abc
      #EXT-X-ENDLIST
      """

      assert {:ok, plan} = Manifest.parse(body, @effective_url)
      assert [segment] = plan.segments
      assert URI.to_string(segment.uri) == "https://cdn.test/Segment0.ts?Token=abc"
    end

    test "reads a snapshot with windows line endings" do
      body =
        "#EXTM3U\r\n#EXT-X-VERSION:3\r\n#EXTINF:10.0,\r\nsegment0.ts\r\n#EXT-X-ENDLIST\r\n"

      assert {:ok, plan} = Manifest.parse(body, @effective_url)
      assert [%{duration: 10.0}] = plan.segments
    end

    test "reads a snapshot with a byte order mark" do
      body =
        "\uFEFF" <>
          """
          #EXTM3U
          #EXT-X-VERSION:3
          #EXTINF:10.0,
          segment0.ts
          #EXT-X-ENDLIST
          """

      assert {:ok, plan} = Manifest.parse(body, @effective_url)
      assert [%{duration: 10.0}] = plan.segments
    end

    test "reads a title that holds a comma" do
      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXTINF:10.0,a title, with a comma
      segment0.ts
      #EXT-X-ENDLIST
      """

      assert {:ok, plan} = Manifest.parse(body, @effective_url)
      assert [%{duration: 10.0}] = plan.segments
    end
  end

  describe "an encrypted media playlist" do
    test "keeps the key URI and the explicit IV" do
      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXT-X-KEY:METHOD=AES-128,URI="https://keys.test/key?Token=abc",IV=0x0123456789ABCDEF0123456789ABCDEF,KEYFORMAT="identity"
      #EXTINF:120.5,
      segment0.ts
      #EXT-X-ENDLIST
      """

      assert {:ok, plan} = Manifest.parse(body, @effective_url)

      assert %Manifest.Encryption{method: :aes_128, iv: iv, key_uri: key_uri} = plan.encryption

      assert iv ==
               <<0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF, 0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF>>

      assert URI.to_string(key_uri) == "https://keys.test/key?Token=abc"
    end

    test "accepts a key without an explicit key format" do
      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXT-X-KEY:METHOD=AES-128,URI="key.bin",IV=0x00000000000000000000000000000001
      #EXTINF:10.0,
      segment0.ts
      #EXT-X-ENDLIST
      """

      assert {:ok, plan} = Manifest.parse(body, @effective_url)
      assert %Manifest.Encryption{method: :aes_128} = plan.encryption

      assert URI.to_string(plan.encryption.key_uri) ==
               "https://media.test/v1/stream/hls/1/key.bin"
    end

    test "reads a quoted key URI that holds punctuation" do
      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXT-X-KEY:METHOD=AES-128,URI="https://keys.test/key.bin?a=1&b=2,3",IV=0x00000000000000000000000000000001
      #EXTINF:10.0,
      segment0.ts
      #EXT-X-ENDLIST
      """

      assert {:ok, plan} = Manifest.parse(body, @effective_url)

      assert URI.to_string(plan.encryption.key_uri) == "https://keys.test/key.bin?a=1&b=2,3"
    end

    test "reads a key tag that uses spaces after the commas" do
      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXT-X-KEY:METHOD=AES-128, URI="https://keys.test/key?Token=abc", IV=0x00000000000000000000000000000001
      #EXTINF:10.0,
      segment0.ts
      #EXT-X-ENDLIST
      """

      assert {:ok, plan} = Manifest.parse(body, @effective_url)

      assert %Manifest.Encryption{method: :aes_128} = plan.encryption
      assert URI.to_string(plan.encryption.key_uri) == "https://keys.test/key?Token=abc"
    end

    test "reads a key tag that uses spaces around the equals sign" do
      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXT-X-KEY:METHOD=AES-128, URI = "https://keys.test/key?Token=abc", IV = 0x00000000000000000000000000000001
      #EXTINF:10.0,
      segment0.ts
      #EXT-X-ENDLIST
      """

      assert {:ok, plan} = Manifest.parse(body, @effective_url)

      assert %Manifest.Encryption{method: :aes_128} = plan.encryption
      assert URI.to_string(plan.encryption.key_uri) == "https://keys.test/key?Token=abc"
    end

    test "reads a key format version of one" do
      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXT-X-KEY:METHOD=AES-128,URI="https://keys.test/key",IV=0x00000000000000000000000000000001,KEYFORMAT="identity",KEYFORMATVERSIONS="1"
      #EXTINF:10.0,
      segment0.ts
      #EXT-X-ENDLIST
      """

      assert {:ok, plan} = Manifest.parse(body, @effective_url)
      assert %Manifest.Encryption{method: :aes_128} = plan.encryption
    end
  end

  describe "a refused attribute list" do
    test "refuses an attribute the acquisition does not know" do
      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXT-X-KEY:METHOD=AES-128,URI="https://keys.test/key",IV=0x00000000000000000000000000000001,SESSION="x"
      #EXTINF:10.0,
      segment0.ts
      #EXT-X-ENDLIST
      """

      assert Manifest.parse(body, @effective_url) == {:error, :unsupported_attribute}
    end

    test "refuses a key format version it does not support" do
      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXT-X-KEY:METHOD=AES-128,URI="https://keys.test/key",IV=0x00000000000000000000000000000001,KEYFORMATVERSIONS="2"
      #EXTINF:10.0,
      segment0.ts
      #EXT-X-ENDLIST
      """

      assert Manifest.parse(body, @effective_url) == {:error, :unsupported_key_format}
    end

    test "refuses a long list of unknown attributes without collecting them" do
      attributes = for index <- 1..8_000, do: ~s(UNKNOWN#{index}="x")

      value =
        Enum.join(
          [
            "METHOD=AES-128",
            ~s(URI="https://keys.test/key"),
            "IV=0x00000000000000000000000000000001" | attributes
          ],
          ","
        )

      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXT-X-KEY:#{value}
      #EXTINF:10.0,
      segment0.ts
      #EXT-X-ENDLIST
      """

      assert Manifest.parse(body, @effective_url) == {:error, :unsupported_attribute}
    end
  end

  describe "a refused snapshot" do
    test "refuses a playlist without an end list" do
      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXTINF:10.0,
      segment0.ts
      """

      assert Manifest.parse(body, @effective_url) == {:error, :live_playlist}
    end

    test "refuses a playlist without segments" do
      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXT-X-ENDLIST
      """

      assert Manifest.parse(body, @effective_url) == {:error, :empty_playlist}
    end

    test "refuses a segment after the end list" do
      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXTINF:10.0,
      segment0.ts
      #EXT-X-ENDLIST
      segment1.ts
      """

      assert Manifest.parse(body, @effective_url) == {:error, :invalid_manifest}
    end

    test "refuses a snapshot without the header" do
      body = """
      #EXT-X-VERSION:3
      #EXTINF:10.0,
      segment0.ts
      #EXT-X-ENDLIST
      """

      assert Manifest.parse(body, @effective_url) == {:error, :invalid_manifest}
    end

    test "refuses a duplicated header" do
      body = """
      #EXTM3U
      #EXTM3U
      #EXT-X-VERSION:3
      #EXTINF:10.0,
      segment0.ts
      #EXT-X-ENDLIST
      """

      assert Manifest.parse(body, @effective_url) == {:error, :invalid_manifest}
    end

    test "refuses a snapshot without a version" do
      body = """
      #EXTM3U
      #EXTINF:10.0,
      segment0.ts
      #EXT-X-ENDLIST
      """

      assert Manifest.parse(body, @effective_url) == {:error, :unsupported_version}
    end

    test "refuses a version it does not support" do
      body = """
      #EXTM3U
      #EXT-X-VERSION:4
      #EXTINF:10.0,
      segment0.ts
      #EXT-X-ENDLIST
      """

      assert Manifest.parse(body, @effective_url) == {:error, :unsupported_version}
    end

    test "refuses a master playlist" do
      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXT-X-STREAM-INF:BANDWIDTH=1280000
      media.m3u8
      """

      assert Manifest.parse(body, @effective_url) == {:error, :master_playlist}
    end

    test "refuses an alternate rendition" do
      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio",NAME="English",URI="audio.m3u8"
      #EXTINF:10.0,
      segment0.ts
      #EXT-X-ENDLIST
      """

      assert Manifest.parse(body, @effective_url) == {:error, :alternate_rendition}
    end

    test "refuses an initialization map" do
      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXT-X-MAP:URI="init.mp4"
      #EXTINF:10.0,
      segment0.ts
      #EXT-X-ENDLIST
      """

      assert Manifest.parse(body, @effective_url) == {:error, :unsupported_map}
    end

    test "refuses a byte range" do
      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXTINF:10.0,
      #EXT-X-BYTERANGE:1000@2000
      segment0.ts
      #EXT-X-ENDLIST
      """

      assert Manifest.parse(body, @effective_url) == {:error, :unsupported_byte_range}
    end

    test "refuses a discontinuity" do
      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXTINF:10.0,
      segment0.ts
      #EXT-X-DISCONTINUITY
      #EXTINF:10.0,
      segment1.ts
      #EXT-X-ENDLIST
      """

      assert Manifest.parse(body, @effective_url) == {:error, :unsupported_discontinuity}
    end

    test "refuses a tag it does not know" do
      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXT-X-SKIP:SKIPPED-SEGMENTS=3
      #EXTINF:10.0,
      segment0.ts
      #EXT-X-ENDLIST
      """

      assert Manifest.parse(body, @effective_url) == {:error, :unsupported_tag}
    end

    test "refuses a key tag that follows the first segment" do
      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXTINF:10.0,
      segment0.ts
      #EXT-X-KEY:METHOD=AES-128,URI="https://keys.test/key",IV=0x00000000000000000000000000000001
      #EXTINF:10.0,
      segment1.ts
      #EXT-X-ENDLIST
      """

      assert Manifest.parse(body, @effective_url) == {:error, :unsupported_encryption}
    end

    test "refuses a duplicated version" do
      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXT-X-VERSION:3
      #EXTINF:10.0,
      segment0.ts
      #EXT-X-ENDLIST
      """

      assert Manifest.parse(body, @effective_url) == {:error, :invalid_manifest}
    end

    test "refuses an implicit IV" do
      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXT-X-KEY:METHOD=AES-128,URI="https://keys.test/key"
      #EXTINF:10.0,
      segment0.ts
      #EXT-X-ENDLIST
      """

      assert Manifest.parse(body, @effective_url) == {:error, :implicit_iv}
    end

    test "refuses an IV that is not a full block" do
      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXT-X-KEY:METHOD=AES-128,URI="https://keys.test/key",IV=0x0123
      #EXTINF:10.0,
      segment0.ts
      #EXT-X-ENDLIST
      """

      assert Manifest.parse(body, @effective_url) == {:error, :invalid_iv}
    end

    test "refuses a second key" do
      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXT-X-KEY:METHOD=AES-128,URI="https://keys.test/key",IV=0x00000000000000000000000000000001
      #EXTINF:10.0,
      segment0.ts
      #EXT-X-KEY:METHOD=AES-128,URI="https://keys.test/other",IV=0x00000000000000000000000000000002
      #EXTINF:10.0,
      segment1.ts
      #EXT-X-ENDLIST
      """

      assert Manifest.parse(body, @effective_url) == {:error, :key_rotation}
    end

    test "refuses an encryption method it does not support" do
      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXT-X-KEY:METHOD=SAMPLE-AES,URI="skd://key",IV=0x00000000000000000000000000000001
      #EXTINF:10.0,
      segment0.ts
      #EXT-X-ENDLIST
      """

      assert Manifest.parse(body, @effective_url) == {:error, :unsupported_encryption}
    end

    test "refuses a key format it does not support" do
      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXT-X-KEY:METHOD=AES-128,URI="https://keys.test/key",IV=0x00000000000000000000000000000001,KEYFORMAT="com.apple.streamingkeydelivery"
      #EXTINF:10.0,
      segment0.ts
      #EXT-X-ENDLIST
      """

      assert Manifest.parse(body, @effective_url) == {:error, :unsupported_key_format}
    end

    test "refuses a key tag without a key URI" do
      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXT-X-KEY:METHOD=AES-128,IV=0x00000000000000000000000000000001
      #EXTINF:10.0,
      segment0.ts
      #EXT-X-ENDLIST
      """

      assert Manifest.parse(body, @effective_url) == {:error, :invalid_manifest}
    end

    test "refuses a duplicated attribute" do
      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXT-X-KEY:METHOD=AES-128,METHOD=AES-128,URI="https://keys.test/key",IV=0x00000000000000000000000000000001
      #EXTINF:10.0,
      segment0.ts
      #EXT-X-ENDLIST
      """

      assert Manifest.parse(body, @effective_url) == {:error, :invalid_manifest}
    end

    test "refuses an unterminated quoted attribute" do
      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXT-X-KEY:METHOD=AES-128,URI="https://keys.test/key,IV=0x00000000000000000000000000000001
      #EXTINF:10.0,
      segment0.ts
      #EXT-X-ENDLIST
      """

      assert Manifest.parse(body, @effective_url) == {:error, :invalid_manifest}
    end

    test "refuses a duration that is not a positive number" do
      for duration <- ["0", "-1.5", "abc", "", "1e3", "NaN"] do
        body = """
        #EXTM3U
        #EXT-X-VERSION:3
        #EXTINF:#{duration},
        segment0.ts
        #EXT-X-ENDLIST
        """

        assert Manifest.parse(body, @effective_url) == {:error, :invalid_duration},
               "expected the duration #{inspect(duration)} to be refused"
      end
    end

    test "refuses a duration that is out of the finite range" do
      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXTINF:#{String.duplicate("9", 400)},
      segment0.ts
      #EXT-X-ENDLIST
      """

      assert Manifest.parse(body, @effective_url) == {:error, :invalid_duration}
    end

    test "refuses a total duration that does not stay finite" do
      duration = "1" <> String.duplicate("0", 308)

      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXTINF:#{duration},
      segment0.ts
      #EXTINF:#{duration},
      segment1.ts
      #EXT-X-ENDLIST
      """

      assert Manifest.parse(body, @effective_url) == {:error, :invalid_duration}
    end

    test "accepts a single finite duration at the edge of the range" do
      duration = "1" <> String.duplicate("0", 308)

      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXTINF:#{duration},
      segment0.ts
      #EXT-X-ENDLIST
      """

      assert {:ok, plan} = Manifest.parse(body, @effective_url)
      assert plan.total_duration == 1.0e308
    end

    test "refuses a tag without a value" do
      for tag <- ["#EXTINF", "#EXT-X-KEY", "#EXT-X-VERSION"] do
        body = """
        #EXTM3U
        #EXT-X-VERSION:3
        #{tag}
        #EXTINF:10.0,
        segment0.ts
        #EXT-X-ENDLIST
        """

        assert {:error, reason} = Manifest.parse(body, @effective_url)
        assert is_atom(reason)
      end
    end

    test "refuses a malformed header" do
      body = """
      #EXTM3U:garbage
      #EXT-X-VERSION:3
      #EXTINF:10.0,
      segment0.ts
      #EXT-X-ENDLIST
      """

      assert Manifest.parse(body, @effective_url) == {:error, :invalid_manifest}
    end

    test "refuses a malformed end list" do
      for tag <- ["#EXT-X-ENDLIST:garbage", "#EXT-X-ENDLIST:"] do
        body = """
        #EXTM3U
        #EXT-X-VERSION:3
        #EXTINF:10.0,
        segment0.ts
        #{tag}
        """

        assert Manifest.parse(body, @effective_url) == {:error, :invalid_manifest},
               "expected the tag #{inspect(tag)} to be refused"
      end
    end

    test "refuses a descriptive tag that misses its value" do
      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXT-X-TARGETDURATION
      #EXTINF:10.0,
      segment0.ts
      #EXT-X-ENDLIST
      """

      assert Manifest.parse(body, @effective_url) == {:error, :invalid_manifest}
    end

    test "refuses a segment without a duration" do
      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      segment0.ts
      #EXT-X-ENDLIST
      """

      assert Manifest.parse(body, @effective_url) == {:error, :invalid_manifest}
    end

    test "refuses a duration without a segment" do
      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXTINF:10.0,
      #EXT-X-ENDLIST
      """

      assert Manifest.parse(body, @effective_url) == {:error, :invalid_manifest}
    end

    test "refuses a segment URI the destination policy refuses" do
      for reference <- [
            "http://media.test/segment0.ts",
            "https://user:secret@media.test/segment0.ts",
            "https://93.184.216.34/segment0.ts",
            "https://media.test/segment 0.ts"
          ] do
        body = """
        #EXTM3U
        #EXT-X-VERSION:3
        #EXTINF:10.0,
        #{reference}
        #EXT-X-ENDLIST
        """

        assert Manifest.parse(body, @effective_url) == {:error, :invalid_segment_uri},
               "expected the reference #{inspect(reference)} to be refused"
      end
    end

    test "refuses a key URI the destination policy refuses" do
      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXT-X-KEY:METHOD=AES-128,URI="http://keys.test/key",IV=0x00000000000000000000000000000001
      #EXTINF:10.0,
      segment0.ts
      #EXT-X-ENDLIST
      """

      assert Manifest.parse(body, @effective_url) == {:error, :invalid_key_uri}
    end

    test "refuses an empty snapshot" do
      assert Manifest.parse("", @effective_url) == {:error, :empty_manifest}
      assert Manifest.parse("\n\n", @effective_url) == {:error, :empty_manifest}
    end

    test "refuses a snapshot larger than the playlist limit" do
      body = String.duplicate("#", 1_048_577)

      assert Manifest.parse(body, @effective_url) == {:error, :manifest_too_large}
    end
  end

  describe "the error reasons" do
    test "never carry a URL, a token or a key" do
      body = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXT-X-KEY:METHOD=AES-128,URI="http://keys.test/key?Signature=Secret",IV=0x00000000000000000000000000000001
      #EXTINF:10.0,
      segment0.ts
      #EXT-X-ENDLIST
      """

      assert {:error, reason} = Manifest.parse(body, @effective_url)
      assert is_atom(reason)

      refute inspect(reason) =~ "Signature"
      refute inspect(reason) =~ "keys.test"
      refute inspect(reason) =~ "media.test"
    end
  end
end
