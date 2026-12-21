defmodule SoundShelf.Media.Chapters do
  @moduledoc """
  Internal chapter-write and chapter-restoration machinery for the media namespace.

  This module owns the chapter feature whole: write-plan validation, mark
  normalization and ordering, FFmetadata generation, probed-chapter parsing
  and matching, stream-copy remux verification, chapter-state comparison and
  original-master restoration checks. It is not part of the public media facade.
  """

  alias SoundShelf.Audio
  alias SoundShelf.Media.Artwork
  alias SoundShelf.Media.FFmpeg
  alias SoundShelf.Media.Metadata
  alias SoundShelf.Storage

  @max_label_length 512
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

  def write_chapters(reference, chapters, opts \\ []) do
    with {:ok, master_path} <- Storage.resolve_master(reference, FFmpeg.storage_options(opts)),
         {:ok, media} <- Audio.probe(master_path, FFmpeg.probe_options(opts)),
         {:ok, format} <- FFmpeg.supported_format(media),
         :ok <- check_no_embedded_chapters(media),
         {:ok, plan} <- chapter_plan(chapters, media.duration),
         :ok <- check_first_chapter_start(format, plan) do
      Storage.replace_master(
        reference,
        &remux_chapters(master_path, &1, media, format, plan, opts),
        FFmpeg.storage_options(opts)
      )
    end
  end

  def restore_original_master(reference, opts \\ []) do
    with {:ok, master_path} <- Storage.resolve_master(reference, FFmpeg.storage_options(opts)),
         {:ok, master_media} <- Audio.probe(master_path, FFmpeg.probe_options(opts)),
         {:ok, format} <- FFmpeg.supported_format(master_media) do
      Storage.restore_master_backup(
        reference,
        &verify_original_backup(&1, master_path, master_media, format, opts),
        FFmpeg.storage_options(opts)
      )
    end
  end

  # The backup must be the original media the chapter write preserved: the
  # same supported format and layout, no chapters, byte-identical compressed
  # audio and the same supported tags and artwork. These are the write's own
  # comparisons, with the backup as the candidate and chapter absence as the
  # restored shape.
  defp verify_original_backup(backup_path, master_path, master_media, format, opts) do
    with {:ok, media} <- FFmpeg.probe_candidate(backup_path, opts),
         :ok <- FFmpeg.check_candidate_codec(media, format),
         :ok <- FFmpeg.check_candidate_layout(media, format),
         :ok <- check_no_embedded_chapters(media),
         :ok <- check_identical_audio(master_path, backup_path, format.demuxer, opts),
         :ok <- Metadata.check_remuxed_tags(media.tags, master_media.tags) do
      Artwork.check_remuxed_artwork(
        media,
        master_path,
        backup_path,
        master_media,
        format.demuxer,
        opts
      )
    end
  end

  def chapters_state(reference, chapters, opts \\ []) do
    with {:ok, master_path} <- Storage.resolve_master(reference, FFmpeg.storage_options(opts)),
         {:ok, media} <- Audio.probe(master_path, FFmpeg.probe_options(opts)),
         {:ok, plan} <- chapter_plan(chapters, media.duration) do
      {:ok, state_of(media.chapters, plan)}
    end
  end

  defp state_of(chapters, _plan) when chapters in [[], nil], do: :absent

  defp state_of(chapters, plan) do
    case check_remuxed_chapters(chapters, plan) do
      :ok -> :match
      {:error, _reason} -> :mismatch
    end
  end

  # The chapter helper exists for chapterless books: a master that already
  # carries embedded chapters is never rewritten by this operation, because
  # the write would silently replace them. The job layer probes the file
  # itself for its retry decision; this guard keeps the mutating operation
  # honest no matter which caller reaches it.
  defp check_no_embedded_chapters(%{chapters: []}), do: :ok
  defp check_no_embedded_chapters(_media), do: {:error, :chapters_exist}

  # The AAC/M4A muxer writes the first chapter at zero no matter which start
  # the metadata carries, so a nonzero first start can never verify. It is
  # refused before the remux with its own reason instead of spending the
  # remux to discover the same fact as a generic chapter mismatch.
  defp check_first_chapter_start(%{codec: "aac"}, [%{start_ms: start_ms} | _rest])
       when start_ms != 0,
       do: {:error, :first_chapter_not_at_zero}

  defp check_first_chapter_start(_format, _plan), do: :ok

  # The chapter-write plan validates the caller's marks once and derives the
  # millisecond container times both the metadata file and the verification
  # compare against.
  defp chapter_plan(chapters, duration) when is_list(chapters) do
    with {:ok, marks} <- normalize_marks(chapters),
         :ok <- ordered_marks(marks),
         :ok <- marks_within_duration(marks, duration) do
      {:ok, build_chapter_plan(marks, duration)}
    end
  end

  defp chapter_plan(_chapters, _duration), do: {:error, :invalid_chapters}

  defp normalize_marks([]), do: {:error, :invalid_chapters}

  defp normalize_marks(chapters) do
    marks =
      Enum.reduce_while(chapters, [], fn
        %{start: start, title: title}, acc when is_number(start) and is_binary(title) ->
          trimmed = String.trim(title)

          if start >= 0 and trimmed != "" and String.length(trimmed) <= @max_label_length and
               not Regex.match?(~r/[\x00-\x1F\x7F]/u, trimmed) do
            {:cont, [%{start: start * 1.0, title: trimmed} | acc]}
          else
            {:halt, :error}
          end

        _invalid_mark, _acc ->
          {:halt, :error}
      end)

    case marks do
      :error -> {:error, :invalid_chapters}
      marks -> {:ok, Enum.reverse(marks)}
    end
  end

  # The starts are strictly increasing in seconds and stay strictly
  # increasing after the millisecond rounding, so no chapter collapses into
  # its neighbor.
  defp ordered_marks(marks) do
    starts = Enum.map(marks, & &1.start)
    rounded = Enum.map(starts, &round(&1 * 1000))

    if strictly_increasing?(starts) and strictly_increasing?(rounded) do
      :ok
    else
      {:error, :invalid_chapters}
    end
  end

  defp strictly_increasing?([first, second | rest]),
    do: first < second and strictly_increasing?([second | rest])

  defp strictly_increasing?(_single_or_empty), do: true

  # Every chapter ends inside the audio: the final start is strictly inside
  # the container duration even after the millisecond rounding.
  defp marks_within_duration(marks, duration) do
    last = List.last(marks)

    if last.start < duration and round(last.start * 1000) < round(duration * 1000) do
      :ok
    else
      {:error, :invalid_chapters}
    end
  end

  defp build_chapter_plan(marks, duration) do
    starts = Enum.map(marks, &round(&1.start * 1000))
    ends = tl(starts) ++ [round(duration * 1000)]

    marks
    |> Enum.zip(starts)
    |> Enum.zip(ends)
    |> Enum.map(fn {{mark, start_ms}, end_ms} ->
      %{start_ms: start_ms, end_ms: end_ms, title: mark.title}
    end)
  end

  # The metadata file is a sibling of the temporary inside the reserved
  # directory, so it is private exactly like the temporary. Its removal is
  # an `after` for the same reason the temporary's is.
  defp remux_chapters(master_path, temporary, media, format, plan, opts) do
    metadata_path = temporary <> ".ffmeta"

    try do
      with :ok <- write_ffmetadata(metadata_path, plan),
           :ok <- remux_master(master_path, temporary, metadata_path, media, format, opts) do
        verify_chaptered(master_path, temporary, media, format, plan, opts)
      end
    after
      File.rm(metadata_path)
    end
  end

  defp write_ffmetadata(metadata_path, plan) do
    case File.write(metadata_path, ffmetadata_content(plan)) do
      :ok -> :ok
      {:error, _reason} -> {:error, :chapter_remux_failed}
    end
  end

  defp ffmetadata_content(plan) do
    chapters =
      Enum.map_join(plan, fn chapter ->
        "[CHAPTER]\n" <>
          "TIMEBASE=1/1000\n" <>
          "START=#{chapter.start_ms}\n" <>
          "END=#{chapter.end_ms}\n" <>
          "title=#{escape_ffmetadata(chapter.title)}\n"
      end)

    ";FFMETADATA1\n" <> chapters
  end

  # Keys and values in the FFmetadata format escape the structural
  # characters; control characters are refused by the validation instead.
  defp escape_ffmetadata(value) do
    value
    |> String.replace("\\", "\\\\")
    |> String.replace("=", "\\=")
    |> String.replace(";", "\\;")
    |> String.replace("#", "\\#")
  end

  # The remux copies the audio packets and the supported attached picture
  # unchanged and takes the chapters from the metadata input only. The
  # video mapping is conditional: a master without artwork has no video
  # stream to map.
  defp remux_master(master_path, temporary, metadata_path, media, format, opts) do
    arguments =
      ["-hide_banner", "-nostdin", "-v", "error", "-n"] ++
        FFmpeg.input_arguments(format.demuxer, master_path) ++
        ["-protocol_whitelist", "file", "-f", "ffmetadata", "-i", metadata_path] ++
        ["-map", "0:a:0"] ++
        remux_artwork_arguments(media) ++
        [
          "-map_metadata",
          "0",
          "-map_chapters",
          "1",
          "-c",
          "copy",
          "-f",
          FFmpeg.output_muxer(format.codec),
          temporary
        ]

    with {:ok, executable} <- FFmpeg.executable(opts),
         {:ok, _output} <- Audio.run(executable, arguments, FFmpeg.runner_options(opts)),
         {:ok, %File.Stat{type: :regular}} <- File.lstat(temporary) do
      :ok
    else
      {:error, reason} -> {:error, reason}
      _unexpected -> {:error, :chapter_remux_failed}
    end
  end

  defp remux_artwork_arguments(%{artwork: [_single]}),
    do: ["-map", "0:v:0", "-disposition:v:0", "attached_pic"]

  defp remux_artwork_arguments(_media), do: []

  # The candidate is verified against the current master before anything is
  # replaced: identical compressed audio, the same supported tags and
  # artwork, and exactly the requested ordered chapter times and labels
  # within the one-millisecond container timebase.
  defp verify_chaptered(master_path, temporary, master_media, format, plan, opts) do
    with {:ok, media} <- FFmpeg.probe_candidate(temporary, opts),
         :ok <- FFmpeg.check_candidate_codec(media, format),
         :ok <- FFmpeg.check_candidate_layout(media, format),
         :ok <- check_identical_audio(master_path, temporary, format.demuxer, opts),
         :ok <- Metadata.check_remuxed_tags(media.tags, master_media.tags),
         :ok <-
           Artwork.check_remuxed_artwork(
             media,
             master_path,
             temporary,
             master_media,
             format.demuxer,
             opts
           ) do
      check_remuxed_chapters(media.chapters, plan)
    end
  end

  # The compressed audio stream is hashed without decoding, so identical
  # hashes prove the copy kept the audio bytes exactly.
  defp check_identical_audio(master_path, temporary, demuxer, opts) do
    with {:ok, master_hash} <- audio_stream_hash(master_path, demuxer, opts),
         {:ok, candidate_hash} <- audio_stream_hash(temporary, demuxer, opts) do
      if master_hash == candidate_hash do
        :ok
      else
        {:error, :audio_mismatch}
      end
    end
  end

  defp audio_stream_hash(path, demuxer, opts) do
    arguments =
      ["-hide_banner", "-nostdin", "-v", "error"] ++
        FFmpeg.input_arguments(demuxer, path) ++
        ["-map", "0:a:0", "-c", "copy", "-f", "streamhash", "-hash", "sha256", "-"]

    with {:ok, executable} <- FFmpeg.executable(opts),
         {:ok, output} <- Audio.run(executable, arguments, FFmpeg.runner_options(opts)) do
      parse_stream_hash(output.stdout)
    end
  end

  defp parse_stream_hash(stdout) do
    line =
      stdout
      |> String.split("\n", trim: true)
      |> Enum.find(&String.starts_with?(&1, "0,a,SHA256="))

    case line do
      nil ->
        {:error, :invalid_media}

      line ->
        hash = String.replace_prefix(line, "0,a,SHA256=", "")

        if Regex.match?(~r/^[0-9a-f]{64}$/, hash) do
          {:ok, hash}
        else
          {:error, :invalid_media}
        end
    end
  end

  defp check_remuxed_chapters(candidate_chapters, plan) do
    expected =
      Enum.map(plan, fn chapter ->
        %{start: chapter.start_ms / 1000, end: chapter.end_ms / 1000, title: chapter.title}
      end)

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
