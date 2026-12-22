defmodule SoundShelf.Media.Chapters do
  @moduledoc """
  Internal chapter-write and chapter-restoration machinery for the media namespace.

  This module owns the chapter feature whole: the positions-to-write
  derivation, write-plan validation, mark normalization and ordering,
  FFmetadata generation, stream-copy remux verification, chapter-state
  comparison and original-master restoration checks. The pure parsing,
  matching and tolerance knowledge lives in `SoundShelf.Media.ChapterShape`.
  It is not part of the public media facade.
  """

  alias SoundShelf.Audio
  alias SoundShelf.Media.ChapterShape
  alias SoundShelf.Media.FFmpeg
  alias SoundShelf.Media.Verification
  alias SoundShelf.Storage

  @max_label_length 512

  def chapter_plan(positions_ms, codec) when is_list(positions_ms) and is_binary(codec) do
    chapters =
      positions_ms
      |> Enum.sort()
      |> Enum.with_index(1)
      |> Enum.map(fn {position_ms, number} ->
        %{start: position_ms / 1000, title: "Chapter #{number}"}
      end)

    adjust_first_start(chapters, codec)
  end

  # The AAC/M4A muxer writes the first chapter at zero no matter which start
  # the metadata carries, so the write plan starts there too: the file then
  # carries exactly what the listener reviewed, and the first chapter keeps
  # its title instead of inventing an extra one.
  defp adjust_first_start([first | rest], "aac"), do: [%{first | start: 0.0} | rest]
  defp adjust_first_start(chapters, _codec), do: chapters

  def write_chapters(reference, chapters, opts \\ []) do
    with {:ok, master_path} <- Storage.resolve_master(reference, FFmpeg.storage_options(opts)),
         {:ok, media} <- Audio.probe(master_path, FFmpeg.probe_options(opts)),
         {:ok, format} <- FFmpeg.supported_format(media),
         :ok <- check_no_embedded_chapters(media),
         {:ok, plan} <- validated_write_plan(chapters, media.duration),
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
         {:ok, _format} <- FFmpeg.supported_format(master_media) do
      Storage.restore_master_backup(
        reference,
        &verify_original_backup(&1, master_path, master_media, opts),
        FFmpeg.storage_options(opts)
      )
    end
  end

  # The backup must be the original media the chapter write preserved: the
  # same supported format and layout, no chapters, byte-identical compressed
  # audio and the same supported tags and artwork. The preservation contract
  # of the chaptered master carries exactly those expectations, with chapter
  # absence as the restored shape, and the backup is verified against it.
  #
  # The restore keeps its own refusal precedence: a backup that itself
  # carries chapters is foreign no matter what else is wrong with it, so
  # the chapter check runs where it always ran — right after the backup's
  # codec and layout, before any audio or tag comparison — and its refusal
  # is the restore's own chapters_exist. The absent-shape contract can
  # still only mismatch on chapters that exist, so the mapping behind it
  # stays as the same refusal.
  defp verify_original_backup(backup_path, master_path, master_media, opts) do
    with {:ok, contract} <-
           Verification.PreservationContract.build(
             master_path,
             master_media,
             :absent,
             :preserved,
             opts
           ),
         :ok <- check_backup_chapters(backup_path, contract, opts) do
      case Verification.PreservationContract.check(contract, backup_path, opts) do
        {:error, :chapter_mismatch} -> {:error, :chapters_exist}
        other -> other
      end
    end
  end

  # The restore's own early chapter check of the backup: probe, codec and
  # layout first — a backup that fails them is answered with the contract's
  # own atoms — then the embedded-chapters refusal, before the contract
  # pays for the audio and tag comparisons. The contract probes the backup
  # again for its own chain; the restore is rare enough that the second
  # probe costs less than the precedence is worth.
  defp check_backup_chapters(backup_path, contract, opts) do
    with {:ok, media} <- FFmpeg.probe_candidate(backup_path, opts),
         :ok <- FFmpeg.check_candidate_codec(media, contract),
         :ok <- FFmpeg.check_candidate_layout(media, contract) do
      check_no_embedded_chapters(media)
    end
  end

  def chapters_state(reference, chapters, opts \\ []) do
    with {:ok, master_path} <- Storage.resolve_master(reference, FFmpeg.storage_options(opts)),
         {:ok, media} <- Audio.probe(master_path, FFmpeg.probe_options(opts)),
         {:ok, plan} <- validated_write_plan(chapters, media.duration) do
      {:ok, state_of(media.chapters, plan)}
    end
  end

  defp state_of(chapters, _plan) when chapters in [[], nil], do: :absent

  defp state_of(chapters, plan) do
    case ChapterShape.check_remuxed_chapters(chapters, plan) do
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
  defp validated_write_plan(chapters, duration) when is_list(chapters) do
    with {:ok, marks} <- normalize_marks(chapters),
         :ok <- ordered_marks(marks),
         :ok <- marks_within_duration(marks, duration) do
      {:ok, build_chapter_plan(marks, duration)}
    end
  end

  defp validated_write_plan(_chapters, _duration), do: {:error, :invalid_chapters}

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
           {:ok, contract} <-
             Verification.PreservationContract.build(
               master_path,
               media,
               {:exactly, plan},
               :preserved,
               opts
             ),
           :ok <- remux_master(master_path, temporary, metadata_path, media, format, opts) do
        Verification.PreservationContract.check(contract, temporary, opts)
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
end
