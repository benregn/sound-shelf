defmodule SoundShelf.Media.ChapterCheckTest do
  @moduledoc """
  The read-only exact chapter-state check marked delivery shares with the
  chapter helper's write-plan derivation.
  """

  use ExUnit.Case, async: true

  alias SoundShelf.Media

  test "chapterless MP3 and AAC media are usable for valid positions" do
    for codec <- ["mp3", "aac"] do
      media = media(codec, nil)
      assert :ok = Media.check_marked_chapters(media, [2_000])
    end
  end

  test "MP3 chapters must match the exact marked write plan" do
    matching = media("mp3", [chapter(2.0, 10.0, "Chapter 1")])
    assert :ok = Media.check_marked_chapters(matching, [2_000])

    foreign = media("mp3", [chapter(0.0, 10.0, "Chapter 1")])
    assert {:error, :chapter_mismatch} = Media.check_marked_chapters(foreign, [2_000])
  end

  test "AAC chapters use the helper's first-chapter-at-zero write rule" do
    matching = media("aac", [chapter(0.0, 10.0, "Chapter 1")])
    assert :ok = Media.check_marked_chapters(matching, [2_000])

    foreign = media("aac", [chapter(2.0, 10.0, "Chapter 1")])
    assert {:error, :chapter_mismatch} = Media.check_marked_chapters(foreign, [2_000])
  end

  test "extra and malformed raw chapters mismatch rather than being discarded" do
    extra =
      media("mp3", [
        chapter(2.0, 10.0, "Chapter 1"),
        chapter(5.0, 10.0, "Foreign")
      ])

    assert {:error, :chapter_mismatch} = Media.check_marked_chapters(extra, [2_000])

    malformed = media("mp3", [%{"start_time" => "bad", "end_time" => "10", "tags" => %{}}])
    assert {:error, :chapter_mismatch} = Media.check_marked_chapters(malformed, [2_000])
  end

  test "duplicate or out-of-duration positions are invalid" do
    media = media("mp3", nil)

    assert {:error, :invalid_chapters} = Media.check_marked_chapters(media, [2_000, 2_000])
    assert {:error, :invalid_chapters} = Media.check_marked_chapters(media, [10_000])
  end

  defp media(codec, chapters) do
    demuxer = if codec == "mp3", do: "mp3", else: "mov"

    %{
      codec: codec,
      container: demuxer,
      duration: 10.0,
      chapters: chapters,
      streams: [
        %{type: "audio", codec: codec, sample_rate: 44_100, channels: 1}
      ]
    }
  end

  defp chapter(start, stop, title) do
    %{
      "start_time" => Float.to_string(start),
      "end_time" => Float.to_string(stop),
      "tags" => %{"title" => title}
    }
  end
end
