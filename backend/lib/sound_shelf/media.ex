defmodule SoundShelf.Media do
  @moduledoc """
  Prepares a private, normalized MP3 candidate from an owned staged source.

  The staged source is resolved through `SoundShelf.Storage`, probed with the
  approved demuxer, measured with the FFmpeg `loudnorm` filter and encoded
  once with `libmp3lame -q:a 2` into a generated, exclusively created attempt
  directory. The measurement pass writes no file: it measures the source and
  discards the audio. The single encode pass applies the measured values, so
  no lossy intermediate exists.

  Normalization targets -16 LUFS integrated loudness and -2 dBTP true peak.
  `loudnorm` applies its linear mode when every measured value is supplied and
  the linear constraints hold, and reverts to its dynamic mode otherwise. The
  dynamic mode works at 192 kHz, so the encode sets the output sample rate
  explicitly to the source rate and keeps the source channel layout.

  Every invocation uses a shell-free argument array, only the local `file`
  protocol, the forced `mp3` demuxer and a finite deadline of six hours per
  invocation. The measurement and the encode each get their own deadline, so
  the preparation budget is the sum of both, not a six-hour total. The source
  sample rate and channel layout are kept explicitly; a source the encoder
  cannot represent is rejected instead of being resampled. AAC sources are
  not prepared here; staging and probing of AAC are unchanged.

  The returned candidate is explicitly unverified. This module does not check
  the encoded file yet, so no caller may treat a candidate as a published
  master or as proof of a complete recording.
  """

  require Logger

  alias SoundShelf.Media.{Probe, Runner}
  alias SoundShelf.Storage

  @target_loudness -16.0
  @target_true_peak -2.0
  @default_timeout 6 * 60 * 60 * 1_000
  @default_output_limit 262_144
  @default_diagnostic_limit 262_144
  @max_label_length 512
  # The sample rates libmp3lame accepts for MPEG audio.
  @supported_sample_rates [8_000, 11_025, 12_000, 16_000, 22_050, 24_000, 32_000, 44_100, 48_000]

  defmodule Candidate do
    @moduledoc """
    An owned, normalized candidate that has not been verified yet.

    This result is internal until a later increment checks the encoded file.
    `status` stays `:unverified`, so a candidate is never a published master.
    """

    @type t :: %__MODULE__{
            status: atom(),
            candidate_reference: String.t(),
            sample_rate: pos_integer(),
            channels: pos_integer(),
            source_duration: float(),
            measurement: map()
          }

    defstruct status: :unverified,
              candidate_reference: nil,
              sample_rate: nil,
              channels: nil,
              source_duration: nil,
              measurement: %{}
  end

  # Prepares an owned MP3 candidate from a staged upload reference. This helper
  # is internal and its result is unverified. `metadata` carries the entered
  # `title` and `author`, which become the candidate's title and artist tags.
  # The remaining options are trusted application settings: the storage
  # `root`, the FFmpeg `executable` and the per-invocation `timeout`,
  # `output_limit` and `diagnostic_limit`.
  @doc false
  @spec prepare_candidate(map(), map(), keyword()) :: {:ok, Candidate.t()} | {:error, atom()}
  def prepare_candidate(reference, metadata, opts \\ []) do
    with {:ok, title, author} <- labels(metadata),
         {:ok, source} <- resolve(reference, opts),
         {:ok, media} <- Probe.probe(source, Keyword.get(opts, :probe, [])),
         {:ok, format} <- supported_format(media),
         {:ok, measurement} <- measure(source, opts) do
      encode_candidate(reference, source, format, measurement, title, author, opts)
    end
  end

  # Only the implemented `title` and `author` are accepted. Optional metadata
  # that this increment does not implement is rejected instead of being
  # silently ignored.
  defp labels(%{title: title, author: author} = metadata) when map_size(metadata) == 2 do
    with {:ok, title} <- label(title),
         {:ok, author} <- label(author) do
      {:ok, title, author}
    end
  end

  defp labels(_metadata), do: {:error, :invalid_metadata}

  defp label(value) when is_binary(value) do
    trimmed = String.trim(value)

    if trimmed != "" and String.length(trimmed) <= @max_label_length do
      {:ok, trimmed}
    else
      {:error, :invalid_metadata}
    end
  end

  defp label(_value), do: {:error, :invalid_metadata}

  defp resolve(reference, opts) do
    case Storage.resolve_upload(reference, storage_options(opts)) do
      {:ok, source} -> {:ok, source}
      {:error, _reason} -> {:error, :invalid_reference}
    end
  end

  defp supported_format(media) do
    with {:ok, stream} <- audio_stream(media),
         :ok <- check_codec(media.codec),
         :ok <- check_channels(stream.channels),
         :ok <- check_sample_rate(stream.sample_rate) do
      {:ok,
       %{
         sample_rate: stream.sample_rate,
         channels: stream.channels,
         duration: media.duration
       }}
    end
  end

  defp audio_stream(media) do
    case Enum.find(media.streams, &(&1.type == "audio")) do
      nil -> {:error, :invalid_media}
      stream -> {:ok, stream}
    end
  end

  defp check_codec("mp3"), do: :ok
  defp check_codec(_codec), do: {:error, :unsupported_format}

  defp check_channels(channels) when channels in [1, 2], do: :ok
  defp check_channels(_channels), do: {:error, :unsupported_channels}

  defp check_sample_rate(rate) when rate in @supported_sample_rates, do: :ok
  defp check_sample_rate(_rate), do: {:error, :unsupported_sample_rate}

  defp measure(source, opts) do
    with {:ok, executable} <- executable(opts),
         {:ok, output} <-
           Runner.run(executable, measurement_arguments(source), runner_options(opts)),
         {:ok, stats} <- parse_stats(output.stdout) do
      measured_values(stats)
    end
  end

  defp measured_values(stats) do
    with {:ok, input_i} <- measured_number(stats, "input_i"),
         {:ok, input_tp} <- measured_number(stats, "input_tp"),
         {:ok, input_lra} <- measured_number(stats, "input_lra"),
         {:ok, input_thresh} <- measured_number(stats, "input_thresh"),
         {:ok, target_offset} <- measured_number(stats, "target_offset") do
      {:ok,
       %{
         input_i: input_i,
         input_tp: input_tp,
         input_lra: input_lra,
         input_thresh: input_thresh,
         target_offset: target_offset
       }}
    end
  end

  defp measured_number(stats, key) do
    case Map.fetch(stats, key) do
      {:ok, value} when is_binary(value) ->
        case Float.parse(value) do
          {number, ""} -> {:ok, number}
          _other -> {:error, :unmeasurable_audio}
        end

      _other ->
        {:error, :invalid_measurement}
    end
  end

  defp encode_candidate(reference, source, format, measurement, title, author, opts) do
    case Storage.allocate_candidate_attempt(reference, storage_options(opts)) do
      {:ok, attempt} ->
        case encode(source, format, measurement, attempt, title, author, opts) do
          {:ok, stats} ->
            {:ok,
             %Candidate{
               candidate_reference: attempt.candidate_reference,
               sample_rate: format.sample_rate,
               channels: format.channels,
               source_duration: format.duration,
               measurement: Map.put(measurement, :normalization_type, normalization_type(stats))
             }}

          {:error, reason} ->
            discard(attempt, opts)
            {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp encode(source, format, measurement, attempt, title, author, opts) do
    arguments =
      encode_arguments(source, format, measurement, attempt.candidate_path, title, author)

    with {:ok, executable} <- executable(opts),
         {:ok, output} <- Runner.run(executable, arguments, runner_options(opts)),
         true <- candidate_written?(attempt.candidate_path) do
      harden(attempt.candidate_path)
      {:ok, encode_stats(output.stdout)}
    else
      false -> {:error, :candidate_missing}
      {:error, reason} -> {:error, reason}
    end
  end

  # The candidate stays private because its attempt directory is private. The
  # mode only matters once a later step moves the file.
  defp harden(path) do
    case File.chmod(path, 0o600) do
      :ok -> :ok
      {:error, _reason} -> :ok
    end
  end

  defp candidate_written?(path) do
    match?({:ok, %File.Stat{type: :regular}}, File.lstat(path))
  end

  defp discard(attempt, opts) do
    case Storage.discard_candidate_attempt(attempt, storage_options(opts)) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "candidate_cleanup_failed event=candidate_cleanup_failed id=#{attempt.audiobook_id} operation=discard reason=#{reason}"
        )

        :ok
    end
  end

  defp measurement_arguments(source) do
    [
      "-hide_banner",
      "-nostdin",
      "-v",
      "error",
      "-protocol_whitelist",
      "file",
      "-f",
      "mp3",
      "-i",
      source,
      "-af",
      loudnorm_filter("print_format=json:stats_file=-"),
      "-f",
      "null",
      "-"
    ]
  end

  defp encode_arguments(source, format, measurement, path, title, author) do
    [
      "-hide_banner",
      "-nostdin",
      "-v",
      "error",
      "-n",
      "-protocol_whitelist",
      "file",
      "-f",
      "mp3",
      "-i",
      source,
      "-map",
      "0:a:0",
      "-af",
      loudnorm_filter(encode_filter_options(measurement)),
      "-ar",
      Integer.to_string(format.sample_rate),
      "-ac",
      Integer.to_string(format.channels),
      "-c:a",
      "libmp3lame",
      "-q:a",
      "2",
      "-metadata",
      "title=#{title}",
      "-metadata",
      "artist=#{author}",
      "-f",
      "mp3",
      path
    ]
  end

  defp loudnorm_filter(options) do
    "loudnorm=I=#{@target_loudness}:TP=#{@target_true_peak}:#{options}"
  end

  defp encode_filter_options(measurement) do
    Enum.join(
      [
        "measured_I=#{measurement.input_i}",
        "measured_TP=#{measurement.input_tp}",
        "measured_LRA=#{measurement.input_lra}",
        "measured_thresh=#{measurement.input_thresh}",
        "offset=#{measurement.target_offset}",
        "linear=true",
        "print_format=json",
        "stats_file=-"
      ],
      ":"
    )
  end

  defp parse_stats(stdout) do
    case Jason.decode(stdout) do
      {:ok, stats} when is_map(stats) -> {:ok, stats}
      _other -> {:error, :invalid_measurement}
    end
  end

  # The encode statistics only report which normalization mode was applied, so
  # an unreadable report never fails an otherwise successful encode.
  defp encode_stats(stdout) do
    case parse_stats(stdout) do
      {:ok, stats} -> stats
      {:error, _reason} -> %{}
    end
  end

  defp normalization_type(stats) do
    case stats do
      %{"normalization_type" => "linear"} -> :linear
      %{"normalization_type" => "dynamic"} -> :dynamic
      _other -> nil
    end
  end

  defp executable(opts) do
    case Keyword.get(opts, :executable, System.find_executable("ffmpeg")) do
      executable when is_binary(executable) -> {:ok, executable}
      _other -> {:error, :executable_not_found}
    end
  end

  defp runner_options(opts) do
    [
      timeout: Keyword.get(opts, :timeout, @default_timeout),
      output_limit: Keyword.get(opts, :output_limit, @default_output_limit),
      diagnostic_limit: Keyword.get(opts, :diagnostic_limit, @default_diagnostic_limit)
    ]
  end

  defp storage_options(opts) do
    case Keyword.fetch(opts, :root) do
      {:ok, root} -> [root: root]
      :error -> []
    end
  end
end
