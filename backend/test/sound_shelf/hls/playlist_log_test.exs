defmodule SoundShelf.HLS.PlaylistLogTest do
  @moduledoc """
  Log-capturing tests for the playlist validation boundary.

  `capture_log` mutes the default `:logger` handler and receives every log
  message in the VM while it runs, so these tests run serially
  (`async: false`) in their own module: a capture inside an async module
  would see other tests' messages and hide their output. Non-capturing
  `Playlist.parse/2` tests stay in `SoundShelf.HLS.PlaylistTest`.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias SoundShelf.HLS.Playlist

  @segment_url "https://cdn.test/one.ts?sig=MARKER"
  @key_url "https://key.test/k?sig=MARKER"

  test "error reasons are fixed atoms and nothing is logged" do
    inputs = [
      vod(["#EXT-X-STREAM-INF:BANDWIDTH=1\n#{@key_url}"]),
      vod(["#EXT-X-TARGETDURATION:8x"]),
      "#EXTM3U\n#EXTINF:8.0,\n",
      "bad\xFF#{@key_url}"
    ]

    for body <- inputs do
      log =
        capture_log(fn ->
          assert {:error, reason} = Playlist.parse(body, 10)
          assert reason in [:invalid_playlist, :unsupported_playlist]
        end)

      refute log =~ "MARKER"
      refute log =~ "key.test"
      refute log =~ "cdn.test"
    end
  end

  defp vod(extra_lines) do
    extra = Enum.map_join(extra_lines, "", &"#{&1}\n")
    "#EXTM3U\n#{extra}#EXTINF:8.0,Title One\n#{@segment_url}\n#EXT-X-ENDLIST\n"
  end
end
