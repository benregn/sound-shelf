defmodule SoundShelf.Media.ChapterShape do
  @moduledoc """
  Pure chapter-shape knowledge for the media namespace.

  This leaf parses probed chapters, decides which chapters are supported,
  compares chapter sequences within their container tolerances and answers
  the exact stream-copy checks the media operations and verification
  contracts share. It owns no files, invokes no FFmpeg machinery and depends
  on no other media module.
  """

  # The chapter times are compared with a concrete tolerance. The MP3
  # encoder delays the audio by 1105 samples and shifts the chapter times
  # with it, so the MP3 tolerance follows the source's sample rate. The
  # AAC/M4A container kept the chapter times unchanged.
  @chapter_time_tolerance 0.05
  # The stream-copy remux writes chapters into the millisecond container
  # timebase the generated fixtures proved, so the chapter write compares
  # within one millisecond instead of the encoder-delay tolerance.
  @chapter_write_tolerance 0.001
  @mp3_encoder_delay_samples 1105
  @chapter_rounding_margin 0.005

  # The written chapters are compared exactly against the plan: the same
  # count, the same order, the same titles and the same times within the
  # one-millisecond container timebase the generated fixtures proved.
  def check_remuxed_chapters(candidate_chapters, plan) do
    expected =
      Enum.map(plan, fn chapter ->
        %{start: chapter.start_ms / 1000, end: chapter.end_ms / 1000, title: chapter.title}
      end)

    check_exact_chapters(candidate_chapters, expected)
  end

  # The copied chapters of a stream-copy remux are compared exactly against
  # the input's own supported chapters, within the same one-millisecond
  # container timebase. A dropped or shifted chapter fails the copy here.
  def check_copied_chapters(candidate_chapters, expected_chapters) do
    check_exact_chapters(candidate_chapters, expected_chapters)
  end

  defp check_exact_chapters(candidate_chapters, expected) do
    actual = Enum.flat_map(candidate_chapters, &chapter/1)

    if chapter_match?(actual, expected, @chapter_write_tolerance) do
      :ok
    else
      {:error, :chapter_mismatch}
    end
  end

  # The source chapters the candidate has to preserve. A chapter is supported
  # when it carries a title and describes an ordered, non-negative interval.
  # The same rule is applied to the source and to the candidate, so the
  # comparison stays symmetric. The chapter's position relative to the length
  # of the audio is not part of the contract: the container rounds the audio
  # length and the encoder delays the audio, so that boundary cannot be
  # compared reliably.
  def supported_chapters(chapters) do
    Enum.flat_map(chapters, &chapter/1)
  end

  # One chapter of the probed media, or nothing when it carries no title or
  # describes an implausible interval.
  defp chapter(%{"start_time" => start, "end_time" => stop, "tags" => tags}) do
    with {:ok, start} <- seconds(start),
         {:ok, stop} <- seconds(stop),
         {:ok, title} <- chapter_title(tags),
         true <- start >= 0 and stop >= start do
      [%{start: start, end: stop, title: title}]
    else
      _unsupported -> []
    end
  end

  defp chapter(_chapter), do: []

  defp seconds(value) when is_float(value), do: {:ok, value}

  defp seconds(value) when is_integer(value), do: {:ok, value * 1.0}

  defp seconds(value) when is_binary(value) do
    case Float.parse(value) do
      {number, ""} -> {:ok, number}
      _other -> :error
    end
  end

  defp seconds(_value), do: :error

  defp chapter_title(tags) when is_map(tags) do
    case Map.get(tags, "title") do
      title when is_binary(title) ->
        trimmed = String.trim(title)
        if trimmed == "", do: :error, else: {:ok, trimmed}

      _other ->
        :error
    end
  end

  defp chapter_title(_tags), do: :error

  # The MP3 encoder delay shifts the chapter times of an MP3 candidate by
  # 1105 samples, so that tolerance follows the source's sample rate. The
  # AAC/M4A container kept the chapter times unchanged, so it only needs the
  # base tolerance.
  def chapter_tolerance(%{codec: "mp3", sample_rate: rate}) do
    max(@chapter_time_tolerance, @mp3_encoder_delay_samples / rate + @chapter_rounding_margin)
  end

  def chapter_tolerance(_format), do: @chapter_time_tolerance

  # The candidate and the published master have to carry the supported source
  # chapters: the same count, the same order, the same titles and the same
  # times within the concrete tolerance. A dropped supported chapter fails
  # here, before the source may be cleaned up.
  def check_chapters(chapters, expected_chapters, tolerance) do
    actual = Enum.flat_map(chapters, &chapter/1)

    if chapter_match?(actual, expected_chapters, tolerance) do
      :ok
    else
      {:error, :chapter_mismatch}
    end
  end

  defp chapter_match?(actual, expected, tolerance)
       when length(actual) == length(expected) do
    actual
    |> Enum.zip(expected)
    |> Enum.all?(fn {chapter, expected_chapter} ->
      chapter.title == expected_chapter.title and
        within_tolerance?(chapter.start, expected_chapter.start, tolerance) and
        within_tolerance?(chapter.end, expected_chapter.end, tolerance)
    end)
  end

  defp chapter_match?(_actual, _expected, _tolerance), do: false

  defp within_tolerance?(actual, expected, tolerance) do
    abs(actual - expected) <= tolerance
  end
end
