defmodule SoundShelf.Media.Chapters do
  @moduledoc """
  Internal chapter-write and chapter-restoration machinery for the media namespace.

  This module owns the chapter feature whole: positions validation, the
  positions-to-write derivation, FFmetadata generation, file classification,
  the stream-copy remux and verification, and original-master restoration
  checks. The pure parsing, matching and tolerance knowledge lives in
  `SoundShelf.Media.ChapterShape`. It is not part of the public media facade.
  """

  alias SoundShelf.Audio
  alias SoundShelf.Media.ChapterShape
  alias SoundShelf.Media.FFmpeg
  alias SoundShelf.Media.Verification
  alias SoundShelf.Storage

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

  def write_chapters(reference, positions_ms, opts \\ []) do
    with {:ok, master_path} <- Storage.resolve_master(reference, FFmpeg.storage_options(opts)),
         {:ok, media} <- probe_master(master_path, opts),
         {:ok, plan} <- write_plan(positions_ms, media) do
      case state_of(media.chapters, plan) do
        :match ->
          {:ok, %{outcome: :already_written}}

        :mismatch ->
          {:ok, %{outcome: :chapters_mismatch}}

        :absent ->
          write_supported_replacement(reference, master_path, media, plan, opts)
      end
    end
  end

  # The no-op classifications are the file's truth even when the mutation's
  # own format gate would refuse it. Only an owed write pays that gate.
  defp write_supported_replacement(reference, master_path, media, plan, opts) do
    with {:ok, format} <- FFmpeg.supported_format(media),
         :ok <- check_first_chapter_start(format, plan) do
      write_replacement(reference, master_path, media, format, plan, opts)
    end
  end

  defp write_replacement(reference, master_path, media, format, plan, opts) do
    with {:ok, replaced} <-
           Storage.replace_master(
             reference,
             &remux_chapters(master_path, &1, media, format, plan, opts),
             FFmpeg.storage_options(opts)
           ) do
      {:ok, Map.put(replaced, :outcome, :written)}
    end
  end

  def restore_original_master(reference, opts \\ []) do
    with {:ok, master_path} <- Storage.resolve_master(reference, FFmpeg.storage_options(opts)),
         {:ok, master_media} <- probe_master(master_path, opts) do
      case Map.get(master_media, :chapters) do
        chapters when chapters in [[], nil] ->
          {:ok, %{outcome: :already_chapterless}}

        _chaptered ->
          restore_supported_replacement(reference, master_path, master_media, opts)
      end
    end
  end

  # Restoration is the mutation that needs the supported-format gate; the
  # chapterless no-op is only the file's already-restored truth.
  defp restore_supported_replacement(reference, master_path, master_media, opts) do
    with {:ok, _format} <- FFmpeg.supported_format(master_media) do
      restore_replacement(reference, master_path, master_media, opts)
    end
  end

  defp restore_replacement(reference, master_path, master_media, opts) do
    with {:ok, restored} <-
           Storage.restore_master_backup(
             reference,
             &verify_original_backup(&1, master_path, master_media, opts),
             FFmpeg.storage_options(opts)
           ) do
      {:ok, Map.put(restored, :outcome, :restored)}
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

  # The initial master probe is the operation's boundary with the job's
  # old master-read composition. Its failure is tagged with the concrete
  # probe atom so the worker can keep the master-unavailability retry
  # contract without guessing the phase from atoms that later verification
  # steps also use.
  defp probe_master(master_path, opts) do
    case Audio.probe(master_path, FFmpeg.probe_options(opts)) do
      {:ok, media} -> {:ok, media}
      {:error, reason} -> {:error, {:initial_probe, reason}}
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

  defp state_of(chapters, _plan) when chapters in [[], nil], do: :absent

  defp state_of(chapters, plan) do
    case ChapterShape.check_remuxed_chapters(chapters, plan) do
      :ok -> :match
      {:error, _reason} -> :mismatch
    end
  end

  # The backup of a chapter write must be the chapterless original. One
  # that itself carries chapters is foreign no matter what else it contains.
  defp check_no_embedded_chapters(%{chapters: chapters}) when chapters in [[], nil], do: :ok
  defp check_no_embedded_chapters(_media), do: {:error, :chapters_exist}

  # The AAC/M4A muxer writes the first chapter at zero no matter which start
  # the metadata carries, so a nonzero first start can never verify. It is
  # refused before the remux with its own reason instead of spending the
  # remux to discover the same fact as a generic chapter mismatch. Positions
  # input makes that unreachable through the public operation — the shared
  # derivation always writes the AAC zero — so the guard remains only as the
  # invariant beside the rule it protects.
  defp check_first_chapter_start(%{codec: "aac"}, [%{start_ms: start_ms} | _rest])
       when start_ms != 0,
       do: {:error, :first_chapter_not_at_zero}

  defp check_first_chapter_start(_format, _plan), do: :ok

  @doc """
  Checks embedded chapters against the exact write plan without writing.

  A chapterless file is usable for the positions. A chaptered file must carry
  exactly the helper's write plan: malformed or extra raw chapters are a
  mismatch even when the supported-chapter parser would discard them. The
  media layout must still be one of the supported MP3 or AAC/M4A layouts.
  """
  @spec check_marked_chapters(map(), [integer()]) :: :ok | {:error, atom()}
  def check_marked_chapters(media, positions_ms) when is_map(media) do
    with {:ok, plan} <- write_plan(positions_ms, media),
         {:ok, _format} <- FFmpeg.supported_format(media) do
      embedded_chapters_match(Map.get(media, :chapters), plan)
    end
  end

  def check_marked_chapters(_media, _positions_ms), do: {:error, :invalid_chapters}

  defp embedded_chapters_match(chapters, _plan) when chapters in [[], nil], do: :ok

  defp embedded_chapters_match(chapters, plan) when is_list(chapters) do
    if length(chapters) == length(plan) do
      ChapterShape.check_remuxed_chapters(chapters, plan)
    else
      {:error, :chapter_mismatch}
    end
  end

  defp embedded_chapters_match(_chapters, _plan), do: {:error, :chapter_mismatch}

  # The operation's positions are the listener's draft marks in whole
  # milliseconds: a nonempty set of non-negative integers. Sorting is part of
  # the shared derivation, while a duplicate position can never become a
  # strictly increasing chapter sequence. The raw positions are validated
  # before the codec adjustment so an AAC first start cannot hide input the
  # write never accepted.
  def write_plan(positions_ms, media) do
    with {:ok, positions_ms} <- valid_positions(positions_ms),
         :ok <- positions_within_duration(positions_ms, media.duration) do
      marks = chapter_plan(positions_ms, media.codec)
      {:ok, build_chapter_plan(marks, media.duration)}
    end
  end

  defp valid_positions(positions_ms) when is_list(positions_ms) do
    if positions_ms != [] and proper_positions?(positions_ms) do
      sorted = Enum.sort(positions_ms)

      if strictly_increasing?(sorted) do
        {:ok, sorted}
      else
        {:error, :invalid_chapters}
      end
    else
      {:error, :invalid_chapters}
    end
  end

  defp valid_positions(_positions_ms), do: {:error, :invalid_chapters}

  # Only a proper list of non-negative integer positions is input to the
  # write. An improper list is malformed input, not an exception.
  defp proper_positions?([position | rest]) when is_integer(position) and position >= 0,
    do: proper_positions?(rest)

  defp proper_positions?([]), do: true

  defp proper_positions?(_improper_or_invalid), do: false

  defp strictly_increasing?([first, second | rest]),
    do: first < second and strictly_increasing?([second | rest])

  defp strictly_increasing?(_single_or_empty), do: true

  # Every chapter ends inside the audio: the final start is strictly inside
  # the container duration even after the millisecond rounding. For an integer
  # millisecond position, staying below the rounded duration already implies
  # the unrounded seconds comparison — without dividing an arbitrary integer.
  defp positions_within_duration(positions_ms, duration) do
    last = List.last(positions_ms)

    if last < round(duration * 1000) do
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
