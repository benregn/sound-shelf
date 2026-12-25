defmodule SoundShelf.Media.YotoTracks do
  @moduledoc """
  Bounded extraction of one independently playable Yoto chapter part.

  The extractor transcodes one half-open interval from an already validated
  MP3 or AAC/M4A stable source into a caller-reserved private temporary. It
  never stream-copies at arbitrary marks, never normalizes a second time,
  never carries metadata, embedded chapters or artwork, and never chooses a
  caller-supplied output path. Validation probes and strictly decodes the
  finished part before it may be read or uploaded.
  """

  alias SoundShelf.Audio
  alias SoundShelf.Media.FFmpeg

  @max_part_bytes 100_000_000
  @progress_period_seconds 3600

  @type interval :: %{
          start_ms: non_neg_integer(),
          duration_ms: pos_integer(),
          final?: boolean()
        }

  @type prepared :: %{size: pos_integer(), media: map()}

  @doc """
  Extracts and validates one interval into `output_path`.

  `output_path` must already be the storage-owned exclusive temporary. FFmpeg
  is allowed to overwrite exactly that file; this module never creates or
  renames it. The result carries only the validated size and probe metadata.
  """
  @spec extract(String.t(), map(), String.t(), interval(), keyword()) ::
          {:ok, prepared()} | {:error, atom()}
  def extract(source_path, source_media, output_path, interval, opts \\ [])

  def extract(source_path, source_media, output_path, interval, opts)
      when is_binary(source_path) and is_binary(output_path) and is_map(source_media) do
    with {:ok, format} <- FFmpeg.supported_format(source_media),
         :ok <- encode(source_path, output_path, format, interval, opts) do
      validate_part(source_path, output_path, format, interval, opts)
    end
  end

  def extract(_source_path, _source_media, _output_path, _interval, _opts),
    do: {:error, :invalid_part}

  defp encode(source_path, output_path, format, interval, opts) do
    arguments = encode_arguments(source_path, output_path, format, interval)

    with {:ok, executable} <- FFmpeg.executable(opts),
         {:ok, _output} <- run_ffmpeg(executable, arguments, opts) do
      :ok
    else
      {:error, _reason} -> {:error, :encode_failed}
    end
  end

  defp encode_arguments(source_path, output_path, format, interval) do
    input = seekable_input_arguments(source_path, format.demuxer, interval.start_ms)

    [
      "-hide_banner",
      "-nostdin",
      "-v",
      "error",
      "-y"
    ] ++
      input ++
      [
        "-map",
        "0:a:0",
        "-map_metadata",
        "-1",
        "-map_chapters",
        "-1",
        "-ar",
        Integer.to_string(format.sample_rate),
        "-ac",
        Integer.to_string(format.channels)
      ] ++
      duration_arguments(interval) ++
      FFmpeg.encoder_arguments(format) ++
      [
        "-f",
        FFmpeg.output_muxer(format.codec),
        output_path
      ]
  end

  # FFmpeg input arguments end in `-i path`. The accurate input seek belongs
  # immediately before that input; because the audio is transcoded, decoding
  # still starts at the requested time rather than at a stream-copy boundary.
  defp seekable_input_arguments(source_path, demuxer, start_ms) do
    arguments = FFmpeg.input_arguments(demuxer, source_path)
    {before_input, input} = Enum.split(arguments, length(arguments) - 2)
    start_seconds = milliseconds(start_ms)

    before_input ++ ["-ss", start_seconds] ++ input
  end

  defp duration_arguments(%{final?: true}), do: []

  defp duration_arguments(interval) do
    ["-t", milliseconds(interval.duration_ms)]
  end

  defp milliseconds(milliseconds) when is_integer(milliseconds) do
    :erlang.float_to_binary(milliseconds / 1000, decimals: 3)
  end

  defp validate_part(source_path, output_path, format, interval, opts) do
    with {:ok, size} <- part_size(output_path),
         {:ok, media} <- probe_part(output_path),
         :ok <- validate_layout(media, format),
         {:ok, decoded} <- decode_duration(output_path, format, opts),
         :ok <- validate_duration(source_path, output_path, format, interval, decoded, opts) do
      {:ok, %{size: size, media: media}}
    end
  end

  defp part_size(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, size: size}}
      when is_integer(size) and size > 0 and size <= @max_part_bytes ->
        {:ok, size}

      {:ok, %File.Stat{type: :regular}} ->
        {:error, :invalid_part}

      _missing_or_foreign ->
        {:error, :invalid_part}
    end
  end

  defp probe_part(path) do
    case Audio.probe(path) do
      {:ok, media} -> {:ok, media}
      {:error, _reason} -> {:error, :invalid_part}
    end
  end

  defp validate_layout(media, format) do
    with :ok <- FFmpeg.check_candidate_codec(media, format),
         :ok <- FFmpeg.check_candidate_layout(media, format) do
      :ok
    else
      {:error, _reason} -> {:error, :invalid_part}
    end
  end

  defp validate_duration(source_path, output_path, format, interval, decoded, opts) do
    expected = interval.duration_ms / 1000

    if duration_within_tolerance?(decoded, expected, format) do
      :ok
    else
      validate_final_decode(source_path, output_path, format, interval, decoded, opts)
    end
  end

  # The container duration of the stable source can disagree with its decoded
  # EOF. Only a final interval pays for the strict source decode on mismatch;
  # the comparison still uses the same narrow tolerance rather than hiding a
  # missing tail.
  defp validate_final_decode(source_path, _output_path, format, interval, decoded, opts)
       when interval.final? do
    case decode_duration(source_path, format, opts) do
      {:ok, source_decoded} ->
        expected = source_decoded - interval.start_ms / 1000

        if duration_within_tolerance?(decoded, expected, format) do
          :ok
        else
          {:error, :invalid_part}
        end

      {:error, _reason} ->
        {:error, :invalid_part}
    end
  end

  defp validate_final_decode(_source_path, _output_path, _format, _interval, _decoded, _opts),
    do: {:error, :invalid_part}

  defp duration_within_tolerance?(decoded, expected, format) do
    abs(decoded - expected) <= duration_tolerance(format)
  end

  defp duration_tolerance(format) do
    frame_samples = if format.codec == "mp3", do: 1_152, else: 1_024
    2 * frame_samples / format.sample_rate + 0.020
  end

  # A strict decode maps exactly the one audio stream to null with `-xerror`.
  # Progress timestamps describe decoded audio rather than the container's
  # advertised duration.
  # Encoding, output validation and any final-source EOF decode each get
  # only the time still left in the caller's shared deadline. Without this
  # recheck three individually bounded commands could exceed that budget.
  defp run_ffmpeg(executable, arguments, opts) do
    runner_options = FFmpeg.runner_options(opts)
    configured_timeout = Keyword.fetch!(runner_options, :timeout)

    with {:ok, timeout} <- bounded_timeout(opts, configured_timeout) do
      Audio.run(executable, arguments, Keyword.put(runner_options, :timeout, timeout))
    end
  end

  defp bounded_timeout(opts, configured_timeout) do
    case Keyword.get(opts, :deadline_ms) do
      deadline when is_integer(deadline) ->
        remaining = deadline - System.monotonic_time(:millisecond)

        if remaining > 0 do
          {:ok, min(remaining, configured_timeout)}
        else
          {:error, :timeout}
        end

      _no_shared_deadline ->
        {:ok, configured_timeout}
    end
  end

  defp decode_duration(path, format, opts) do
    arguments =
      [
        "-hide_banner",
        "-nostdin",
        "-v",
        "error",
        "-xerror",
        "-stats_period",
        Integer.to_string(@progress_period_seconds),
        "-progress",
        "pipe:2"
      ] ++
        FFmpeg.input_arguments(format.demuxer, path) ++
        ["-map", "0:a:0", "-f", "null", "-"]

    with {:ok, executable} <- FFmpeg.executable(opts),
         {:ok, output} <- run_ffmpeg(executable, arguments, opts),
         true <- FFmpeg.clean_diagnostics?(output.stderr),
         {:ok, duration} <- FFmpeg.decoded_duration(output.stderr) do
      {:ok, duration}
    else
      _failed -> {:error, :decode_failed}
    end
  end
end
