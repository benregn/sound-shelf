defmodule SoundShelf.LogSinksTest do
  @moduledoc """
  Bounds the sinks that could carry a signed URL out of the process: the
  SQL query log and the Phoenix request log. The markers are synthetic —
  no real credential or provider is involved.
  """

  use SoundShelf.DataCase, async: false

  import ExUnit.CaptureLog

  @marker "sig-marker-9f2c7a1b3d"

  test "the SQL query log emits nothing for a parameterized query" do
    log =
      capture_log([level: :debug], fn ->
        assert %{rows: [[@marker]]} =
                 Repo.query!("SELECT $1::text AS marker", [@marker])
      end)

    refute log =~ @marker
    refute log =~ "QUERY OK"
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
end
