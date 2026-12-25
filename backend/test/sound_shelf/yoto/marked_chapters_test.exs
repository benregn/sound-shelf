defmodule SoundShelf.Yoto.MarkedChaptersTest do
  use ExUnit.Case, async: true

  alias SoundShelf.Yoto.MarkedChapters

  test "a late first mark adds an introduction and ordered chapter intervals" do
    assert {:ok, intervals} = MarkedChapters.plan_intervals(10.0, [2_000, 5_500])

    assert intervals == [
             %{
               title: "Introduction",
               start_ms: 0,
               end_ms: 2_000,
               duration_ms: 2_000,
               final?: false
             },
             %{
               title: "Chapter 1",
               start_ms: 2_000,
               end_ms: 5_500,
               duration_ms: 3_500,
               final?: false
             },
             %{
               title: "Chapter 2",
               start_ms: 5_500,
               end_ms: 10_000,
               duration_ms: 4_500,
               final?: true
             }
           ]
  end

  test "a single zero mark takes the marked path without an introduction" do
    assert {:ok, [interval]} = MarkedChapters.plan_intervals(10.0, [0])

    assert interval.title == "Chapter 1"
    assert interval.start_ms == 0
    assert interval.end_ms == 10_000
    assert interval.final?
  end

  test "malformed, duplicate, unordered and out-of-duration positions do not fit" do
    for positions <- [[], [-1], [1_000, 1_000], [2_000, 1_000], [10_000], ["1000"], nil] do
      assert {:error, code} = MarkedChapters.plan_intervals(10.0, positions)
      assert code in [:no_chapter_marks, :marked_chapters_do_not_fit]
    end
  end

  test "a source over the playlist duration ceiling does not fit" do
    assert {:error, :marked_chapters_do_not_fit} =
             MarkedChapters.plan_intervals(18_000.1, [0])

    hourly_marks = Enum.map(0..5, &(&1 * 3_000_000))
    assert {:ok, intervals} = MarkedChapters.plan_intervals(18_000.0, hourly_marks)
    assert Enum.count(intervals) == 6
  end

  test "an over-hour interval fits the current positive-duration policy" do
    assert {:ok, intervals} = MarkedChapters.plan_intervals(3_700.0, [0, 100_000])
    assert Enum.map(intervals, & &1.duration_ms) == [100_000, 3_600_000]

    assert {:ok, [interval]} = MarkedChapters.plan_intervals(3_700.0, [0])
    assert interval.duration_ms == 3_700_000
  end

  test "the possible introduction counts toward one hundred tracks" do
    positions = Enum.map(1..100, &(&1 * 1_000))

    assert {:error, :marked_chapters_do_not_fit} =
             MarkedChapters.plan_intervals(101.0, positions)

    zero_started = Enum.map(0..99, &(&1 * 1_000))
    assert {:ok, intervals} = MarkedChapters.plan_intervals(101.0, zero_started)
    assert Enum.count(intervals) == 100
  end

  test "missing or invalid media duration is unknown" do
    for duration <- [0, -1, nil, "10"] do
      assert {:error, :unknown_duration} = MarkedChapters.plan_intervals(duration, [0])
    end
  end
end
