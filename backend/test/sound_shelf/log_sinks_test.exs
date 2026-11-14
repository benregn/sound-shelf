defmodule SoundShelf.LogSinksTest do
  @moduledoc """
  Characterizes the sinks that could carry a signed URL out of the
  process: the SQL query log and the Phoenix request log. The markers are
  synthetic — no real credential or provider is involved.
  """

  use SoundShelf.DataCase, async: false

  import ExUnit.CaptureLog

  require Logger

  @marker "sig-marker-9f2c7a1b3d"

  test "the SQL query log renders supplied params in test" do
    # Dev/test keep native Ecto logging: a param renders verbatim at debug
    # level, so only synthetic markers may reach query params there — a
    # signed playlist or cover URL would leak the same way. Production
    # disables the default automatic query log in runtime.exs.
    log =
      capture_debug_log(fn ->
        assert %{rows: [[@marker]]} =
                 Repo.query!("SELECT $1::text AS marker", [@marker])
      end)

    assert log =~ @marker
    assert log =~ "QUERY OK"
  end

  test "Phoenix request logs filter the URL-bearing parameters" do
    filtered =
      Phoenix.Logger.filter_values(%{
        "playlist_url" => "https://cdn.test/m.m3u8?" <> @marker,
        "source_url" => "https://card.test/1?" <> @marker,
        "cover_image_url" => "https://img.test/c.jpg?" <> @marker,
        "title" => "a harmless title"
      })

    for key <- ["playlist_url", "source_url", "cover_image_url"] do
      assert filtered[key] == "[FILTERED]"
    end

    assert filtered["title"] == "a harmless title"
  end

  # `capture_log` never overrides `Logger.level/0`, and test.exs pins the
  # primary level to :warning — debug events must be let through for the
  # duration of the capture so the emitted lines are the real output.
  defp capture_debug_log(fun) do
    level = Logger.level()
    Logger.configure(level: :debug)

    try do
      capture_log([level: :debug], fun)
    after
      Logger.configure(level: level)
    end
  end
end
