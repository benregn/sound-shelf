defmodule SoundShelf.Media.ChapterPlanTest do
  @moduledoc """
  The shared positions-to-write derivation: playback ordering, generated
  titles and the codec-specific first start.
  """

  use ExUnit.Case, async: true

  alias SoundShelf.Media

  test "mp3 keeps the marked starts, numbered in playback order" do
    assert Media.chapter_plan([9_000, 1_500, 5_000], "mp3") == [
             %{start: 1.5, title: "Chapter 1"},
             %{start: 5.0, title: "Chapter 2"},
             %{start: 9.0, title: "Chapter 3"}
           ]
  end

  test "aac writes the first chapter at zero and keeps the rest" do
    assert Media.chapter_plan([9_000, 1_500], "aac") == [
             %{start: 0.0, title: "Chapter 1"},
             %{start: 9.0, title: "Chapter 2"}
           ]
  end
end
