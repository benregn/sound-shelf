defmodule SoundShelf.HLS.ClientLogTest do
  @moduledoc """
  Log-capturing tests for the small HLS client.

  `capture_log` mutes the default `:logger` handler and receives every log
  message in the VM while it runs, so these tests run serially
  (`async: false`) in their own module: a capture inside an async module
  would see other tests' messages and hide their output. Non-capturing
  client tests stay in `SoundShelf.HLS.ClientTest`.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias SoundShelf.HLS.Client

  @playlist_url "https://media.test/v1/playlist?signature=secret"

  setup do
    Req.Test.verify_on_exit!()
    Process.put({Client, :req_test_options}, plug: {Req.Test, self()})
    :ok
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
end
